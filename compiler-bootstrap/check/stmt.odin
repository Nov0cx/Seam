package check

import "core:slice"
import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/types"

@(private)
check_stmt_list :: proc(c: ^Checker, stmts: []^ast.Node) {
    dead        := false
    warned_dead := false
    for s in stmts {
        if c.yielded {
            return
        }
        if dead && !warned_dead {
            emit_warning(c, .Unreachable, s.span, "unreachable statement")
            warned_dead = true
        }
        check_stmt(c, s)
        if !c.yielded && !dead && stmt_terminates_flow(c, s) {
            dead = true
        }
    }
}

@(private)
check_stmt :: proc(c: ^Checker, n: ^ast.Node) {
    if c.yielded {
        return
    }
    if len(c.out.node_files) > 0 {
        if f := c.out.node_files[n]; f != nil && f != c.file {
            // Inserted code from another file.
            saved := c.file
            c.file = f
            defer c.file = saved
            check_stmt(c, n)
            return
        }
    }
    #partial switch v in n.derived {
    case ^ast.Block:
        open_scope(c)
        check_stmt_list(c, v.stmts)
        close_scope(c)
    case ^ast.Expr_Stmt:
        if d, is_dir := v.expr.derived.(^ast.Directive); is_dir && d.name == "import" {
            if mod := resolve_import(c, d); mod != nil {
                tr := new(Tracked_Import)
                tr^ = {
                    file       = c.file,
                    span       = d.span,
                    module     = c.module,
                    target     = mod,
                    suppressed = c.suppressed_warnings,
                }
                append(&c.tracked_imports, tr)
                append(&c.scope.imports, mod)
                c.scope.import_trackers[mod] = tr
            }
            return
        }
        if d, is_dir := v.expr.derived.(^ast.Directive); is_dir && d.name == "insert" {
            if nodes, ok := insert_code(c, d, expr = false); ok {
                saved_ret    := c.return_expansion
                saved_origin := push_origin(c, .Insert, c.file, d.span)
                if ret_exp, has_ret := c.insert_return_exps[d]; has_ret && is_ancestor_expansion(c.expansion, ret_exp) {
                    c.return_expansion = ret_exp
                }
                check_stmt_list(c, nodes)
                c.origin = saved_origin
                c.return_expansion = saved_ret
            }
            return
        }
        x := check_expr(c, v.expr, nil)
        check_unused_expr_stmt(c, v.expr, &x)
    case ^ast.Decl:
        check_local_decl(c, v)
    case ^ast.Assign:
        check_assign(c, v)
    case ^ast.If:
        check_if(c, v)
    case ^ast.For:
        check_for(c, v)
    case ^ast.Return:
        check_return(c, v)
    case ^ast.Defer:
        if v.is_err {
            if c.proc_info == nil || len(c.proc_info.type.results) == 0 || !is_error_type(c.proc_info.type.results[len(c.proc_info.type.results) - 1]) {
                error(c, v.span, "'errdefer' requires a procedure whose last return value is a bool or error type")
            }
        }
        // A break or continue in a defer cannot leave a loop outside of it.
        saved_loops := c.loop_depth
        saved_loop  := c.current_loop
        c.loop_depth = 0
        c.current_loop = nil
        c.scope.defers += 1
        c.defer_depth += 1
        check_body(c, v.stmt)
        c.defer_depth -= 1
        c.loop_depth = saved_loops
        c.current_loop = saved_loop
    case ^ast.Branch:
        if target, has_target := c.insert_branch_targets[v]; has_target {
            if target == nil || c.defer_depth > 0 {
                error(c, v.span, "'%s' is outside of a loop", lexer.token_kind_string[v.kind])
            } else {
                c.out.branch_targets[v] = target
            }
        } else if c.loop_depth == 0 {
            error(c, v.span, "'%s' is outside of a loop", lexer.token_kind_string[v.kind])
        } else {
            delete_key(&c.out.branch_targets, v)
        }
    case ^ast.Directive:
        switch v.name {
        case "no_bounds_check":
            if v.operand != nil {
                check_stmt(c, v.operand)
                return
            }
        case "no_warnings":
            if v.operand == nil {
                error(c, n.span, "'#no_warnings;' without a statement is only allowed at file scope")
                return
            }
            saved := c.suppressed_warnings
            c.suppressed_warnings += parse_no_warnings(c, v)
            check_stmt(c, v.operand)
            c.suppressed_warnings = saved
            return
        case "scope_file", "scope_export", "load", "module_parameters", "add_context":
            error(c, n.span, "#%s is only allowed at file scope", v.name)
            return
        case "assert":
            check_static_assert(c, v)
            return
        }
        not_supported(c, n, "#%s", v.name)
    case ^ast.Using:
        not_supported(c, n, "'using'")
    case ^ast.Push_Context:
        check_push_context(c, v)
    case ^ast.Backtick_Stmt:
        check_backtick_stmt(c, v)
    case ^ast.Bad:
    case:
        error(c, n.span, "expected a statement")
    }
}

// The body of if, for and defer. A body that is not a block gets its own scope.
@(private)
check_body :: proc(c: ^Checker, n: ^ast.Node) {
    open_scope(c)
    check_stmt(c, n)
    close_scope(c)
}

@(private)
is_call :: proc(n: ^ast.Node) -> bool {
    #partial switch v in n.derived {
    case ^ast.Call, ^ast.Or_Branch:
        return true
    case ^ast.Paren:
        return is_call(v.expr)
    case ^ast.Directive:
        // The result of #run may be unused: the code can run for its effects.
        return v.name == "run" || (v.name == "force_inline" && v.operand != nil && is_call(v.operand))
    }
    return false
}

@(private)
check_cond :: proc(c: ^Checker, n: ^ast.Node) -> Operand {
    x := check_expr(c, n, types.t_bool)
    if !use_as_value(c, &x, n) || is_bad(x) {
        return invalid()
    }
    if !types.is_boolean(x.type) {
        error(c, n.span, "the condition must be a bool, found %s", type_name(x.type))
        return invalid()
    }
    if types.is_untyped(x.type) {
        convert(c, &x, types.t_bool, n)
    }
    return x
}

