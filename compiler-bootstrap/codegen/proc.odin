package codegen

import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lir"
import "seam:compiler-bootstrap/types"

@(private)
gen_proc :: proc(g: ^Gen, index: int) {
    p  := g.m.procs[index]
    lp := g.out.procs[g.procs[index]]
    g.p = p
    g.lp = lp
    g.sret = nil
    lir.make_body(g.out, lp)
    g.vals = make([]lir.Value, len(p.reg_types), context.temp_allocator)
    g.is_mem = make([]bool, len(p.reg_types), context.temp_allocator)
    g.slots = make([]lir.Slot, len(p.slots), context.temp_allocator)
    g.blocks = make([]lir.Block_Id, len(p.blocks), context.temp_allocator)
    g.block_extra = make([][dynamic]lir.Block_Id, len(p.blocks), context.temp_allocator)
    for &extra in g.block_extra {
        extra.allocator = context.temp_allocator
    }

    for s in p.scopes {
        ls := lir.Scope_Info{parent = lir.Scope_Id(s.parent), span = s.span}
        if s.inlined != nil {
            inl := new(lir.Inline_Info, g.allocator)
            inl^ = {
                name       = name(g, "seam.%s", s.inlined.name),
                debug_name = s.inlined.debug_name != "" ? s.inlined.debug_name : s.inlined.name,
                type       = s.inlined.type,
                file       = s.inlined.file != nil ? s.inlined.file : g.m.file,
                span       = s.inlined.span,
            }
            if s.inlined.has_callee {
                inl.callee = g.procs[s.inlined.callee]
                inl.has_callee = true
            }
            ls.inlined = inl
        }
        append(&lp.scopes, ls)
    }
    for s, i in p.slots {
        g.slots[i] = lir.add_slot(lp, s.type.size, s.type.size == 0 ? 1 : s.type.align, name(g, "s%d", i))
        if s.is_var {
            lp.slots[g.slots[i]].var = {type = s.type, name = s.name, span = s.span, scope = lir.Scope_Id(s.scope), arg = s.arg}
        }
    }

    // The entry block: the parameters, the debug copies of the by-reference parameters, then a
    // branch to the first block.
    g.cur = 0
    g.cur_seam_block = -1
    g.scope = lir.NO_SCOPE
    if types.underlying(p.type).c_call {
        bind_c_params(g)
    } else {
        bind_seam_params(g)
    }
    // An aggregate register is a slot, written by its instruction.
    for block in p.blocks {
        for instr in block.instrs {
            if instr.dst != ir.NO_REG && instr.op != .Cmp && instr.op != .Field_Addr && instr.op != .Index_Addr && is_mem_type(instr.type) {
                g.is_mem[instr.dst] = true
                g.vals[instr.dst] = mem_slot(g, instr.type, name(g, "r%d", instr.dst))
            }
        }
    }
    for t, i in p.type.params {
        g.is_mem[i] = is_mem_type(t) && !ir.param_by_ref(p.type, i)
    }
    g.dbg_reg_slots = nil
    if g.opts.debug {
        g.dbg_reg_slots = make([]lir.Slot, len(p.reg_types), context.temp_allocator)
        for &slot in g.dbg_reg_slots {
            slot = NO_SLOT
        }
        // A by-reference parameter without a slot: the debugger reads the address from a slot.
        for r in p.ref_params {
            if !r.info.is_var {
                continue
            }
            s := lir.add_slot(lp, types.POINTER_SIZE, types.POINTER_SIZE, name(g, "ref%d.addr", r.index))
            lp.slots[s].var = {type = r.info.type, name = r.info.name, span = r.info.span, scope = lir.Scope_Id(r.info.scope), arg = r.index + 1, deref = true}
            emit(g, {op = .Store, type = lir.PTR, args = {s, g.vals[r.index]}, align = types.POINTER_SIZE})
            g.dbg_reg_slots[r.index] = s
        }
        lower_debug_vars(g)
    }

    // One block for each block that the first block reaches. The other blocks are not needed.
    order   := reachable_blocks(p)
    reached := make([]bool, len(p.blocks), context.temp_allocator)
    for b in order {
        reached[b] = true
    }
    for &b, i in g.blocks {
        b = reached[i] ? lir.add_block(lp) : NO_BLOCK
    }
    emit(g, {op = .Br, then_block = g.blocks[0]})

    // A register is defined before its uses when the blocks are made in reverse post-order.
    for b in order {
        g.cur_seam_block = b
        g.cur = g.blocks[b]
        for instr in p.blocks[b].instrs {
            g.span = instr.span
            g.scope = lir.Scope_Id(instr.scope)
            gen_instr(g, instr)
            if instr.tail {
                // The call also returns: the Extracts and the Ret after it are not needed.
                break
            }
            if g.opts.debug && instr.dst != ir.NO_REG {
                if s := g.dbg_reg_slots[instr.dst]; s != NO_SLOT {
                    emit(g, {op = .Store, type = lir.PTR, args = {s, g.vals[instr.dst]}, align = types.POINTER_SIZE})
                }
            }
        }
    }
    layout_blocks(g)
}

