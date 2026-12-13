package lower

import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// The type of an expression before its implicit conversion. An untyped constant gets its default type.
@(private)
type_of :: proc(l: ^Lowerer, n: ^ast.Node) -> ^types.Type {
    t := l.checked.expr_types[n]
    if t != nil && types.is_untyped(t) {
        return types.default_type(t)
    }
    return t
}

// The type of an expression after its implicit conversion.
@(private)
final_type :: proc(l: ^Lowerer, n: ^ast.Node) -> ^types.Type {
    if t, ok := l.checked.converts[n]; ok {
        return t
    }
    return type_of(l, n)
}

@(private)
const_value :: proc(l: ^Lowerer, value: check.Value, t: ^types.Type) -> ir.Value {
    switch v in value {
    case i128:
        if types.is_float(t) {
            return ir.Const_Float{f64(v)}
        }
        return ir.Const_Int{v}
    case f64:
        return ir.Const_Float{v}
    case bool:
        return ir.Const_Int{v ? 1 : 0}
    case string:
        if ref, ok := l.strings[v]; ok {
            return ref
        }
        text := strings.clone(v)
        ref  := ir.add_string(l.m, text)
        l.strings[text] = ref
        return ref
    }
    return ir.Const_Int{0} // null
}

// The value of an expression after its implicit conversion. nil for a call without results.
@(private)
lower_expr :: proc(l: ^Lowerer, n: ^ast.Node) -> ir.Value {
    if len(l.precomputed) > 0 {
        if value, ok := l.precomputed[n]; ok {
            return value
        }
    }
    saved := l.span
    set_span(l, n.span)
    defer l.span = saved

    if value, ok := l.checked.values[n]; ok {
        from := type_of(l, n)
        if to, has_conv := l.checked.converts[n]; has_conv {
            if to.is_any {
                return convert_value(l, const_value(l, value, from), from, to)
            }
            return const_value(l, value, to)
        }
        return const_value(l, value, from)
    }
    if to, ok := l.checked.converts[n]; ok {
        from := type_of(l, n)
        if types.underlying(from).kind == .Relative_Ptr && types.underlying(to).kind == .Pointer {
            abs   := resolve_rel_ptr_node(l, n, from)
            ptr_t := types.pointer_to(&l.checked.table, types.underlying(from).elem)
            return convert_value(l, abs, ptr_t, to)
        }
        v := lower_value(l, n)
        return convert_value(l, v, from, to)
    }
    return lower_value(l, n)
}

// Evaluates an expression as an absolute pointer suitable for storing into a relative pointer of type rp_type.
@(private)
lower_ptr_for_rel :: proc(l: ^Lowerer, n: ^ast.Node, rp_type: ^types.Type) -> ir.Value {
    saved := l.span
    l.span = n.span
    defer l.span = saved

    if value, ok := l.checked.values[n]; ok {
        return const_value(l, value, rp_type)
    }
    #partial switch v in n.derived {
    case ^ast.Paren:
        return lower_ptr_for_rel(l, v.expr, rp_type)
    case ^ast.Ifx:
        if v.is_static {
            chosen := l.checked.static_ifs[v] ? v.then_expr : v.else_expr
            return lower_ptr_for_rel(l, chosen, rp_type)
        }
    }
    from := type_of(l, n)
    fu   := types.underlying(from)
    if fu.kind == .Relative_Ptr {
        return resolve_rel_ptr_node(l, n, from)
    }
    // Raw pointer expression (skip the implicit *T -> ~T conversion).
    return lower_value(l, n)
}

// Resolves a relative pointer AST node (in memory) to an absolute *T pointer.
@(private)
resolve_rel_ptr_node :: proc(l: ^Lowerer, n: ^ast.Node, rp_type: ^types.Type) -> ir.Value {
    if _, is_const := l.checked.values[n]; is_const {
        return ir.Const_Int{0}
    }
    addr := lower_addr(l, n)
    return resolve_rel_ptr_addr(l, addr, rp_type)
}

// Resolves a relative pointer stored in memory at addr to an absolute *T pointer.
@(private)
resolve_rel_ptr_addr :: proc(l: ^Lowerer, addr: ir.Value, rp_type: ^types.Type) -> ir.Value {
    rpu      := types.underlying(rp_type)
    off_t    := rpu.offset_type
    ptr_t    := types.pointer_to(&l.checked.table, rpu.elem)
    raw_off  := emit(l, {op = .Load, type = rp_type}, addr)
    is_zero  := emit(l, {op = .Cmp, cmp = .Eq, type = rp_type}, raw_off, ir.Const_Int{0})
    res_slot := temp_slot(l, ptr_t)
    null_b, valid_b, done_b := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
    emit(l, {op = .Br_If, then_block = null_b, else_block = valid_b}, is_zero)
    l.block = null_b
    emit(l, {op = .Store, type = ptr_t}, res_slot, ir.Const_Int{0})
    emit(l, {op = .Br, then_block = done_b})
    l.block = valid_b
    base_i := emit(l, {op = .Ptr_To_Int, type = types.t_s64}, addr)
    off_64: ir.Value = raw_off
    if off_t.size < 8 {
        off_64 = emit(l, {op = .Sext, type = types.t_s64}, raw_off)
    }
    abs_i   := emit(l, {op = .Add, type = types.t_s64}, base_i, off_64)
    abs_ptr := emit(l, {op = .Int_To_Ptr, type = ptr_t}, abs_i)
    emit(l, {op = .Store, type = ptr_t}, res_slot, abs_ptr)
    emit(l, {op = .Br, then_block = done_b})
    l.block = done_b
    return emit(l, {op = .Load, type = ptr_t}, res_slot)
}

// Encodes an absolute pointer ptr_val as a signed offset from dst_addr and stores it.
@(private)
store_rel_ptr :: proc(l: ^Lowerer, dst_addr: ir.Value, ptr_val: ir.Value, rp_type: ^types.Type) {
    rpu   := types.underlying(rp_type)
    off_t := rpu.offset_type
    ptr_t := types.pointer_to(&l.checked.table, rpu.elem)
    if ci, is_c := ptr_val.(ir.Const_Int); is_c && ci.value == 0 {
        emit(l, {op = .Store, type = rp_type}, dst_addr, ir.Const_Int{0})
        return
    }
    if _, is_z := ptr_val.(ir.Zero); is_z {
        emit(l, {op = .Store, type = rp_type}, dst_addr, ir.Const_Int{0})
        return
    }
    is_null := emit(l, {op = .Cmp, cmp = .Eq, type = ptr_t}, ptr_val, ir.Const_Int{0})
    null_b, valid_b, done_b := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
    emit(l, {op = .Br_If, then_block = null_b, else_block = valid_b}, is_null)
    l.block = null_b
    emit(l, {op = .Store, type = rp_type}, dst_addr, ir.Const_Int{0})
    emit(l, {op = .Br, then_block = done_b})
    l.block = valid_b
    target_i := emit(l, {op = .Ptr_To_Int, type = types.t_s64}, ptr_val)
    base_i   := emit(l, {op = .Ptr_To_Int, type = types.t_s64}, dst_addr)
    diff     := emit(l, {op = .Sub, type = types.t_s64}, target_i, base_i)
    stored: ir.Value = diff
    if off_t.size < 8 {
        stored = emit(l, {op = .Trunc, type = rp_type}, diff)
    }
    emit(l, {op = .Store, type = rp_type}, dst_addr, stored)
    emit(l, {op = .Br, then_block = done_b})
    l.block = done_b
}

// Lowers rhs into dst_addr, constructing compound literals and relative pointers directly in place.
@(private)
lower_store_to :: proc(l: ^Lowerer, dst_addr: ir.Value, rhs: ^ast.Node, dst_type: ^types.Type) {
    if types.underlying(dst_type).kind == .Relative_Ptr {
        ptr := lower_ptr_for_rel(l, rhs, dst_type)
        store_rel_ptr(l, dst_addr, ptr, dst_type)
        return
    }
    if comp, is_comp := rhs.derived.(^ast.Compound_Lit); is_comp {
        if _, has_conv := l.checked.converts[rhs]; !has_conv {
            lower_compound_into(l, dst_addr, comp, dst_type)
            return
        }
    }
    if call, fi, is_call := direct_call(l, rhs); is_call {
        lower_call_into(l, call, fi, dst_type, dst_addr)
        return
    }
    emit(l, {op = .Store, type = dst_type}, dst_addr, lower_expr(l, rhs))
}

// True when lower_store_to writes parts of the value to the destination before the value is complete:
// a compound literal, or a call with a by-reference result.
@(private)
builds_in_place :: proc(l: ^Lowerer, rhs: ^ast.Node, dst_type: ^types.Type) -> bool {
    if has_relative_ptr(dst_type) {
        // A relative pointer is an offset from its own address: the value cannot move after it is built.
        return false
    }
    if _, is_comp := rhs.derived.(^ast.Compound_Lit); is_comp {
        _, has_conv := l.checked.converts[rhs]
        return !has_conv
    }
    _, _, is_call := direct_call(l, rhs)
    return is_call && dst_type.size > ir.MAX_BY_VALUE_SIZE
}

@(private)
has_relative_ptr :: proc(t: ^types.Type) -> bool {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Relative_Ptr:
        return true
    case .Array:
        return has_relative_ptr(u.elem)
    case .Struct, .Union:
        for f in u.fields {
            if has_relative_ptr(f.type) {
                return true
            }
        }
    }
    return false
}

@(private)
lower_value :: proc(l: ^Lowerer, n: ^ast.Node) -> ir.Value {
    if of, ok := l.checked.type_values[n]; ok {
        return type_value(l, of)
    }
    t := type_of(l, n)
    #partial switch v in n.derived {
    case ^ast.Paren:
        return lower_expr(l, v.expr)
    case ^ast.Ident:
        e := l.checked.uses[v]
        if e.kind == .Proc {
            return proc_ref(l, e.proc_lit)
        }
        if e.kind == .Field_Alias {
            return emit(l, {op = .Load, type = t}, lower_field_alias_addr(l, e))
        }
        return emit(l, {op = .Load, type = t}, var_addr(l, e))
    case ^ast.Proc_Lit:
        return proc_ref(l, v)
    case ^ast.Unary:
        return lower_unary(l, v, t)
    case ^ast.Binary:
        return lower_binary(l, v, t)
    case ^ast.Call:
        return lower_call(l, v, t)
    case ^ast.Directive:
        if v.name == "force_inline" {
            return lower_call(l, v.operand.derived.(^ast.Call), t, force_inline = true)
        }
        if v.name == "tail" {
            return lower_call(l, v.operand.derived.(^ast.Call), t)
        }
        if v.name == "procedure_of_call" {
            return proc_ref(l, l.checked.proc_of_call[v])
        }
        if v.name == "insert" {
            l.inserted += 1
            defer l.inserted -= 1
            return lower_expr(l, l.checked.inserts[v][0])
        }
        if v.name == "code" {
            return lower_quote(l, v)
        }
        if v.name == "caller_location" {
            // The directive's own location. In an inlined body it is in the file of the callee.
            file := l.p.file
            if len(l.inline_stack) > 0 {
                file = l.checked.lits[l.inline_stack[len(l.inline_stack) - 1]].file
            }
            return source_location(l, file, v.span)
        }
        if run := check.run_data_of(l.checked, v); run != nil {
            return emit(l, {op = .Load, type = t}, run_data_global(l, run.data))
        }
    case ^ast.Cast:
        from := final_type(l, v.expr)
        if types.underlying(from).kind == .Relative_Ptr && types.underlying(t).kind == .Pointer {
            abs   := resolve_rel_ptr_node(l, v.expr, from)
            ptr_t := types.pointer_to(&l.checked.table, types.underlying(from).elem)
            return convert_value(l, abs, ptr_t, t)
        }
        return convert_value(l, lower_expr(l, v.expr), from, t)
    case ^ast.Ifx:
        if v.is_static {
            chosen := l.checked.static_ifs[v] ? v.then_expr : v.else_expr
            return lower_expr(l, chosen)
        }
        if sw, is_switch := v.cond.derived.(^ast.Switch); is_switch {
            return lower_switch_ifx(l, sw, t)
        }
        if v.then_expr == nil {
            result := temp_slot(l, t)
            a_val  := lower_expr(l, v.cond)
            emit(l, {op = .Store, type = t}, result, a_val)
            cond := lower_truthy(l, a_val, t)
            else_b, done := ir.add_block(l.p), ir.add_block(l.p)
            emit(l, {op = .Br_If, weight = branch_weight(l, v), then_block = done, else_block = else_b}, cond)
            l.block = else_b
            emit(l, {op = .Store, type = t}, result, lower_expr(l, v.else_expr))
            emit(l, {op = .Br, then_block = done})
            l.block = done
            return emit(l, {op = .Load, type = t}, result)
        }
        result := temp_slot(l, t)
        cond   := lower_expr(l, v.cond)
        then_b, else_b, done := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
        emit(l, {op = .Br_If, weight = branch_weight(l, v), then_block = then_b, else_block = else_b}, cond)
        l.block = then_b
        emit(l, {op = .Store, type = t}, result, lower_expr(l, v.then_expr))
        emit(l, {op = .Br, then_block = done})
        l.block = else_b
        emit(l, {op = .Store, type = t}, result, lower_expr(l, v.else_expr))
        emit(l, {op = .Br, then_block = done})
        l.block = done
        return emit(l, {op = .Load, type = t}, result)
    case ^ast.Compound_Lit:
        return lower_compound(l, v, t)
    case ^ast.Selector:
        if e, is_mod := l.checked.module_selectors[v]; is_mod {
            if e.kind == .Proc {
                return proc_ref(l, e.proc_lit)
            }
            return emit(l, {op = .Load, type = t}, var_addr(l, e))
        }
        base := types.underlying(type_of(l, v.expr))
        if base.kind == .String || base.kind == .Slice || base.kind == .Dynamic_Array {
            // s.data, s.count, a.allocated
            x := lower_expr(l, v.expr)
            return emit(l, {op = .Extract, type = t, index = string_field(v)}, x)
        }
        if base.kind == .Array {
            if v.field.derived.(^ast.Ident).name == "Count" {
                lower_expr(l, v.expr)
                return ir.Const_Int{i128(base.len)}
            }
            return addr_of_operand(l, v.expr) // a.data
        }
        if step, is_bits := check.bitfield_step(l.checked, n); is_bits {
            return load_bits(l, lower_addr(l, n), step)
        }
        return emit(l, {op = .Load, type = t}, lower_addr(l, n))
    case ^ast.Index:
        if b, is_bin := v.index.derived.(^ast.Binary); is_bin && (b.op == .Dot_Dot_Lt || b.op == .Dot_Dot_Eq) {
            return lower_slice(l, v, b, t)
        }
        if oc, is_op := l.checked.operator_calls[v]; is_op && !oc.deref {
            return lower_call(l, oc.call, t)
        }
        return emit(l, {op = .Load, type = t}, lower_addr(l, n))
    case ^ast.Deref:
        return emit(l, {op = .Load, type = t}, lower_addr(l, n))
    case ^ast.Or_Branch:
        return lower_or_branch(l, v, t)
    case ^ast.Or_Else:
        return lower_or_else(l, v, t)
    }
    panic("lower: expression outside of the checked subset")
}