// A constant is in scope before its value is checked, so a local procedure can call itself.
// A variable is in scope after its value: in "x := x + 1" the right x is the outer x.
@(private)
check_local_decl :: proc(c: ^Checker, d: ^ast.Decl) {
    if d.is_constant {
        for e in declare_decl(c, d) {
            if e != nil {
                resolve_local_entity(c, e)
                if c.yielded {
                    return
                }
                if c.proc_info != nil && e.name != "_" {
                    append(&c.proc_info.locals, e)
                }
            }
        }
        return
    }

    list := declare_decl(c, d, add = false)
    for e in list {
        if e != nil {
            resolve_local_entity(c, e)
            if c.yielded {
                return
            }
        }
    }
    for e in list {
        if e != nil {
            if add_entity(c, e) {
                check_shadowing(c, e)
                if c.proc_info != nil && e.name != "_" {
                    append(&c.proc_info.locals, e)
                }
            }
        }
    }
}

@(private)
check_assign :: proc(c: ^Checker, a: ^ast.Assign) {
    defer for lhs in a.lhs {
        note_change(c, lhs)
    }
    if a.op != .Eq {
        check_op_assign(c, a)
        return
    }

    // a, b = f();
    if len(a.rhs) == 1 && len(a.lhs) > 1 {
        r := check_expr(c, a.rhs[0], nil)
        check_multi_value(c, r, a.rhs[0], len(a.lhs))
        ok := r.mode != .Invalid && r.type.kind == .Tuple && len(r.type.results) == len(a.lhs)
        for l, i in a.lhs {
            if is_blank(l) {
                continue
            }
            saved_lhs := c.lhs_write_ident
            if id, is_id := unwrap_parens(l).derived.(^ast.Ident); is_id {
                c.lhs_write_ident = id
            }
            x := check_expr(c, l, nil)
            c.lhs_write_ident = saved_lhs
            if !check_assignable(c, x, l) || !ok {
                continue
            }
            if !types.can_convert_implicit(r.type.results[i], x.type) {
                mismatch(c, a.rhs[0].span, r.type.results[i], x.type)
            }
        }
        return
    }

    if len(a.lhs) != len(a.rhs) {
        error(c, a.span, "%d values on the left but %d on the right", len(a.lhs), len(a.rhs))
        return
    }
    for l, i in a.lhs {
        r := a.rhs[i]
        if is_blank(l) {
            y := check_expr(c, r, nil)
            if use_as_value(c, &y, r) && check_no_copy(c, &y, r) {
                finalize(c, &y, r)
            }
            continue
        }
        if idx, is_index := l.derived.(^ast.Index); is_index {
            handled := check_index_write(c, idx, r)
            if handled || c.yielded {
                delete_key(&c.arg_cache, idx.expr)
                delete_key(&c.arg_cache, idx.index)
                continue
            }
            // 'operator *[]' gives the address when there is no 'operator []='.
            saved_index_addr := c.index_addr
            c.index_addr = idx
            x := check_expr(c, l, nil)
            c.index_addr = saved_index_addr
            delete_key(&c.arg_cache, idx.expr)
            delete_key(&c.arg_cache, idx.index)
            if !check_assignable(c, x, l) {
                check_expr(c, r, nil)
                continue
            }
            y := check_expr(c, r, x.type)
            convert(c, &y, x.type, r)
            continue
        }
        saved_lhs := c.lhs_write_ident
        if id, ok := unwrap_parens(l).derived.(^ast.Ident); ok {
            c.lhs_write_ident = id
        }
        x := check_expr(c, l, nil)
        c.lhs_write_ident = saved_lhs
        if !check_assignable(c, x, l) {
            check_expr(c, r, nil)
            continue
        }
        y := check_expr(c, r, x.type)
        convert(c, &y, x.type, r)
    }
    if !c.yielded {
        check_assign_warnings(c, a)
    }
}

// x += y, x <<= n, ...
@(private)
check_op_assign :: proc(c: ^Checker, a: ^ast.Assign) {
    if len(a.lhs) != 1 || len(a.rhs) != 1 {
        error(c, a.span, "'%s' takes one value on each side", lexer.token_kind_string[a.op])
        return
    }
    l, r := a.lhs[0], a.rhs[0]
    saved_index_addr := c.index_addr
    if idx, is_index := l.derived.(^ast.Index); is_index {
        c.index_addr = idx
    }
    x := check_expr(c, l, nil)
    c.index_addr = saved_index_addr
    if check_op_assign_operator(c, a, l, r, x) {
        return
    }
    if !check_assignable(c, x, l) {
        check_expr(c, r, nil)
        return
    }
    t := x.type

    #partial switch a.op {
    case .Shl_Eq, .Shr_Eq:
        y := check_expr(c, r, nil)
        if !use_as_value(c, &y, r) || is_bad(y) {
            return
        }
        if !types.is_integer(t) {
            error(c, a.span, "the operator '%s' is not defined for %s", lexer.token_kind_string[a.op], type_name(t))
        } else if !types.is_integer(y.type) {
            error(c, r.span, "the shift count must be an integer, found %s", type_name(y.type))
        } else {
            if y.mode == .Const {
                count := y.value.(i128)
                limit := i128(t.size * 8)
                if count < 0 || count >= limit {
                    error(c, r.span, "the shift count %v is out of range", count)
                    return
                }
            }
            finalize(c, &y, r)
        }
        return
    }

    // p += n on a pointer.
    if (a.op == .Plus_Eq || a.op == .Minus_Eq) && types.underlying(t).kind == .Pointer && !types.is_type_value(t) {
        y := check_expr(c, r, types.t_s64)
        if use_as_value(c, &y, r) && !is_bad(y) {
            if !types.is_integer(y.type) {
                error(c, r.span, "a pointer can only move by an integer, found %s", type_name(y.type))
            } else {
                finalize(c, &y, r)
            }
        }
        return
    }

    y := check_expr(c, r, t)
    if !convert(c, &y, t, r) {
        return
    }
    ok: bool
    #partial switch a.op {
    case .Plus_Eq, .Minus_Eq, .Star_Eq, .Slash_Eq:
        ok = types.is_numeric(t)
    case .Percent_Eq:
        ok = types.is_integer(t)
    case .Amp_Eq, .Pipe_Eq, .Caret_Eq:
        ok = types.is_integer(t) || types.is_enum_flags(t)
    }
    if !ok {
        error(c, a.span, "the operator '%s' is not defined for %s", lexer.token_kind_string[a.op], type_name(t))
    }
}

