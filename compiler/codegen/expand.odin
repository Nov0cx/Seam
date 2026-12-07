package codegen

import "seam:compiler/ir"
import "seam:compiler/lir"
import "seam:compiler/source"
import "seam:compiler/types"

// The declaration of a procedure of the C runtime. The traps do not return.
@(private = "file")
runtime_fn :: proc(g: ^Gen, f: Runtime_Fn) -> lir.Proc_Ref {
    if g.has_runtime[f] {
        return g.runtime[f]
    }
    P, I8, I32, I64 :: lir.PTR, lir.I8, lir.I32, lir.I64
    params: []lir.Type
    result: []lir.Type
    symbol: string
    trap := false
    switch f {
    case .Print_Str:
        symbol, params = "__seam_print_str", {P, I64}
    case .Print_Bool:
        symbol, params = "__seam_print_bool", {I8}
    case .Print_S64:
        symbol, params = "__seam_print_s64", {I64}
    case .Print_U64:
        symbol, params = "__seam_print_u64", {I64}
    case .Print_F32:
        symbol, params = "__seam_print_f32", {lir.F32}
    case .Print_F64:
        symbol, params = "__seam_print_f64", {lir.F64}
    case .Print_Ptr:
        symbol, params = "__seam_print_ptr", {P}
    case .Print_Enum_S64:
        symbol, params = "__seam_print_enum_s64", {I64, P, I64}
    case .Print_Enum_U64:
        symbol, params = "__seam_print_enum_u64", {I64, P, I64}
    case .Print_Enum_Flags_U64:
        symbol, params = "__seam_print_enum_flags_u64", {I64, P, I64}
    case .Trap_Div_Zero:
        symbol, params, trap = "__seam_trap_div_zero", {P, I64, I64}, true
    case .Trap_Bounds:
        symbol, params, trap = "__seam_trap_bounds", {P, I64, I64, I64, I64}, true
    case .Trap_Shift_S64:
        symbol, params, trap = "__seam_trap_shift_s64", {P, I64, I64, I64, I64}, true
    case .Trap_Shift_U64:
        symbol, params, trap = "__seam_trap_shift_u64", {P, I64, I64, I64, I64}, true
    case .Trap_Slice_Bounds:
        symbol, params, trap = "__seam_trap_slice_bounds", {P, I64, I64, I64, I64, I64, I64}, true
    case .Trap_Assert:
        symbol, params, trap = "__seam_trap_assert", {P, I64, I64, P, I64}, true
    case .Str_Eq:
        symbol, params, result = "__seam_str_eq", {P, I64, P, I64}, {I8}
    case .Str_Cmp:
        symbol, params, result = "__seam_str_cmp", {P, I64, P, I64}, {I32}
    }
    sig_params := make([]lir.Param, len(params), context.temp_allocator)
    for t, i in params {
        sig_params[i] = {type = t}
        if t == I8 {
            // uint8_t in C: the caller extends it to 32 bits (System V)
            sig_params[i].attrs = {.Zeroext}
        }
    }
    sig     := lir.add_sig(g.out, {conv = .C, params = sig_params, results = result})
    lp, ref := lir.add_proc(g.out, symbol, sig, .Foreign, g.allocator)
    lp.cold = trap
    lp.noreturn = trap
    g.runtime[f] = ref
    g.has_runtime[f] = true
    return ref
}

@(private = "file")
call_runtime :: proc(g: ^Gen, f: Runtime_Fn, args: ..lir.Value) -> lir.Reg {
    ref := runtime_fn(g, f)
    all := make([]lir.Value, len(args) + 1, context.temp_allocator)
    all[0] = ref
    copy(all[1:], args)
    return emit(g, {op = .Call, sig = g.out.procs[ref].sig, args = all})
}