@(private)
lower_slice :: proc(l: ^Lowerer, v: ^ast.Index, b: ^ast.Binary, t: ^types.Type) -> ir.Value {
    base      := types.underlying(type_of(l, v.expr))
    inclusive := b.op == .Dot_Dot_Eq
    data: ir.Value
    count: ir.Value
    has_count := true
    elem: ^types.Type

    #partial switch base.kind {
    case .Array:
        elem = base.elem
        data = addr_of_operand(l, v.expr)
        count = ir.Const_Int{i128(base.len)}
    case .Slice, .Dynamic_Array:
        elem = base.elem
        x := lower_expr(l, v.expr)
        data = emit(l, {op = .Extract, type = types.pointer_to(&l.checked.table, elem), index = 0}, x)
        count = emit(l, {op = .Extract, type = types.t_s64, index = 1}, x)
    case .String:
        elem = types.t_u8
        x := lower_expr(l, v.expr)
        data = emit(l, {op = .Extract, type = types.pointer_to(&l.checked.table, elem), index = 0}, x)
        count = emit(l, {op = .Extract, type = types.t_s64, index = 1}, x)
    case .Pointer:
        elem = base.elem
        data = lower_expr(l, v.expr)
        has_count = false
    }

    lo := to_s64(l, lower_expr(l, b.left), final_type(l, b.left))
    hi := to_s64(l, lower_expr(l, b.right), final_type(l, b.right))

    if !l.no_bounds_check {
        idx_flag := inclusive ? 1 : 0
        if has_count {
            emit(l, {op = .Slice_Bounds_Check, type = types.t_s64, index = idx_flag}, lo, hi, count)
        } else {
            emit(l, {op = .Slice_Bounds_Check, type = types.t_s64, index = idx_flag}, lo, hi)
        }
    }

    new_data  := emit(l, {op = .Index_Addr, type = elem}, data, lo)
    new_count := emit(l, {op = .Sub, type = types.t_s64}, hi, lo)
    if inclusive {
        new_count = emit(l, {op = .Add, type = types.t_s64}, new_count, ir.Const_Int{1})
    }

    s      := temp_slot(l, t)
    d_addr := emit(l, {op = .Field_Addr, type = types.pointer_to(&l.checked.table, elem), index = 0}, s)
    c_addr := emit(l, {op = .Field_Addr, type = types.t_s64, index = 1}, s)
    emit(l, {op = .Store, type = types.pointer_to(&l.checked.table, elem)}, d_addr, new_data)
    emit(l, {op = .Store, type = types.t_s64}, c_addr, new_count)
    return emit(l, {op = .Load, type = t}, s)
}

@(private)
lower_truthy :: proc(l: ^Lowerer, v: ir.Value, t: ^types.Type) -> ir.Value {
    #partial switch types.underlying(t).kind {
    case .Bool:
        return v
    case .Int, .Enum, .Relative_Ptr, .Pointer, .Proc:
        return emit(l, {op = .Cmp, cmp = .Ne, type = t}, v, ir.Const_Int{0})
    case .Float:
        return emit(l, {op = .Cmp, cmp = .Ne, type = t}, v, ir.Const_Float{0})
    case .String, .Slice, .Dynamic_Array:
        cnt := emit(l, {op = .Extract, type = types.t_s64, index = 1}, v)
        return emit(l, {op = .Cmp, cmp = .Ne, type = types.t_s64}, cnt, ir.Const_Int{0})
    }
    panic("lower: unsupported type for truthy check")
}

@(private)
lower_switch_ifx :: proc(l: ^Lowerer, sw: ^ast.Switch, t: ^types.Type) -> ir.Value {
    subj   := lower_expr(l, sw.subject)
    subj_t := final_type(l, sw.subject)
    result := temp_slot(l, t)
    done   := ir.add_block(l.p)

    body_blocks := make([]ir.Block_Id, len(sw.cases), context.temp_allocator)
    default_idx := -1
    last_val_ci := -1
    for clause, ci in sw.cases {
        body_blocks[ci] = ir.add_block(l.p)
        if len(clause.values) == 0 {
            default_idx = ci
        } else {
            last_val_ci = ci
        }
    }

    default_block := default_idx >= 0 ? body_blocks[default_idx] : ir.add_block(l.p)
    default_w     := default_idx >= 0 ? branch_weight(l, sw.cases[default_idx]) : ir.Branch_Weight.None

    for clause, ci in sw.cases {
        if len(clause.values) == 0 {
            continue
        }
        cw := branch_weight(l, clause)
        for val_node, vi in clause.values {
            w := cw
            if w == .None {
                if default_w == .Likely {
                    w = .Unlikely
                } else if default_w == .Unlikely && ci == last_val_ci && vi == len(clause.values) - 1 {
                    w = .Likely
                }
            }
            val := lower_expr(l, val_node)
            eq  := emit(l, {op = .Cmp, cmp = .Eq, type = subj_t}, subj, val)
            nxt := ir.add_block(l.p)
            emit(l, {op = .Br_If, weight = w, then_block = body_blocks[ci], else_block = nxt}, eq)
            l.block = nxt
        }
    }
    emit(l, {op = .Br, then_block = default_block})

    for clause, ci in sw.cases {
        l.block = body_blocks[ci]
        base  := len(l.defers)
        saved := l.scope
        defer l.scope = saved
        enter_decl_scope(l, clause.body)
        for s in clause.body[:len(clause.body) - 1] {
            if terminated(l) {
                break
            }
            lower_stmt(l, s)
        }
        if !terminated(l) {
            es := clause.body[len(clause.body) - 1].derived.(^ast.Expr_Stmt)
            v  := lower_expr(l, es.expr)
            emit(l, {op = .Store, type = t}, result, v)
        }
        run_defers(l, base)
        resize(&l.defers, base)
        branch_to(l, done)
    }
    if default_idx < 0 {
        l.block = default_block
        emit(l, {op = .Unreachable})
    }
    l.block = done
    return emit(l, {op = .Load, type = t}, result)
}

@(private)
lower_field_path :: proc(l: ^Lowerer, base_addr: ir.Value, steps: []check.Field_Step) -> ir.Value {
    addr := base_addr
    for step in steps {
        addr = emit(l, {op = .Field_Addr, type = step.type, index = step.index}, addr)
        if step.deref {
            addr = emit(l, {op = .Load, type = step.type}, addr)
        }
    }
    return addr
}

@(private)
lower_field_alias_addr :: proc(l: ^Lowerer, e: ^check.Entity) -> ir.Value {
    addr := var_addr(l, e.using_base)
    if e.using_base_deref {
        addr = emit(l, {op = .Load, type = e.using_base.type}, addr)
    }
    return lower_field_path(l, addr, e.using_steps)
}

// The address of a variable.
@(private)
var_addr :: proc(l: ^Lowerer, e: ^check.Entity) -> ir.Value {
    if e.kind == .Context {
        return l.ctx
    }
    if e.kind == .Const && e.run != nil {
        return run_data_global(l, e.run.data)
    }
    if e.owner == nil || e.aggregate {
        return global_ref(l, e)
    }
    return slot_for(l, e)
}

// The address of an expression that is a variable.
@(private)
lower_addr :: proc(l: ^Lowerer, n: ^ast.Node) -> ir.Value {
    if len(l.precomputed_addr) > 0 {
        if addr, ok := l.precomputed_addr[n]; ok {
            return addr
        }
    }
    saved := l.span
    set_span(l, n.span)
    defer l.span = saved

    #partial switch v in n.derived {
    case ^ast.Paren:
        return lower_addr(l, v.expr)
    case ^ast.Ifx:
        if v.is_static {
            chosen := l.checked.static_ifs[v] ? v.then_expr : v.else_expr
            return lower_addr(l, chosen)
        }
    case ^ast.Ident:
        e := l.checked.uses[v]
        if e.kind == .Field_Alias {
            return lower_field_alias_addr(l, e)
        }
        return var_addr(l, e)
    case ^ast.Directive:
        if v.name == "insert" {
            l.inserted += 1
            defer l.inserted -= 1
            return lower_addr(l, l.checked.inserts[v][0])
        }
        if run := check.run_data_of(l.checked, v); run != nil {
            return run_data_global(l, run.data)
        }
    case ^ast.Deref:
        et := type_of(l, v.expr)
        if types.underlying(et).kind == .Relative_Ptr {
            return resolve_rel_ptr_node(l, v.expr, et)
        }
        return lower_expr(l, v.expr)
    case ^ast.Selector:
        if e, is_mod := l.checked.module_selectors[v]; is_mod {
            return var_addr(l, e)
        }
        base := types.underlying(type_of(l, v.expr))
        if base.kind == .Slice || base.kind == .Dynamic_Array {
            return emit(l, {op = .Field_Addr, type = type_of(l, n), index = string_field(v)}, addr_of_operand(l, v.expr))
        }
        addr: ir.Value
        if base.kind == .Pointer {
            addr = lower_expr(l, v.expr)
        } else if base.kind == .Relative_Ptr {
            addr = resolve_rel_ptr_node(l, v.expr, type_of(l, v.expr))
        } else {
            addr = addr_of_operand(l, v.expr)
        }
        return lower_field_path(l, addr, l.checked.selector_paths[v])
    case ^ast.Index:
        if oc, is_op := l.checked.operator_calls[v]; is_op {
            return lower_call(l, oc.call, type_of(l, oc.call))
        }
        base  := types.underlying(type_of(l, v.expr))
        index := to_s64(l, lower_expr(l, v.index), final_type(l, v.index))
        data: ir.Value
        count: ir.Value
        need_check := !l.no_bounds_check
        if base.kind == .Array {
            data = addr_of_operand(l, v.expr)
            count = ir.Const_Int{i128(base.len)}
            if _, is_const_idx := index.(ir.Const_Int); is_const_idx {
                need_check = false
            }
        } else {
            // A slice, dynamic array or string: index from its data pointer.
            elem := (base.kind == .Slice || base.kind == .Dynamic_Array) ? base.elem : types.t_u8
            x    := lower_expr(l, v.expr)
            data = emit(l, {op = .Extract, type = types.pointer_to(&l.checked.table, elem), index = 0}, x)
            if need_check {
                count = emit(l, {op = .Extract, type = types.t_s64, index = 1}, x)
            }
        }
        if need_check {
            emit(l, {op = .Bounds_Check, type = types.t_s64}, index, count)
        }
        return emit(l, {op = .Index_Addr, type = type_of(l, n)}, data, index)
    }
    assert(false, "lower: expression is not a variable")
    return nil
}

// The address of a struct, array, string or slice operand. A value that is not
// in memory is stored to a new slot first, at the root of a field or index chain.
@(private)
addr_of_operand :: proc(l: ^Lowerer, n: ^ast.Node) -> ir.Value {
    if has_address(l, n) {
        return lower_addr(l, n)
    }
    t := type_of(l, n)
    s := temp_slot(l, t)
    emit(l, {op = .Store, type = t}, s, lower_expr(l, n))
    return s
}

// True when lower_addr can give the address of the expression.
@(private)
has_address :: proc(l: ^Lowerer, n: ^ast.Node) -> bool {
    if _, is_const := l.checked.values[n]; is_const {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Paren:
        return has_address(l, v.expr)
    case ^ast.Ifx:
        if v.is_static {
            chosen := l.checked.static_ifs[v] ? v.then_expr : v.else_expr
            return has_address(l, chosen)
        }
    case ^ast.Ident:
        e := l.checked.uses[v]
        return e.kind == .Var || e.kind == .Field_Alias || e.kind == .Context || e.run != nil || e.aggregate
    case ^ast.Directive:
        if v.name == "insert" {
            return has_address(l, l.checked.inserts[v][0])
        }
        return check.run_data_of(l.checked, v) != nil
    case ^ast.Deref:
        return true
    case ^ast.Index:
        oc, is_op := l.checked.operator_calls[v]
        return !is_op || oc.deref
    case ^ast.Selector:
        if e, is_mod := l.checked.module_selectors[v]; is_mod {
            return e.kind == .Var
        }
        base_kind := types.underlying(type_of(l, v.expr)).kind
        return base_kind != .Array && base_kind != .String // a.Data, s.Data and s.Count are values
    }
    return false
}