@(private)
is_blank :: proc(n: ^ast.Node) -> bool {
    ident, ok := n.derived.(^ast.Ident)
    return ok && ident.name == "_"
}

@(private)
check_assignable :: proc(c: ^Checker, x: Operand, n: ^ast.Node) -> bool {
    #partial switch x.mode {
    case .Invalid:
        return false
    case .Var:
        return !is_bad(x)
    case .Const:
        if ident, ok := n.derived.(^ast.Ident); ok {
            error(c, n.span, "cannot assign to the constant '%s'", ident.name)
            return false
        }
        if sel, ok := n.derived.(^ast.Selector); ok {
            if _, is_mod := c.out.module_selectors[sel]; is_mod {
                if field, fok := sel.field.derived.(^ast.Ident); fok {
                    error(c, n.span, "cannot assign to the constant '%s'", field.name)
                    return false
                }
            }
        }
    case .Module:
        if ident, ok := n.derived.(^ast.Ident); ok && c.proc_info != nil && c.proc_info.is_modify {
            error(c, n.span, "'%s' is an instance parameter: '#modify' cannot assign to it", ident.name)
            return false
        }
    }
    if idx, ok := n.derived.(^ast.Index); ok {
        if bt, has := c.out.expr_types[idx.expr]; has {
            if u := types.underlying(bt); u.kind == .String || u.kind == .Untyped_String {
                error(c, n.span, "cannot assign to an element of a string; strings are immutable")
                return false
            }
        }
    }
    if sel, ok := n.derived.(^ast.Selector); ok {
        if bt, has := c.out.expr_types[sel.expr]; has {
            if u := types.underlying(bt); u.kind == .String || u.kind == .Untyped_String {
                if field, fok := sel.field.derived.(^ast.Ident); fok {
                    error(c, n.span, "cannot assign to '.%s' of a string; strings are immutable", field.name)
                    return false
                }
            }
        }
    }
    error(c, n.span, "cannot assign to this expression")
    return false
}

@(private)
check_static_cond :: proc(c: ^Checker, cond: ^ast.Node) -> (bool, bool) {
    x := check_expr(c, cond, types.t_bool)
    if !use_as_value(c, &x, cond) || is_bad(x) {
        return false, false
    }
    if x.mode != .Const {
        error(c, cond.span, "the condition of '#if' must be a compile-time constant")
        return false, false
    }
    if !types.is_boolean(x.type) {
        error(c, cond.span, "the condition of '#if' must be a bool, found %s", type_name(x.type))
        return false, false
    }
    convert(c, &x, types.t_bool, cond)
    return x.value.(bool), true
}

// Body of #if in a procedure: does not open a new scope.
@(private)
check_static_branch :: proc(c: ^Checker, n: ^ast.Node) {
    if b, is_block := n.derived.(^ast.Block); is_block {
        check_stmt_list(c, b.stmts)
    } else {
        check_stmt(c, n)
    }
}

@(private)
check_if :: proc(c: ^Checker, v: ^ast.If, in_else_if := false) {
    if v.is_static {
        if _, is_switch := v.cond.derived.(^ast.Switch); is_switch {
            not_supported(c, v, "a static switch")
            return
        }
        taken, ok := check_static_cond(c, v.cond)
        if !ok {
            return
        }
        c.out.static_ifs[v] = taken
        if taken {
            check_static_branch(c, v.body)
        } else if v.else_stmt != nil {
            check_static_branch(c, v.else_stmt)
        }
        return
    }
    if sw, is_switch := v.cond.derived.(^ast.Switch); is_switch {
        check_switch_stmt(c, sw)
        return
    }
    cond_op := check_cond(c, v.cond)
    if !c.yielded && cond_op.mode == .Const && !in_poly_instance(c) {
        if bv, ok := cond_op.value.(bool); ok {
            emit_warning(c, .Constant_Condition, v.cond.span, "condition is always %s; use '#if' for a compile-time branch", bv ? "true" : "false")
        }
    }
    check_body(c, v.body)
    if v.else_stmt != nil {
        if else_if, is_elif := v.else_stmt.derived.(^ast.If); is_elif && !else_if.is_static {
            open_scope(c)
            check_if(c, else_if, in_else_if = true)
            close_scope(c)
        } else {
            check_body(c, v.else_stmt)
        }
    }
    if c.yielded {
        return
    }
    if !in_else_if {
        check_if_chain_warnings(c, v)
    }
    if v.hint != .None {
        c.out.branch_hints[v] = v.hint
    } else {
        then_cold := v.body != nil && stmt_always_calls_cold(c, v.body)
        else_cold := v.else_stmt != nil && stmt_always_calls_cold(c, v.else_stmt)
        if then_cold && !else_cold {
            c.out.branch_hints[v] = .Unlikely
        } else if !then_cold && else_cold {
            c.out.branch_hints[v] = .Likely
        }
    }
}

@(private)
check_switch_stmt :: proc(c: ^Checker, sw: ^ast.Switch) {
    check_switch_header(c, sw, is_expr = false)
    for clause in sw.cases {
        open_scope(c)
        check_stmt_list(c, clause.body)
        close_scope(c)
        if c.yielded {
            return
        }
        if clause.hint != .None {
            c.out.branch_hints[clause] = clause.hint
        } else if stmts_always_call_cold(c, clause.body) {
            c.out.branch_hints[clause] = .Unlikely
        }
    }
}

