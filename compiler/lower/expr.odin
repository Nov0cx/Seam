package lower

import "core:strings"

import "seam:compiler/ast"
import "seam:compiler/check"
import "seam:compiler/ir"
import "seam:compiler/lexer"
import "seam:compiler/types"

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
    saved := l.span
    l.span = n.span
    defer l.span = saved

    if value, ok := l.checked.values[n]; ok {
        return const_value(l, value, type_of(l, n))
    }
    v := lower_value(l, n)
    if to, ok := l.checked.converts[n]; ok {
        v = convert_value(l, v, type_of(l, n), to)
    }
    return v
}

@(private)
lower_value :: proc(l: ^Lowerer, n: ^ast.Node) -> ir.Value {
    t := type_of(l, n)
    #partial switch v in n.derived {
    case ^ast.Paren:
        return lower_expr(l, v.expr)
    case ^ast.Ident:
        e := l.checked.uses[v]
        if e.kind == .Proc {
            return l.proc_refs[e.decl.values[e.index].derived.(^ast.Proc_Lit)]
        }
        if e.kind == .Field_Alias {
            return emit(l, {op = .Load, type = t}, lower_field_alias_addr(l, e))
        }
        return emit(l, {op = .Load, type = t}, var_addr(l, e))
    case ^ast.Proc_Lit:
        return l.proc_refs[v]
    case ^ast.Unary:
        return lower_unary(l, v, t)
    case ^ast.Binary:
        return lower_binary(l, v, t)
    case ^ast.Call:
        return lower_call(l, v, t)
    case ^ast.Cast:
        return convert_value(l, lower_expr(l, v.expr), final_type(l, v.expr), t)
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
            emit(l, {op = .Br_If, then_block = done, else_block = else_b}, cond)
            l.block = else_b
            emit(l, {op = .Store, type = t}, result, lower_expr(l, v.else_expr))
            emit(l, {op = .Br, then_block = done})
            l.block = done
            return emit(l, {op = .Load, type = t}, result)
        }
        result := temp_slot(l, t)
        cond   := lower_expr(l, v.cond)
        then_b, else_b, done := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
        emit(l, {op = .Br_If, then_block = then_b, else_block = else_b}, cond)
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
                return l.proc_refs[e.decl.values[e.index].derived.(^ast.Proc_Lit)]
            }
            return emit(l, {op = .Load, type = t}, var_addr(l, e))
        }
        base := types.underlying(type_of(l, v.expr))
        if base.kind == .String || base.kind == .Slice {
            // s.data, s.count
            x := lower_expr(l, v.expr)
            return emit(l, {op = .Extract, type = t, index = string_field(v)}, x)
        }
        if base.kind == .Array {
            if v.field.derived.(^ast.Ident).name == "count" {
                lower_expr(l, v.expr)
                return ir.Const_Int{i128(base.len)}
            }
            return addr_of_operand(l, v.expr) // a.data
        }
        return emit(l, {op = .Load, type = t}, lower_addr(l, n))
    case ^ast.Index, ^ast.Deref:
        return emit(l, {op = .Load, type = t}, lower_addr(l, n))
    }
    panic("lower: expression outside of the checked subset")
}