// The field index of .data, .count and .allocated in a string, slice or dynamic array.
@(private)
string_field :: proc(v: ^ast.Selector) -> int {
    switch v.field.derived.(^ast.Ident).name {
    case "Data":
        return 0
    case "Count":
        return 1
    case "Allocated":
        return 2
    case "Allocator":
        return 3
    }
    return 1
}

@(private)
lower_unary :: proc(l: ^Lowerer, v: ^ast.Unary, t: ^types.Type) -> ir.Value {
    if oc, is_op := l.checked.operator_calls[v]; is_op {
        return lower_call(l, oc.call, t)
    }
    #partial switch v.op {
    case .Star:
        return lower_addr(l, v.expr)
    case .Xx:
        from := final_type(l, v.expr)
        if types.underlying(from).kind == .Relative_Ptr && types.underlying(t).kind == .Pointer {
            abs   := resolve_rel_ptr_node(l, v.expr, from)
            ptr_t := types.pointer_to(&l.checked.table, types.underlying(from).elem)
            return convert_value(l, abs, ptr_t, t)
        }
        return convert_value(l, lower_expr(l, v.expr), from, t)
    case .Minus:
        return emit(l, {op = .Neg, type = t}, lower_expr(l, v.expr))
    case .Bang, .Tilde:
        return emit(l, {op = .Not, type = t}, lower_expr(l, v.expr))
    }
    panic("lower: unknown unary operator")
}

// A binary user operator. The operands are evaluated from left to right, also for a swapped '#symmetric' call.
@(private)
lower_binary_operator :: proc(l: ^Lowerer, v: ^ast.Binary, oc: check.Operator_Call, t: ^types.Type) -> ir.Value {
    if oc.swapped {
        l.precomputed[v.left] = lower_expr(l, v.left)
        l.precomputed[v.right] = lower_expr(l, v.right)
    }
    result := lower_call(l, oc.call, oc.negate ? types.t_bool : t)
    if oc.swapped {
        delete_key(&l.precomputed, v.left)
        delete_key(&l.precomputed, v.right)
    }
    if oc.negate {
        return emit(l, {op = .Not, type = types.t_bool}, result)
    }
    return result
}

@(private)
lower_binary :: proc(l: ^Lowerer, v: ^ast.Binary, t: ^types.Type) -> ir.Value {
    if oc, is_op := l.checked.operator_calls[v]; is_op {
        return lower_binary_operator(l, v, oc, t)
    }
    #partial switch v.op {
    case .Amp_Amp, .Pipe_Pipe:
        // The right side runs only when the left side does not decide the result.
        result := temp_slot(l, types.t_bool)
        x      := lower_expr(l, v.left)
        emit(l, {op = .Store, type = types.t_bool}, result, x)
        right_b, done := ir.add_block(l.p), ir.add_block(l.p)
        if v.op == .Amp_Amp {
            emit(l, {op = .Br_If, then_block = right_b, else_block = done}, x)
        } else {
            emit(l, {op = .Br_If, then_block = done, else_block = right_b}, x)
        }
        l.block = right_b
        emit(l, {op = .Store, type = types.t_bool}, result, lower_expr(l, v.right))
        emit(l, {op = .Br, then_block = done})
        l.block = done
        return emit(l, {op = .Load, type = types.t_bool}, result)
    case .Eq_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq:
        ot := final_type(l, v.left)
        if otu := types.underlying(ot); otu.kind == .Relative_Ptr {
            _, l_const := l.checked.values[v.left]
            _, r_const := l.checked.values[v.right]
            if !l_const && !r_const {
                ptr_t := types.pointer_to(&l.checked.table, otu.elem)
                lx    := resolve_rel_ptr_node(l, v.left, ot)
                ry    := resolve_rel_ptr_node(l, v.right, final_type(l, v.right))
                return emit(l, {op = .Cmp, cmp = cmp_kind(ptr_t, v.op), type = ptr_t}, lx, ry)
            }
        }
        x := lower_expr(l, v.left)
        y := lower_expr(l, v.right)
        return emit(l, {op = .Cmp, cmp = cmp_kind(ot, v.op), type = ot}, x, y)
    }

    if (v.op == .Plus || v.op == .Minus) && types.underlying(type_of(l, v.left)).kind == .Relative_Ptr {
        lx := resolve_rel_ptr_node(l, v.left, type_of(l, v.left))
        y  := lower_expr(l, v.right)
        return pointer_add(l, lx, t, y, final_type(l, v.right), v.op == .Minus)
    }

    x := lower_expr(l, v.left)
    y := lower_expr(l, v.right)
    #partial switch v.op {
    case .Plus, .Minus:
        if types.underlying(t).kind == .Pointer {
            return pointer_add(l, x, t, y, final_type(l, v.right), v.op == .Minus)
        }
    case .Shl, .Shr:
        return arith(l, v.op, t, x, shift_count(l, y, final_type(l, v.right), t))
    }
    return arith(l, v.op, t, x, y)
}

// An arithmetic or bitwise operation on two values of type t.
@(private)
arith :: proc(l: ^Lowerer, op: lexer.Token_Kind, t: ^types.Type, x, y: ir.Value) -> ir.Value {
    u      := types.underlying(t)
    base   := u.kind == .Enum ? u.elem : u
    float  := base.kind == .Float
    signed := base.signed
    o: ir.Op
    #partial switch op {
    case .Plus:
        o = .Add
    case .Minus:
        o = .Sub
    case .Star:
        o = .Mul
    case .Slash:
        o = float ? .Div_F : signed ? .Div_S : .Div_U
    case .Percent:
        o = signed ? .Rem_S : .Rem_U
    case .Amp:
        o = .And
    case .Pipe:
        o = .Or
    case .Caret:
        o = .Xor
    case .Shl:
        o = .Shl
    case .Shr:
        o = signed ? .Shr_S : .Shr_U
    case:
        panic("lower: unknown binary operator")
    }
    return emit(l, {op = o, type = t}, x, y)
}

@(private)
cmp_kind :: proc(t: ^types.Type, op: lexer.Token_Kind) -> ir.Cmp_Kind {
    #partial switch op {
    case .Eq_Eq:
        return .Eq
    case .Not_Eq:
        return .Ne
    }
    if types.underlying(t).kind == .String {
        #partial switch op {
        case .Lt:
            return .Lt_U
        case .Lt_Eq:
            return .Le_U
        case .Gt:
            return .Gt_U
        }
        return .Ge_U
    }
    if types.underlying(t).kind == .Float {
        #partial switch op {
        case .Lt:
            return .Lt_F
        case .Lt_Eq:
            return .Le_F
        case .Gt:
            return .Gt_F
        }
        return .Ge_F
    }
    return int_cmp(t, op)
}

@(private)
int_cmp :: proc(t: ^types.Type, op: lexer.Token_Kind) -> ir.Cmp_Kind {
    u    := types.underlying(t)
    base := u.kind == .Enum ? u.elem : u
    #partial switch op {
    case .Lt:
        return base.signed ? .Lt_S : .Lt_U
    case .Lt_Eq:
        return base.signed ? .Le_S : .Le_U
    case .Gt:
        return base.signed ? .Gt_S : .Gt_U
    }
    return base.signed ? .Ge_S : .Ge_U
}

// p + n and p - n: n elements of the pointed-to type.
@(private)
pointer_add :: proc(l: ^Lowerer, p: ir.Value, pt: ^types.Type, n: ir.Value, nt: ^types.Type, negate: bool) -> ir.Value {
    index := to_s64(l, n, nt)
    if c, is_const := index.(ir.Const_Int); negate && is_const {
        index = ir.Const_Int{-c.value}
    } else if negate {
        index = emit(l, {op = .Neg, type = types.t_s64}, index)
    }
    return emit(l, {op = .Index_Addr, type = types.underlying(pt).elem}, p, index)
}

// An index as s64. A smaller int extends by its sign.
@(private)
to_s64 :: proc(l: ^Lowerer, v: ir.Value, t: ^types.Type) -> ir.Value {
    u := types.underlying(t)
    if u.size == 8 {
        return v
    }
    return emit(l, {op = u.signed ? .Sext : .Zext, type = types.t_s64}, v)
}

// The number and the arguments of a syscall become s64: integers and enums by the sign of their type,
// pointers by their address.
@(private)
lower_syscall :: proc(l: ^Lowerer, v: ^ast.Call) -> ir.Value {
    args := make([]ir.Value, len(v.args), context.temp_allocator)
    for arg, i in v.args {
        t := types.underlying(final_type(l, arg))
        x := lower_expr(l, arg)
        if t.kind == .Pointer {
            args[i] = emit(l, {op = .Ptr_To_Int, type = types.t_s64}, x)
        } else {
            if t.kind == .Enum {
                t = types.underlying(t.elem)
            }
            args[i] = to_s64(l, x, t)
        }
    }
    return emit(l, {op = .Syscall, type = types.t_s64}, ..args)
}

// Checks and converts the shift count to the type of the shifted value.
@(private)
shift_count :: proc(l: ^Lowerer, v: ir.Value, from, to: ^types.Type) -> ir.Value {
    if _, is_const := v.(ir.Const_Int); is_const {
        return v
    }
    emit(l, {op = .Shift_Check, type = from, index = to.size * 8}, v)
    if from.size == to.size {
        return v
    }
    return emit(l, {op = from.size > to.size ? .Trunc : .Zext, type = to}, v)
}

// Converts a value from one type to another. The checker allowed the conversion.
@(private)
convert_value :: proc(l: ^Lowerer, v: ir.Value, from, to: ^types.Type) -> ir.Value {
    if from == to {
        return v
    }
    if to.is_any {
        return pack_any(l, v, from, to)
    }
    fu := types.underlying(from)
    tu := types.underlying(to)
    if fu == tu {
        return v
    }
    is_slice_like :: proc(k: types.Kind) -> bool {
        return k == .String || k == .Slice || k == .Dynamic_Array
    }
    if is_slice_like(fu.kind) && is_slice_like(tu.kind) {
        elem  := tu.kind == .String ? types.t_u8 : tu.elem
        ptr_t := types.pointer_to(&l.checked.table, elem)
        data  := emit(l, {op = .Extract, type = ptr_t, index = 0}, v)
        count := emit(l, {op = .Extract, type = types.t_s64, index = 1}, v)
        s     := temp_slot(l, to)
        da    := emit(l, {op = .Field_Addr, type = ptr_t, index = 0}, s)
        ca    := emit(l, {op = .Field_Addr, type = types.t_s64, index = 1}, s)
        emit(l, {op = .Store, type = ptr_t}, da, data)
        emit(l, {op = .Store, type = types.t_s64}, ca, count)
        return emit(l, {op = .Load, type = to}, s)
    }
    f := fu.kind == .Enum ? fu.elem : fu.kind == .Relative_Ptr ? fu.offset_type : fu
    t := tu.kind == .Enum ? tu.elem : tu.kind == .Relative_Ptr ? tu.offset_type : tu
    op: ir.Op
    switch {
    case f.kind == .Int && t.kind == .Bool:
        return emit(l, {op = .Cmp, cmp = .Ne, type = to}, v, ir.Const_Int{0})
    case f.kind == .Int && t.kind == .Int:
        switch {
        case t.size < f.size:
            op = .Trunc
        case t.size > f.size:
            op = f.signed ? .Sext : .Zext
        case:
            return v
        }
    case f.kind == .Int && t.kind == .Float:
        op = f.signed ? .S_To_F : .U_To_F
    case f.kind == .Float && t.kind == .Int:
        op = t.signed ? .F_To_S : .F_To_U
    case f.kind == .Float && t.kind == .Float:
        op = t.size > f.size ? .F_Ext : .F_Trunc
    case f.kind == .Pointer && t.kind == .Pointer:
        op = .Ptr_Cast
    case f.kind == .Pointer:
        op = .Ptr_To_Int
    case t.kind == .Pointer:
        op = .Int_To_Ptr
    case:
        return v
    }
    return emit(l, {op = op, type = to}, v)
}

// T.{...} and T.[...]: a zero slot with struct field defaults, then the given fields or elements.
@(private)
lower_compound :: proc(l: ^Lowerer, v: ^ast.Compound_Lit, t: ^types.Type) -> ir.Value {
    s := temp_slot(l, t)
    lower_compound_into(l, s, v, t)
    return emit(l, {op = .Load, type = t}, s)
}

@(private)
lower_compound_into :: proc(l: ^Lowerer, dst: ir.Value, v: ^ast.Compound_Lit, t: ^types.Type) {
    tu := types.underlying(t)
    emit(l, {op = .Store, type = t}, dst, ir.Zero{})
    if types.has_default_init(t) {
        emit_default_fields(l, dst, t)
    }
    for elem, i in v.elems {
        if tu.kind == .Array {
            addr := emit(l, {op = .Index_Addr, type = tu.elem}, dst, ir.Const_Int{i128(i)})
            lower_store_to(l, addr, elem, tu.elem)
            continue
        }
        if fv, named := elem.derived.(^ast.Field_Value); named {
            path := l.checked.compound_paths[fv]
            last := path[len(path) - 1]
            addr := lower_field_path(l, dst, path)
            if last.bit_size > 0 {
                store_bits(l, addr, last, lower_expr(l, fv.value))
            } else {
                lower_store_to(l, addr, fv.value, last.type)
            }
            continue
        }
        f    := tu.fields[i]
        addr := emit(l, {op = .Field_Addr, type = f.type, index = i}, dst)
        if f.bit_size > 0 {
            store_bits(l, addr, field_bits(f, i), lower_expr(l, elem))
        } else {
            lower_store_to(l, addr, elem, f.type)
        }
    }
}