// Checks the subject, all case values, duplicate constant cases, and exhaustiveness.
@(private)
check_switch_header :: proc(c: ^Checker, sw: ^ast.Switch, is_expr: bool) -> (subj_ok: bool, has_default: bool) {
    subj := check_expr(c, sw.subject, nil)
    if use_as_value(c, &subj, sw.subject) && !is_bad(subj) {
        if subj.type.kind == .Untyped_Null {
            error(c, sw.subject.span, "'null' needs a type")
        } else {
            finalize(c, &subj, sw.subject)
            #partial switch types.underlying(subj.type).kind {
            case .Int, .Enum, .Bool, .Float, .Pointer, .Proc, .String, .Untyped_String:
                subj_ok = !types.is_type_value(subj.type)
                if !subj_ok {
                    error(c, sw.subject.span, "cannot switch on a value of type %s", type_name(subj.type))
                }
            case:
                error(c, sw.subject.span, "cannot switch on a value of type %s", type_name(subj.type))
            }
        }
    }

    subj_u := subj_ok ? types.underlying(subj.type) : nil
    if sw.is_complete && subj_ok {
        if subj_u.kind != .Enum {
            error(c, sw.subject.span, "'#complete' requires an enum type, found %s", type_name(subj.type))
        } else if subj_u.is_flags {
            error(c, sw.subject.span, "'#complete' cannot be used with enum_flags %s", type_name(subj.type))
        }
    }

    seen_int   := make(map[i128]bool, context.temp_allocator)
    seen_float := make(map[u64]bool, context.temp_allocator)
    seen_str   := make(map[string]bool, context.temp_allocator)
    seen_bool  := [2]bool{}
    all_const  := true

    for clause in sw.cases {
        if len(clause.values) == 0 {
            if sw.is_complete {
                error(c, clause.span, "a '#complete' switch cannot have a default 'case;'")
            } else if has_default {
                error(c, clause.span, "more than one default 'case;' in switch")
            }
            has_default = true
            continue
        }
        for val_node in clause.values {
            val := check_expr(c, val_node, subj_ok ? subj.type : nil)
            if !subj_ok {
                continue
            }
            if !convert(c, &val, subj.type, val_node) {
                continue
            }
            if val.mode != .Const {
                all_const = false
                if sw.is_complete {
                    error(c, val_node.span, "a case value in a '#complete' switch must be a constant")
                }
                continue
            }
            #partial switch subj_u.kind {
            case .Int, .Enum:
                iv := val.value.(i128)
                if seen_int[iv] {
                    error(c, val_node.span, "duplicate case value")
                } else {
                    seen_int[iv] = true
                }
            case .Bool:
                idx := val.value.(bool) ? 1 : 0
                if seen_bool[idx] {
                    error(c, val_node.span, "duplicate case value")
                } else {
                    seen_bool[idx] = true
                }
            case .Float:
                fv := val.value.(f64)
                if fv == 0 {
                    fv = 0
                }
                bits := transmute(u64)fv
                if seen_float[bits] {
                    error(c, val_node.span, "duplicate case value")
                } else {
                    seen_float[bits] = true
                }
            case .String:
                sv := val.value.(string)
                if seen_str[sv] {
                    error(c, val_node.span, "duplicate case value")
                } else {
                    seen_str[sv] = true
                }
            }
        }
    }

    if subj_ok && subj_u.kind == .Enum && !subj_u.is_flags && (sw.is_complete || (is_expr && !has_default)) {
        if !all_const {
            if is_expr && !sw.is_complete {
                error(c, sw.span, "'ifx' switch needs a default 'case;'")
            }
        } else {
            missing      := make([dynamic]string, context.temp_allocator)
            missing_vals := make(map[i128]bool, context.temp_allocator)
            for m in subj_u.members {
                if !seen_int[m.value] && !missing_vals[m.value] {
                    missing_vals[m.value] = true
                    append(&missing, m.name)
                }
            }
            if len(missing) > 0 {
                b := strings.builder_make(context.temp_allocator)
                for name, i in missing {
                    if i > 0 {
                        strings.write_string(&b, ", ")
                    }
                    strings.write_string(&b, "'.")
                    strings.write_string(&b, name)
                    strings.write_byte(&b, '\'')
                }
                error(c, sw.span, "incomplete switch on %s: missing %s", type_name(subj.type), strings.to_string(b))
            }
        }
    } else if is_expr && !has_default && subj_ok {
        if !(subj_u.kind == .Bool && seen_bool[0] && seen_bool[1]) {
            if len(sw.cases) == 0 {
                error(c, sw.span, "'ifx' switch needs at least one case")
            } else {
                error(c, sw.span, "'ifx' switch needs a default 'case;'")
            }
        }
    }
    if is_expr && len(sw.cases) == 0 && subj_ok && subj_u.kind == .Enum && len(subj_u.members) == 0 {
        error(c, sw.span, "'ifx' switch needs at least one case")
    }
    return subj_ok, has_default
}