@(private)
lower_truthy :: proc(l: ^Lowerer, v: ir.Value, t: ^types.Type) -> ir.Value {
    #partial switch types.underlying(t).kind {
    case .Bool:
        return v
    case .Int, .Enum, .Pointer, .Proc:
        return emit(l, {op = .Cmp, cmp = .Ne, type = t}, v, ir.Const_Int{0})
    case .Float:
        return emit(l, {op = .Cmp, cmp = .Ne, type = t}, v, ir.Const_Float{0})
    case .String, .Slice:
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
    for clause, ci in sw.cases {
        body_blocks[ci] = ir.add_block(l.p)
        if len(clause.values) == 0 {
            default_idx = ci
        }
    }

    default_block := default_idx >= 0 ? body_blocks[default_idx] : ir.add_block(l.p)

    for clause, ci in sw.cases {
        if len(clause.values) == 0 {
            continue
        }
        for val_node in clause.values {
            val := lower_expr(l, val_node)
            eq  := emit(l, {op = .Cmp, cmp = .Eq, type = subj_t}, subj, val)
            nxt := ir.add_block(l.p)
            emit(l, {op = .Br_If, then_block = body_blocks[ci], else_block = nxt}, eq)
            l.block = nxt
        }
    }
    emit(l, {op = .Br, then_block = default_block})

    for clause, ci in sw.cases {
        l.block = body_blocks[ci]
        base := len(l.defers)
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
    if e.owner == nil {
        return l.globals[e]
    }
    return slot_for(l, e)
}

// The address of an expression that is a variable.
@(private)
lower_addr :: proc(l: ^Lowerer, n: ^ast.Node) -> ir.Value {
    saved := l.span
    l.span = n.span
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
    case ^ast.Deref:
        return lower_expr(l, v.expr)
    case ^ast.Selector:
        if e, is_mod := l.checked.module_selectors[v]; is_mod {
            return var_addr(l, e)
        }
        base := types.underlying(type_of(l, v.expr))
        if base.kind == .String || base.kind == .Slice {
            return emit(l, {op = .Field_Addr, type = type_of(l, n), index = string_field(v)}, addr_of_operand(l, v.expr))
        }
        addr: ir.Value
        if base.kind == .Pointer {
            addr = lower_expr(l, v.expr)
        } else {
            addr = addr_of_operand(l, v.expr)
        }
        return lower_field_path(l, addr, l.checked.selector_paths[v])
    case ^ast.Index:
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
            // A slice or a string: index from its data pointer.
            elem := base.kind == .Slice ? base.elem : types.t_u8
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
        k := l.checked.uses[v].kind
        return k == .Var || k == .Field_Alias
    case ^ast.Deref, ^ast.Index:
        return true
    case ^ast.Selector:
        if e, is_mod := l.checked.module_selectors[v]; is_mod {
            return e.kind == .Var
        }
        return types.underlying(type_of(l, v.expr)).kind != .Array // a.data is a value
    }
    return false
}

// The field index of .data and .count in a string or slice.
@(private)
string_field :: proc(v: ^ast.Selector) -> int {
    return v.field.derived.(^ast.Ident).name == "data" ? 0 : 1
}

@(private)
lower_unary :: proc(l: ^Lowerer, v: ^ast.Unary, t: ^types.Type) -> ir.Value {
    #partial switch v.op {
    case .Star:
        return lower_addr(l, v.expr)
    case .Xx:
        return convert_value(l, lower_expr(l, v.expr), final_type(l, v.expr), t)
    case .Minus:
        return emit(l, {op = .Neg, type = t}, lower_expr(l, v.expr))
    case .Bang, .Tilde:
        return emit(l, {op = .Not, type = t}, lower_expr(l, v.expr))
    }
    panic("lower: unknown unary operator")
}