@(private)
field_bits :: proc(f: types.Field, index: int) -> check.Field_Step {
    return {index = index, type = f.type, bit_offset = f.bit_offset, bit_size = f.bit_size}
}

// The bits of a field set to ones, in an integer of the unit type.
@(private)
bit_mask :: proc(step: check.Field_Step) -> ir.Const_Int {
    width := step.type.size * 8
    mask  := ((u128(1) << u128(step.bit_size)) - 1) << u128(step.bit_offset)
    return wrap_const(mask, width, step.type)
}

// v as a constant of type t: two's complement for a signed type.
@(private)
wrap_const :: proc(v: u128, width: int, t: ^types.Type) -> ir.Const_Int {
    low := v & ((u128(1) << u128(width)) - 1)
    if types.underlying(t).signed && low >> u128(width - 1) != 0 {
        return {i128(low) - (i128(1) << u128(width))}
    }
    return {i128(low)}
}

// Reads a #bits field from its storage unit at unit: shifts it down and extends the sign
// for a signed type.
@(private)
load_bits :: proc(l: ^Lowerer, unit: ir.Value, step: check.Field_Step) -> ir.Value {
    t     := step.type
    width := t.size * 8
    x     := emit(l, {op = .Load, type = t}, unit)
    if types.underlying(t).signed {
        hi := width - step.bit_offset - step.bit_size
        if hi > 0 {
            x = emit(l, {op = .Shl, type = t}, x, ir.Const_Int{i128(hi)})
        }
        if width - step.bit_size > 0 {
            x = emit(l, {op = .Shr_S, type = t}, x, ir.Const_Int{i128(width - step.bit_size)})
        }
        return x
    }
    if step.bit_offset > 0 {
        x = emit(l, {op = .Shr_U, type = t}, x, ir.Const_Int{i128(step.bit_offset)})
    }
    if step.bit_size < width {
        x = emit(l, {op = .And, type = t}, x, wrap_const((u128(1) << u128(step.bit_size)) - 1, width, t))
    }
    return x
}

// Writes the low bits of v into a #bits field of the storage unit at unit. The other bits
// of the unit keep their value.
@(private)
store_bits :: proc(l: ^Lowerer, unit: ir.Value, step: check.Field_Step, v: ir.Value) {
    t     := step.type
    width := t.size * 8
    if step.bit_size == width {
        emit(l, {op = .Store, type = t}, unit, v)
        return
    }
    mask := bit_mask(step)
    keep := wrap_const(~u128(mask.value), width, t)
    old  := emit(l, {op = .Load, type = t}, unit)
    kept := emit(l, {op = .And, type = t}, old, keep)
    bits := v
    if step.bit_offset > 0 {
        bits = emit(l, {op = .Shl, type = t}, bits, ir.Const_Int{i128(step.bit_offset)})
    }
    bits = emit(l, {op = .And, type = t}, bits, mask)
    emit(l, {op = .Store, type = t}, unit, emit(l, {op = .Or, type = t}, kept, bits))
}

// A place that an assignment writes: an address, or a #bits field in the storage unit at addr.
@(private)
Place :: struct {
    addr: ir.Value,
    bits: check.Field_Step, // bits.bit_size > 0 for a #bits field
}

@(private)
lower_place :: proc(l: ^Lowerer, n: ^ast.Node) -> Place {
    step, _ := check.bitfield_step(l.checked, n)
    return {addr = lower_addr(l, n), bits = step}
}

@(private)
load_place :: proc(l: ^Lowerer, p: Place, t: ^types.Type) -> ir.Value {
    if p.bits.bit_size > 0 {
        return load_bits(l, p.addr, p.bits)
    }
    return emit(l, {op = .Load, type = t}, p.addr)
}

@(private)
store_place :: proc(l: ^Lowerer, p: Place, t: ^types.Type, v: ir.Value) {
    if p.bits.bit_size > 0 {
        store_bits(l, p.addr, p.bits, v)
        return
    }
    emit(l, {op = .Store, type = t}, p.addr, v)
}

// Writes non-zero default field values into an already-zeroed memory address of type t.
@(private)
emit_default_fields :: proc(l: ^Lowerer, addr: ir.Value, t: ^types.Type) {
    tu := types.underlying(t)
    #partial switch tu.kind {
    case .Struct:
        for f, i in tu.fields {
            if def_node, ok := l.checked.field_defaults[{tu, i}]; ok {
                faddr := emit(l, {op = .Field_Addr, type = f.type, index = i}, addr)
                store_place(l, {faddr, field_bits(f, i)}, f.type, lower_expr(l, def_node))
            } else if types.has_default_init(f.type) {
                faddr := emit(l, {op = .Field_Addr, type = f.type, index = i}, addr)
                emit_default_fields(l, faddr, f.type)
            }
        }
    case .Array:
        if tu.len <= 0 || !types.has_default_init(tu.elem) {
            return
        }
        if tu.len <= 8 {
            for idx in 0 ..< tu.len {
                eaddr := emit(l, {op = .Index_Addr, type = tu.elem}, addr, ir.Const_Int{i128(idx)})
                emit_default_fields(l, eaddr, tu.elem)
            }
            return
        }
        idx_slot := temp_slot(l, types.t_s64)
        emit(l, {op = .Store, type = types.t_s64}, idx_slot, ir.Const_Int{0})
        cond_b, body_b, exit_b := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
        branch_to(l, cond_b)
        l.block = cond_b
        cur := emit(l, {op = .Load, type = types.t_s64}, idx_slot)
        cmp := emit(l, {op = .Cmp, cmp = .Lt_S, type = types.t_s64}, cur, ir.Const_Int{i128(tu.len)})
        emit(l, {op = .Br_If, then_block = body_b, else_block = exit_b}, cmp)
        l.block = body_b
        eaddr := emit(l, {op = .Index_Addr, type = tu.elem}, addr, cur)
        emit_default_fields(l, eaddr, tu.elem)
        nxt := emit(l, {op = .Add, type = types.t_s64}, cur, ir.Const_Int{1})
        emit(l, {op = .Store, type = types.t_s64}, idx_slot, nxt)
        emit(l, {op = .Br, then_block = cond_b})
        l.block = exit_b
    }
}

// Lowers the constant default value of type t for global initializers.
@(private)
lower_const_default :: proc(l: ^Lowerer, t: ^types.Type) -> ir.Value {
    if !types.has_default_init(t) {
        return ir.Zero{}
    }
    tu := types.underlying(t)
    #partial switch tu.kind {
    case .Struct:
        elems := default_struct_elems(l, tu)
        return ir.add_aggregate(l.m, t, elems)
    case .Array:
        elems := make([]ir.Value, tu.len, context.temp_allocator)
        def   := lower_const_default(l, tu.elem)
        for i in 0 ..< tu.len {
            elems[i] = def
        }
        return ir.add_aggregate(l.m, t, elems)
    }
    return ir.Zero{}
}

@(private)
default_struct_elems :: proc(l: ^Lowerer, t: ^types.Type) -> []ir.Value {
    tu    := types.underlying(t)
    elems := make([]ir.Value, len(tu.fields), context.temp_allocator)
    for f, i in tu.fields {
        if def_node, ok := l.checked.field_defaults[{tu, i}]; ok {
            elems[i] = lower_const_expr(l, def_node, f.type)
        } else {
            elems[i] = lower_const_default(l, f.type)
        }
    }
    return elems
}

// Lowers a compile-time constant expression (scalar, proc ref, or compound literal) for globals.
@(private)
lower_const_expr :: proc(l: ^Lowerer, n: ^ast.Node, expected_t: ^types.Type) -> ir.Value {
    if of, ok := l.checked.type_values[n]; ok {
        return emit_type_info(l, of)
    }
    if v, ok := l.checked.values[n]; ok {
        return const_value(l, v, expected_t)
    }
    #partial switch v in n.derived {
    case ^ast.Paren:
        return lower_const_expr(l, v.expr, expected_t)
    case ^ast.Ifx:
        if v.is_static {
            chosen := l.checked.static_ifs[v] ? v.then_expr : v.else_expr
            return lower_const_expr(l, chosen, expected_t)
        }
    case ^ast.Proc_Lit:
        return proc_ref(l, v)
    case ^ast.Ident:
        e := l.checked.uses[v]
        if e != nil && e.kind == .Proc {
            return proc_ref(l, e.proc_lit)
        }
        if e != nil && e.aggregate {
            src := check.aggregate_source(e)
            return lower_const_expr(l, src.decl.values[src.index], e.type)
        }
    case ^ast.Selector:
        if e, is_mod := l.checked.module_selectors[v]; is_mod && e.kind == .Proc {
            return proc_ref(l, e.proc_lit)
        }
        if e, is_mod := l.checked.module_selectors[v]; is_mod && e.aggregate {
            src := check.aggregate_source(e)
            return lower_const_expr(l, src.decl.values[src.index], e.type)
        }
    case ^ast.Compound_Lit:
        t  := expected_t != nil ? expected_t : type_of(l, n)
        tu := types.underlying(t)
        #partial switch tu.kind {
        case .Array:
            elems := make([]ir.Value, tu.len, context.temp_allocator)
            def   := lower_const_default(l, tu.elem)
            for i in 0 ..< tu.len {
                elems[i] = def
            }
            for elem, i in v.elems {
                elems[i] = lower_const_expr(l, elem, tu.elem)
            }
            return ir.add_aggregate(l.m, t, elems)
        case .Struct:
            elems := default_struct_elems(l, tu)
            for elem, i in v.elems {
                if fv, named := elem.derived.(^ast.Field_Value); named {
                    path := l.checked.compound_paths[fv]
                    ft   := path[len(path) - 1].type
                    val  := lower_const_expr(l, fv.value, ft)
                    set_const_path(l, elems, tu, path, val)
                } else {
                    elems[i] = lower_const_expr(l, elem, tu.fields[i].type)
                }
            }
            return ir.add_aggregate(l.m, t, elems)
        case .Union:
            if len(v.elems) == 0 {
                return ir.Zero{}
            }
            first_fv := v.elems[0].derived.(^ast.Field_Value)
            first_p  := l.checked.compound_paths[first_fv]
            top_idx  := first_p[0].index
            top_type := tu.fields[top_idx].type
            if len(first_p) == 1 {
                val := lower_const_expr(l, first_fv.value, top_type)
                return ir.add_aggregate(l.m, t, {val}, union_field = top_idx)
            }
            // Sub-fields of a `using` struct inside a union.
            sub_elems := default_struct_elems(l, top_type)
            for elem in v.elems {
                fv   := elem.derived.(^ast.Field_Value)
                path := l.checked.compound_paths[fv]
                ft   := path[len(path) - 1].type
                val  := lower_const_expr(l, fv.value, ft)
                set_const_path(l, sub_elems, top_type, path[1:], val)
            }
            sub_agg := ir.add_aggregate(l.m, top_type, sub_elems)
            return ir.add_aggregate(l.m, t, {sub_agg}, union_field = top_idx)
        }
    }
    return ir.Zero{}
}

// Writes val into a nested struct element slice along a field path (for `using` named literals).
@(private)
set_const_path :: proc(l: ^Lowerer, elems: []ir.Value, t: ^types.Type, path: []check.Field_Step, val: ir.Value) {
    tu  := types.underlying(t)
    idx := path[0].index
    if len(path) == 1 {
        elems[idx] = val
        return
    }
    sub_t  := tu.fields[idx].type
    sub_tu := types.underlying(sub_t)
    sub_elems: []ir.Value
    if existing, is_agg := elems[idx].(ir.Agg_Ref); is_agg {
        old := l.m.aggregates[existing]
        sub_elems = make([]ir.Value, len(old.elems), context.temp_allocator)
        copy(sub_elems, old.elems)
    } else if sub_tu.kind == .Struct {
        sub_elems = default_struct_elems(l, sub_tu)
    } else if sub_tu.kind == .Union {
        sub_idx := path[1].index
        sub_ft  := sub_tu.fields[sub_idx].type
        if len(path) == 2 {
            elems[idx] = ir.add_aggregate(l.m, sub_t, {val}, union_field = sub_idx)
        } else {
            nested := default_struct_elems(l, sub_ft)
            set_const_path(l, nested, sub_ft, path[2:], val)
            elems[idx] = ir.add_aggregate(l.m, sub_t, {ir.add_aggregate(l.m, sub_ft, nested)}, union_field = sub_idx)
        }
        return
    }
    set_const_path(l, sub_elems, sub_tu, path[1:], val)
    elems[idx] = ir.add_aggregate(l.m, sub_t, sub_elems)
}

@(private)
direct_proc_lit :: proc(l: ^Lowerer, n: ^ast.Node) -> ^ast.Proc_Lit {
    cur := n
    for cur != nil {
        #partial switch v in cur.derived {
        case ^ast.Paren:
            cur = v.expr
            continue
        case ^ast.Ifx:
            if v.is_static {
                cur = l.checked.static_ifs[v] ? v.then_expr : v.else_expr
                continue
            }
            return nil
        case ^ast.Proc_Lit:
            return v
        case ^ast.Ident:
            e := l.checked.uses[v]
            return e != nil && e.kind == .Proc ? e.proc_lit : nil
        case ^ast.Selector:
            e := l.checked.module_selectors[v]
            return e != nil && e.kind == .Proc ? e.proc_lit : nil
        case ^ast.Directive:
            if v.name == "procedure_of_call" {
                return l.checked.proc_of_call[v]
            }
        }
        return nil
    }
    return nil
}