// Lowers Seam IR derived debug variables ('context' and 'using' parameter members) into LIR Debug_Vars.
// Reg and Global bases get pointer slots; parameter Regs and Globals are stored here in the entry block,
// and non-parameter Regs are stored right after their defining instruction.
@(private = "file")
lower_debug_vars :: proc(g: ^Gen) {
    p, lp := g.p, g.lp
    n_params := ir.param_count(g.m, p)
    g_slots  := make(map[ir.Global]lir.Slot, context.temp_allocator)
    for dv in p.debug_vars {
        slot: lir.Slot
        extra_deref := false
        #partial switch b in dv.base {
        case ir.Slot:
            slot = g.slots[b]
        case ir.Global:
            s, ok := g_slots[b]
            if !ok {
                s = lir.add_slot(lp, types.POINTER_SIZE, types.POINTER_SIZE, name(g, "dbg.g%d.addr", int(b)))
                emit(g, {op = .Store, type = lir.PTR, args = {s, g.globals[b]}, align = types.POINTER_SIZE})
                g_slots[b] = s
            }
            slot = s
            extra_deref = true
        case ir.Reg:
            s := g.dbg_reg_slots[b]
            if s == NO_SLOT {
                is_ctx := ir.has_context_param(g.m, p.type) && b == ir.context_param(p)
                sname  := is_ctx ? name(g, "ctx.addr") : name(g, "dbg.r%d.addr", int(b))
                s = lir.add_slot(lp, types.POINTER_SIZE, types.POINTER_SIZE, sname)
                if int(b) < n_params {
                    emit(g, {op = .Store, type = lir.PTR, args = {s, g.vals[b]}, align = types.POINTER_SIZE})
                }
                g.dbg_reg_slots[b] = s
            }
            slot = s
            extra_deref = true
        }
        prefix := extra_deref && dv.deref ? 1 : 0
        steps: []lir.Addr_Step
        if len(dv.steps) + prefix > 0 {
            steps = make([]lir.Addr_Step, len(dv.steps) + prefix, g.allocator)
            if prefix == 1 {
                steps[0] = {offset = 0, deref = true}
            }
            for step, i in dv.steps {
                steps[i + prefix] = {offset = step.offset, deref = step.deref}
            }
        }
        append(&lp.debug_vars, lir.Debug_Var{
            var   = {
                type  = dv.info.type,
                name  = dv.info.name,
                span  = dv.info.span,
                scope = lir.Scope_Id(dv.info.scope),
                arg   = dv.info.arg,
                deref = extra_deref || dv.deref,
            },
            slot  = slot,
            steps = steps,
        })
    }
}

// The blocks that the first block reaches, in reverse post-order.
@(private = "file")
reachable_blocks :: proc(p: ^ir.Proc) -> []int {
    n       := len(p.blocks)
    visited := make([]bool, n, context.temp_allocator)
    post    := make([dynamic]int, 0, n, context.temp_allocator)
    Frame :: struct {
        block, next: int,
    }
    stack := make([dynamic]Frame, context.temp_allocator)
    visited[0] = true
    append(&stack, Frame{0, 0})
    for len(stack) > 0 {
        top    := &stack[len(stack) - 1]
        last   := p.blocks[top.block].instrs[len(p.blocks[top.block].instrs) - 1]
        succs  := [2]int{int(last.then_block), int(last.else_block)}
        n_succ := 0
        #partial switch last.op {
        case .Br:
            n_succ = 1
        case .Br_If:
            n_succ = 2
        }
        if top.next < n_succ {
            s := succs[top.next]
            top.next += 1
            if !visited[s] {
                visited[s] = true
                append(&stack, Frame{s, 0})
            }
            continue
        }
        append(&post, top.block)
        pop(&stack)
    }
    order := make([]int, len(post), context.temp_allocator)
    for b, i in post {
        order[len(post) - 1 - i] = b
    }
    return order
}