// The source file, line and column of the current instruction, for a trap.
@(private = "file")
trap_location :: proc(g: ^Gen) -> (file, line, col: lir.Value) {
    f := g.scope != lir.NO_SCOPE ? ir.scope_file(g.m, g.p, ir.Scope_Id(g.scope)) : (g.p.file != nil ? g.p.file : g.m.file)
    if f == nil {
        return lir.Const_Int{0}, lir.Const_Int{0}, lir.Const_Int{0}
    }
    lc := source.line_col(f, g.span.lo)
    return g.file_strings[f], lir.Const_Int{i64(lc.line)}, lir.Const_Int{i64(lc.col)}
}

// Branches to a new trap block when cond is not 0, else to a new block after it. The caller calls
// the trap procedure in the trap block and continues with end_trap.
@(private = "file")
begin_trap :: proc(g: ^Gen, cond: lir.Value) -> (ok: lir.Block_Id) {
    trap := new_block(g)
    ok = new_block(g)
    emit(g, {op = .Br_If, args = {cond}, then_block = trap, else_block = ok, weight = .Unlikely})
    g.cur = trap
    return ok
}

@(private = "file")
end_trap :: proc(g: ^Gen, ok: lir.Block_Id) {
    emit(g, {op = .Unreachable})
    g.cur = ok
}

@(private = "file")
cmp :: proc(g: ^Gen, kind: lir.Cmp_Kind, t: lir.Type, a, b: lir.Value) -> lir.Reg {
    return emit(g, {op = .Cmp, cmp = kind, type = t, args = {a, b}})
}

@(private = "file")
or8 :: proc(g: ^Gen, a, b: lir.Value) -> lir.Reg {
    return emit(g, {op = .Or, type = lir.I8, args = {a, b}})
}

// A value of the integer type t as i64: extended with its sign or with zeros.
@(private = "file")
widen_to_i64 :: proc(g: ^Gen, v: ir.Value, t: ^types.Type, signed: bool) -> lir.Value {
    #partial switch x in v {
    case ir.Zero:
        return lir.Const_Int{0}
    case ir.Const_Int:
        return lir.Const_Int{enum_member_bits(x.value, t)}
    case ir.Reg:
        if t.size == 8 {
            return g.vals[x]
        }
        return emit(g, {op = signed ? .Sext : .Zext, from = machine_type(t), type = lir.I64, args = {g.vals[x]}})
    }
    unreachable()
}

// Integer division and remainder. Division by zero traps in all builds. Signed min / -1 is min and
// min % -1 is 0, so the machine instruction never gets the operands that it does not define.
@(private)
gen_div_rem :: proc(g: ^Gen, instr: ir.Instr) {
    base   := int_base(instr.type)
    mt     := machine_type(base)
    signed := instr.op == .Div_S || instr.op == .Rem_S
    op: lir.Op
    #partial switch instr.op {
    case .Div_S:
        op = .Div_S
    case .Div_U:
        op = .Div_U
    case .Rem_S:
        op = .Rem_S
    case .Rem_U:
        op = .Rem_U
    }
    // A constant divisor needs fewer checks.
    need_zero_check := true
    need_ovf_check  := signed
    const_m1        := false
    if c, is_const := instr.args[1].(ir.Const_Int); is_const {
        bits := uint(base.size * 8)
        mask := bits == 64 ? ~u64(0) : (u64(1) << bits) - 1
        raw  := u64(c.value) & mask
        need_zero_check = raw == 0
        need_ovf_check = signed && raw == mask
        const_m1 = need_ovf_check
    }
    lhs := val(g, instr.args[0], base)
    rhs := val(g, instr.args[1], base)
    if need_zero_check {
        ok              := begin_trap(g, cmp(g, .Eq, mt, rhs, lir.Const_Int{0}))
        file, line, col := trap_location(g)
        call_runtime(g, .Trap_Div_Zero, file, line, col)
        end_trap(g, ok)
    }
    if need_ovf_check {
        min_val := i64(min(i64))
        switch base.size {
        case 1:
            min_val = i64(min(i8))
        case 2:
            min_val = i64(min(i16))
        case 4:
            min_val = i64(min(i32))
        }
        overflow := cmp(g, .Eq, mt, lhs, lir.Const_Int{min_val})
        if !const_m1 {
            is_m1 := cmp(g, .Eq, mt, rhs, lir.Const_Int{-1})
            overflow = emit(g, {op = .And, type = lir.I8, args = {overflow, is_m1}})
        }
        // min / 1 is min and min % 1 is 0.
        rhs = emit(g, {op = .Select, type = mt, args = {overflow, lir.Const_Int{1}, rhs}})
    }
    g.vals[instr.dst] = emit(g, {op = op, type = mt, args = {lhs, rhs}})
}