@(private)
lower_default_arg :: proc(l: ^Lowerer, call, n: ^ast.Node, param_t: ^types.Type) -> ir.Value {
    if d, ok := n.derived.(^ast.Directive); ok && d.name == "caller_location" {
        return call_location(l, call.span)
    }
    if val, ok := l.checked.values[n]; ok {
        return const_value(l, val, param_t)
    }
    if lit := direct_proc_lit(l, n); lit != nil {
        return proc_ref(l, lit)
    }
    // A default that reads the context, evaluated with the caller's context.
    return lower_expr(l, n)
}

@(private)
MAX_INLINE_DEPTH :: 32

@(private)
can_inline :: proc(l: ^Lowerer, lit: ^ast.Proc_Lit) -> bool {
    if l.lazy {
        if info := l.checked.lits[lit]; info != nil && info.body_state != .Done {
            return false
        }
    }
    if len(l.inline_frames) >= MAX_INLINE_DEPTH {
        return false
    }
    for active in l.inline_stack {
        if active == lit {
            return false
        }
    }
    return true
}

@(private)
inline_proc_call :: proc(l: ^Lowerer, call_node: ^ast.Call, info: ^check.Proc_Info, arg_vals: []ir.Value, res_t: ^types.Type, call_span: source.Span) -> ir.Value {
    results      := info.type.results
    result_slots := make([]ir.Slot, len(results), context.temp_allocator)
    for rt, i in results {
        result_slots[i] = temp_slot(l, rt)
    }
    exit_b := ir.add_block(l.p)

    if len(l.inline_frames) == 0 {
        l.inline_call_span = call_span
    }

    key           := Inline_Cache_Key{l.scope, call_node}
    entry, cached := l.inline_cache[key]
    if !cached {
        inl := ir.Inline_Info{
            name       = proc_base_name(l, info),
            debug_name = info.display_name,
            type       = info.type,
            file       = info.file,
            span       = info.lit.span,
        }
        if ref, has_ref := l.proc_refs[info.lit]; has_ref {
            inl.callee = ref
            inl.has_callee = true
        }
        entry = {
            scope  = ir.add_inline_scope(l.p, l.scope, call_span, inl),
            slots  = make(map[^check.Entity]ir.Slot, context.temp_allocator),
            scopes = make(map[^ast.Node]ir.Scope_Id, context.temp_allocator),
        }
    }

    saved_slots  := l.slots
    saved_scopes := l.scopes
    saved_scope  := l.scope
    saved_span   := l.span
    saved_nbc    := l.no_bounds_check
    saved_insert := l.inserted
    defer_base   := len(l.defers)
    l.slots = entry.slots
    l.scopes = entry.scopes
    l.scope = entry.scope
    l.span = info.lit.span
    l.no_bounds_check = info.no_bounds_check
    l.inserted = 0

    append(&l.inline_stack, info.lit)
    append(&l.inline_frames, Inline_Frame{
        lit          = info.lit,
        type         = info.type,
        result_slots = result_slots,
        exit_block   = exit_b,
        defer_base   = defer_base,
    })

    for e, i in info.params {
        if e != nil {
            s := slot_for(l, e)
            l.p.slots[s].arg = i + 1
            emit(l, {op = .Store, type = e.type}, s, arg_vals[i])
        }
    }
    if !cached {
        if !info.type.c_call && l.ctx != nil {
            add_context_debug_var(l, l.ctx, info.lit.span)
        }
        add_using_debug_vars(l, info)
    }
    lower_stmts(l, info.lit.body.stmts)
    if !terminated(l) {
        l.span = {info.lit.body.span.hi - 1, info.lit.body.span.hi}
        if len(results) == 0 {
            emit(l, {op = .Br, then_block = exit_b})
        } else {
            emit(l, {op = .Unreachable})
        }
    }

    l.inline_cache[key] = {scope = entry.scope, slots = l.slots, scopes = l.scopes}
    pop(&l.inline_frames)
    pop(&l.inline_stack)
    l.slots = saved_slots
    l.scopes = saved_scopes
    l.scope = saved_scope
    l.span = saved_span
    l.no_bounds_check = saved_nbc
    l.inserted = saved_insert

    l.block = exit_b
    switch len(results) {
    case 0:
        return nil
    case 1:
        return emit(l, {op = .Load, type = results[0]}, result_slots[0])
    }
    vals := make([]ir.Value, len(results), context.temp_allocator)
    for rt, i in results {
        vals[i] = emit(l, {op = .Load, type = rt}, result_slots[i])
    }
    return emit(l, {op = .Make_Tuple, type = res_t}, ..vals)
}

// The code of a macro call: its body with the argument values in its parameters.
@(private)
lower_expansion :: proc(l: ^Lowerer, exp: ^check.Expansion, arg_vals: []ir.Value, res_t: ^types.Type) -> ir.Value {
    results      := exp.results
    result_slots := make([]ir.Slot, len(results), context.temp_allocator)
    for rt, i in results {
        result_slots[i] = temp_slot(l, rt)
    }
    exit_b := ir.add_block(l.p)
    if len(l.inline_frames) == 0 {
        l.inline_call_span = exp.call.span
    }
    saved_span   := l.span
    saved_insert := l.inserted
    saved_scope  := l.scope
    // A macro of another file keeps the span of the call.
    if exp.info.file != l.p.file {
        l.span = exp.call.span
        l.inserted += 1
    }
    append(&l.inline_frames, Inline_Frame{
        lit           = exp.info.lit,
        type          = exp.info.type,
        result_slots  = result_slots,
        exit_block    = exit_b,
        defer_base    = len(l.defers),
        is_macro      = true,
        expansion     = exp,
        caller_defers = make([dynamic]Defer_Entry, context.temp_allocator),
    })
    for e, i in exp.params {
        if e != nil && e.kind == .Var && arg_vals[i] != nil {
            emit(l, {op = .Store, type = e.type}, slot_for(l, e), arg_vals[i])
        }
    }
    enter_decl_scope(l, exp.body)
    lower_stmts(l, exp.body)
    if !terminated(l) {
        if len(results) == 0 {
            emit(l, {op = .Br, then_block = exit_b})
        } else {
            emit(l, {op = .Unreachable})
        }
    }
    frame := pop(&l.inline_frames)
    l.scope = saved_scope
    l.span = saved_span
    l.inserted = saved_insert
    l.block = exit_b
    append(&l.defers, ..frame.caller_defers[:])
    switch len(results) {
    case 0:
        return nil
    case 1:
        return emit(l, {op = .Load, type = results[0]}, result_slots[0])
    }
    vals := make([]ir.Value, len(results), context.temp_allocator)
    for rt, i in results {
        vals[i] = emit(l, {op = .Load, type = rt}, result_slots[i])
    }
    return emit(l, {op = .Make_Tuple, type = res_t}, ..vals)
}

// `defer and `return in a macro body.
@(private)
lower_backtick :: proc(l: ^Lowerer, v: ^ast.Backtick_Stmt) {
    frame := &l.inline_frames[len(l.inline_frames) - 1]
    #partial switch s in v.stmt.derived {
    case ^ast.Defer:
        append(&frame.caller_defers, Defer_Entry{stmt = s.stmt, is_err = s.is_err, ctx = l.ctx, scope = l.scope})
    case ^ast.Return:
        // A return of the caller. The deferred statements run in order: those of the macro, its
        // `defer statements, then those of the caller.
        lower_return_to(l, s, frame.expansion.parent)
    }
}

@(private)
// A call. When dest is not nil and the call writes its by-reference result to dest, the result is nil.
// With tail, the call is a #tail call that ends the procedure: it passes the by-reference results of the
// procedure and returns the value results.
lower_call :: proc(l: ^Lowerer, v: ^ast.Call, t: ^types.Type, force_inline := false, dest: ir.Value = nil, tail := false) -> ir.Value {
    callee_node := v.expr
    for {
        p, is_paren := callee_node.derived.(^ast.Paren)
        if !is_paren {
            break
        }
        callee_node = p.expr
    }
    callee_entity: ^check.Entity
    #partial switch cn in callee_node.derived {
    case ^ast.Ident:
        callee_entity = l.checked.uses[cn]
    case ^ast.Selector:
        callee_entity = l.checked.module_selectors[cn] // an #intrinsic procedure of a named import
    }
    if e := callee_entity; e != nil {
        if e.kind == .Builtin {
            #partial switch e.builtin {
            case .Compiler_Report:
                lower_compiler_report(l, v)
                return nil
            case .Move:
                p   := lower_place(l, v.args[0])
                val := load_place(l, p, t)
                store_place(l, p, t, p.bits.bit_size > 0 ? ir.Const_Int{0} : ir.Zero{})
                return val
            case .Array_Add:
                return lower_array_add(l, v)
            case .Array_Reserve:
                arr_ptr := lower_expr(l, v.args[0])
                arr_t   := types.underlying(final_type(l, v.args[0])).elem
                cap_val := to_s64(l, lower_expr(l, v.args[1]), final_type(l, v.args[1]))
                grow_array(l, arr_ptr, arr_t, cap_val, v.span)
                return nil
            case .Array_Free:
                arr_ptr := lower_expr(l, v.args[0])
                elem    := types.underlying(types.underlying(final_type(l, v.args[0])).elem).elem
                call_array_proc(l, l.checked.free_array, arr_ptr, v.span, ir.Const_Int{i128(elem.size)})
                return nil
            case .Array_Reset:
                arr_ptr  := lower_expr(l, v.args[0])
                cnt_addr := emit(l, {op = .Field_Addr, type = types.t_s64, index = 1}, arr_ptr)
                emit(l, {op = .Store, type = types.t_s64}, cnt_addr, ir.Const_Int{0})
                return nil
            case .Array_Pop:
                return lower_array_pop(l, v, t)
            case .Type_Info:
                if use, is_iface := l.checked.interface_infos[v.args[0]]; is_iface {
                    g := use.iface != nil ? emit_interface_info(l, use.iface) : emit_instance_info(l, use.instance)
                    return emit(l, {op = .Ptr_Cast, type = t}, g)
                }
                ti := emit_type_info(l, l.checked.expr_types[v.args[0]])
                return emit(l, {op = .Ptr_Cast, type = t}, ti)
            case .Atomic_Load ..= .Cpu_Relax:
                return lower_atomic(l, v, e.builtin, t)
            case .Math_Sqrt ..= .Math_Fma:
                return lower_math_intrinsic(l, v, e.builtin, t)
            case .Syscall:
                return lower_syscall(l, v)
            }
            return nil
        }
    }

    poly_lit    := l.checked.poly_calls[v]
    target_lit  := poly_lit != nil ? poly_lit : direct_proc_lit(l, callee_node)
    target_info := target_lit != nil ? l.checked.lits[target_lit] : nil
    fields      := target_lit != nil ? target_lit.type.params : nil
    if target_info != nil && target_info.compiler_proc != .None {
        return lower_compiler_call(l, v, target_info, fields, t)
    }
    expansion := l.checked.expansions[v]
    do_inline := expansion != nil || target_info != nil && (force_inline || target_info.force_inline) && can_inline(l, target_lit)

    callee: ir.Value
    pt: ^types.Type
    if poly_lit != nil {
        if !do_inline {
            callee = proc_ref(l, poly_lit)
        }
        pt = target_info.type
    } else {
        if !do_inline {
            callee = lower_expr(l, v.expr)
            // Materialize constant null callees through a typed slot so Call always has a typed callee.
            _, is_ci := callee.(ir.Const_Int)
            _, is_z  := callee.(ir.Zero)
            if is_ci || is_z {
                ct := final_type(l, v.expr)
                s  := temp_slot(l, ct)
                emit(l, {op = .Store, type = ct}, s, callee)
                callee = emit(l, {op = .Load, type = ct}, s)
            }
        }
        pt = types.underlying(final_type(l, v.expr))
    }
    args := make([]ir.Value, len(pt.params) + 1, context.temp_allocator)
    args[0] = callee
    // by_addr: the argument is already the address of a by-reference parameter.
    by_addr := make([]bool, len(pt.params), context.temp_allocator)
    plan    := l.checked.call_plans[v]
    for ev in plan.evals {
        switch ev.kind {
        case .Expr:
            pi := ev.param_index
            if expansion != nil && (types.is_code(pt.params[pi]) || pt.params[pi] == types.t_caller_scope || (pi < len(expansion.params) && expansion.params[pi] != nil && expansion.params[pi].kind == .Const)) {
                continue
            }
            if !do_inline && ir.param_by_ref(pt, pi) && has_address(l, ev.expr) && types.underlying(final_type(l, ev.expr)) == types.underlying(pt.params[pi]) {
                args[pi + 1] = lower_addr(l, ev.expr)
                by_addr[pi] = true
                continue
            }
            if call, fi, is_call := direct_call(l, ev.expr); is_call && !do_inline && ir.param_by_ref(pt, pi) {
                s := temp_slot(l, pt.params[pi])
                lower_call_into(l, call, fi, pt.params[pi], s)
                args[pi + 1] = s
                by_addr[pi] = true
                continue
            }
            args[pi + 1] = lower_expr(l, ev.expr)
        case .Spread_Fixed:
            arr_t    := types.underlying(final_type(l, ev.expr))
            arr_addr := addr_of_operand(l, ev.expr)
            for k in 0 ..< ev.spread_len {
                eaddr := emit(l, {op = .Index_Addr, type = arr_t.elem}, arr_addr, ir.Const_Int{i128(k)})
                elem  := emit(l, {op = .Load, type = arr_t.elem}, eaddr)
                pi    := ev.param_index + k
                args[pi + 1] = convert_value(l, elem, arr_t.elem, pt.params[pi])
            }
        }
    }
    for pi in plan.defaults {
        args[pi + 1] = lower_default_arg(l, v, fields[pi].default_value, pt.params[pi])
    }
    if plan.variadic_param >= 0 {
        vi        := plan.variadic_param
        var_slice := pt.params[vi]
        var_elem  := var_slice.elem
        if plan.variadic_spread != nil {
            sp := plan.variadic_spread
            st := types.underlying(type_of(l, sp))
            #partial switch st.kind {
            case .Slice:
                args[vi + 1] = lower_expr(l, sp)
            case .Dynamic_Array:
                args[vi + 1] = convert_value(l, lower_expr(l, sp), type_of(l, sp), var_slice)
            case .Array:
                ptr_t  := types.pointer_to(&l.checked.table, var_elem)
                data   := addr_of_operand(l, sp)
                s_slot := temp_slot(l, var_slice)
                da     := emit(l, {op = .Field_Addr, type = ptr_t, index = 0}, s_slot)
                ca     := emit(l, {op = .Field_Addr, type = types.t_s64, index = 1}, s_slot)
                emit(l, {op = .Store, type = ptr_t}, da, data)
                emit(l, {op = .Store, type = types.t_s64}, ca, ir.Const_Int{i128(st.len)})
                args[vi + 1] = emit(l, {op = .Load, type = var_slice}, s_slot)
            }
        } else if len(plan.variadic_elems) == 0 {
            args[vi + 1] = ir.Zero{}
        } else {
            k        := len(plan.variadic_elems)
            arr_t    := types.array_of(&l.checked.table, var_elem, k)
            arr_slot := temp_slot(l, arr_t)
            for elem_node, j in plan.variadic_elems {
                ev    := lower_expr(l, elem_node)
                eaddr := emit(l, {op = .Index_Addr, type = var_elem}, arr_slot, ir.Const_Int{i128(j)})
                emit(l, {op = .Store, type = var_elem}, eaddr, ev)
            }
            ptr_t  := types.pointer_to(&l.checked.table, var_elem)
            s_slot := temp_slot(l, var_slice)
            da     := emit(l, {op = .Field_Addr, type = ptr_t, index = 0}, s_slot)
            ca     := emit(l, {op = .Field_Addr, type = types.t_s64, index = 1}, s_slot)
            emit(l, {op = .Store, type = ptr_t}, da, arr_slot)
            emit(l, {op = .Store, type = types.t_s64}, ca, ir.Const_Int{i128(k)})
            args[vi + 1] = emit(l, {op = .Load, type = var_slice}, s_slot)
        }
    }
    if len(plan.c_var_args) > 0 {
        with_var := make([]ir.Value, len(args) + len(plan.c_var_args), context.temp_allocator)
        copy(with_var, args)
        for n, j in plan.c_var_args {
            with_var[len(args) + j] = typed_value(l, lower_expr(l, n), final_type(l, n))
        }
        args = with_var
    }
    if expansion != nil {
        return lower_expansion(l, expansion, args[1:], t)
    }
    if do_inline {
        return inline_proc_call(l, v, target_info, args[1:], t, v.span)
    }
    for pi in 0 ..< len(pt.params) {
        if !by_addr[pi] && ir.param_by_ref(pt, pi) {
            s := temp_slot(l, pt.params[pi])
            emit(l, {op = .Store, type = pt.params[pi]}, s, args[pi + 1])
            args[pi + 1] = s
        }
    }
    if ir.has_context_param(l.m, pt) {
        with_ctx := make([]ir.Value, len(args) + 1, context.temp_allocator)
        copy(with_ctx, args)
        with_ctx[len(args)] = l.ctx
        args = with_ctx
    }
    if tail {
        emit_tail_call(l, pt, args)
        return nil
    }
    if ir.by_ref_result_count(pt) == 0 {
        return emit(l, {op = .Call, type = t}, ..args)
    }
    return emit_by_ref_call(l, pt, t, args, dest)
}