@(private)
check_for :: proc(c: ^Checker, f: ^ast.For) {
    reverse := f.reverse
    if f.reverse_if != nil {
        rc := check_expr(c, f.reverse_if, types.t_bool)
        if c.yielded {
            return
        }
        if rc.mode != .Const || !types.is_boolean(rc.type) {
            if !is_bad(rc) {
                error(c, f.reverse_if.span, "'for <=COND' needs a constant bool")
            }
        } else {
            reverse ||= rc.value.(bool)
        }
    }
    open_scope(c)
    defer close_scope(c)

    info: For_Info
    info.reverse = reverse
    if r, is_range := f.iter.derived.(^ast.Binary); is_range && (r.op == .Dot_Dot_Lt || r.op == .Dot_Dot_Eq) {
        info.kind = .Range
        if f.by_pointer {
            error(c, f.span, "'for *' needs an array or a slice")
        }
        if len(f.names) > 1 {
            error(c, f.names[1].span, "a range gives one value per step")
        }
        x, y := check_pair(c, r.left, r.right, nil)
        t    := types.t_invalid
        if unify(c, &x, &y, r.left, r.right, r) {
            if !types.is_integer(x.type) {
                error(c, r.span, "a range needs integers, found %s", type_name(x.type))
            } else {
                finalize(c, &x, r.left)
                finalize(c, &y, r.right)
                t = x.type
            }
        }
        info.value = loop_var(c, f, 0, "it", t)
    } else {
        x := check_expr(c, f.iter, nil)
        if c.yielded {
            return
        }
        valid := use_as_value(c, &x, f.iter) && !is_bad(x)
        t     := x.type
        tu    := types.underlying(t)
        switch {
        case valid && types.is_boolean(t):
            info.kind = .Cond
            if len(f.names) > 0 || f.by_pointer || f.reverse || f.reverse_if != nil {
                error(c, f.span, "a 'for' with a condition takes no names, '*' or '<'")
            }
            if types.is_untyped(t) {
                convert(c, &x, types.t_bool, f.iter)
            }
        case valid && (tu.kind == .Array || tu.kind == .Slice || tu.kind == .Dynamic_Array):
            info.kind = tu.kind == .Array ? .Array : .Slice
            elem := tu.elem
            if f.by_pointer {
                if tu.kind == .Array && x.mode != .Var {
                    error(c, f.iter.span, "'for *' needs an array in a variable")
                }
                note_change(c, f.iter)
                elem = types.pointer_to(&c.out.table, elem)
            } else if types.is_no_copy(elem) {
                error(c, f.iter.span, "cannot iterate by value over '#no_copy' type %s; use 'for *'", type_name(elem))
            }
            info.value = loop_var(c, f, 0, "it", elem)
            info.index = loop_var(c, f, 1, "itIndex", types.t_s64)
        case:
            if valid {
                if call, matched := check_for_expansion(c, f, x, reverse); matched {
                    if !c.yielded {
                        info.kind = .Expansion
                        info.call = call
                        c.out.fors[f] = info
                    }
                    return
                }
                error(c, f.iter.span, "cannot iterate over %s", type_name(t))
            }
            info.kind = .Array
            info.value = loop_var(c, f, 0, "it", types.t_invalid)
            info.index = loop_var(c, f, 1, "itIndex", types.t_invalid)
        }
    }
    c.out.fors[f] = info

    saved_loop := c.current_loop
    c.current_loop = f
    c.loop_depth += 1
    check_body(c, f.body)
    c.loop_depth -= 1
    c.current_loop = saved_loop
}

// Resolves a forExpansion macro for a 'for' statement over a custom type.
@(private)
check_for_expansion :: proc(c: ^Checker, f: ^ast.For, x: Operand, reverse: bool) -> (call: ^ast.Call, matched: bool) {
    res := lookup(c.scope, "forExpansion")
    if c.open_producers > 0 && !c.final_pass && !c.producers_blocked && (res.entity == nil || res.entity.owner == nil) {
        yield_name(c, c.scope, "forExpansion")
        return nil, true
    }
    found := make([dynamic]^Entity, context.temp_allocator)
    if res.entity != nil && !res.ambiguous {
        add_for_expansions(&found, res.entity)
    }
    iter_type := x.type
    if iter_type != nil && iter_type.kind == .Pointer {
        iter_type = iter_type.elem
    }
    if mod, has_mod := c.type_modules[iter_type]; has_mod {
        if e, has := mod.export_scope.entities["forExpansion"]; has {
            add_for_expansions(&found, e)
        }
    }
    if len(found) == 0 {
        return nil, false
    }
    members, rok := resolve_overloads(c, found[:])
    if c.yielded {
        return nil, true
    }
    if !rok || len(members) == 0 {
        return nil, false
    }

    body_block: ^ast.Block
    if b, is_block := f.body.derived.(^ast.Block); is_block {
        body_block = b
    } else {
        body_block = ast.new_node(ast.Block, f.body.span, c.parse_allocator)
        stmts := make([]^ast.Node, 1, c.parse_allocator)
        stmts[0] = f.body
        body_block.stmts = stmts
    }
    body_quote := make_code_quote(c, body_block, is_typed = false, auto_quote = false)
    c.for_body_quotes[body_quote] = true

    flags_idx   := (f.by_pointer ? 1 : 0) | (reverse ? 2 : 0)
    flags_texts := [4]string{"0", "1", "2", "3"}
    flags_lit   := ast.new_node(ast.Basic_Lit, f.span, c.parse_allocator)
    flags_lit.kind = .Int
    flags_lit.text = flags_texts[flags_idx]
    flags_type := ast.new_node(ast.Ident, f.span, c.parse_allocator)
    flags_type.name = "ForFlags"
    flags_cast := ast.new_node(ast.Cast, f.span, c.parse_allocator)
    flags_cast.type = flags_type
    flags_cast.expr = flags_lit

    args   := [3]^ast.Node{f.iter, body_quote, flags_cast}
    cached := make([dynamic]^ast.Node, context.temp_allocator)
    defer uncache(c, cached[:])
    if !(f.iter in c.arg_cache) {
        c.arg_cache[f.iter] = x
        append(&cached, f.iter)
    }

    call = synthetic_call("forExpansion", f.span, args[:])
    best, status, tied := pick_overload(c, call, members)
    if c.yielded {
        return nil, true
    }
    if status == .No_Match && x.mode == .Var {
        addr_arg  := synthetic_addr(f.iter)
        addr_args := [3]^ast.Node{addr_arg, body_quote, flags_cast}
        addr_call := synthetic_call("forExpansion", f.span, addr_args[:])
        best, status, tied = pick_overload(c, addr_call, members)
        if c.yielded {
            return nil, true
        }
        if status != .No_Match {
            call = addr_call
        }
    }
    switch status {
    case .No_Match:
        return nil, false
    case .Ambiguous:
        report_ambiguous(c, f.span, "forExpansion", tied)
        return call, true
    case .Ok:
    }
    if len(f.names) > 2 {
        error(c, f.names[2].span, "'for' takes at most two names")
    }
    pt := member_proc_type(best)
    if pt == nil || !has_proc_directive(pt, "expand") {
        error(c, f.span, "'forExpansion' must be an #expand procedure")
        return call, true
    }
    c.for_expansion_calls[call] = f
    record_overload_choice(c, call.expr, best)
    errors := c.diags.error_count
    res_op := call_member(c, call, best)
    if c.yielded || c.diags.error_count != errors {
        return call, true
    }
    if info := macro_of_call(c, call); info != nil {
        check_expansion(c, call, info, res_op)
    }
    return call, true
}