// Puts the blocks in the order of Seam IR, each followed by the blocks of its expansions.
@(private = "file")
layout_blocks :: proc(g: ^Gen) {
    lp    := g.lp
    order := make([dynamic]lir.Block_Id, 0, len(lp.blocks), context.temp_allocator)
    append(&order, 0)
    for b, i in g.blocks {
        if b != NO_BLOCK {
            append(&order, b)
            append(&order, ..g.block_extra[i][:])
        }
    }
    assert(len(order) == len(lp.blocks))
    new_id := make([]lir.Block_Id, len(lp.blocks), context.temp_allocator)
    for b, i in order {
        new_id[b] = lir.Block_Id(i)
    }
    blocks := make([]lir.Block, len(lp.blocks), context.temp_allocator)
    for b, i in order {
        blocks[i] = lp.blocks[b]
    }
    for &block, i in blocks {
        last := &block.instrs[len(block.instrs) - 1]
        if last.op == .Br || last.op == .Br_If {
            last.then_block = new_id[last.then_block]
            last.else_block = new_id[last.else_block]
        }
        lp.blocks[i] = block
    }
}

@(private = "file")
gen_instr :: proc(g: ^Gen, instr: ir.Instr) {
    switch instr.op {
    case .Add, .Sub, .Mul, .Div_F, .And, .Or, .Xor:
        op: lir.Op
        #partial switch instr.op {
        case .Add:
            op = .Add
        case .Sub:
            op = .Sub
        case .Mul:
            op = .Mul
        case .Div_F:
            op = .Div_F
        case .And:
            op = .And
        case .Or:
            op = .Or
        case .Xor:
            op = .Xor
        }
        t := int_base(instr.type)
        g.vals[instr.dst] = emit(g, {op = op, type = machine_type(t), args = {val(g, instr.args[0], t), val(g, instr.args[1], t)}})
    case .Div_S, .Div_U, .Rem_S, .Rem_U:
        gen_div_rem(g, instr)
    case .Shl, .Shr_S, .Shr_U:
        gen_shift(g, instr)
    case .Neg:
        t := int_base(instr.type)
        g.vals[instr.dst] = emit(g, {op = .Neg, type = machine_type(t), args = {val(g, instr.args[0], t)}})
    case .Not:
        t    := int_base(instr.type)
        ones := types.underlying(instr.type).kind == .Bool ? lir.Const_Int{1} : lir.Const_Int{-1}
        g.vals[instr.dst] = emit(g, {op = .Xor, type = machine_type(t), args = {val(g, instr.args[0], t), ones}})
    case .Cmp:
        gen_cmp(g, instr)
    case .Trunc, .Zext, .Sext, .F_Trunc, .F_Ext, .S_To_F, .U_To_F, .F_To_S, .F_To_U, .Ptr_To_Int, .Int_To_Ptr, .Ptr_Cast:
        gen_conv(g, instr)
    case .Load:
        load_to_reg(g, instr.dst, addr(g, instr.args[0]), instr.type)
    case .Store:
        store_value(g, addr(g, instr.args[0]), instr.args[1], instr.type)
    case .Atomic_Load, .Atomic_Store, .Atomic_RMW, .Atomic_Cmpxchg:
        gen_atomic(g, instr)
    case .Fence:
        flags: lir.Instr_Flags
        if instr.index == 1 {
            flags = {.Single_Thread}
        }
        emit(g, {op = .Fence, order = instr.order, flags = flags})
    case .Cpu_Relax:
        emit(g, {op = .Cpu_Relax})
    case .Syscall:
        args := make([]lir.Value, len(instr.args), context.temp_allocator)
        for a, i in instr.args {
            args[i] = val(g, a, types.t_s64)
        }
        g.vals[instr.dst] = emit(g, {op = .Syscall, type = lir.I64, args = args})
    case .Math_Sqrt, .Math_Floor, .Math_Ceil, .Math_Trunc, .Math_Round, .Math_Abs, .Math_Fma:
        mt := machine_type(instr.type)
        lop: lir.Op
        #partial switch instr.op {
        case .Math_Sqrt:
            lop = .Math_Sqrt
        case .Math_Floor:
            lop = .Math_Floor
        case .Math_Ceil:
            lop = .Math_Ceil
        case .Math_Trunc:
            lop = .Math_Trunc
        case .Math_Round:
            lop = .Math_Round
        case .Math_Abs:
            lop = .Math_Abs
        case .Math_Fma:
            lop = .Math_Fma
        }
        if lop == .Math_Fma {
            a := val(g, instr.args[0], instr.type)
            b := val(g, instr.args[1], instr.type)
            c := val(g, instr.args[2], instr.type)
            g.vals[instr.dst] = emit(g, {op = .Math_Fma, type = mt, args = {a, b, c}})
        } else {
            x := val(g, instr.args[0], instr.type)
            g.vals[instr.dst] = emit(g, {op = lop, type = mt, args = {x}})
        }
    case .Field_Addr:
        g.vals[instr.dst] = ptr_add(g, addr(g, instr.args[0]), elem_offset(address_pointee(g, instr.args[0]), instr.index))
    case .Index_Addr:
        base := addr(g, instr.args[0])
        size := instr.type.size
        if c, is_const := instr.args[1].(ir.Const_Int); is_const {
            g.vals[instr.dst] = ptr_add(g, base, int(c.value) * size)
        } else {
            g.vals[instr.dst] = emit(g, {op = .Ptr_Add, type = lir.PTR, args = {base, val(g, instr.args[1], types.t_s64)}, scale = i64(size)})
        }
    case .Extract:
        gen_extract(g, instr)
    case .Make_Tuple:
        dst := g.vals[instr.dst]
        for rt, i in instr.type.results {
            store_value(g, ptr_add(g, dst, elem_offset(instr.type, i)), instr.args[i], rt)
        }
    case .Call:
        gen_call(g, instr)
    case .Bounds_Check:
        gen_bounds_check(g, instr)
    case .Slice_Bounds_Check:
        gen_slice_bounds_check(g, instr)
    case .Shift_Check:
        gen_shift_check(g, instr)
    case .Compiler_Report, .Compiler_Call, .Code_Quote:
        // Only #compile_time code has them, and code generation never gets that.
        panic("compile-time instruction in a program")
    case .Br:
        emit(g, {op = .Br, then_block = g.blocks[instr.then_block]})
    case .Br_If:
        emit(g, {op = .Br_If, args = {val(g, instr.args[0], types.t_bool)}, then_block = g.blocks[instr.then_block], else_block = g.blocks[instr.else_block], weight = lir.Branch_Weight(instr.weight)})
    case .Ret:
        gen_ret(g, instr)
    case .Unreachable:
        emit(g, {op = .Unreachable})
    }
}