// A #tail call: the callee writes the by-reference results of the procedure, and the procedure
// returns the value results of the call.
@(private = "file")
emit_tail_call :: proc(l: ^Lowerer, pt: ^types.Type, args: []ir.Value) {
    with_dest := make([dynamic]ir.Value, 0, len(args) + len(pt.results), context.temp_allocator)
    append(&with_dest, ..args)
    for _, k in pt.results {
        if ir.result_by_ref(pt, k) {
            append(&with_dest, ir.result_param(l.m, l.p, k))
        }
    }
    vr := ir.value_results(pt)
    ct := types.t_void
    if len(vr) == 1 {
        ct = vr[0]
    } else if len(vr) > 1 {
        ct = types.tuple(&l.checked.table, vr)
    }
    res  := emit(l, {op = .Call, type = ct, tail = true}, ..with_dest[:])
    rets := make([]ir.Value, len(vr), context.temp_allocator)
    if len(vr) == 1 {
        rets[0] = res
    } else {
        for rt, i in vr {
            rets[i] = emit(l, {op = .Extract, type = rt, index = i}, res)
        }
    }
    emit(l, {op = .Ret}, ..rets)
}

// A call of a procedure with by-reference results. A single result goes to dest when it is not nil,
// and the result is nil. Other by-reference results go to temporaries, and the result is the
// value of type t.
@(private)
emit_by_ref_call :: proc(l: ^Lowerer, pt, t: ^types.Type, args: []ir.Value, dest: ir.Value) -> ir.Value {
    results   := types.underlying(pt).results
    dests     := make([]ir.Value, len(results), context.temp_allocator)
    with_dest := make([dynamic]ir.Value, 0, len(args) + len(results), context.temp_allocator)
    append(&with_dest, ..args)
    for rt, k in results {
        if !ir.result_by_ref(pt, k) {
            continue
        }
        dests[k] = dest != nil && len(results) == 1 ? dest : ir.Value(temp_slot(l, rt))
        append(&with_dest, dests[k])
    }
    vr := ir.value_results(pt)
    ct := types.t_void
    if len(vr) == 1 {
        ct = vr[0]
    } else if len(vr) > 1 {
        ct = types.tuple(&l.checked.table, vr)
    }
    res := emit(l, {op = .Call, type = ct}, ..with_dest[:])
    if dest != nil && len(results) == 1 {
        return nil
    }
    if len(results) == 1 {
        return emit(l, {op = .Load, type = results[0]}, dests[0])
    }
    vals := make([]ir.Value, len(results), context.temp_allocator)
    vi   := 0
    for rt, k in results {
        switch {
        case dests[k] != nil:
            vals[k] = emit(l, {op = .Load, type = rt}, dests[k])
        case len(vr) == 1:
            vals[k] = res
        case:
            vals[k] = emit(l, {op = .Extract, type = rt, index = vi}, res)
            vi += 1
        }
    }
    return emit(l, {op = .Make_Tuple, type = t}, ..vals)
}

// The call of n, when lower_expr of n is that call with no conversion.
@(private)
direct_call :: proc(l: ^Lowerer, n: ^ast.Node) -> (call: ^ast.Call, force_inline: bool, ok: bool) {
    x := n
    for {
        if _, pre := l.precomputed[x]; pre {
            return
        }
        if _, is_const := l.checked.values[x]; is_const {
            return
        }
        if _, conv := l.checked.converts[x]; conv {
            return
        }
        if _, is_type := l.checked.type_values[x]; is_type {
            return
        }
        #partial switch v in x.derived {
        case ^ast.Paren:
            x = v.expr
            continue
        case ^ast.Call:
            return v, false, true
        case ^ast.Directive:
            if v.name == "force_inline" {
                return v.operand.derived.(^ast.Call), true, true
            }
        }
        return
    }
}

// Lowers the call of n into dest. A by-reference result is written to dest with no copy.
@(private)
lower_call_into :: proc(l: ^Lowerer, call: ^ast.Call, force_inline: bool, t: ^types.Type, dest: ir.Value) {
    saved := l.span
    set_span(l, call.span)
    defer l.span = saved
    if v := lower_call(l, call, t, force_inline, dest); v != nil {
        emit(l, {op = .Store, type = t}, dest, v)
    }
}

// v in a register of type t, for a use without a parameter type (C varargs). A constant goes through a slot.
@(private)
typed_value :: proc(l: ^Lowerer, v: ir.Value, t: ^types.Type) -> ir.Value {
    #partial switch _ in v {
    case ir.Reg, ir.Proc_Ref:
        return v
    }
    s := temp_slot(l, t)
    emit(l, {op = .Store, type = t}, s, v)
    return emit(l, {op = .Load, type = t}, s)
}

@(private)
lower_or_branch :: proc(l: ^Lowerer, v: ^ast.Or_Branch, res_t: ^types.Type) -> ir.Value {
    x        := lower_expr(l, v.expr)
    xt       := final_type(l, v.expr)
    is_tuple := xt.kind == .Tuple
    err_t    := is_tuple ? xt.results[len(xt.results) - 1] : xt
    err_val  := x
    if is_tuple {
        err_val = emit(l, {op = .Extract, type = err_t, index = len(xt.results) - 1}, x)
    }
    is_err := lower_is_error(l, err_val, err_t)

    err_b, ok_b := ir.add_block(l.p), ir.add_block(l.p)
    emit(l, {op = .Br_If, then_block = err_b, else_block = ok_b}, is_err)

    l.block = err_b
    if v.kind == .Or_Return {
        results    := current_results(l)
        defer_base := current_defer_base(l)
        proc_err_t := results[len(results) - 1]
        conv_err   := convert_value(l, err_val, err_t, proc_err_t)
        run_defers(l, defer_base, ir.Const_Int{1})
        if !terminated(l) {
            ret_vals := make([]ir.Value, len(results), context.temp_allocator)
            for i in 0 ..< len(results) - 1 {
                ret_vals[i] = ir.Zero{}
            }
            ret_vals[len(results) - 1] = conv_err
            emit_return(l, ret_vals)
        }
    } else {
        loop := l.loops[len(l.loops) - 1]
        run_defers(l, loop.defer_count, nil)
        branch_to(l, loop.break_to)
    }

    l.block = ok_b
    if !is_tuple {
        return nil
    }
    rem := len(xt.results) - 1
    if rem == 1 {
        return emit(l, {op = .Extract, type = xt.results[0], index = 0}, x)
    }
    elems := make([]ir.Value, rem, context.temp_allocator)
    for i in 0 ..< rem {
        elems[i] = emit(l, {op = .Extract, type = xt.results[i], index = i}, x)
    }
    return emit(l, {op = .Make_Tuple, type = res_t}, ..elems)
}

@(private)
lower_or_else :: proc(l: ^Lowerer, v: ^ast.Or_Else, res_t: ^types.Type) -> ir.Value {
    x        := lower_expr(l, v.expr)
    xt       := final_type(l, v.expr)
    val_t    := xt.results[0]
    err_t    := xt.results[1]
    val      := emit(l, {op = .Extract, type = val_t, index = 0}, x)
    err_val  := emit(l, {op = .Extract, type = err_t, index = 1}, x)
    is_err   := lower_is_error(l, err_val, err_t)
    res_slot := temp_slot(l, res_t)

    err_b, ok_b, done_b := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
    emit(l, {op = .Br_If, then_block = err_b, else_block = ok_b}, is_err)

    l.block = ok_b
    emit(l, {op = .Store, type = val_t}, res_slot, val)
    emit(l, {op = .Br, then_block = done_b})

    l.block = err_b
    fb := lower_expr(l, v.fallback)
    if !terminated(l) {
        emit(l, {op = .Store, type = val_t}, res_slot, fb)
        emit(l, {op = .Br, then_block = done_b})
    }

    l.block = done_b
    return emit(l, {op = .Load, type = res_t}, res_slot)
}

// Packs a value of concrete type `from` into an Any struct { type: *Type_Info, value_pointer: *void }.
@(private)
pack_any :: proc(l: ^Lowerer, v: ir.Value, from, any_t: ^types.Type) -> ir.Value {
    ti_global := emit_type_info(l, from)
    ti_ptr_t  := types.pointer_to(&l.checked.table, l.checked.table.t_type_info)
    void_ptr  := types.pointer_to(&l.checked.table, types.t_void)

    val_slot := temp_slot(l, from)
    emit(l, {op = .Store, type = from}, val_slot, v)

    ti_cast  := emit(l, {op = .Ptr_Cast, type = ti_ptr_t}, ti_global)
    val_cast := emit(l, {op = .Ptr_Cast, type = void_ptr}, val_slot)

    any_slot := temp_slot(l, any_t)
    t_addr   := emit(l, {op = .Field_Addr, type = ti_ptr_t, index = 0}, any_slot)
    v_addr   := emit(l, {op = .Field_Addr, type = void_ptr, index = 1}, any_slot)
    emit(l, {op = .Store, type = ti_ptr_t}, t_addr, ti_cast)
    emit(l, {op = .Store, type = void_ptr}, v_addr, val_cast)
    return emit(l, {op = .Load, type = any_t}, any_slot)
}

// The location of the call at span. In an inlined body it is the outermost call that is not inlined.
@(private)
call_location :: proc(l: ^Lowerer, span: source.Span) -> ir.Value {
    return source_location(l, l.p.file, len(l.inline_frames) > 0 ? l.inline_call_span : span)
}