// Adds e, or the members of the overload set e, to list once each.
@(private)
add_for_expansions :: proc(list: ^[dynamic]^Entity, e: ^Entity) {
    if e.kind == .Overload_Set {
        for m in e.overloads {
            add_for_expansions(list, m)
        }
        return
    }
    if !slice.contains(list[:], e) {
        append(list, e)
    }
}

// A loop variable: the name at index in the for, or the implicit name.
@(private)
loop_var :: proc(c: ^Checker, f: ^ast.For, index: int, implicit: string, t: ^types.Type) -> ^Entity {
    e: ^Entity
    if index < len(f.names) {
        e = new_entity(c, .Var, f.names[index])
    } else {
        e = new(Entity)
        e.kind = .Var
        e.name = implicit
        e.span = f.span
        e.implicit = true
        if c.proc_info != nil {
            e.owner = c.proc_info.lit
        }
    }
    e.type = t
    e.state = .Resolved
    if add_entity(c, e) && !e.implicit {
        check_shadowing(c, e)
        if c.proc_info != nil && e.name != "_" {
            append(&c.proc_info.locals, e)
        }
    }
    return e
}

@(private)
check_return :: proc(c: ^Checker, r: ^ast.Return) {
    if c.defer_depth > 0 {
        error(c, r.span, "'return' is not allowed in a defer")
    }
    if len(r.results) == 1 {
        if d, is_dir := r.results[0].derived.(^ast.Directive); is_dir && d.name == "tail" {
            c.tail_return = d
        }
    }
    defer c.tail_return = nil
    if c.return_expansion != c.expansion {
        c.out.return_targets[r] = c.return_expansion
    } else {
        delete_key(&c.out.return_targets, r)
    }
    results := current_results(c)

    // 'return b;' in a #modify block gives an empty message.
    if c.proc_info.is_modify && len(r.results) == 1 {
        x := check_expr(c, r.results[0], types.t_bool)
        if c.yielded {
            return
        }
        if x.mode == .Invalid || x.type.kind != .Tuple {
            convert(c, &x, types.t_bool, r.results[0])
            message := ast.new_node(ast.Basic_Lit, r.span)
            message.kind = .String
            message.text = `""`
            op := check_expr(c, message, types.t_string)
            convert(c, &op, types.t_string, message)
            both := make([]^ast.Node, 2)
            both[0] = r.results[0]
            both[1] = message
            r.results = both
            return
        }
    }

    // return f(); f gives all results.
    if len(r.results) == 1 && len(results) > 1 {
        x := check_expr(c, r.results[0], nil)
        check_multi_value(c, x, r.results[0], len(results))
        if x.mode != .Invalid && x.type.kind == .Tuple && len(x.type.results) == len(results) {
            for t, i in x.type.results {
                if !types.can_convert_implicit(t, results[i]) {
                    mismatch(c, r.results[0].span, t, results[i])
                }
            }
        }
        return
    }

    if len(r.results) != len(results) {
        error(c, r.span, "expected %d return values, found %d", len(results), len(r.results))
        for x in r.results {
            check_expr(c, x, nil)
        }
        return
    }
    for x, i in r.results {
        op := check_expr(c, x, results[i])
        convert(c, &op, results[i], x)
    }
}

// True when the statements end in a return targeting target (or an ancestor) on every path.
@(private)
terminates_list :: proc(c: ^Checker, stmts: []^ast.Node, target: ^Expansion = nil) -> bool {
    return terminates_list_for(c, stmts, target, target)
}

@(private)
terminates :: proc(c: ^Checker, n: ^ast.Node, target: ^Expansion = nil) -> bool {
    return terminates_for(c, n, target, target)
}

@(private)
terminates_list_for :: proc(c: ^Checker, stmts: []^ast.Node, current, target: ^Expansion) -> bool {
    for s in stmts {
        if terminates_for(c, s, current, target) {
            return true
        }
    }
    return false
}

@(private)
terminates_for :: proc(c: ^Checker, n: ^ast.Node, current, target: ^Expansion) -> bool {
    #partial switch v in n.derived {
    case ^ast.Return:
        if ret_target, has := c.out.return_targets[v]; has {
            return is_ancestor_expansion(target, ret_target)
        }
        return is_ancestor_expansion(target, current)
    case ^ast.Backtick_Stmt:
        if _, is_ret := v.stmt.derived.(^ast.Return); is_ret && current != nil {
            return is_ancestor_expansion(target, current.parent)
        }
    case ^ast.Expr_Stmt:
        if d, is_dir := v.expr.derived.(^ast.Directive); is_dir && d.name == "insert" {
            if nodes, ok := c.out.inserts[d]; ok {
                return terminates_list_for(c, nodes, current, target)
            }
        }
        if call, is_call := v.expr.derived.(^ast.Call); is_call {
            if exp := c.out.expansions[call]; exp != nil {
                return terminates_list_for(c, exp.body, exp, target)
            }
        }
    case ^ast.Block:
        return terminates_list_for(c, v.stmts, current, target)
    case ^ast.If:
        if v.is_static {
            taken, ok := c.out.static_ifs[v]
            if !ok {
                return false
            }
            if taken {
                return v.body != nil && terminates_for(c, v.body, current, target)
            }
            return v.else_stmt != nil && terminates_for(c, v.else_stmt, current, target)
        }
        if sw, is_switch := v.cond.derived.(^ast.Switch); is_switch {
            has_default := false
            for clause in sw.cases {
                if len(clause.values) == 0 {
                    has_default = true
                }
                if !terminates_list_for(c, clause.body, current, target) {
                    return false
                }
            }
            return has_default || sw.is_complete
        }
        return v.body != nil && v.else_stmt != nil && terminates_for(c, v.body, current, target) && terminates_for(c, v.else_stmt, current, target)
    case ^ast.Directive:
        return (v.name == "no_bounds_check" || v.name == "no_warnings") && v.operand != nil && terminates_for(c, v.operand, current, target)
    case ^ast.Push_Context:
        return terminates_for(c, v.body, current, target)
    }
    return false
}