@(private = "file")
gen_extract :: proc(g: ^Gen, instr: ir.Instr) {
    if s, is_str := instr.args[0].(ir.String_Ref); is_str {
        data, count := string_parts(g, s)
        g.vals[instr.dst] = instr.index == 0 ? data : count
        return
    }
    base := value_type(g, instr.args[0])
    ptr  := ptr_add(g, value_addr(g, instr.args[0], base), elem_offset(base, instr.index))
    load_to_reg(g, instr.dst, ptr, instr.type)
}

@(private = "file")
gen_conv :: proc(g: ^Gen, instr: ir.Instr) {
    arg := instr.args[0]
    #partial switch instr.op {
    case .Ptr_Cast:
        g.vals[instr.dst] = addr(g, arg)
        return
    case .Ptr_To_Int:
        g.vals[instr.dst] = emit(g, {op = .Ptr_To_Int, from = lir.PTR, type = machine_type(instr.type), args = {addr(g, arg)}})
        return
    case .Trunc, .Zext, .Sext, .Int_To_Ptr:
        // A constant integer operand has no source width: it is a constant of the result type.
        if c, is_const := arg.(ir.Const_Int); is_const {
            g.vals[instr.dst] = const_int(c.value, instr.type)
            return
        }
    }
    from := conv_source_type(g, instr)
    op: lir.Op
    #partial switch instr.op {
    case .Trunc:
        op = .Trunc
    case .Zext:
        op = .Zext
    case .Sext:
        op = .Sext
    case .F_Trunc:
        op = .F_Trunc
    case .F_Ext:
        op = .F_Ext
    case .S_To_F:
        op = .S_To_F
    case .U_To_F:
        op = .U_To_F
    case .F_To_S:
        op = .F_To_S
    case .F_To_U:
        op = .F_To_U
    case .Int_To_Ptr:
        op = .Int_To_Ptr
    }
    g.vals[instr.dst] = emit(g, {op = op, from = machine_type(from), type = machine_type(instr.type), args = {val(g, arg, from)}})
}

@(private = "file")
conv_source_type :: proc(g: ^Gen, instr: ir.Instr) -> ^types.Type {
    if r, is_reg := instr.args[0].(ir.Reg); is_reg {
        return g.p.reg_types[r]
    }
    #partial switch instr.op {
    case .F_Trunc, .F_To_S, .F_To_U:
        return types.t_f64
    case .F_Ext:
        return types.t_f32
    case .U_To_F:
        return types.t_u64
    }
    return types.t_s64
}