// A SourceCodeLocation value.
@(private)
source_location :: proc(l: ^Lowerer, file: ^source.Source_File, span: source.Span) -> ir.Value {
    t    := l.checked.table.t_source_code_location
    lc   := source.line_col(file, span.lo)
    path := check.full_path(file.path, context.temp_allocator)
    s    := temp_slot(l, t)
    pa   := emit(l, {op = .Field_Addr, type = types.t_string, index = 0}, s)
    la   := emit(l, {op = .Field_Addr, type = types.t_s64, index = 1}, s)
    ca   := emit(l, {op = .Field_Addr, type = types.t_s64, index = 2}, s)
    emit(l, {op = .Store, type = types.t_string}, pa, const_value(l, strings.clone(path), types.t_string))
    emit(l, {op = .Store, type = types.t_s64}, la, ir.Const_Int{i128(lc.line)})
    emit(l, {op = .Store, type = types.t_s64}, ca, ir.Const_Int{i128(lc.col)})
    return emit(l, {op = .Load, type = t}, s)
}

@(private)
lower_compiler_report :: proc(l: ^Lowerer, v: ^ast.Call) {
    t       := l.checked.table.t_source_code_location
    message := lower_expr(l, v.args[0])
    loc     := len(v.args) == 2 ? lower_expr(l, v.args[1]) : call_location(l, v.span)
    s       := temp_slot(l, t)
    emit(l, {op = .Store, type = t}, s, loc)
    field :: proc(l: ^Lowerer, s: ir.Value, index: int, t: ^types.Type) -> ir.Value {
        return emit(l, {op = .Load, type = t}, emit(l, {op = .Field_Addr, type = t, index = index}, s))
    }
    emit(l, {op = .Compiler_Report, type = types.t_void}, message, field(l, s, 0, types.t_string), field(l, s, 1, types.t_s64), field(l, s, 2, types.t_s64))
}

// A #code with #unquote: each value and the result go through a slot.
@(private)
lower_quote :: proc(l: ^Lowerer, d: ^ast.Directive) -> ir.Value {
    h    := l.checked.quotes[d]
    t    := l.checked.codes[h - 1]
    args := make([]ir.Value, len(t.unquotes) + 1, context.temp_allocator)
    for u, i in t.unquotes {
        arg := u.args[0]
        if sp, is_spread := arg.derived.(^ast.Spread); is_spread {
            arg = sp.expr
        }
        ut := t.unquote_types[i]
        s  := temp_slot(l, ut)
        emit(l, {op = .Store, type = ut}, s, lower_expr(l, arg))
        args[i] = s
    }
    result := temp_slot(l, types.t_code)
    args[len(args) - 1] = result
    emit(l, {op = .Code_Quote, type = types.t_void, index = int(h)}, ..args)
    return emit(l, {op = .Load, type = types.t_code}, result)
}

// A call of a #compiler procedure: each argument and the result go through a slot.
@(private)
lower_compiler_call :: proc(l: ^Lowerer, v: ^ast.Call, info: ^check.Proc_Info, fields: []^ast.Field, t: ^types.Type) -> ir.Value {
    pt   := info.type
    vals := make([]ir.Value, len(pt.params), context.temp_allocator)
    plan := l.checked.call_plans[v]
    for ev in plan.evals {
        vals[ev.param_index] = lower_expr(l, ev.expr)
    }
    for pi in plan.defaults {
        vals[pi] = lower_default_arg(l, v, fields[pi].default_value, pt.params[pi])
    }
    has_result := t != nil && t != types.t_void
    res_types  := has_result ? (t.kind == .Tuple ? t.results : []^types.Type{t}) : nil
    args       := make([]ir.Value, len(pt.params) + len(res_types), context.temp_allocator)
    for val, i in vals {
        s := temp_slot(l, pt.params[i])
        emit(l, {op = .Store, type = pt.params[i]}, s, val)
        args[i] = s
    }
    res_slots := make([]ir.Value, len(res_types), context.temp_allocator)
    for rt, i in res_types {
        s := temp_slot(l, rt)
        res_slots[i] = s
        args[len(pt.params) + i] = s
    }
    emit(l, {op = .Compiler_Call, type = types.t_void, index = int(info.compiler_proc)}, ..args)
    if !has_result {
        return nil
    }
    if t.kind != .Tuple {
        return emit(l, {op = .Load, type = t}, res_slots[0])
    }
    res_vals := make([]ir.Value, len(res_types), context.temp_allocator)
    for rt, i in res_types {
        res_vals[i] = emit(l, {op = .Load, type = rt}, res_slots[i])
    }
    return emit(l, {op = .Make_Tuple, type = t}, ..res_vals)
}

// The Type value of t.
@(private)
type_value :: proc(l: ^Lowerer, t: ^types.Type) -> ir.Value {
    return emit(l, {op = .Ptr_Cast, type = types.t_type}, emit_type_info(l, t))
}

// Emits (or returns cached) global constant Type_Info for Seam type t.
@(private)
emit_type_info :: proc(l: ^Lowerer, t: ^types.Type) -> ir.Global {
    if g, ok := l.type_infos[t]; ok {
        return g
    }
    tbl := &l.checked.table

    // The specific Type_Info_* struct and the Type_Info_Tag value.
    ti_type := tbl.t_type_info
    tag: i128
    // Type has no data past the tag.
    kind := t == types.t_type ? types.Kind.Void : t.kind
    switch kind {
    case .Void, .Invalid, .Tuple, .Untyped_Int, .Untyped_Float, .Untyped_Bool, .Untyped_String, .Untyped_Null:
        tag = 0
    case .Int:
        ti_type, tag = tbl.t_type_info_int, 1
    case .Float:
        tag = 2
    case .Bool:
        tag = 3
    case .String:
        tag = 4
    case .Pointer:
        ti_type, tag = tbl.t_type_info_ptr, 5
    case .Relative_Ptr:
        ti_type, tag = tbl.t_type_info_rel_ptr, 6
    case .Proc:
        ti_type, tag = tbl.t_type_info_proc, 7
    case .Struct:
        if t.is_any {
            tag = 13
        } else {
            ti_type, tag = tbl.t_type_info_struct, 8
        }
    case .Union:
        ti_type, tag = tbl.t_type_info_struct, 9
    case .Array, .Slice, .Dynamic_Array:
        ti_type, tag = tbl.t_type_info_array, 10
    case .Enum:
        ti_type, tag = tbl.t_type_info_enum, 11
    case .Distinct:
        ti_type, tag = tbl.t_type_info_distinct, 12
    }

    if t == types.t_type {
        tag = 14
    }

    // The global exists before its value, so that cyclic types (Node -> *Node) refer to it.
    g_idx := ir.Global(len(l.m.globals))
    append(&l.m.globals, ir.Global_Info{name = "__ti", type = ti_type})
    l.type_infos[t] = g_idx

    base_agg := ir.add_aggregate(l.m, tbl.t_type_info, {ir.Const_Int{tag}, ir.Const_Int{i128(t.size)}})
    val: ir.Value = base_agg

    #partial switch kind {
    case .Int:
        val = ir.add_aggregate(l.m, ti_type, {base_agg, ir.Const_Int{t.signed ? 1 : 0}})
    case .Pointer:
        val = ir.add_aggregate(l.m, ti_type, {base_agg, emit_type_info(l, t.elem)})
    case .Relative_Ptr:
        val = ir.add_aggregate(l.m, ti_type, {base_agg, emit_type_info(l, t.elem), emit_type_info(l, t.offset_type)})
    case .Proc:
        ti_ptr := types.pointer_to(tbl, tbl.t_type_info)
        args   := make([]ir.Value, len(t.params), context.temp_allocator)
        for p, i in t.params {
            args[i] = emit_type_info(l, p)
        }
        results := make([]ir.Value, len(t.results), context.temp_allocator)
        for r, i in t.results {
            results[i] = emit_type_info(l, r)
        }
        val = ir.add_aggregate(l.m, ti_type, {
            base_agg,
            type_info_slice(l, "__ti_args", ti_ptr, args),
            type_info_slice(l, "__ti_results", ti_ptr, results),
            ir.Const_Int{t.is_variadic ? 1 : 0},
            ir.Const_Int{t.c_call ? 1 : 0},
            ir.Const_Int{t.c_variadic ? 1 : 0},
        })
    case .Struct, .Union:
        if !t.is_any {
            members := make([]ir.Value, len(t.fields), context.temp_allocator)
            for f, i in t.fields {
                members[i] = ir.add_aggregate(l.m, tbl.t_type_info_member, {
                    const_value(l, f.name, types.t_string),
                    emit_type_info(l, f.type),
                    ir.Const_Int{i128(f.offset)},
                    ir.Const_Int{i128(f.bit_offset)},
                    ir.Const_Int{i128(f.bit_size)},
                    ir.Const_Int{f.is_using ? 1 : 0},
                    type_info_notes(l, f.notes),
                })
            }
            members_slice := type_info_slice(l, "__ti_members", tbl.t_type_info_member, members)
            val = ir.add_aggregate(l.m, ti_type, {base_agg, const_value(l, t.name, types.t_string), members_slice, type_info_notes(l, t.notes)})
        }
    case .Array, .Slice, .Dynamic_Array:
        count_v  := t.kind == .Array ? i128(t.len) : i128(-1)
        is_dyn_v := t.kind == .Dynamic_Array ? i128(1) : i128(0)
        val = ir.add_aggregate(l.m, ti_type, {base_agg, emit_type_info(l, t.elem), ir.Const_Int{count_v}, ir.Const_Int{is_dyn_v}})
    case .Enum:
        names        := make([]ir.Value, len(t.members), context.temp_allocator)
        values       := make([]ir.Value, len(t.members), context.temp_allocator)
        member_notes := make([]ir.Value, len(t.members), context.temp_allocator)
        any_notes    := false
        for m, i in t.members {
            names[i] = const_value(l, m.name, types.t_string)
            values[i] = ir.Const_Int{m.value}
            member_notes[i] = type_info_notes(l, m.notes)
            any_notes ||= len(m.notes) > 0
        }
        val = ir.add_aggregate(l.m, ti_type, {
            base_agg,
            const_value(l, t.name, types.t_string),
            emit_type_info(l, t.elem),
            type_info_slice(l, "__ti_enum_names", types.t_string, names),
            type_info_slice(l, "__ti_enum_vals", types.t_s64, values),
            ir.Const_Int{t.is_flags ? 1 : 0},
            type_info_notes(l, t.notes),
            any_notes ? type_info_slice(l, "__ti_member_notes", types.slice_of(tbl, tbl.t_note), member_notes) : ir.Zero{},
        })
    case .Distinct:
        val = ir.add_aggregate(l.m, ti_type, {base_agg, const_value(l, t.name, types.t_string), emit_type_info(l, t.elem), type_info_notes(l, t.notes)})
    }

    l.m.globals[g_idx].value = val
    return g_idx
}

// The [] Note constant of notes. The value of each argument is an Any that points to a global
// with the constant.
@(private)
type_info_notes :: proc(l: ^Lowerer, notes: []types.Note) -> ir.Value {
    tbl   := &l.checked.table
    elems := make([]ir.Value, len(notes), context.temp_allocator)
    for n, i in notes {
        args := make([]ir.Value, len(n.args), context.temp_allocator)
        for a, j in n.args {
            g := ir.Global(len(l.m.globals))
            append(&l.m.globals, ir.Global_Info{name = "__ti_note_value", type = a.type, value = const_value(l, a.value, a.type)})
            any := ir.add_aggregate(l.m, tbl.t_any, {emit_type_info(l, a.type), g})
            args[j] = ir.add_aggregate(l.m, tbl.t_note_arg, {const_value(l, a.name, types.t_string), any})
        }
        elems[i] = ir.add_aggregate(l.m, tbl.t_note, {const_value(l, n.name, types.t_string), type_info_slice(l, "__ti_note_args", tbl.t_note_arg, args)})
    }
    return type_info_slice(l, "__ti_notes", tbl.t_note, elems)
}

// A slice constant over a new global array with the elements; a zero slice when there are none.
@(private)
type_info_slice :: proc(l: ^Lowerer, name: string, elem: ^types.Type, elems: []ir.Value) -> ir.Value {
    if len(elems) == 0 {
        return ir.Zero{}
    }
    tbl   := &l.checked.table
    arr_t := types.array_of(tbl, elem, len(elems))
    g     := ir.Global(len(l.m.globals))
    append(&l.m.globals, ir.Global_Info{name = name, type = arr_t, value = ir.add_aggregate(l.m, arr_t, elems)})
    append(&l.type_info_data, g)
    return ir.add_aggregate(l.m, types.slice_of(tbl, elem), {g, ir.Const_Int{i128(len(elems))}})
}