// True when a direct call targets a procedure marked #cold.
@(private)
is_cold_call :: proc(c: ^Checker, call: ^ast.Call) -> bool {
    lit := c.out.poly_calls[call]
    if lit == nil {
        lit = resolve_const_proc_lit(c, call.expr)
    }
    if lit == nil {
        return false
    }
    info := c.out.lits[lit]
    return info != nil && info.cold
}

// True when evaluating n unconditionally calls a #cold procedure.
@(private)
expr_always_calls_cold :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    if n == nil {
        return false
    }
    if oc, is_op := c.out.operator_calls[n]; is_op && is_cold_call(c, oc.call) {
        return true
    }
    #partial switch v in n.derived {
    case ^ast.Paren:
        return expr_always_calls_cold(c, v.expr)
    case ^ast.Directive:
        return (v.name == "force_inline" || v.name == "tail") && expr_always_calls_cold(c, v.operand)
    case ^ast.Call:
        if is_cold_call(c, v) || expr_always_calls_cold(c, v.expr) {
            return true
        }
        for arg in v.args {
            #partial switch a in arg.derived {
            case ^ast.Field_Value:
                if expr_always_calls_cold(c, a.value) {
                    return true
                }
            case ^ast.Spread:
                if expr_always_calls_cold(c, a.expr) {
                    return true
                }
            case:
                if expr_always_calls_cold(c, arg) {
                    return true
                }
            }
        }
        return false
    case ^ast.Unary:
        return expr_always_calls_cold(c, v.expr)
    case ^ast.Deref:
        return expr_always_calls_cold(c, v.expr)
    case ^ast.Cast:
        return expr_always_calls_cold(c, v.expr)
    case ^ast.Or_Branch:
        return expr_always_calls_cold(c, v.expr)
    case ^ast.Or_Else:
        return expr_always_calls_cold(c, v.expr)
    case ^ast.Selector:
        return expr_always_calls_cold(c, v.expr)
    case ^ast.Index:
        return expr_always_calls_cold(c, v.expr) || expr_always_calls_cold(c, v.index)
    case ^ast.Binary:
        if v.op == .Amp_Amp || v.op == .Pipe_Pipe {
            return expr_always_calls_cold(c, v.left)
        }
        return expr_always_calls_cold(c, v.left) || expr_always_calls_cold(c, v.right)
    case ^ast.Compound_Lit:
        for elem in v.elems {
            e := elem
            if fv, named := elem.derived.(^ast.Field_Value); named {
                e = fv.value
            }
            if expr_always_calls_cold(c, e) {
                return true
            }
        }
        return false
    case ^ast.Ifx:
        if v.is_static {
            if taken, ok := c.out.static_ifs[v]; ok {
                return expr_always_calls_cold(c, taken ? v.then_expr : v.else_expr)
            }
            return false
        }
        if sw, is_sw := v.cond.derived.(^ast.Switch); is_sw {
            if expr_always_calls_cold(c, sw.subject) {
                return true
            }
            if len(sw.cases) == 0 {
                return false
            }
            for clause in sw.cases {
                if !stmts_always_call_cold(c, clause.body) {
                    return false
                }
            }
            return true
        }
        if v.then_expr == nil {
            return expr_always_calls_cold(c, v.cond)
        }
        return expr_always_calls_cold(c, v.cond) || (expr_always_calls_cold(c, v.then_expr) && expr_always_calls_cold(c, v.else_expr))
    }
    return false
}

// True when executing stmts unconditionally calls a #cold procedure.
@(private)
stmts_always_call_cold :: proc(c: ^Checker, stmts: []^ast.Node) -> bool {
    for s in stmts {
        if stmt_always_calls_cold(c, s) {
            return true
        }
        if stmt_may_exit_early(c, s) {
            return false
        }
    }
    return false
}