// Shifts with the count masked to 0 ..< bits. The checks of debug builds come before (Shift_Check).
@(private)
gen_shift :: proc(g: ^Gen, instr: ir.Instr) {
    base := int_base(instr.type)
    mt   := machine_type(base)
    mask := i64(base.size * 8 - 1)
    op: lir.Op
    #partial switch instr.op {
    case .Shl:
        op = .Shl
    case .Shr_S:
        op = .Shr_S
    case .Shr_U:
        op = .Shr_U
    }
    count: lir.Value
    if c, is_const := instr.args[1].(ir.Const_Int); is_const {
        count = lir.Const_Int{i64(c.value) & mask}
    } else {
        count = emit(g, {op = .And, type = mt, args = {val(g, instr.args[1], base), lir.Const_Int{mask}}})
    }
    g.vals[instr.dst] = emit(g, {op = op, type = mt, args = {val(g, instr.args[0], base), count}})
}

@(private)
gen_bounds_check :: proc(g: ^Gen, instr: ir.Instr) {
    if !g.opts.checks {
        return
    }
    idx             := val(g, instr.args[0], types.t_s64)
    count           := val(g, instr.args[1], types.t_s64)
    bad             := or8(g, cmp(g, .Lt_S, lir.I64, idx, lir.Const_Int{0}), cmp(g, .Ge_S, lir.I64, idx, count))
    ok              := begin_trap(g, bad)
    file, line, col := trap_location(g)
    call_runtime(g, .Trap_Bounds, file, line, col, idx, count)
    end_trap(g, ok)
}

@(private)
gen_slice_bounds_check :: proc(g: ^Gen, instr: ir.Instr) {
    if !g.opts.checks {
        return
    }
    inclusive := instr.index != 0
    lo        := val(g, instr.args[0], types.t_s64)
    hi        := val(g, instr.args[1], types.t_s64)
    bad       := lir.Value(or8(g, cmp(g, .Lt_S, lir.I64, lo, lir.Const_Int{0}), cmp(g, .Gt_S, lir.I64, lo, hi)))
    count     := lir.Value(lir.Const_Int{-1})
    if len(instr.args) == 3 {
        count = val(g, instr.args[2], types.t_s64)
        bad = or8(g, bad, cmp(g, inclusive ? .Ge_S : .Gt_S, lir.I64, hi, count))
    }
    ok              := begin_trap(g, bad)
    file, line, col := trap_location(g)
    call_runtime(g, .Trap_Slice_Bounds, file, line, col, lo, hi, count, lir.Const_Int{inclusive ? 1 : 0})
    end_trap(g, ok)
}

@(private)
gen_shift_check :: proc(g: ^Gen, instr: ir.Instr) {
    if !g.opts.checks {
        return
    }
    base            := int_base(instr.type)
    // An unsigned compare finds negative counts and counts >= bits: bits fits in every integer type.
    bad             := cmp(g, .Ge_U, machine_type(base), val(g, instr.args[0], base), lir.Const_Int{i64(instr.index)})
    ok              := begin_trap(g, bad)
    file, line, col := trap_location(g)
    count           := widen_to_i64(g, instr.args[0], base, base.signed)
    call_runtime(g, base.signed ? .Trap_Shift_S64 : .Trap_Shift_U64, file, line, col, count, lir.Const_Int{i64(instr.index)})
    end_trap(g, ok)
}