// The TypeInfoInterface global of info.
@(private)
emit_interface_info :: proc(l: ^Lowerer, info: ^check.Interface_Info) -> ir.Global {
    if g, ok := l.iface_infos[info]; ok {
        return g
    }
    tbl  := &l.checked.table
    str  := proc(l: ^Lowerer, s: string) -> ir.Value {
        return const_value(l, s, types.t_string)
    }
    null := ir.Value(ir.Const_Int{0})

    params := make([]ir.Value, len(info.params), context.temp_allocator)
    for p, i in info.params {
        t := p.type != nil ? ir.Value(emit_type_info(l, p.type)) : null
        params[i] = ir.add_aggregate(l.m, tbl.t_ti_iface_param, {str(l, p.name), t, str(l, p.interface_name)})
    }
    procs := make([]ir.Value, len(info.procs), context.temp_allocator)
    for p, i in info.procs {
        names := make([]ir.Value, len(p.param_names), context.temp_allocator)
        for n, j in p.param_names {
            names[j] = str(l, n)
        }
        procs[i] = ir.add_aggregate(l.m, tbl.t_ti_iface_proc, {
            str(l, p.name),
            ir.Const_Int{i128(p.kind)},
            str(l, p.signature),
            type_info_slice(l, "__ti_iface_param_names", types.t_string, names),
            ir.Const_Int{i128(p.lifecycle)},
            str(l, p.lifecycle_arg),
            type_info_notes(l, p.notes),
            ir.Const_Int{p.conditional ? 1 : 0},
        })
    }
    consts := make([]ir.Value, len(info.consts), context.temp_allocator)
    for k, i in info.consts {
        consts[i] = ir.add_aggregate(l.m, tbl.t_ti_iface_const, {str(l, k.name), ir.Const_Int{k.required ? 1 : 0}, str(l, k.text), ir.Const_Int{k.conditional ? 1 : 0}})
    }
    tys := make([]ir.Value, len(info.types), context.temp_allocator)
    for t, i in info.types {
        tys[i] = ir.add_aggregate(l.m, tbl.t_ti_iface_type, {str(l, t.name), ir.Const_Int{t.opaque ? 1 : 0}, ir.Const_Int{t.conditional ? 1 : 0}})
    }
    impls := make([]ir.Value, len(info.impls), context.temp_allocator)
    for name, i in info.impls {
        impls[i] = str(l, name)
    }
    value := ir.add_aggregate(l.m, tbl.t_ti_interface, {
        str(l, info.name),
        type_info_slice(l, "__ti_iface_params", tbl.t_ti_iface_param, params),
        type_info_slice(l, "__ti_iface_procs", tbl.t_ti_iface_proc, procs),
        type_info_slice(l, "__ti_iface_consts", tbl.t_ti_iface_const, consts),
        type_info_slice(l, "__ti_iface_types", tbl.t_ti_iface_type, tys),
        type_info_slice(l, "__ti_iface_impls", types.t_string, impls),
    })
    g     := ir.Global(len(l.m.globals))
    append(&l.m.globals, ir.Global_Info{name = "__ti_interface", type = tbl.t_ti_interface, value = value})
    append(&l.type_info_data, g)
    l.iface_infos[info] = g
    return g
}

// The TypeInfoInterfaceInstance global of info. The value of each constant is an Any that points
// to a global with the constant.
@(private)
emit_instance_info :: proc(l: ^Lowerer, info: ^check.Instance_Info) -> ir.Global {
    if g, ok := l.instance_infos[info]; ok {
        return g
    }
    tbl := &l.checked.table
    str := proc(l: ^Lowerer, s: string) -> ir.Value {
        return const_value(l, s, types.t_string)
    }

    args := make([]ir.Value, len(info.args), context.temp_allocator)
    for a, i in info.args {
        args[i] = ir.add_aggregate(l.m, tbl.t_ti_iface_arg, {str(l, a.name), str(l, a.value)})
    }
    consts := make([]ir.Value, len(info.consts), context.temp_allocator)
    for e, i in info.consts {
        value: ir.Global
        if e.aggregate {
            value = global_ref(l, e)
        } else {
            value = ir.Global(len(l.m.globals))
            append(&l.m.globals, ir.Global_Info{name = "__ti_iface_value", type = e.type, value = const_value(l, e.value, e.type)})
        }
        any := ir.add_aggregate(l.m, tbl.t_any, {emit_type_info(l, e.type), value})
        consts[i] = ir.add_aggregate(l.m, tbl.t_ti_iface_value, {str(l, e.name), any})
    }
    value := ir.add_aggregate(l.m, tbl.t_ti_iface_instance, {
        emit_interface_info(l, info.iface),
        str(l, info.impl_name),
        type_info_slice(l, "__ti_iface_args", tbl.t_ti_iface_arg, args),
        type_info_slice(l, "__ti_iface_values", tbl.t_ti_iface_value, consts),
    })
    g     := ir.Global(len(l.m.globals))
    append(&l.m.globals, ir.Global_Info{name = "__ti_instance", type = tbl.t_ti_iface_instance, value = value})
    append(&l.type_info_data, g)
    l.instance_infos[info] = g
    return g
}

@(private)
lower_array_add :: proc(l: ^Lowerer, v: ^ast.Call) -> ir.Value {
    arr_ptr := lower_expr(l, v.args[0])
    arr_t   := types.underlying(final_type(l, v.args[0])).elem
    elem_t  := types.underlying(arr_t).elem
    ptr_t   := types.pointer_to(&l.checked.table, elem_t)

    // Evaluate element value before growing (if 2-arg form).
    has_val := len(v.args) == 2
    val: ir.Value
    if has_val && types.underlying(elem_t).kind != .Relative_Ptr {
        val = lower_expr(l, v.args[1])
    } else if has_val {
        val = lower_ptr_for_rel(l, v.args[1], elem_t)
    }

    cnt_addr   := emit(l, {op = .Field_Addr, type = types.t_s64, index = 1}, arr_ptr)
    alloc_addr := emit(l, {op = .Field_Addr, type = types.t_s64, index = 2}, arr_ptr)
    cnt        := emit(l, {op = .Load, type = types.t_s64}, cnt_addr)
    alloc      := emit(l, {op = .Load, type = types.t_s64}, alloc_addr)
    need_grow  := emit(l, {op = .Cmp, cmp = .Ge_S, type = types.t_s64}, cnt, alloc)

    grow_b, ready_b := ir.add_block(l.p), ir.add_block(l.p)
    emit(l, {op = .Br_If, then_block = grow_b, else_block = ready_b}, need_grow)
    l.block = grow_b
    is_zero  := emit(l, {op = .Cmp, cmp = .Eq, type = types.t_s64}, alloc, ir.Const_Int{0})
    cap_slot := temp_slot(l, types.t_s64)
    init_b, dbl_b, do_res_b := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
    emit(l, {op = .Br_If, then_block = init_b, else_block = dbl_b}, is_zero)
    l.block = init_b
    emit(l, {op = .Store, type = types.t_s64}, cap_slot, ir.Const_Int{8})
    emit(l, {op = .Br, then_block = do_res_b})
    l.block = dbl_b
    doubled := emit(l, {op = .Mul, type = types.t_s64}, alloc, ir.Const_Int{2})
    emit(l, {op = .Store, type = types.t_s64}, cap_slot, doubled)
    emit(l, {op = .Br, then_block = do_res_b})
    l.block = do_res_b
    new_cap := emit(l, {op = .Load, type = types.t_s64}, cap_slot)
    grow_array(l, arr_ptr, arr_t, new_cap, v.span)
    emit(l, {op = .Br, then_block = ready_b})

    l.block = ready_b
    data_addr := emit(l, {op = .Field_Addr, type = ptr_t, index = 0}, arr_ptr)
    data      := emit(l, {op = .Load, type = ptr_t}, data_addr)
    elem_addr := emit(l, {op = .Index_Addr, type = elem_t}, data, cnt)
    if has_val {
        if types.underlying(elem_t).kind == .Relative_Ptr {
            store_rel_ptr(l, elem_addr, val, elem_t)
        } else {
            emit(l, {op = .Store, type = elem_t}, elem_addr, val)
        }
    } else {
        emit(l, {op = .Store, type = elem_t}, elem_addr, ir.Zero{})
        if types.has_default_init(elem_t) {
            emit_default_fields(l, elem_addr, elem_t)
        }
    }
    next_cnt := emit(l, {op = .Add, type = types.t_s64}, cnt, ir.Const_Int{1})
    emit(l, {op = .Store, type = types.t_s64}, cnt_addr, next_cnt)
    return has_val ? nil : elem_addr
}

// Grows the dynamic array of type arr_t at arr_ptr to capacity elements.
@(private)
grow_array :: proc(l: ^Lowerer, arr_ptr: ir.Value, arr_t: ^types.Type, capacity: ir.Value, span: source.Span) {
    elem := types.underlying(arr_t).elem
    call_array_proc(l, l.checked.grow_array, arr_ptr, span, capacity, ir.Const_Int{i128(elem.size)}, ir.Const_Int{i128(max(elem.align, 1))})
}

// A call of growArray or freeArray of the Memory module: the array, args, the location of span
// and the context.
@(private)
call_array_proc :: proc(l: ^Lowerer, lit: ^ast.Proc_Lit, arr_ptr: ir.Value, span: source.Span, args: ..ir.Value) {
    pt   := l.checked.lits[lit].type
    call := make([dynamic]ir.Value, 0, len(pt.params) + 2, context.temp_allocator)
    append(&call, proc_ref(l, lit))
    append(&call, emit(l, {op = .Ptr_Cast, type = pt.params[0]}, arr_ptr))
    append(&call, ..args)
    append(&call, call_location(l, span))
    for pi in 0 ..< len(pt.params) {
        if ir.param_by_ref(pt, pi) {
            s := temp_slot(l, pt.params[pi])
            emit(l, {op = .Store, type = pt.params[pi]}, s, call[pi + 1])
            call[pi + 1] = s
        }
    }
    append(&call, l.ctx)
    emit(l, {op = .Call, type = types.t_void}, ..call[:])
}

// A call of an atomic built-in. t is the type of the call.
@(private)
lower_atomic :: proc(l: ^Lowerer, v: ^ast.Call, b: check.Builtin, t: ^types.Type) -> ir.Value {
    info := l.checked.atomic_calls[v]
    #partial switch b {
    case .Atomic_Fence, .Atomic_Signal_Fence:
        emit(l, {op = .Fence, order = info.order, index = b == .Atomic_Signal_Fence ? 1 : 0})
        return nil
    case .Cpu_Relax:
        emit(l, {op = .Cpu_Relax})
        return nil
    }
    addr := lower_expr(l, v.args[0])
    #partial switch b {
    case .Atomic_Load:
        return emit(l, {op = .Atomic_Load, type = info.type, order = info.order}, addr)
    case .Atomic_Store:
        val := lower_expr(l, v.args[1])
        emit(l, {op = .Atomic_Store, type = info.type, order = info.order}, addr, val)
        return nil
    case .Atomic_Compare_Exchange, .Atomic_Compare_Exchange_Weak:
        expected := lower_expr(l, v.args[1])
        desired  := lower_expr(l, v.args[2])
        index    := int(info.fail_order)
        if b == .Atomic_Compare_Exchange_Weak {
            index |= ir.CMPXCHG_WEAK
        }
        return emit(l, {op = .Atomic_Cmpxchg, type = t, order = info.order, index = index}, addr, expected, desired)
    }
    aop: ir.Atomic_Op
    #partial switch b {
    case .Atomic_Exchange:
        aop = .Xchg
    case .Atomic_Add:
        aop = .Add
    case .Atomic_Sub:
        aop = .Sub
    case .Atomic_And:
        aop = .And
    case .Atomic_Or:
        aop = .Or
    case .Atomic_Xor:
        aop = .Xor
    case .Atomic_Nand:
        aop = .Nand
    case .Atomic_Min:
        aop = .Min
    case .Atomic_Max:
        aop = .Max
    case .Atomic_Increment_Wrap:
        aop = .Inc_Wrap
    case .Atomic_Decrement_Wrap:
        aop = .Dec_Wrap
    }
    val := lower_expr(l, v.args[1])
    return emit(l, {op = .Atomic_RMW, type = info.type, order = info.order, index = int(aop)}, addr, val)
}

@(private = "file")
lower_math_intrinsic :: proc(l: ^Lowerer, v: ^ast.Call, b: check.Builtin, t: ^types.Type) -> ir.Value {
    op: ir.Op
    #partial switch b {
    case .Math_Sqrt:
        op = .Math_Sqrt
    case .Math_Floor:
        op = .Math_Floor
    case .Math_Ceil:
        op = .Math_Ceil
    case .Math_Trunc:
        op = .Math_Trunc
    case .Math_Round:
        op = .Math_Round
    case .Math_Abs:
        op = .Math_Abs
    case .Math_Fma:
        op = .Math_Fma
    }
    if op == .Math_Fma {
        a    := lower_expr(l, v.args[0])
        bval := lower_expr(l, v.args[1])
        c    := lower_expr(l, v.args[2])
        return emit(l, {op = .Math_Fma, type = t}, a, bval, c)
    }
    x := lower_expr(l, v.args[0])
    return emit(l, {op = op, type = t}, x)
}

@(private)
lower_array_pop :: proc(l: ^Lowerer, v: ^ast.Call, elem_t: ^types.Type) -> ir.Value {
    arr_ptr  := lower_expr(l, v.args[0])
    ptr_t    := types.pointer_to(&l.checked.table, elem_t)
    cnt_addr := emit(l, {op = .Field_Addr, type = types.t_s64, index = 1}, arr_ptr)
    cnt      := emit(l, {op = .Load, type = types.t_s64}, cnt_addr)
    new_cnt  := emit(l, {op = .Sub, type = types.t_s64}, cnt, ir.Const_Int{1})
    if !l.no_bounds_check {
        emit(l, {op = .Bounds_Check, type = types.t_s64}, new_cnt, cnt)
    }
    emit(l, {op = .Store, type = types.t_s64}, cnt_addr, new_cnt)
    data_addr := emit(l, {op = .Field_Addr, type = ptr_t, index = 0}, arr_ptr)
    data      := emit(l, {op = .Load, type = ptr_t}, data_addr)
    elem_addr := emit(l, {op = .Index_Addr, type = elem_t}, data, new_cnt)
    return emit(l, {op = .Load, type = elem_t}, elem_addr)
}