@(private)
stmt_always_calls_cold :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    if n == nil {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Block:
        return stmts_always_call_cold(c, v.stmts)
    case ^ast.Expr_Stmt:
        return expr_always_calls_cold(c, v.expr)
    case ^ast.Decl:
        if v.is_constant {
            return false
        }
        for val in v.values {
            if expr_always_calls_cold(c, val) {
                return true
            }
        }
        return false
    case ^ast.Assign:
        if op, is_op := c.out.assign_ops[v]; is_op {
            if is_cold_call(c, op.call) || expr_always_calls_cold(c, op.value) {
                return true
            }
        }
        for rhs in v.rhs {
            if expr_always_calls_cold(c, rhs) {
                return true
            }
        }
        for lhs in v.lhs {
            if call, is_write := c.out.index_writes[lhs]; is_write && is_cold_call(c, call) {
                return true
            }
            if expr_always_calls_cold(c, lhs) {
                return true
            }
        }
        return false
    case ^ast.Return:
        for res in v.results {
            if expr_always_calls_cold(c, res) {
                return true
            }
        }
        return false
    case ^ast.Defer:
        return !v.is_err && stmt_always_calls_cold(c, v.stmt)
    case ^ast.Push_Context:
        return expr_always_calls_cold(c, v.expr) || stmt_always_calls_cold(c, v.body)
    case ^ast.Directive:
        return (v.name == "no_bounds_check" || v.name == "no_warnings") && stmt_always_calls_cold(c, v.operand)
    case ^ast.If:
        if v.is_static {
            if taken, ok := c.out.static_ifs[v]; ok {
                return stmt_always_calls_cold(c, taken ? v.body : v.else_stmt)
            }
            return false
        }
        if sw, is_sw := v.cond.derived.(^ast.Switch); is_sw {
            if expr_always_calls_cold(c, sw.subject) {
                return true
            }
            if len(sw.cases) == 0 {
                return false
            }
            has_default := false
            for clause in sw.cases {
                if len(clause.values) == 0 {
                    has_default = true
                }
                if !stmts_always_call_cold(c, clause.body) {
                    return false
                }
            }
            return has_default || sw.is_complete
        }
        return expr_always_calls_cold(c, v.cond) || (v.body != nil && v.else_stmt != nil && stmt_always_calls_cold(c, v.body) && stmt_always_calls_cold(c, v.else_stmt))
    }
    return false
}

// Conservative check: true when s might return, break, continue or not fall through to the next statement.
@(private)
stmt_may_exit_early :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    if n == nil {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Return, ^ast.Branch, ^ast.For:
        return true
    case ^ast.Block:
        for s in v.stmts {
            if stmt_may_exit_early(c, s) {
                return true
            }
        }
        return false
    case ^ast.Expr_Stmt:
        return expr_may_exit_early(v.expr)
    case ^ast.Decl:
        if v.is_constant {
            return false
        }
        for val in v.values {
            if expr_may_exit_early(val) {
                return true
            }
        }
        return false
    case ^ast.Assign:
        for rhs in v.rhs {
            if expr_may_exit_early(rhs) {
                return true
            }
        }
        for lhs in v.lhs {
            if expr_may_exit_early(lhs) {
                return true
            }
        }
        return false
    case ^ast.Directive:
        return (v.name == "no_bounds_check" || v.name == "no_warnings") && stmt_may_exit_early(c, v.operand)
    case ^ast.Push_Context:
        return expr_may_exit_early(v.expr) || stmt_may_exit_early(c, v.body)
    case ^ast.If:
        if v.is_static {
            if taken, ok := c.out.static_ifs[v]; ok {
                return stmt_may_exit_early(c, taken ? v.body : v.else_stmt)
            }
            return false
        }
        if sw, is_sw := v.cond.derived.(^ast.Switch); is_sw {
            if expr_may_exit_early(sw.subject) {
                return true
            }
            for clause in sw.cases {
                for s in clause.body {
                    if stmt_may_exit_early(c, s) {
                        return true
                    }
                }
            }
            return false
        }
        return expr_may_exit_early(v.cond) || stmt_may_exit_early(c, v.body) || stmt_may_exit_early(c, v.else_stmt)
    }
    return false
}

@(private)
expr_may_exit_early :: proc(n: ^ast.Node) -> bool {
    if n == nil {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Or_Branch:
        return true
    case ^ast.Paren:
        return expr_may_exit_early(v.expr)
    case ^ast.Directive:
        return (v.name == "force_inline" || v.name == "tail") && expr_may_exit_early(v.operand)
    case ^ast.Unary:
        return expr_may_exit_early(v.expr)
    case ^ast.Deref:
        return expr_may_exit_early(v.expr)
    case ^ast.Cast:
        return expr_may_exit_early(v.expr)
    case ^ast.Selector:
        return expr_may_exit_early(v.expr)
    case ^ast.Index:
        return expr_may_exit_early(v.expr) || expr_may_exit_early(v.index)
    case ^ast.Binary:
        return expr_may_exit_early(v.left) || expr_may_exit_early(v.right)
    case ^ast.Or_Else:
        return expr_may_exit_early(v.expr) || expr_may_exit_early(v.fallback)
    case ^ast.Call:
        if expr_may_exit_early(v.expr) {
            return true
        }
        for arg in v.args {
            #partial switch a in arg.derived {
            case ^ast.Field_Value:
                if expr_may_exit_early(a.value) {
                    return true
                }
            case ^ast.Spread:
                if expr_may_exit_early(a.expr) {
                    return true
                }
            case:
                if expr_may_exit_early(arg) {
                    return true
                }
            }
        }
        return false
    case ^ast.Compound_Lit:
        for elem in v.elems {
            e := elem
            if fv, named := elem.derived.(^ast.Field_Value); named {
                e = fv.value
            }
            if expr_may_exit_early(e) {
                return true
            }
        }
        return false
    case ^ast.Ifx:
        return expr_may_exit_early(v.cond) || expr_may_exit_early(v.then_expr) || expr_may_exit_early(v.else_expr)
    }
    return false
}

// push_context x { ... }: x becomes the context of the block.
@(private)
check_push_context :: proc(c: ^Checker, v: ^ast.Push_Context) {
    ctx_t := c.out.context_type
    if !ctx_t.complete {
        if !c.final_pass {
            yield_type_complete(c, ctx_t)
            return
        }
        error(c, v.span, "the Context type is not complete here")
        return
    }
    x := check_expr(c, v.expr, ctx_t)
    if c.yielded {
        return
    }
    if x.mode != .Invalid {
        if x.mode == .Var && x.type == ctx_t {
            c.out.push_aliases[v] = true
            note_change(c, v.expr)
        } else if use_as_value(c, &x, v.expr) && !is_bad(x) && convert(c, &x, ctx_t, v.expr) {
            c.out.push_aliases[v] = false
        }
    }
    saved := c.has_context
    c.has_context = true
    c.push_depth += 1
    check_body(c, v.body)
    c.push_depth -= 1
    c.has_context = saved
}