@(private)
gen_assert_check :: proc(g: ^Gen, instr: ir.Instr) {
    fail            := cmp(g, .Eq, lir.I8, val(g, instr.args[0], types.t_bool), lir.Const_Int{0})
    ok              := begin_trap(g, fail)
    file, line, col := trap_location(g)
    msg, msg_len := lir.Value(lir.Const_Int{0}), lir.Value(lir.Const_Int{0})
    if len(instr.args) == 2 {
        msg, msg_len = string_parts(g, instr.args[1])
    }
    call_runtime(g, .Trap_Assert, file, line, col, msg, msg_len)
    end_trap(g, ok)
}

@(private)
gen_cmp :: proc(g: ^Gen, instr: ir.Instr) {
    base := int_base(instr.type)
    if base.kind == .String {
        ap, al := string_parts(g, instr.args[0])
        bp, bl := string_parts(g, instr.args[1])
        #partial switch instr.cmp {
        case .Eq:
            g.vals[instr.dst] = call_runtime(g, .Str_Eq, ap, al, bp, bl)
            return
        case .Ne:
            eq := call_runtime(g, .Str_Eq, ap, al, bp, bl)
            g.vals[instr.dst] = emit(g, {op = .Xor, type = lir.I8, args = {eq, lir.Const_Int{1}}})
            return
        }
        order := call_runtime(g, .Str_Cmp, ap, al, bp, bl)
        kind: lir.Cmp_Kind
        #partial switch instr.cmp {
        case .Lt_U:
            kind = .Lt_S
        case .Le_U:
            kind = .Le_S
        case .Gt_U:
            kind = .Gt_S
        case .Ge_U:
            kind = .Ge_S
        }
        g.vals[instr.dst] = cmp(g, kind, lir.I32, order, lir.Const_Int{0})
        return
    }
    mt := base.kind == .Pointer || base.kind == .Proc ? lir.PTR : machine_type(base)
    a  := base.kind == .Pointer || base.kind == .Proc ? addr(g, instr.args[0]) : val(g, instr.args[0], base)
    b  := base.kind == .Pointer || base.kind == .Proc ? addr(g, instr.args[1]) : val(g, instr.args[1], base)
    g.vals[instr.dst] = cmp(g, lir.Cmp_Kind(instr.cmp), mt, a, b)
}

@(private)
gen_print :: proc(g: ^Gen, instr: ir.Instr) {
    t   := types.underlying(instr.type)
    arg := instr.args[0]
    #partial switch t.kind {
    case .String:
        data, count := string_parts(g, arg)
        call_runtime(g, .Print_Str, data, count)
    case .Bool:
        call_runtime(g, .Print_Bool, val(g, arg, t))
    case .Int:
        call_runtime(g, t.signed ? .Print_S64 : .Print_U64, widen_to_i64(g, arg, t, t.signed))
    case .Float:
        call_runtime(g, t.size == 4 ? .Print_F32 : .Print_F64, val(g, arg, t))
    case .Pointer:
        call_runtime(g, .Print_Ptr, addr(g, arg))
    case .Enum:
        backing := t.elem
        v64     := widen_to_i64(g, arg, backing, backing.signed)
        n       := lir.Const_Int{i64(len(t.members))}
        switch {
        case t.is_flags && len(t.members) == 0:
            call_runtime(g, .Print_Enum_Flags_U64, v64, lir.Const_Int{0}, lir.Const_Int{0})
        case t.is_flags:
            call_runtime(g, .Print_Enum_Flags_U64, v64, enum_table(g, t), n)
        case len(t.members) == 0:
            call_runtime(g, backing.signed ? .Print_S64 : .Print_U64, v64)
        case:
            call_runtime(g, backing.signed ? .Print_Enum_S64 : .Print_Enum_U64, v64, enum_table(g, t), n)
        }
    }
}