@(private)
lower_binary :: proc(l: ^Lowerer, v: ^ast.Binary, t: ^types.Type) -> ir.Value {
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
        x  := lower_expr(l, v.left)
        y  := lower_expr(l, v.right)
        return emit(l, {op = .Cmp, cmp = cmp_kind(ot, v.op), type = ot}, x, y)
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
    fu := types.underlying(from)
    tu := types.underlying(to)
    if fu == tu {
        return v
    }
    f := fu.kind == .Enum ? fu.elem : fu
    t := tu.kind == .Enum ? tu.elem : tu
    op: ir.Op
    switch {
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
    tu := types.underlying(t)
    s  := temp_slot(l, t)
    emit(l, {op = .Store, type = t}, s, ir.Zero{})
    if types.has_default_init(t) {
        emit_default_fields(l, s, t)
    }
    for elem, i in v.elems {
        if tu.kind == .Array {
            addr := emit(l, {op = .Index_Addr, type = tu.elem}, s, ir.Const_Int{i128(i)})
            emit(l, {op = .Store, type = tu.elem}, addr, lower_expr(l, elem))
            continue
        }
        if fv, named := elem.derived.(^ast.Field_Value); named {
            path := l.checked.compound_paths[fv]
            ft   := path[len(path) - 1].type
            addr := lower_field_path(l, s, path)
            emit(l, {op = .Store, type = ft}, addr, lower_expr(l, fv.value))
            continue
        }
        ft   := tu.fields[i].type
        addr := emit(l, {op = .Field_Addr, type = ft, index = i}, s)
        emit(l, {op = .Store, type = ft}, addr, lower_expr(l, elem))
    }
    return emit(l, {op = .Load, type = t}, s)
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
                emit(l, {op = .Store, type = f.type}, faddr, lower_expr(l, def_node))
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
    case ^ast.Ident:
        e := l.checked.uses[v]
        if e != nil && e.kind == .Proc {
            return l.proc_refs[e.decl.values[e.index].derived.(^ast.Proc_Lit)]
        }
    case ^ast.Selector:
        if e, is_mod := l.checked.module_selectors[v]; is_mod && e.kind == .Proc {
            return l.proc_refs[e.decl.values[e.index].derived.(^ast.Proc_Lit)]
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
lower_call :: proc(l: ^Lowerer, v: ^ast.Call, t: ^types.Type) -> ir.Value {
    callee_node := v.expr
    for {
        p, is_paren := callee_node.derived.(^ast.Paren)
        if !is_paren {
            break
        }
        callee_node = p.expr
    }
    // Parameters of a procedure constant, for default values.
    fields: []^ast.Field
    #partial switch cn in callee_node.derived {
    case ^ast.Ident:
        e := l.checked.uses[cn]
        #partial switch e.kind {
        case .Builtin:
            #partial switch e.builtin {
            case .Print:
                lower_print(l, v)
                return nil
            case .Move:
                addr := lower_addr(l, v.args[0])
                val  := emit(l, {op = .Load, type = t}, addr)
                emit(l, {op = .Store, type = t}, addr, ir.Zero{})
                return val
            }
            return nil
        case .Proc:
            fields = e.decl.values[e.index].derived.(^ast.Proc_Lit).type.params
        }
    case ^ast.Selector:
        if e, is_mod := l.checked.module_selectors[cn]; is_mod && e.kind == .Proc {
            fields = e.decl.values[e.index].derived.(^ast.Proc_Lit).type.params
        }
    }

    callee := lower_expr(l, v.expr)
    pt     := types.underlying(final_type(l, v.expr))
    args   := make([]ir.Value, len(pt.params) + 1, context.temp_allocator)
    args[0] = callee
    for arg, i in v.args {
        args[i + 1] = lower_expr(l, arg)
    }
    for i in len(v.args) ..< len(pt.params) {
        args[i + 1] = const_value(l, l.checked.values[fields[i].default_value], pt.params[i])
    }
    return emit(l, {op = .Call, type = t}, ..args)
}

// print(format, values): the values are computed first; then each text part
// and each value is one Print instruction.
@(private)
lower_print :: proc(l: ^Lowerer, v: ^ast.Call) {
    values := make([]ir.Value, len(v.args), context.temp_allocator)
    for arg, i in v.args[1:] {
        values[i] = lower_expr(l, arg)
    }
    format := l.checked.values[v.args[0]].(string)
    part   := make([dynamic]u8, context.temp_allocator)
    next   := 0
    flush :: proc(l: ^Lowerer, part: ^[dynamic]u8) {
        if len(part) > 0 {
            s := string(part[:])
            emit(l, {op = .Print, type = types.t_string}, const_value(l, s, types.t_string))
            clear(part)
        }
    }
    for i := 0; i < len(format); i += 1 {
        switch format[i] {
        case '%':
            flush(l, &part)
            arg := v.args[next + 1]
            emit(l, {op = .Print, type = final_type(l, arg)}, values[next])
            next += 1
        case check.ESCAPED_PERCENT:
            append(&part, '%')
        case:
            append(&part, format[i])
        }
    }
    flush(l, &part)
}