@(private)
gen_atomic :: proc(g: ^Gen, instr: ir.Instr) {
    t     := instr.op == .Atomic_Cmpxchg ? instr.type.results[0] : instr.type
    base  := int_base(t)
    mt    := machine_type(base)
    align := u32(max(t.size, 1))
    ptr   := addr(g, instr.args[0])
    #partial switch instr.op {
    case .Atomic_Load:
        g.vals[instr.dst] = emit(g, {op = .Atomic_Load, type = mt, order = instr.order, args = {ptr}, align = align})
    case .Atomic_Store:
        emit(g, {op = .Atomic_Store, type = mt, order = instr.order, args = {ptr, val(g, instr.args[1], t)}, align = align})
    case .Atomic_RMW:
        gen_atomic_rmw(g, instr, t, base, ptr, align)
    case .Atomic_Cmpxchg:
        // cmpxchg compares integers and pointers: a float compares and stores its bits.
        is_float := base.kind == .Float
        int_t    := base.size == 4 ? lir.I32 : lir.I64
        expected := val(g, instr.args[1], t)
        desired  := val(g, instr.args[2], t)
        ct       := mt
        if is_float {
            ct = int_t
            expected = emit(g, {op = .Bitcast, from = mt, type = int_t, args = {expected}})
            desired = emit(g, {op = .Bitcast, from = mt, type = int_t, args = {desired}})
        }
        flags: lir.Instr_Flags
        if instr.index & ir.CMPXCHG_WEAK != 0 {
            flags = {.Weak}
        }
        r   := emit(g, {op = .Atomic_Cmpxchg, type = ct, order = instr.order, fail_order = ir.Memory_Order(instr.index & 0xFF), flags = flags, args = {ptr, expected, desired}, align = align})
        old := lir.Value(r)
        if is_float {
            old = emit(g, {op = .Bitcast, from = int_t, type = mt, args = {old}})
        }
        dst := g.vals[instr.dst]
        emit(g, {op = .Store, type = mt, args = {ptr_add(g, dst, elem_offset(instr.type, 0)), old}, align = align})
        emit(g, {op = .Store, type = lir.I8, args = {ptr_add(g, dst, elem_offset(instr.type, 1)), r + 1}, align = 1})
    }
}

@(private = "file")
gen_atomic_rmw :: proc(g: ^Gen, instr: ir.Instr, t, base: ^types.Type, ptr: lir.Value, align: u32) {
    aop := ir.Atomic_Op(instr.index)
    if base.kind == .Pointer && aop != .Xchg {
        // Pointer arithmetic and compares run on the address as i64.
        operand: lir.Value
        if aop == .Add || aop == .Sub {
            operand = val(g, instr.args[1], types.t_s64)
        } else {
            operand = emit(g, {op = .Ptr_To_Int, from = lir.PTR, type = lir.I64, args = {addr(g, instr.args[1])}})
        }
        rmw: lir.Rmw_Op
        #partial switch aop {
        case .Add:
            rmw = .Add
        case .Sub:
            rmw = .Sub
        case .Min:
            rmw = .Min_U
        case .Max:
            rmw = .Max_U
        }
        old := emit(g, {op = .Atomic_RMW, rmw = rmw, type = lir.I64, order = instr.order, args = {ptr, operand}, align = align})
        g.vals[instr.dst] = emit(g, {op = .Int_To_Ptr, from = lir.I64, type = lir.PTR, args = {old}})
        return
    }
    float := base.kind == .Float
    rmw: lir.Rmw_Op
    switch aop {
    case .Xchg:
        rmw = .Xchg
    case .Add:
        rmw = float ? .F_Add : .Add
    case .Sub:
        rmw = float ? .F_Sub : .Sub
    case .And:
        rmw = .And
    case .Or:
        rmw = .Or
    case .Xor:
        rmw = .Xor
    case .Nand:
        rmw = .Nand
    case .Min:
        rmw = float ? .F_Min : base.signed ? .Min_S : .Min_U
    case .Max:
        rmw = float ? .F_Max : base.signed ? .Max_S : .Max_U
    case .Inc_Wrap:
        rmw = .Inc_Wrap
    case .Dec_Wrap:
        rmw = .Dec_Wrap
    }
    g.vals[instr.dst] = emit(g, {op = .Atomic_RMW, rmw = rmw, type = machine_type(base), order = instr.order, args = {ptr, val(g, instr.args[1], t)}, align = align})
}
