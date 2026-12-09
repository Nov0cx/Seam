package check

import "core:strconv"
import "core:strings"

import "seam:compiler/ast"
import "seam:compiler/diag"
import "seam:compiler/lexer"
import "seam:compiler/source"
import "seam:compiler/types"

// Checks an expression. expected is a hint for untyped parts, '.NAME', '.{...}' and 'xx'.
// It does not convert the result: call convert for that.
@(private)
check_expr :: proc(c: ^Checker, n: ^ast.Node, expected: ^types.Type) -> Operand {
    if c.yielded {
        return invalid()
    }
    if len(c.out.node_files) > 0 {
        if f := c.out.node_files[n]; f != nil && f != c.file {
            // Inserted code from another file.
            saved := c.file
            c.file = f
            defer c.file = saved
            return check_expr(c, n, expected)
        }
    }
    op: Operand
    cached := false
    if len(c.arg_cache) > 0 {
        op, cached = c.arg_cache[n]
    }
    if !cached {
        op = check_expr_inner(c, n, expected)
        if c.yielded {
            return invalid()
        }
    }
    if op.mode == .Overloaded && expected != nil && types.underlying(expected).kind == .Proc {
        op = select_overload(c, op, expected, n)
    }
    if op.mode == .Invalid || op.type == nil {
        op.type = types.t_invalid
    }
    if op.mode != .Invalid && op.mode != .No_Value && op.mode != .Builtin && op.mode != .Module && op.mode != .Library && op.mode != .Poly_Struct && op.mode != .Poly_Proc && op.mode != .Overloaded {
        c.out.expr_types[n] = op.type
        if op.mode == .Const {
            c.out.values[n] = op.value
        }
    }
    return op
}

@(private)
check_type :: proc(c: ^Checker, n: ^ast.Node) -> ^types.Type {
    op := check_expr(c, n, nil)
    #partial switch op.mode {
    case .Type:
        return op.type
    case .Poly_Struct:
        error(c, n.span, "polymorphic %s '%s' requires type arguments", op.poly_struct.node.is_union ? "union" : "struct", op.poly_struct.name)
        return types.t_invalid
    case .Invalid:
        return types.t_invalid
    }
    error(c, n.span, "expected a type")
    return types.t_invalid
}

@(private)
invalid :: proc() -> Operand {
    return {mode = .Invalid, type = types.t_invalid}
}

@(private)
is_bad :: proc(op: Operand) -> bool {
    return op.mode == .Invalid || op.type.kind == .Invalid
}

// Reports an error when the operand is not a value.
@(private)
use_as_value :: proc(c: ^Checker, op: ^Operand, n: ^ast.Node) -> bool {
    switch op.mode {
    case .Value, .Var, .Const:
        if op.type.kind == .Tuple {
            error(c, n.span, "the call gives %d values, but one value is expected here", len(op.type.results))
            op^ = invalid()
            return false
        }
        return true
    case .Invalid:
        return false
    case .No_Value:
        error(c, n.span, "the expression has no value")
    case .Type:
        // A type used as a value is a Type value.
        c.out.type_values[n] = op.type
        c.out.expr_types[n] = types.t_type
        op^ = {mode = .Value, type = types.t_type}
        return true
    case .Poly_Struct:
        error(c, n.span, "polymorphic %s '%s' is a type, not a value", op.poly_struct.node.is_union ? "union" : "struct", op.poly_struct.name)
    case .Poly_Proc:
        error(c, n.span, "polymorphic procedure '%s' must be called", op.poly_proc.name)
    case .Builtin:
        error(c, n.span, "a built-in procedure must be called")
    case .Module:
        error(c, n.span, "module '%s' is not a value", op.mod.name)
    case .Library:
        error(c, n.span, "a library is not a value; use it in '#foreign'")
    case .Interface:
        error(c, n.span, "the interface '%s' is not a value; it is the type of an interface parameter, such as 'P: %s'", op.iface.name, op.iface.name)
    case .Overloaded:
        error(c, n.span, "'%s' is overloaded: an expected procedure type or '#procedure_of_call' selects one overload", op.overloads[0].name)
    }
    op^ = invalid()
    return false
}

// Reports an error when an addressable #no_copy value is copied implicitly.
@(private)
check_no_copy :: proc(c: ^Checker, op: ^Operand, n: ^ast.Node) -> bool {
    if op.mode == .Var && types.is_no_copy(op.type) {
        error(c, n.span, "cannot copy '#no_copy' type %s; use 'move(...)' or pass by pointer", type_name(op.type))
        op^ = invalid()
        return false
    }
    return true
}

// Converts an operand implicitly to target. Reports an error when that is not allowed.
@(private)
convert :: proc(c: ^Checker, op: ^Operand, target: ^types.Type, n: ^ast.Node) -> bool {
    if op.mode == .Overloaded {
        op^ = select_overload(c, op^, target, n)
    }
    if !use_as_value(c, op, n) {
        return false
    }
    if !check_no_copy(c, op, n) {
        return false
    }
    from := op.type
    if from == target || from.kind == .Invalid || target.kind == .Invalid {
        return true
    }
    if target.is_any {
        if types.is_untyped(from) {
            if from.kind == .Untyped_Null {
                void_ptr := types.pointer_to(&c.out.table, types.t_void)
                set_const(c, op, n, nil, void_ptr)
            } else {
                def_t     := types.default_type(from)
                value, ok := represent(c, op.value, from, def_t, n)
                if !ok {
                    op^ = invalid()
                    return false
                }
                set_const(c, op, n, value, def_t)
            }
        }
        set_convert(c, n, target)
        op.mode = .Value
        op.type = target
        return true
    }
    if types.is_untyped(from) && op.mode == .Const {
        value, ok := represent(c, op.value, from, target, n)
        if !ok {
            op^ = invalid()
            return false
        }
        set_const(c, op, n, value, target)
        return true
    }
    if types.can_convert_implicit(from, target) {
        if types.underlying(from).kind == .Relative_Ptr && types.underlying(target).kind == .Pointer && op.mode != .Var && op.mode != .Const {
            error(c, n.span, "a relative pointer must be in memory to resolve its address")
            op^ = invalid()
            return false
        }
        if op.mode == .Const {
            set_const(c, op, n, op.value, target)
        } else {
            set_convert(c, n, target)
            op.mode = .Value
            op.type = target
        }
        return true
    }
    mismatch(c, n.span, from, target)
    op^ = invalid()
    return false
}

// Records an implicit conversion. Conversions from overload trials are removed after the trial.
@(private)
set_convert :: proc(c: ^Checker, n: ^ast.Node, target: ^types.Type) {
    c.out.converts[n] = target
    if c.speculative > 0 {
        append(&c.spec_converts, n)
    }
}

// Gives an untyped constant its default type.
@(private)
finalize :: proc(c: ^Checker, op: ^Operand, n: ^ast.Node) {
    if op.mode == .Const && types.is_untyped(op.type) && op.type.kind != .Untyped_Null {
        convert(c, op, types.default_type(op.type), n)
    }
}

@(private)
set_const :: proc(c: ^Checker, op: ^Operand, n: ^ast.Node, value: Value, type: ^types.Type) {
    op.value = value
    op.type = type
    c.out.expr_types[n] = type
    c.out.values[n] = value
}

// The value of an untyped constant as a value of target.
@(private)
represent :: proc(c: ^Checker, value: Value, from, target: ^types.Type, n: ^ast.Node) -> (Value, bool) {
    t := types.underlying(target)
    if t.kind == .Enum {
        if t.is_flags && from.kind == .Untyped_Int && value.(i128) == 0 {
            return i128(0), true
        }
        mismatch(c, n.span, from, target)
        return nil, false
    }
    #partial switch t.kind {
    case .Int:
        #partial switch from.kind {
        case .Untyped_Int:
            return check_range(c, value.(i128), target, n)
        case .Untyped_Float:
            f := value.(f64)
            i := i128(f)
            if f64(i) != f {
                error(c, n.span, "%v has a fraction part and cannot be converted to %s", f, type_name(target))
                return nil, false
            }
            return check_range(c, i, target, n)
        }
    case .Float:
        #partial switch from.kind {
        case .Untyped_Int:
            return f64(value.(i128)), true
        case .Untyped_Float:
            return value, true
        }
    case .Bool:
        if from.kind == .Untyped_Bool {
            return value, true
        }
    case .String:
        if from.kind == .Untyped_String {
            return value, true
        }
    case .Pointer, .Relative_Ptr, .Proc:
        if from.kind == .Untyped_Null {
            return nil, true
        }
    }
    mismatch(c, n.span, from, target)
    return nil, false
}

@(private)
check_range :: proc(c: ^Checker, v: i128, t: ^types.Type, n: ^ast.Node) -> (Value, bool) {
    lo, hi := types.int_range(t)
    if v < lo || v > hi {
        error(c, n.span, "the constant %v does not fit in %s", v, type_name(t))
        return nil, false
    }
    return v, true
}

@(private)
check_expr_inner :: proc(c: ^Checker, n: ^ast.Node, expected: ^types.Type) -> Operand {
    switch v in n.derived {
    case ^ast.Ident:
        return check_ident(c, v)
    case ^ast.Basic_Lit:
        return check_basic_lit(c, v)
    case ^ast.Paren:
        return check_expr(c, v.expr, expected)
    case ^ast.Unary:
        return check_unary(c, v, expected)
    case ^ast.Binary:
        return check_binary(c, v, expected)
    case ^ast.Call:
        return check_call(c, v)
    case ^ast.Index:
        return check_index(c, v)
    case ^ast.Selector:
        return check_selector(c, v)
    case ^ast.Deref:
        x := check_expr(c, v.expr, nil)
        if !use_as_value(c, &x, v.expr) || is_bad(x) {
            return invalid()
        }
        xu := types.underlying(x.type)
        if xu.kind == .Relative_Ptr {
            if x.mode != .Var {
                error(c, v.expr.span, "a relative pointer must be in memory to resolve its address")
                return invalid()
            }
            if xu.elem == types.t_void {
                error(c, n.span, "cannot dereference ~void")
                return invalid()
            }
            return {mode = .Var, type = xu.elem}
        }
        if xu.kind != .Pointer || types.is_type_value(x.type) {
            error(c, v.expr.span, "cannot dereference a value of type %s", type_name(x.type))
            return invalid()
        }
        if xu.elem == types.t_void {
            error(c, n.span, "cannot dereference *void")
            return invalid()
        }
        if !check_opaque_use(c, xu.elem, n.span) {
            return invalid()
        }
        return {mode = .Var, type = xu.elem}
    case ^ast.Or_Branch:
        return check_or_branch(c, v)
    case ^ast.Or_Else:
        return check_or_else(c, v)
    case ^ast.Implicit_Selector:
        if expected == nil || types.underlying(expected).kind != .Enum {
            error(c, n.span, "'.%s' needs a known enum type", v.name.name)
            return invalid()
        }
        return enum_member(c, expected, v.name)
    case ^ast.Compound_Lit:
        return check_compound(c, v, expected)
    case ^ast.Cast:
        t := check_type(c, v.type)
        x := check_expr(c, v.expr, t)
        if !c.yielded {
            check_cast_warnings(c, v, x, t)
        }
        return explicit_convert(c, x, t, v.expr)
    case ^ast.Ifx:
        return check_ifx(c, v, expected)
    case ^ast.Proc_Lit:
        if is_poly_proc_type(v.type) {
            tmpl := make_poly_proc_template(c, v, "lit")
            if c.yielded || tmpl == nil {
                return invalid()
            }
            return {mode = .Poly_Proc, poly_proc = tmpl}
        }
        info := check_proc_lit(c, v)
        if c.yielded || info == nil {
            return invalid()
        }
        info.used_as_value = true
        return {mode = .Value, type = info.type}
    case ^ast.Proc_Type:
        return {mode = .Type, type = check_proc_type(c, v)}
    case ^ast.Struct_Type:
        if len(v.poly_params) > 0 {
            tmpl := make_poly_struct_template(c, v, "")
            if c.yielded || tmpl == nil {
                return invalid()
            }
            return {mode = .Poly_Struct, poly_struct = tmpl}
        }
        return {mode = .Type, type = check_struct_type(c, v, nil)}
    case ^ast.Enum_Type:
        return {mode = .Type, type = check_enum_type(c, v, "")}
    case ^ast.Array_Type:
        return check_array_type(c, v)
    case ^ast.Relative_Ptr_Type:
        return check_relative_ptr_type(c, v)
    case ^ast.Directive:
        if v.name == "import" {
            mod := resolve_import(c, v)
            if mod == nil {
                return invalid()
            }
            return {mode = .Module, mod = mod}
        }
        if v.name == "type" {
            t := v.flag ? check_distinct_type(c, v, "") : check_type(c, v.operand)
            if c.yielded || t.kind == .Invalid {
                return invalid()
            }
            return {mode = .Type, type = t}
        }
        if v.name == "procedure_of_call" {
            return check_procedure_of_call(c, v)
        }
        if v.name == "run" {
            return check_run(c, v)
        }
        if v.name == "code" {
            return check_code(c, v)
        }
        if v.name == "insert" {
            nodes, ok := insert_code(c, v, expr = true)
            if !ok || len(nodes) != 1 {
                return invalid()
            }
            saved_origin := push_origin(c, .Insert, c.file, v.span)
            res := check_expr(c, nodes[0], expected)
            c.origin = saved_origin
            return res
        }
        if v.name == "unquote" {
            error(c, v.span, "'#unquote' is only allowed inside '#code'")
            return invalid()
        }
        if v.name == "compiles" {
            return check_compiles(c, v)
        }
        if v.name == "exists" {
            return check_exists(c, v)
        }
        if v.name == "interface" {
            return check_interface_value(c, v)
        }
        if v.name == "caller_location" {
            return {mode = .Value, type = c.out.table.t_source_code_location}
        }
        if v.name == "caller_scope" {
            error(c, n.span, "'#caller_scope' is only allowed as the type of a parameter of an #expand procedure")
            return invalid()
        }
        if v.name == "library" || v.name == "system_library" {
            error(c, n.span, "'#%s' is only allowed in a constant declaration: 'name :: #%s \"...\";'", v.name, v.name)
            return invalid()
        }
        if v.name == "force_inline" {
            if v.operand == nil {
                return invalid()
            }
            if call, ok := v.operand.derived.(^ast.Call); ok {
                return check_call(c, call)
            }
            return invalid()
        }
        if v.name == "tail" {
            if v.operand == nil {
                return invalid()
            }
            call, ok := v.operand.derived.(^ast.Call)
            if !ok {
                return invalid()
            }
            is_return := c.tail_return == v
            c.tail_return = nil
            x := check_call(c, call)
            if !is_return {
                error(c, v.span, "'#tail' is only allowed on the value of a 'return': 'return #tail f(x);'")
            } else if !c.yielded {
                check_tail_call(c, v, call, x)
            }
            return x
        }
        not_supported(c, n, "#%s", v.name)
    case ^ast.Bad:
    case ^ast.Switch:
        not_supported(c, n, "a switch")
    case ^ast.Type_Ref:
        return {mode = .Type, type = (^types.Type)(v.type)}
    case ^ast.Spread, ^ast.Field_Value:
        error(c, n.span, "this is only allowed as a call argument")
    case ^ast.Variadic_Type:
        error(c, n.span, "a variadic type is only allowed as the last parameter of a procedure")
    case ^ast.Poly:
        if c.in_poly_sig {
            res := lookup(c.scope, v.name.name)
            if res.entity != nil {
                c.out.uses[v.name] = res.entity
                return entity_operand(c, res.entity, v.name)
            }
        }
        error(c, n.span, "'$%s' is only allowed in a polymorphic procedure or struct", v.name.name)
    case ^ast.File, ^ast.Block, ^ast.Expr_Stmt, ^ast.Decl, ^ast.Assign, ^ast.If, ^ast.Case_Clause, ^ast.For, ^ast.Return, ^ast.Defer, ^ast.Branch, ^ast.Using, ^ast.Push_Context, ^ast.Backtick_Stmt, ^ast.Field, ^ast.Note:
        error(c, n.span, "expected an expression")
    }
    return invalid()
}

@(private)
is_expansion_caller_scope :: proc(exp: ^Expansion, sc: ^Scope) -> bool {
    if sc == nil {
        return false
    }
    for e := exp; e != nil; e = e.parent {
        if e.caller == sc {
            return true
        }
    }
    return false
}

@(private)
check_ident :: proc(c: ^Checker, v: ^ast.Ident) -> Operand {
    if v.backtick {
        error(c, v.span, "a backtick name is only allowed in the body of an #expand procedure or in '#code'")
        return invalid()
    }
    if v.name == "_" {
        error(c, v.span, "'_' cannot be used as a value")
        return invalid()
    }
    scope     := c.scope
    from_home := false
    res: Lookup_Result
    if h, marked := c.hygiene[v]; len(c.hygiene) > 0 && marked {
        // A name of inserted Code: the declarations of its insertion, backtick declarations in
        // enclosing macro scopes between c.scope and h.home, an implicit loop variable, then the
        // scope of its #code.
        res = lookup(c.scope, h.key)
        if res.entity == nil && !res.ambiguous {
            if is_expansion_caller_scope(c.expansion, h.home) {
                for sc := c.scope; sc != nil && sc != h.home; sc = sc.parent {
                    if e, ok := sc.entities[v.name]; ok {
                        res = {entity = e}
                        break
                    }
                }
            }
        }
        if res.entity == nil && !res.ambiguous {
            if r := lookup(c.scope, v.name); r.entity != nil && r.entity.implicit {
                res = r
            } else {
                scope, from_home = h.home, true
                res = lookup(scope, v.name)
            }
        }
    } else {
        res = lookup(scope, v.name)
    }
    if res.ambiguous {
        error(c, v.span, "'%s' is ambiguous: declared in more than one imported module", v.name)
        return invalid()
    }
    e := res.entity
    if e == nil {
        if can_wait_for_name(c) {
            yield_name(c, scope, v.name)
            return invalid()
        }
        error(c, v.span, "undeclared name '%s'", v.name)
        return invalid()
    }
    if from_home && e.owner != nil && (c.proc_info == nil || e.owner != c.proc_info.lit) {
        error(c, v.span, "'%s' is a local declaration of the procedure around the '#code'; splice its value with '#unquote(%s)'", v.name, v.name)
        return invalid()
    }
    if e.owner == nil && is_overloadable(e) && c.open_producers > 0 && !c.final_pass && !c.producers_blocked {
        // An open #if or bare #import can add an overload.
        yield_name(c, scope, v.name)
        return invalid()
    }
    c.out.uses[v] = e
    return entity_operand(c, e, v)
}

@(private)
entity_operand :: proc(c: ^Checker, e: ^Entity, use_node: ^ast.Ident) -> Operand {
    if e.owner != nil {
        // Local entity inside the current procedure body.
        if !(e.state == .Resolving && e.kind == .Type && e.type != nil) {
            resolve_local_entity(c, e)
            if c.yielded {
                return invalid()
            }
        }
    } else if e.state != .Resolved {
        // A top-level struct stub can be named before its fields complete (for pointers such as *Node).
        if e.kind == .Type && e.type != nil {
            e.used = true
            return {mode = .Type, type = e.type}
        }
        if e == c.active_entity {
            error(c, e.span, "the declaration of '%s' depends on itself", e.name)
            e.type = types.t_invalid
            e.state = .Resolved
            return invalid()
        }
        if !c.final_pass {
            yield_entity(c, e)
            return invalid()
        }
        return invalid()
    }
    if c.proc_info != nil && e.type != nil && e.type.kind == .Invalid {
        c.proc_info.uses_failed = true
    }
    switch e.kind {
    case .Const:
        e.used = true
        if e.type == types.t_caller_scope && use_node != c.selector_base && use_node != c.caller_scope_arg {
            error(c, use_node.span, "'%s' is a #caller_scope parameter; it can only be used as '%s.name' or passed to a #caller_scope parameter", use_node.name, use_node.name)
            return invalid()
        }
        if e.run != nil || e.aggregate {
            return {mode = .Value, type = e.type}
        }
        return {mode = .Const, type = e.type, value = e.value}
    case .Var, .Field_Alias:
        if e.owner != nil && c.proc_info != nil && c.proc_info.is_run && e.owner != c.proc_info.lit {
            e.used = true
            error(c, use_node.span, "'%s' is a local variable. #run code runs at compile time and cannot use the variables around it", use_node.name)
            return invalid()
        }
        if e.owner != nil && (c.proc_info == nil || e.owner != c.proc_info.lit) {
            e.used = true
            error(c, use_node.span, "'%s' is a local variable of another procedure. A procedure cannot use the variables around it", use_node.name)
            return invalid()
        }
        if e.kind == .Field_Alias {
            e.used = true
            if e.using_base != nil {
                e.using_base.used = true
            }
        } else if use_node == c.lhs_write_ident {
            e.written = true
        } else {
            e.used = true
        }
        return {mode = .Var, type = e.type}
    case .Type:
        e.used = true
        return {mode = .Type, type = e.type}
    case .Proc:
        e.used = true
        if e.missing_optional {
            error(c, use_node.span, "the impl does not declare the optional procedure '%s'; guard its use with '#if #exists(...)'", use_node.name)
            return invalid()
        }
        if e.proc_lit != nil && is_compile_time_lit(e.proc_lit) && !in_compile_time_code(c) {
            error(c, use_node.span, "'%s' is a #compile_time procedure. Only #run code and other #compile_time procedures can use it", use_node.name)
            if !c.yielded {
                diag.add(c.diags, .Note, e.file, e.span, "'%s' is declared here", e.name)
            }
            return invalid()
        }
        if info := c.out.lits[e.proc_lit]; info != nil {
            if info.is_macro && !is_callee(c, use_node) {
                error(c, use_node.span, "'%s' is an #expand procedure; it cannot be a procedure value", use_node.name)
                return invalid()
            }
            if !is_callee(c, use_node) {
                if info.compiler_proc != .None {
                    error(c, use_node.span, "'%s' is a #compiler procedure. It can only be called, not used as a value", use_node.name)
                    return invalid()
                }
                info.used_as_value = true
            }
        }
        return {mode = .Value, type = e.type}
    case .Poly_Struct:
        e.used = true
        return {mode = .Poly_Struct, poly_struct = e.poly_struct}
    case .Poly_Proc:
        e.used = true
        if is_compile_time_lit(e.poly_proc.lit) && !in_compile_time_code(c) {
            error(c, use_node.span, "'%s' is a #compile_time procedure. Only #run code and other #compile_time procedures can use it", use_node.name)
            if !c.yielded {
                diag.add(c.diags, .Note, e.file, e.span, "'%s' is declared here", e.name)
            }
            return invalid()
        }
        return {mode = .Poly_Proc, poly_proc = e.poly_proc}
    case .Builtin:
        return {mode = .Builtin, builtin = e.builtin}
    case .Module:
        e.used = true
        return {mode = .Module, mod = e.mod}
    case .Library:
        return {mode = .Library, library = e.library}
    case .Interface:
        return {mode = .Interface, iface = e.iface}
    case .Overload_Set:
        members, ok := resolve_overloads(c, e.overloads[:])
        if !ok || len(members) == 0 {
            return invalid()
        }
        if len(members) == 1 {
            c.out.uses[use_node] = members[0]
            return entity_operand(c, members[0], use_node)
        }
        return {mode = .Overloaded, overloads = members}
    case .Context:
        if !c.has_context {
            if c.c_call_sig {
                error(c, use_node.span, "a default value of a #c_call procedure cannot use 'context'")
            } else if c.proc_info != nil {
                error(c, use_node.span, "'context' is not available in a #c_call procedure; use push_context")
            } else {
                error(c, use_node.span, "'context' is only available inside a procedure")
            }
            return invalid()
        }
        if !e.type.complete {
            if !c.final_pass {
                yield_type_complete(c, e.type)
                return invalid()
            }
            error(c, use_node.span, "the Context type is not complete here")
            return invalid()
        }
        return {mode = .Var, type = e.type}
    }
    return invalid()
}

// True in #run code, in #compile_time procedures and in the default values of their parameters.
@(private)
in_compile_time_code :: proc(c: ^Checker) -> bool {
    return c.compile_time_sig || c.proc_info != nil && (c.proc_info.is_run || c.proc_info.compile_time)
}

// True when n is the callee of the call that is checked now.
@(private)
is_callee :: proc(c: ^Checker, n: ^ast.Ident) -> bool {
    for callee := c.callee; callee != nil; {
        if callee == n {
            return true
        }
        #partial switch x in callee.derived {
        case ^ast.Paren:
            callee = x.expr
        case ^ast.Selector:
            callee = x.field
        case:
            return false
        }
    }
    return false
}

@(private)
is_compile_time_lit :: proc(lit: ^ast.Proc_Lit) -> bool {
    for d in lit.type.directives {
        if d.name == "compile_time" {
            return true
        }
    }
    return false
}

@(private)
check_basic_lit :: proc(c: ^Checker, v: ^ast.Basic_Lit) -> Operand {
    #partial switch v.kind {
    case .Int:
        text := v.text
        if len(text) > 2 && text[0] == '0' && 'A' <= text[1] && text[1] <= 'Z' {
            text = strings.concatenate({"0", strings.to_lower(text[1:2], context.temp_allocator), text[2:]}, context.temp_allocator)
        }
        value, ok := strconv.parse_i128_maybe_prefixed(text)
        if !ok {
            error(c, v.span, "the integer literal is too large")
            return invalid()
        }
        return {mode = .Const, type = types.t_untyped_int, value = value}
    case .Float:
        text, _   := strings.remove_all(v.text, "_", context.temp_allocator)
        value, ok := strconv.parse_f64(text)
        if !ok {
            error(c, v.span, "invalid float literal")
            return invalid()
        }
        return {mode = .Const, type = types.t_untyped_float, value = value}
    case .String:
        value, ok := unquote_string(v.text)
        if !ok {
            error(c, v.span, "invalid escape sequence in the string")
            return invalid()
        }
        return {mode = .Const, type = types.t_untyped_string, value = value}
    case .Raw_String:
        return {mode = .Const, type = types.t_untyped_string, value = v.text}
    case .True:
        return {mode = .Const, type = types.t_untyped_bool, value = true}
    case .False:
        return {mode = .Const, type = types.t_untyped_bool, value = false}
    case .Null:
        return {mode = .Const, type = types.t_untyped_null}
    }
    return invalid()
}

// The value of a string literal with its quotes and escapes.
unquote_string :: proc(text: string, allocator := context.allocator) -> (string, bool) {
    if len(text) < 2 || text[0] != '"' || text[len(text) - 1] != '"' {
        return "", false
    }
    has_escaped_percent := false
    for i := 1; i < len(text) - 1; i += 1 {
        if text[i] == '\\' {
            if i + 1 >= len(text) - 1 {
                return "", false
            }
            if text[i + 1] == '%' {
                has_escaped_percent = true
                break
            }
            i += 1
        }
    }
    input := text
    if has_escaped_percent {
        b := strings.builder_make(context.temp_allocator)
        strings.write_byte(&b, '"')
        for i := 1; i < len(text) - 1; i += 1 {
            if text[i] == '\\' {
                if i + 1 >= len(text) - 1 {
                    return "", false
                }
                if text[i + 1] == '%' {
                    strings.write_string(&b, `\x10`)
                } else {
                    strings.write_byte(&b, '\\')
                    strings.write_byte(&b, text[i + 1])
                }
                i += 1
            } else {
                strings.write_byte(&b, text[i])
            }
        }
        strings.write_byte(&b, '"')
        input = strings.to_string(b)
    }
    value, _, err := strconv.unquote_string(input, allocator)
    return value, err == nil
}

@(private)
check_unary :: proc(c: ^Checker, v: ^ast.Unary, expected: ^types.Type) -> Operand {
    #partial switch v.op {
    case .Star:
        hint: ^types.Type
        if expected != nil && expected.kind == .Pointer {
            hint = expected.elem
        }
        saved_index_addr := c.index_addr
        if idx, is_index := v.expr.derived.(^ast.Index); is_index {
            c.index_addr = idx
        }
        x := check_expr(c, v.expr, hint)
        c.index_addr = saved_index_addr
        note_change(c, v.expr)
        #partial switch x.mode {
        case .Invalid:
            return invalid()
        case .Type:
            return {mode = .Type, type = types.pointer_to(&c.out.table, x.type)}
        case .Var:
            if _, is_bits := bitfield_step(c.out, v.expr); is_bits {
                error(c, v.expr.span, "cannot take the address of a '#bits' field")
                return invalid()
            }
            return {mode = .Value, type = types.pointer_to(&c.out.table, x.type)}
        }
        if idx, ok := v.expr.derived.(^ast.Index); ok {
            if bt, has := c.out.expr_types[idx.expr]; has {
                if u := types.underlying(bt); u.kind == .String || u.kind == .Untyped_String {
                    error(c, v.expr.span, "cannot take the address of an element of a string; strings are immutable")
                    return invalid()
                }
            }
        }
        if sel, ok := v.expr.derived.(^ast.Selector); ok {
            if bt, has := c.out.expr_types[sel.expr]; has {
                if u := types.underlying(bt); u.kind == .String || u.kind == .Untyped_String {
                    if field, fok := sel.field.derived.(^ast.Ident); fok {
                        error(c, v.expr.span, "cannot take the address of '.%s' of a string; strings are immutable", field.name)
                        return invalid()
                    }
                }
            }
        }
        error(c, v.expr.span, "cannot take the address of this value")
        return invalid()
    case .Xx:
        if expected == nil {
            error(c, v.span, "'xx' needs a known target type")
            check_expr(c, v.expr, nil)
            return invalid()
        }
        x := check_expr(c, v.expr, expected)
        return explicit_convert(c, x, expected, v.expr)
    case .Minus, .Bang, .Tilde:
    case:
        not_supported(c, v, "this operator")
        return invalid()
    }

    x := check_expr(c, v.expr, expected)
    if v.op == .Tilde && x.mode == .Type {
        return {mode = .Type, type = types.relative_pointer_to(&c.out.table, x.type, types.t_s32)}
    }
    if !use_as_value(c, &x, v.expr) || is_bad(x) {
        return invalid()
    }
    if v.op != .Bang {
        if op, handled := check_unary_operator(c, v, x); handled {
            return op
        }
    }
    t := x.type
    #partial switch v.op {
    case .Minus:
        if !types.is_numeric(t) {
            return bad_operand(c, v, v.op, t)
        }
        if x.mode == .Const {
            switch value in x.value {
            case i128:
                if types.underlying(t).kind == .Int {
                    r, ok := check_range(c, -value, t, v)
                    return ok ? Operand{mode = .Const, type = t, value = r} : invalid()
                }
                return {mode = .Const, type = t, value = -value}
            case f64:
                return {mode = .Const, type = t, value = -value}
            case bool, string:
            }
        }
    case .Bang:
        if !types.is_boolean(t) {
            return bad_operand(c, v, v.op, t)
        }
        if x.mode == .Const {
            return {mode = .Const, type = t, value = !x.value.(bool)}
        }
    case .Tilde:
        if !types.is_integer(t) && !types.is_enum_flags(t) {
            return bad_operand(c, v, v.op, t)
        }
        if x.mode == .Const {
            r    := ~x.value.(i128)
            tu   := types.underlying(t)
            base := tu.kind == .Enum ? tu.elem : tu
            if base.kind == .Int && !base.signed {
                _, hi := types.int_range(base)
                r &= hi
            }
            return {mode = .Const, type = t, value = r}
        }
    }
    return {mode = .Value, type = t}
}

@(private)
bad_operand :: proc(c: ^Checker, n: ^ast.Node, op: lexer.Token_Kind, t: ^types.Type) -> Operand {
    error(c, n.span, "the operator '%s' is not defined for %s", lexer.token_kind_string[op], type_name(t))
    return invalid()
}

// Checks two operands. A side that needs a type hint ('.A', '.{...}', 'xx x') is checked second.
@(private)
check_pair :: proc(c: ^Checker, l, r: ^ast.Node, expected: ^types.Type) -> (x, y: Operand) {
    if needs_hint(l) && !needs_hint(r) {
        y = check_expr(c, r, expected)
        x = check_expr(c, l, typed_hint(y, expected))
    } else {
        x = check_expr(c, l, expected)
        y = check_expr(c, r, typed_hint(x, expected))
    }
    return
}

@(private)
needs_hint :: proc(n: ^ast.Node) -> bool {
    #partial switch v in n.derived {
    case ^ast.Implicit_Selector:
        return true
    case ^ast.Compound_Lit:
        return v.type == nil
    case ^ast.Unary:
        return v.op == .Xx || needs_hint(v.expr)
    case ^ast.Binary:
        return needs_hint(v.left) && needs_hint(v.right)
    case ^ast.Paren:
        return needs_hint(v.expr)
    }
    return false
}

@(private)
typed_hint :: proc(op: Operand, fallback: ^types.Type) -> ^types.Type {
    if op.mode == .Type {
        return types.t_type
    }
    if op.mode != .Invalid && op.type != nil && !types.is_untyped(op.type) && op.type.kind != .Invalid {
        return op.type
    }
    return fallback
}

// Gives both operands the same type. Reports an error when there is none.
@(private)
unify :: proc(c: ^Checker, x, y: ^Operand, l, r: ^ast.Node, n: ^ast.Node) -> bool {
    if !use_as_value(c, x, l) | !use_as_value(c, y, r) {
        return false
    }
    if is_bad(x^) || is_bad(y^) {
        return false
    }
    xu, yu := types.is_untyped(x.type), types.is_untyped(y.type)
    switch {
    case x.type == y.type:
        return true
    case xu && yu:
        // untyped int and untyped float give untyped float.
        if types.is_numeric(x.type) && types.is_numeric(y.type) {
            to_untyped_float(x)
            to_untyped_float(y)
            return true
        }
    case xu:
        return convert(c, x, y.type, l)
    case yu:
        return convert(c, y, x.type, r)
    case types.underlying(x.type).kind == .Relative_Ptr && types.underlying(y.type).kind == .Pointer && types.can_convert_implicit(x.type, y.type):
        return convert(c, x, y.type, l)
    case types.underlying(y.type).kind == .Relative_Ptr && types.underlying(x.type).kind == .Pointer && types.can_convert_implicit(y.type, x.type):
        return convert(c, y, x.type, r)
    case types.can_convert_implicit(x.type, y.type):
        return convert(c, x, y.type, l)
    case types.can_convert_implicit(y.type, x.type):
        return convert(c, y, x.type, r)
    }
    error(c, n.span, "mismatched types %s and %s", type_name(x.type), type_name(y.type))
    return false
}

@(private)
to_untyped_float :: proc(op: ^Operand) {
    if op.type.kind == .Untyped_Int {
        op.type = types.t_untyped_float
        op.value = f64(op.value.(i128))
    }
}

@(private)
check_binary :: proc(c: ^Checker, v: ^ast.Binary, expected: ^types.Type) -> Operand {
    #partial switch v.op {
    case .Dot_Dot_Lt, .Dot_Dot_Eq:
        error(c, v.span, "a range is only allowed in a 'for' loop")
        return invalid()
    case .Shl, .Shr:
        return check_shift(c, v, expected)
    }

    is_compare := false
    #partial switch v.op {
    case .Eq_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq:
        is_compare = true
    }
    hint := expected
    if is_compare || v.op == .Amp_Amp || v.op == .Pipe_Pipe {
        hint = nil
    }
    x, y := check_pair(c, v.left, v.right, hint)
    if x.mode == .Type && y.mode == .Type && (v.op == .Eq_Eq || v.op == .Not_Eq) {
        return {mode = .Const, type = types.t_bool, value = (x.type == y.type) == (v.op == .Eq_Eq)}
    }
    if x.mode == .Module && y.mode == .Module && (v.op == .Eq_Eq || v.op == .Not_Eq) {
        return {mode = .Const, type = types.t_bool, value = (x.mod == y.mod) == (v.op == .Eq_Eq)}
    }
    if x.mode == .Type {
        use_as_value(c, &x, v.left)
    }
    if y.mode == .Type {
        use_as_value(c, &y, v.right)
    }
    if op, handled := check_binary_operator(c, v, x, y); handled {
        return op
    }

    // Pointer arithmetic: p + n, p - n (also on relative pointers, yielding *T).
    if (v.op == .Plus || v.op == .Minus) && x.mode != .Invalid && y.mode != .Invalid && types.is_integer(y.type) {
        xu := types.underlying(x.type)
        if xu.kind == .Pointer && !types.is_type_value(x.type) {
            if y.mode == .Const && types.is_untyped(y.type) {
                convert(c, &y, types.t_s64, v.right)
            }
            return {mode = .Value, type = x.type}
        }
        if xu.kind == .Relative_Ptr {
            if x.mode != .Var {
                error(c, v.left.span, "a relative pointer must be in memory to resolve its address")
                return invalid()
            }
            if y.mode == .Const && types.is_untyped(y.type) {
                convert(c, &y, types.t_s64, v.right)
            }
            return {mode = .Value, type = types.pointer_to(&c.out.table, xu.elem)}
        }
    }

    if !unify(c, &x, &y, v.left, v.right, v) {
        return invalid()
    }
    t  := x.type
    tu := types.underlying(t)
    if types.is_code(t) {
        return bad_operand(c, v, v.op, t)
    }

    ok: bool
    #partial switch v.op {
    case .Plus, .Minus, .Star, .Slash:
        ok = types.is_numeric(t)
    case .Percent:
        ok = types.is_integer(t)
    case .Amp, .Pipe, .Caret:
        ok = types.is_integer(t) || types.is_enum_flags(t)
    case .Amp_Amp, .Pipe_Pipe:
        ok = types.is_boolean(t)
    case .Eq_Eq, .Not_Eq:
        #partial switch tu.kind {
        case .Int, .Float, .Bool, .Pointer, .Enum, .Proc, .String, .Untyped_Int, .Untyped_Float, .Untyped_Bool, .Untyped_String, .Untyped_Null:
            ok = true
        case .Relative_Ptr:
            // Comparing two non-null relative pointers resolves both to absolute addresses.
            if x.mode != .Const && y.mode != .Const {
                if x.mode != .Var {
                    error(c, v.left.span, "a relative pointer must be in memory to resolve its address")
                    return invalid()
                }
                if y.mode != .Var {
                    error(c, v.right.span, "a relative pointer must be in memory to resolve its address")
                    return invalid()
                }
            }
            ok = true
        }
    case .Lt, .Lt_Eq, .Gt, .Gt_Eq:
        ok = types.is_numeric(t) || (tu.kind == .Enum && !tu.is_flags) || tu.kind == .String || tu.kind == .Untyped_String
    case:
        not_supported(c, v, "the operator '%s'", lexer.token_kind_string[v.op])
        return invalid()
    }
    if !ok {
        return bad_operand(c, v, v.op, t)
    }
    check_binary_warnings(c, v, x, y, t)

    result_type := t
    if is_compare {
        result_type = types.t_bool
    }
    if x.mode == .Const && y.mode == .Const {
        if is_compare && types.is_untyped(t) {
            result_type = types.t_untyped_bool
        }
        value, folded := fold(c, v, x.value, y.value, t)
        if !folded {
            return invalid()
        }
        return {mode = .Const, type = result_type, value = value}
    }
    if types.is_untyped(t) {
        // A value that is not constant has a type, so both sides are constants here.
        finalize(c, &x, v.left)
        finalize(c, &y, v.right)
        result_type = is_compare ? types.t_bool : x.type
    }
    return {mode = .Value, type = result_type}
}

@(private)
check_shift :: proc(c: ^Checker, v: ^ast.Binary, expected: ^types.Type) -> Operand {
    x := check_expr(c, v.left, expected)
    y := check_expr(c, v.right, nil)
    if !use_as_value(c, &x, v.left) | !use_as_value(c, &y, v.right) || is_bad(x) || is_bad(y) {
        return invalid()
    }
    if op, handled := check_binary_operator(c, v, x, y); handled {
        return op
    }
    if !types.is_integer(x.type) {
        return bad_operand(c, v, v.op, x.type)
    }
    if !types.is_integer(y.type) {
        error(c, v.right.span, "the shift count must be an integer, found %s", type_name(y.type))
        return invalid()
    }
    if y.mode == .Const {
        count := y.value.(i128)
        limit := i128(128)
        if xu := types.underlying(x.type); xu.kind == .Int {
            limit = i128(xu.size * 8)
        }
        if count < 0 || count >= limit {
            error(c, v.right.span, "the shift count %v is out of range", count)
            return invalid()
        }
        if x.mode == .Const {
            value, ok := fold(c, v, x.value, y.value, x.type)
            if !ok {
                return invalid()
            }
            return {mode = .Const, type = x.type, value = value}
        }
    } else if types.is_untyped(y.type) {
        finalize(c, &y, v.right)
    }
    if x.mode == .Const && types.is_untyped(x.type) {
        // 1 << n: the left side gets the expected type or int.
        target := expected if expected != nil && types.underlying(expected).kind == .Int else types.t_s64
        if !convert(c, &x, target, v.left) {
            return invalid()
        }
    }
    return {mode = .Value, type = x.type}
}

// Computes a binary operation on two constants of type t.
@(private)
fold :: proc(c: ^Checker, v: ^ast.Binary, a, b: Value, t: ^types.Type) -> (Value, bool) {
    #partial switch v.op {
    case .Eq_Eq:
        return a == b, true
    case .Not_Eq:
        return a != b, true
    }
    switch x in a {
    case i128:
        y := b.(i128)
        r: i128
        #partial switch v.op {
        case .Plus:
            r = x + y
        case .Minus:
            r = x - y
        case .Star:
            r = x * y
        case .Slash, .Percent:
            if y == 0 {
                error(c, v.right.span, "division by zero")
                return nil, false
            }
            r = v.op == .Slash ? x / y : x % y
        case .Amp:
            r = x & y
        case .Pipe:
            r = x | y
        case .Caret:
            r = x ~ y
        case .Shl:
            r = x << uint(y)
        case .Shr:
            r = x >> uint(y)
        case .Lt:
            return x < y, true
        case .Lt_Eq:
            return x <= y, true
        case .Gt:
            return x > y, true
        case .Gt_Eq:
            return x >= y, true
        }
        if tu := types.underlying(t); tu.kind == .Int {
            if v.op == .Shl {
                // Bits shifted out of the type are lost, as at run time.
                bits := uint(tu.size * 8)
                r &= (i128(1) << bits) - 1
                if tu.signed && r >= i128(1) << (bits - 1) {
                    r -= i128(1) << bits
                }
            }
            lo, hi := types.int_range(t)
            if r < lo || r > hi {
                error(c, v.span, "the constant %v does not fit in %s", r, type_name(t))
                return nil, false
            }
        }
        return r, true
    case f64:
        y := b.(f64)
        #partial switch v.op {
        case .Plus:
            return x + y, true
        case .Minus:
            return x - y, true
        case .Star:
            return x * y, true
        case .Slash:
            return x / y, true
        case .Lt:
            return x < y, true
        case .Lt_Eq:
            return x <= y, true
        case .Gt:
            return x > y, true
        case .Gt_Eq:
            return x >= y, true
        }
    case bool:
        y := b.(bool)
        #partial switch v.op {
        case .Amp_Amp:
            return x && y, true
        case .Pipe_Pipe:
            return x || y, true
        }
    case string:
        y := b.(string)
        #partial switch v.op {
        case .Lt:
            return x < y, true
        case .Lt_Eq:
            return x <= y, true
        case .Gt:
            return x > y, true
        case .Gt_Eq:
            return x >= y, true
        }
    }
    return nil, false
}

// cast(T) x and xx x.
@(private)
explicit_convert :: proc(c: ^Checker, x: Operand, t: ^types.Type, n: ^ast.Node) -> Operand {
    x := x
    if !use_as_value(c, &x, n) || !check_no_copy(c, &x, n) || is_bad(x) || t.kind == .Invalid {
        return invalid()
    }
    from := x.type
    if from == t {
        return {mode = x.mode == .Const ? .Const : .Value, type = t, value = x.value}
    }
    // Type casts only to *TypeInfo and back.
    if types.is_type_value(from) || types.is_type_value(t) {
        other := types.underlying(types.is_type_value(from) ? t : from)
        if types.is_type_value(from) && types.is_type_value(t) || other.kind == .Pointer && other.elem == c.out.table.t_type_info {
            return {mode = .Value, type = t}
        }
        error(c, n.span, "cannot cast %s to %s", type_name(from), type_name(t))
        return invalid()
    }

    // A constant number converts as at run time: ints wrap, floats lose the fraction.
    tu := types.underlying(t)
    if x.mode == .Const && types.is_numeric(from) && (types.is_numeric(t) || tu.kind == .Enum) {
        target := tu.kind == .Enum ? tu.elem : tu
        value  := x.value
        if target.kind == .Int {
            i: i128
            switch xv in value {
            case i128:
                i = xv
            case f64:
                lo, hi := types.int_range(target)
                if xv < f64(lo) || xv > f64(hi) {
                    error(c, n.span, "the constant %v does not fit in %s", xv, type_name(t))
                    return invalid()
                }
                i = i128(xv)
            case bool, string:
            }
            value = wrap(i, target)
        } else {
            switch xv in value {
            case i128:
                value = f64(xv)
            case f64:
                if target.size == 4 {
                    value = f64(f32(xv))
                }
            case bool, string:
            }
        }
        return {mode = .Const, type = t, value = value}
    }
    // An integer constant casts to a pointer constant with the same bits as a u64.
    if x.mode == .Const && tu.kind == .Pointer && types.is_integer(from) {
        return {mode = .Const, type = t, value = wrap(x.value.(i128), types.t_u64)}
    }
    // Casting a string (including a constant or untyped string) to [] u8 gives a runtime slice value.
    if (from.kind == .Untyped_String || types.underlying(from).kind == .String) && tu.kind == .Slice && tu.elem == types.t_u8 {
        if from.kind == .Untyped_String {
            finalize(c, &x, n)
        }
        return {mode = .Value, type = t}
    }
    // Casting an integer or enum constant to bool gives value != 0.
    if fu := types.underlying(from); x.mode == .Const && tu.kind == .Bool && (fu.kind == .Int || fu.kind == .Enum || from.kind == .Untyped_Int) {
        return {mode = .Const, type = t, value = x.value.(i128) != 0}
    }
    if types.is_untyped(from) && x.mode == .Const {
        value, ok := represent(c, x.value, from, t, n)
        if !ok {
            return invalid()
        }
        return {mode = .Const, type = t, value = value}
    }
    if can_cast(from, t) {
        if types.underlying(from).kind == .Relative_Ptr && types.underlying(t).kind == .Pointer && x.mode != .Var && x.mode != .Const {
            error(c, n.span, "a relative pointer must be in memory to resolve its address")
            return invalid()
        }
        return {mode = x.mode == .Const ? .Const : .Value, type = t, value = x.value}
    }
    error(c, n.span, "cannot cast %s to %s", type_name(from), type_name(t))
    return invalid()
}

@(private)
can_cast :: proc(from, to: ^types.Type) -> bool {
    if types.can_convert_implicit(from, to) {
        return true
    }
    fu := types.underlying(from)
    tu := types.underlying(to)
    if fu == tu {
        return true
    }
    if types.can_convert_implicit(fu, tu) {
        return true
    }
    num_or_enum :: proc(t: ^types.Type) -> bool {
        return t.kind == .Int || t.kind == .Float || t.kind == .Enum
    }
    word_int    :: proc(t: ^types.Type) -> bool {
        return t.kind == .Int && t.size == types.POINTER_SIZE
    }
    switch {
    case num_or_enum(fu) && num_or_enum(tu):
        // An enum converts to and from integers, not floats.
        return !(fu.kind == .Enum && tu.kind == .Float) && !(fu.kind == .Float && tu.kind == .Enum)
    case (fu.kind == .Int || fu.kind == .Enum) && tu.kind == .Bool:
        return true
    case fu.kind == .Pointer && tu.kind == .Pointer:
        return true
    case fu.kind == .Relative_Ptr && tu.kind == .Pointer:
        return true
    case fu.kind == .Relative_Ptr && tu.kind == .Int:
        return true
    case fu.kind == .Pointer && word_int(tu), word_int(fu) && tu.kind == .Pointer:
        return true
    case fu.kind == .String && tu.kind == .Slice && tu.elem == types.t_u8:
        return true
    case (fu.kind == .Slice || fu.kind == .Dynamic_Array) && fu.elem == types.t_u8 && tu.kind == .String:
        return true
    }
    return false
}

// Truncates an integer to the bits of t, as at run time.
@(private)
wrap :: proc(i: i128, t: ^types.Type) -> i128 {
    bits := uint(t.size * 8)
    r    := i & ((i128(1) << bits) - 1)
    if t.signed && r >= i128(1) << (bits - 1) {
        r -= i128(1) << bits
    }
    return r
}

@(private)
check_call :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    saved_callee := c.callee
    c.callee = v.expr
    callee := check_expr(c, v.expr, nil)
    c.callee = saved_callee
    if callee.mode == .Value || callee.mode == .Poly_Proc || callee.mode == .Overloaded {
        orig_args := v.args
        defer v.args = orig_args
        if callee.mode != .Overloaded {
            pt: ^ast.Proc_Type
            if callee.mode == .Poly_Proc {
                pt = callee.poly_proc.lit.type
            } else if lit := callee_lit(c, v.expr); lit != nil {
                pt = lit.type
            }
            args, ok := prepare_macro_args(c, v, pt)
            if !ok {
                return invalid()
            }
            v.args = args
        }
        errors := c.diags.error_count
        x      := check_call_target(c, v, callee)
        if info := macro_of_call(c, v); info != nil && !c.yielded {
            if c.diags.error_count != errors {
                // An argument has an error: the expansion is not checked.
                return invalid()
            }
            return check_expansion(c, v, info, x)
        }
        return x
    }
    if v.trailing != nil {
        if callee.mode != .Invalid {
            error(c, v.trailing.span, "a trailing block requires an #expand procedure whose last parameter is 'body: Code'")
        }
        return invalid()
    }
    #partial switch callee.mode {
    case .Invalid:
        for arg in v.args {
            check_call_arg_fallback(c, arg)
        }
        return invalid()
    case .Builtin:
        for arg in v.args {
            #partial switch _ in arg.derived {
            case ^ast.Field_Value:
                error(c, arg.span, "built-in procedures do not accept named arguments")
                return invalid()
            case ^ast.Spread:
                error(c, arg.span, "built-in procedures do not accept spread arguments")
                return invalid()
            }
        }
        #partial switch callee.builtin {
        case .Print:
            return check_print(c, v)
        case .Assert:
            return check_assert(c, v)
        case .Compiler_Report:
            return check_compiler_report(c, v)
        case .Move:
            return check_move(c, v)
        case .Array_Add:
            return check_array_add(c, v)
        case .Array_Reserve:
            return check_array_reserve(c, v)
        case .Array_Free:
            return check_array_free_or_reset(c, v, "arrayFree")
        case .Array_Reset:
            return check_array_free_or_reset(c, v, "arrayReset")
        case .Array_Pop:
            return check_array_pop(c, v)
        case .Size_Of:
            return check_size_or_align_of(c, v, is_align = false)
        case .Align_Of:
            return check_size_or_align_of(c, v, is_align = true)
        case .Offset_Of:
            return check_offset_of(c, v)
        case .Type_Info:
            return check_type_info(c, v)
        case .Atomic_Load ..= .Cpu_Relax:
            return check_atomic(c, v, callee.builtin)
        }
        return invalid()
    case .Type:
        error(c, v.span, "use cast(%s) x to convert a value to a type", type_name(callee.type))
        return invalid()
    case .Poly_Struct:
        return check_poly_struct_inst(c, v, callee.poly_struct)
    }
    return check_call_with(c, v, callee)
}

@(private)
check_call_target :: proc(c: ^Checker, v: ^ast.Call, callee: Operand) -> Operand {
    #partial switch callee.mode {
    case .Poly_Proc:
        return check_poly_proc_call(c, v, callee.poly_proc)
    case .Overloaded:
        return check_overloaded_call(c, v, callee.overloads)
    }
    return check_call_with(c, v, callee)
}

// Checks a call of a procedure value: maps the arguments to the parameters and records the call plan.
@(private)
check_call_with :: proc(c: ^Checker, v: ^ast.Call, callee: Operand) -> Operand {
    callee := callee
    if !use_as_value(c, &callee, v.expr) || is_bad(callee) {
        return invalid()
    }
    pt := types.underlying(callee.type)
    if pt.kind != .Proc {
        error(c, v.expr.span, "cannot call a value of type %s", type_name(callee.type))
        return invalid()
    }
    if !pt.c_call {
        check_call_has_context(c, v)
    }

    fields         := proc_fields(c, v.expr)
    num_params     := len(pt.params)
    var_idx        := pt.is_variadic ? num_params - 1 : -1
    fixed_count    := pt.is_variadic ? num_params - 1 : num_params
    var_elem_t     := pt.is_variadic ? pt.params[var_idx].elem : nil
    filled         := make([]bool, num_params, context.temp_allocator)
    evals          := make([dynamic]Call_Eval)
    variadic_elems := make([dynamic]^ast.Node)
    c_var_args     := make([dynamic]^ast.Node)
    variadic_spread: ^ast.Node
    seen_named   := false
    no_names_err := false
    pos_idx      := 0
    ok           := true

    for arg in v.args {
        if fv, is_named := arg.derived.(^ast.Field_Value); is_named {
            seen_named = true
            name := fv.name.derived.(^ast.Ident)
            if fields == nil {
                if !no_names_err {
                    error(c, arg.span, "named arguments require a procedure with known parameter names")
                    no_names_err = true
                }
                check_expr(c, fv.value, nil)
                ok = false
                continue
            }
            pi := find_param_index(fields, name.name)
            if pi < 0 {
                error(c, name.span, "procedure has no parameter '%s'", name.name)
                check_expr(c, fv.value, nil)
                ok = false
                continue
            }
            if filled[pi] {
                error(c, name.span, "parameter '%s' is specified more than once", name.name)
                check_expr(c, fv.value, nil)
                ok = false
                continue
            }
            if pi == var_idx {
                if sp, is_sp := fv.value.derived.(^ast.Spread); is_sp {
                    if !check_variadic_spread(c, sp, var_elem_t) {
                        ok = false
                    } else {
                        variadic_spread = sp.expr
                    }
                    filled[pi] = true
                    continue
                }
                x := check_expr(c, fv.value, var_elem_t)
                convert_arg(c, v, &x, var_elem_t, fv.value)
                append(&variadic_elems, fv.value)
                filled[pi] = true
                continue
            }
            filled[pi] = true
            x := check_call_arg_expr(c, fv.value, pt.params[pi])
            convert_arg(c, v, &x, pt.params[pi], fv.value)
            append(&evals, Call_Eval{kind = .Expr, expr = fv.value, param_index = pi})
            continue
        }

        if seen_named {
            error(c, arg.span, "a positional argument cannot follow a named argument")
            check_call_arg_fallback(c, arg)
            ok = false
            continue
        }

        if sp, is_spread := arg.derived.(^ast.Spread); is_spread {
            if pt.is_variadic && pos_idx == fixed_count {
                if len(variadic_elems) > 0 || variadic_spread != nil {
                    error(c, sp.span, "cannot mix spread and individual arguments for a variadic parameter")
                    check_expr(c, sp.expr, nil)
                    ok = false
                    continue
                }
                if !check_variadic_spread(c, sp, var_elem_t) {
                    ok = false
                } else {
                    variadic_spread = sp.expr
                }
                filled[var_idx] = true
                continue
            }
            x := check_expr(c, sp.expr, nil)
            if !use_as_value(c, &x, sp.expr) || !check_no_copy(c, &x, sp.expr) || is_bad(x) {
                ok = false
                continue
            }
            xu := types.underlying(x.type)
            if xu.kind != .Array {
                error(c, sp.span, "cannot spread %s into fixed parameters; expected a fixed array", type_name(x.type))
                ok = false
                continue
            }
            if pos_idx + xu.len > fixed_count {
                error(c, sp.span, "too many arguments: expected %d, found %d", fixed_count, pos_idx + xu.len)
                ok = false
                continue
            }
            for k in 0 ..< xu.len {
                pi := pos_idx + k
                if !types.can_convert_implicit(xu.elem, pt.params[pi]) {
                    mismatch(c, sp.expr.span, xu.elem, pt.params[pi])
                    ok = false
                    break
                }
                if v == c.trial_call && xu.elem != pt.params[pi] {
                    c.trial_cost += 2
                }
                filled[pi] = true
            }
            append(&evals, Call_Eval{kind = .Spread_Fixed, expr = sp.expr, param_index = pos_idx, spread_len = xu.len})
            pos_idx += xu.len
            continue
        }

        if pt.is_variadic && pos_idx >= fixed_count {
            if variadic_spread != nil {
                error(c, arg.span, "cannot mix spread and individual arguments for a variadic parameter")
                check_expr(c, arg, nil)
                ok = false
                continue
            }
            x := check_expr(c, arg, var_elem_t)
            convert_arg(c, v, &x, var_elem_t, arg)
            append(&variadic_elems, arg)
            filled[var_idx] = true
            continue
        }

        if pt.c_variadic && pos_idx >= fixed_count {
            x := check_expr(c, arg, nil)
            if !convert_c_vararg(c, &x, arg) {
                ok = false
            }
            append(&c_var_args, arg)
            continue
        }
        for pos_idx < fixed_count && pt.params[pos_idx] == types.t_caller_scope && !is_caller_scope_ident(c, arg) {
            pos_idx += 1
        }
        if pos_idx >= fixed_count {
            error(c, v.span, "too many arguments: expected %d, found %d", num_params, len(v.args))
            check_expr(c, arg, nil)
            ok = false
            break
        }
        x := check_call_arg_expr(c, arg, pt.params[pos_idx])
        convert_arg(c, v, &x, pt.params[pos_idx], arg)
        filled[pos_idx] = true
        append(&evals, Call_Eval{kind = .Expr, expr = arg, param_index = pos_idx})
        pos_idx += 1
    }

    defaults := make([dynamic]int)
    if ok {
        for pi in 0 ..< fixed_count {
            if filled[pi] || pt.params[pi] == types.t_caller_scope {
                continue
            }
            if fields != nil && pi < len(fields) && fields[pi].default_value != nil {
                append(&defaults, pi)
                continue
            }
            if seen_named && fields != nil && pi < len(fields) && fields[pi].name != nil {
                error(c, v.span, "missing argument for parameter '%s'", fields[pi].name.name)
            } else if pt.is_variadic {
                error(c, v.span, "too few arguments: expected at least %d, found %d", fixed_count, pos_idx)
                break
            } else {
                error(c, v.span, "too few arguments: expected %d, found %d", num_params, pos_idx)
                break
            }
            ok = false
        }
    }
    if ok {
        c.out.call_plans[v] = Call_Plan{
            evals           = evals[:],
            defaults        = defaults[:],
            variadic_param  = var_idx,
            variadic_spread = variadic_spread,
            variadic_elems  = variadic_elems[:],
            c_var_args      = c_var_args[:],
        }
    }

    switch len(pt.results) {
    case 0:
        return {mode = .No_Value}
    case 1:
        return {mode = .Value, type = pt.results[0]}
    }
    return {mode = .Value, type = types.tuple(&c.out.table, pt.results)}
}

// Converts an argument for C varargs to its type after the C default promotions:
// integers smaller than 32 bits to s32, f32 to f64, untyped integers to s32 when they fit, else s64.
@(private)
convert_c_vararg :: proc(c: ^Checker, x: ^Operand, n: ^ast.Node) -> bool {
    if !use_as_value(c, x, n) || !check_no_copy(c, x, n) || is_bad(x^) {
        return false
    }
    u := types.underlying(x.type)
    target: ^types.Type
    #partial switch u.kind {
    case .Untyped_Int:
        target = types.t_s64
        if value, is_int := x.value.(i128); is_int && value >= i128(min(i32)) && value <= i128(max(i32)) {
            target = types.t_s32
        }
    case .Untyped_Float:
        target = types.t_f64
    case .Untyped_Null:
        target = types.pointer_to(&c.out.table, types.t_void)
    case .Int, .Enum:
        base := u.kind == .Enum ? u.elem : u
        target = base.size < 4 ? types.t_s32 : base
    case .Float:
        target = types.t_f64
    case .Pointer:
        target = x.type
    case .Proc:
        if !u.c_call {
            error(c, n.span, "cannot pass a Seam procedure to C; its type needs #c_call")
            return false
        }
        target = x.type
    case .Bool, .Untyped_Bool:
        error(c, n.span, "cannot pass bool to a C variadic parameter; use cast(s32)")
        return false
    case .String, .Untyped_String:
        error(c, n.span, "cannot pass a string to a C variadic parameter; pass a *u8 such as 's.Data'")
        return false
    case:
        error(c, n.span, "cannot pass %s to a C variadic parameter", type_name(x.type))
        return false
    }
    if types.is_untyped(x.type) {
        return convert(c, x, target, n)
    }
    if target != x.type {
        if x.mode == .Const {
            set_const(c, x, n, x.value, target)
        } else {
            set_convert(c, n, target)
            x.mode = .Value
            x.type = target
        }
    }
    return true
}

@(private)
check_variadic_spread :: proc(c: ^Checker, sp: ^ast.Spread, var_elem_t: ^types.Type) -> bool {
    x := check_expr(c, sp.expr, nil)
    if !use_as_value(c, &x, sp.expr) || is_bad(x) {
        return false
    }
    xu := types.underlying(x.type)
    #partial switch xu.kind {
    case .Slice, .Dynamic_Array, .Array:
        if xu.elem != var_elem_t {
            mismatch(c, sp.expr.span, x.type, types.slice_of(&c.out.table, var_elem_t))
            return false
        }
        return true
    }
    error(c, sp.span, "cannot spread %s into variadic parameter '..%s'; expected a slice or array", type_name(x.type), type_name(var_elem_t))
    return false
}

@(private)
check_call_arg_fallback :: proc(c: ^Checker, arg: ^ast.Node) {
    #partial switch a in arg.derived {
    case ^ast.Field_Value:
        check_expr(c, a.value, nil)
    case ^ast.Spread:
        check_expr(c, a.expr, nil)
    case:
        check_expr(c, arg, nil)
    }
}

@(private)
find_param_index :: proc(fields: []^ast.Field, name: string) -> int {
    for f, i in fields {
        if f.name != nil && f.name.name == name {
            return i
        }
    }
    return -1
}

// Resolves a constant procedure expression (proc literal, proc constant, or module proc) to its Proc_Lit.
@(private)
resolve_const_proc_lit :: proc(c: ^Checker, n: ^ast.Node) -> ^ast.Proc_Lit {
    cur := n
    for cur != nil {
        #partial switch v in cur.derived {
        case ^ast.Paren:
            cur = v.expr
            continue
        case ^ast.Ifx:
            if v.is_static {
                if taken, ok := c.out.static_ifs[v]; ok {
                    cur = taken ? v.then_expr : v.else_expr
                    continue
                }
            }
            return nil
        case ^ast.Proc_Lit:
            return v
        case ^ast.Ident:
            e := c.out.uses[v]
            return e != nil && e.kind == .Proc ? e.proc_lit : nil
        case ^ast.Selector:
            e := c.out.module_selectors[v]
            return e != nil && e.kind == .Proc ? e.proc_lit : nil
        case ^ast.Directive:
            if v.name == "procedure_of_call" {
                return c.out.proc_of_call[v]
            }
        }
        return nil
    }
    return nil
}

// The parameters of a called procedure constant or literal, for default values and named arguments.
@(private)
proc_fields :: proc(c: ^Checker, callee: ^ast.Node) -> []^ast.Field {
    lit := resolve_const_proc_lit(c, callee)
    if lit == nil {
        return nil
    }
    return lit.type.params
}

// print(format, values): each % in the constant format takes one value.
// \% becomes ESCAPED_PERCENT (0x10) during unescaping and writes a literal %.
// @Incomplete: the format must be a constant until variadic ..Any exists.
@(private)
check_print :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    if len(v.args) == 0 {
        error(c, v.span, "print needs a format string")
        return invalid()
    }
    ok     := true
    format := v.args[0]
    f      := check_expr(c, format, types.t_string)
    if f.mode != .Invalid {
        if f.mode != .Const || !(f.type.kind == .String || f.type.kind == .Untyped_String) {
            not_supported(c, format, "a format that is not a constant string")
            ok = false
        } else {
            convert(c, &f, types.t_string, format)
        }
    } else {
        ok = false
    }

    values := v.args[1:]
    for arg in values {
        x := check_expr(c, arg, nil)
        if !use_as_value(c, &x, arg) || is_bad(x) {
            ok = false
            continue
        }
        finalize(c, &x, arg)
        #partial switch types.underlying(x.type).kind {
        case .Int, .Float, .Bool, .String, .Enum, .Pointer:
            if types.is_type_value(x.type) {
                error(c, arg.span, "print cannot print a value of type %s", type_name(x.type))
                ok = false
            }
        case .Relative_Ptr:
            if x.mode != .Var && x.mode != .Const {
                error(c, arg.span, "a relative pointer must be in memory to resolve its address")
                ok = false
            }
        case:
            error(c, arg.span, "print cannot print a value of type %s", type_name(x.type))
            ok = false
        }
    }
    if !ok {
        return invalid()
    }

    count := 0
    text  := f.value.(string)
    for i := 0; i < len(text); i += 1 {
        if text[i] == '%' {
            count += 1
        }
    }
    if count != len(values) {
        error(c, format.span, "the format has %d '%%' but %d values follow", count, len(values))
        return invalid()
    }
    return {mode = .No_Value}
}

@(private)
check_assert :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    if len(v.args) != 1 && len(v.args) != 2 {
        error(c, v.span, "'assert' expects 1 or 2 arguments, found %d", len(v.args))
        for arg in v.args {
            check_expr(c, arg, nil)
        }
        return invalid()
    }
    check_cond(c, v.args[0])
    if len(v.args) == 2 {
        msg := check_expr(c, v.args[1], types.t_string)
        convert(c, &msg, types.t_string, v.args[1])
    }
    return {mode = .No_Value}
}

// #compiles(expr): true when expr type checks without errors.
@(private)
check_compiles :: proc(c: ^Checker, d: ^ast.Directive) -> Operand {
    if len(d.args) != 1 {
        error(c, d.span, "'#compiles' takes one expression")
        return invalid()
    }
    trial := begin_trial(c, nil)
    op    := check_expr(c, d.args[0], nil)
    ok, _ := end_trial(c, trial)
    if c.yielded {
        // A name that is not resolved yet: the answer is not known.
        return invalid()
    }
    return {mode = .Const, type = types.t_bool, value = ok && op.mode != .Invalid}
}

// compilerReport(message: string, loc := #caller_location)
@(private)
check_compiler_report :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    if !in_compile_time_code(c) {
        error(c, v.span, "'compilerReport' is a #compile_time procedure. Only #run code and other #compile_time procedures can use it")
    }
    if len(v.args) != 1 && len(v.args) != 2 {
        error(c, v.span, "'compilerReport' expects 1 or 2 arguments, found %d", len(v.args))
        for arg in v.args {
            check_expr(c, arg, nil)
        }
        return invalid()
    }
    types_of := [2]^types.Type{types.t_string, c.out.table.t_source_code_location}
    for arg, i in v.args {
        op := check_expr(c, arg, types_of[i])
        convert(c, &op, types_of[i], arg)
    }
    return {mode = .No_Value}
}

@(private)
check_move :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    if len(v.args) != 1 {
        error(c, v.span, "'move' expects 1 argument, found %d", len(v.args))
        for arg in v.args {
            check_expr(c, arg, nil)
        }
        return invalid()
    }
    arg := v.args[0]
    x   := check_expr(c, arg, nil)
    if is_bad(x) {
        return invalid()
    }
    if x.mode != .Var {
        error(c, arg.span, "'move' requires an addressable variable")
        return invalid()
    }
    return {mode = .Value, type = x.type}
}

@(private)
check_dyn_array_ptr_arg :: proc(c: ^Checker, arg: ^ast.Node, name: string) -> (^types.Type, bool) {
    x := check_expr(c, arg, nil)
    if !use_as_value(c, &x, arg) || is_bad(x) {
        return nil, false
    }
    xu := types.underlying(x.type)
    if xu.kind != .Pointer || types.underlying(xu.elem).kind != .Dynamic_Array {
        error(c, arg.span, "'%s' expects a pointer to a dynamic array (*[..] T), found %s", name, type_name(x.type))
        return nil, false
    }
    return types.underlying(xu.elem), true
}

@(private)
check_array_add :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    if len(v.args) != 1 && len(v.args) != 2 {
        error(c, v.span, "'arrayAdd' expects 1 or 2 arguments, found %d", len(v.args))
        for arg in v.args {
            check_expr(c, arg, nil)
        }
        return invalid()
    }
    arr_t, ok := check_dyn_array_ptr_arg(c, v.args[0], "arrayAdd")
    if !ok {
        if len(v.args) == 2 {
            check_expr(c, v.args[1], nil)
        }
        return invalid()
    }
    if !use_array_proc(c, v, "growArray", &c.out.grow_array) {
        return invalid()
    }
    if len(v.args) == 1 {
        return {mode = .Value, type = types.pointer_to(&c.out.table, arr_t.elem)}
    }
    elem := check_expr(c, v.args[1], arr_t.elem)
    convert(c, &elem, arr_t.elem, v.args[1])
    return {mode = .No_Value}
}

@(private)
check_array_reserve :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    if len(v.args) != 2 {
        error(c, v.span, "'arrayReserve' expects 2 arguments, found %d", len(v.args))
        for arg in v.args {
            check_expr(c, arg, nil)
        }
        return invalid()
    }
    _, ok  := check_dyn_array_ptr_arg(c, v.args[0], "arrayReserve")
    cap_op := check_expr(c, v.args[1], types.t_s64)
    if use_as_value(c, &cap_op, v.args[1]) && !is_bad(cap_op) {
        if !types.is_integer(cap_op.type) {
            error(c, v.args[1].span, "capacity must be an integer, found %s", type_name(cap_op.type))
        } else if types.is_untyped(cap_op.type) {
            convert(c, &cap_op, types.t_s64, v.args[1])
        }
    }
    if !ok || !use_array_proc(c, v, "growArray", &c.out.grow_array) {
        return invalid()
    }
    return {mode = .No_Value}
}

@(private)
check_array_free_or_reset :: proc(c: ^Checker, v: ^ast.Call, name: string) -> Operand {
    if len(v.args) != 1 {
        error(c, v.span, "'%s' expects 1 argument, found %d", name, len(v.args))
        for arg in v.args {
            check_expr(c, arg, nil)
        }
        return invalid()
    }
    _, ok := check_dyn_array_ptr_arg(c, v.args[0], name)
    if !ok || (name == "arrayFree" && !use_array_proc(c, v, "freeArray", &c.out.free_array)) {
        return invalid()
    }
    return {mode = .No_Value}
}

// A dynamic array built-in that allocates calls the procedure name of the Memory module with the
// context. Records its literal in lit. False when the checker waits or on an error.
@(private)
use_array_proc :: proc(c: ^Checker, v: ^ast.Call, name: string, lit: ^^ast.Proc_Lit) -> bool {
    check_call_has_context(c, v)
    e := memory_entity(c, name, v.span)
    if e == nil {
        return false
    }
    if e.kind != .Proc || e.proc_lit == nil {
        error(c, v.span, "'%s' of the Memory module is not a procedure", name)
        return false
    }
    lit^ = e.proc_lit
    return true
}

// The resolved top-level entity name of the Memory module, for code that the compiler generates.
// Nil when the checker waits or on an error at span.
@(private)
memory_entity :: proc(c: ^Checker, name: string, span: source.Span) -> ^Entity {
    if c.memory_mod == nil {
        error(c, span, "this needs '%s' of the Memory module, which is not loaded", name)
        return nil
    }
    e := c.memory_mod.export_scope.entities[name]
    if e == nil {
        error(c, span, "the Memory module has no '%s'", name)
        return nil
    }
    if e.state != .Resolved {
        if !c.final_pass {
            yield_entity(c, e)
        }
        return nil
    }
    return e
}

@(private)
check_array_pop :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    if len(v.args) != 1 {
        error(c, v.span, "'arrayPop' expects 1 argument, found %d", len(v.args))
        for arg in v.args {
            check_expr(c, arg, nil)
        }
        return invalid()
    }
    arr_t, ok := check_dyn_array_ptr_arg(c, v.args[0], "arrayPop")
    if !ok {
        return invalid()
    }
    return {mode = .Value, type = arr_t.elem}
}

// type_info(T): the read-only *Type_Info of T.
@(private)
check_type_info :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    if len(v.args) != 1 {
        error(c, v.span, "'typeInfo' expects 1 argument, found %d", len(v.args))
        return invalid()
    }
    // An interface or an interface instance.
    #partial switch a in v.args[0].derived {
    case ^ast.Ident, ^ast.Selector, ^ast.Directive:
        if d, is_dir := a.(^ast.Directive); is_dir && d.name != "interface" {
            break
        }
        op := check_expr(c, v.args[0], nil)
        if c.yielded || op.mode == .Invalid {
            return invalid()
        }
        if op.mode == .Interface {
            if !complete_interface_info(c, op.iface, v.args[0].span) {
                return invalid()
            }
            c.out.interface_infos[v.args[0]] = {iface = op.iface.info}
            return {mode = .Value, type = types.pointer_to(&c.out.table, c.out.table.t_ti_interface)}
        }
        if op.mode == .Module {
            if op.mod.iface == nil {
                error(c, v.args[0].span, "'typeInfo' takes a type, an interface or an interface instance; '%s' is a module", op.mod.name)
                return invalid()
            }
            info, ok := instance_info_of(c, op.mod)
            if !ok {
                return invalid()
            }
            c.out.interface_infos[v.args[0]] = {instance = info}
            return {mode = .Value, type = types.pointer_to(&c.out.table, c.out.table.t_ti_iface_instance)}
        }
    }
    t := check_type(c, v.args[0])
    if c.yielded || t.kind == .Invalid || !check_opaque_use(c, t, v.args[0].span) {
        return invalid()
    }
    if !types.underlying(t).complete {
        if !c.final_pass {
            yield_type_complete(c, types.underlying(t))
            return invalid()
        }
        error(c, v.args[0].span, "cannot take typeInfo of incomplete type %s", type_name(t))
        return invalid()
    }
    return {mode = .Value, type = types.pointer_to(&c.out.table, c.out.table.t_type_info)}
}

@(private)
check_size_or_align_of :: proc(c: ^Checker, v: ^ast.Call, is_align: bool) -> Operand {
    name := is_align ? "alignOf" : "sizeOf"
    if len(v.args) != 1 {
        error(c, v.span, "'%s' expects 1 argument, found %d", name, len(v.args))
        return invalid()
    }
    t := check_type(c, v.args[0])
    if c.yielded || t.kind == .Invalid || !check_opaque_use(c, t, v.args[0].span) {
        return invalid()
    }
    tu := types.underlying(t)
    if !tu.complete {
        if !c.final_pass {
            yield_type_complete(c, tu)
            return invalid()
        }
        error(c, v.args[0].span, "cannot take %s of incomplete type %s", name, type_name(t))
        return invalid()
    }
    val := is_align ? i128(max(tu.align, 1)) : i128(tu.size)
    return {mode = .Const, type = types.t_untyped_int, value = val}
}

@(private)
check_offset_of :: proc(c: ^Checker, v: ^ast.Call) -> Operand {
    if len(v.args) != 2 {
        error(c, v.span, "'offsetOf' expects 2 arguments, found %d", len(v.args))
        return invalid()
    }
    t := check_type(c, v.args[0])
    if c.yielded || t.kind == .Invalid || !check_opaque_use(c, t, v.args[0].span) {
        return invalid()
    }
    tu := types.underlying(t)
    if tu.kind != .Struct && tu.kind != .Union {
        error(c, v.args[0].span, "'offsetOf' expects a struct or union type, found %s", type_name(t))
        return invalid()
    }
    if !tu.complete {
        if !c.final_pass {
            yield_type_complete(c, tu)
            return invalid()
        }
        error(c, v.args[0].span, "cannot take offsetOf on incomplete type %s", type_name(t))
        return invalid()
    }
    field, is_ident := v.args[1].derived.(^ast.Ident)
    if !is_ident {
        error(c, v.args[1].span, "'offsetOf' expects a field name")
        return invalid()
    }
    path, _, found := lookup_struct_field(tu, field.name)
    if !found {
        error(c, field.span, "%s has no field '%s'", type_name(t), field.name)
        return invalid()
    }
    total := 0
    cur   := tu
    for step in path {
        if step.deref {
            error(c, field.span, "cannot take offsetOf field '%s' through a 'using' pointer", field.name)
            return invalid()
        }
        if step.bit_size > 0 {
            error(c, field.span, "cannot take offsetOf the '#bits' field '%s'", field.name)
            return invalid()
        }
        total += cur.fields[step.index].offset
        cur = types.underlying(cur.fields[step.index].type)
    }
    return {mode = .Const, type = types.t_untyped_int, value = i128(total)}
}

// True when t can act as the trailing ok/error value for or_return, or_else, or_break and errdefer.
// bool uses false as error; enum, int, pointer and string use non-zero/non-empty as error.
@(private)
is_error_type :: proc(t: ^types.Type) -> bool {
    if t == nil {
        return false
    }
    u := types.underlying(t)
    #partial switch u.kind {
    case .Bool, .Enum, .Int, .Pointer, .String:
        return true
    }
    return false
}

@(private)
check_or_branch :: proc(c: ^Checker, v: ^ast.Or_Branch) -> Operand {
    is_ret := v.kind == .Or_Return
    op_str := is_ret ? "or_return" : "or_break"

    proc_err_t: ^types.Type
    ctx_ok := true
    if is_ret {
        if c.defer_depth > 0 {
            error(c, v.span, "'or_return' is not allowed in a defer")
            ctx_ok = false
        }
        if c.proc_info == nil || len(c.proc_info.type.results) == 0 || !is_error_type(c.proc_info.type.results[len(c.proc_info.type.results) - 1]) {
            error(c, v.span, "'or_return' requires a procedure whose last return value is a bool or error type")
            ctx_ok = false
        } else {
            proc_err_t = c.proc_info.type.results[len(c.proc_info.type.results) - 1]
        }
    } else {
        if c.loop_depth == 0 {
            error(c, v.span, "'or_break' is outside of a loop")
            ctx_ok = false
        }
    }

    x := check_expr(c, v.expr, proc_err_t)
    if c.yielded || x.mode == .Invalid {
        return invalid()
    }
    if x.mode != .Value && x.mode != .Var && x.mode != .Const {
        use_as_value(c, &x, v.expr)
        return invalid()
    }
    if x.type.kind == .Invalid {
        return invalid()
    }

    if x.type.kind == .Tuple {
        n     := len(x.type.results)
        err_t := x.type.results[n - 1]
        if !is_error_type(err_t) {
            error(c, v.span, "'%s' expects a trailing bool or error value, found %s", op_str, type_name(err_t))
            return invalid()
        }
        if !ctx_ok {
            return invalid()
        }
        if is_ret {
            err_is_bool  := types.underlying(err_t).kind == .Bool
            proc_is_bool := types.underlying(proc_err_t).kind == .Bool
            if err_is_bool != proc_is_bool || !types.can_convert_implicit(err_t, proc_err_t) {
                mismatch(c, v.span, err_t, proc_err_t)
                return invalid()
            }
        }
        vals := x.type.results[:n - 1]
        if len(vals) == 1 {
            return {mode = .Value, type = vals[0]}
        }
        return {mode = .Value, type = types.tuple(&c.out.table, vals)}
    }

    // Single error value: strips it, leaving No_Value.
    if types.is_untyped(x.type) {
        if is_ret && proc_err_t != nil {
            if !convert(c, &x, proc_err_t, v.expr) {
                return invalid()
            }
        } else if x.type.kind == .Untyped_Null {
            error(c, v.expr.span, "'null' needs a pointer type here")
            return invalid()
        } else {
            finalize(c, &x, v.expr)
        }
    }
    if !is_error_type(x.type) {
        error(c, v.span, "'%s' expects a bool or error value, found %s", op_str, type_name(x.type))
        return invalid()
    }
    if !ctx_ok {
        return invalid()
    }
    if is_ret {
        err_is_bool  := types.underlying(x.type).kind == .Bool
        proc_is_bool := types.underlying(proc_err_t).kind == .Bool
        if err_is_bool != proc_is_bool || !types.can_convert_implicit(x.type, proc_err_t) {
            mismatch(c, v.span, x.type, proc_err_t)
            return invalid()
        }
    }
    return {mode = .No_Value}
}

@(private)
check_or_else :: proc(c: ^Checker, v: ^ast.Or_Else) -> Operand {
    x := check_expr(c, v.expr, nil)
    if c.yielded {
        return invalid()
    }
    if x.mode == .Invalid || x.type.kind == .Invalid {
        check_expr(c, v.fallback, nil)
        return invalid()
    }
    if x.type.kind != .Tuple || len(x.type.results) != 2 || !is_error_type(x.type.results[1]) {
        error(c, v.expr.span, "'or_else' expects an expression returning (T, bool) or (T, error), found %s", type_name(x.type))
        check_expr(c, v.fallback, nil)
        return invalid()
    }
    val_t := x.type.results[0]
    fb    := check_expr(c, v.fallback, val_t)
    if c.yielded {
        return invalid()
    }
    convert(c, &fb, val_t, v.fallback)
    return {mode = .Value, type = val_t}
}

@(private)
check_index :: proc(c: ^Checker, v: ^ast.Index) -> Operand {
    if b, is_binary := v.index.derived.(^ast.Binary); is_binary && (b.op == .Dot_Dot_Lt || b.op == .Dot_Dot_Eq) {
        return check_slice_expr(c, v, b)
    }
    want_addr := c.index_addr == v
    x         := check_expr(c, v.expr, nil)
    i         := check_expr(c, v.index, nil)
    if !use_as_value(c, &x, v.expr) | !use_as_value(c, &i, v.index) || is_bad(x) || is_bad(i) {
        return invalid()
    }
    if op, handled := check_index_operator(c, v, x, i, want_addr); handled {
        return op
    }
    if !types.is_integer(i.type) {
        error(c, v.index.span, "the index must be an integer, found %s", type_name(i.type))
        return invalid()
    }
    if types.is_untyped(i.type) && !convert(c, &i, types.t_s64, v.index) {
        return invalid()
    }

    t  := x.type
    tu := types.underlying(t)
    #partial switch tu.kind {
    case .Array:
        if i.mode == .Const {
            index := i.value.(i128)
            if index < 0 || index >= i128(tu.len) {
                error(c, v.index.span, "the index %v is out of range 0..<%d", index, tu.len)
                return invalid()
            }
        }
        return {mode = x.mode == .Var ? .Var : .Value, type = tu.elem}
    case .Slice, .Dynamic_Array:
        return {mode = .Var, type = tu.elem}
    case .String, .Untyped_String:
        if x.mode == .Const && types.is_untyped(t) {
            finalize(c, &x, v.expr)
        }
        return {mode = .Value, type = types.t_u8}
    }
    error(c, v.expr.span, "cannot index a value of type %s", type_name(t))
    return invalid()
}

@(private)
check_slice_expr :: proc(c: ^Checker, v: ^ast.Index, b: ^ast.Binary) -> Operand {
    defer note_change(c, v.expr)
    x  := check_expr(c, v.expr, nil)
    lo := check_expr(c, b.left, types.t_s64)
    hi := check_expr(c, b.right, types.t_s64)
    if !use_as_value(c, &x, v.expr) | !use_as_value(c, &lo, b.left) | !use_as_value(c, &hi, b.right) || is_bad(x) || is_bad(lo) || is_bad(hi) {
        return invalid()
    }
    if !types.is_integer(lo.type) {
        error(c, b.left.span, "the slice start must be an integer, found %s", type_name(lo.type))
        return invalid()
    }
    if !types.is_integer(hi.type) {
        error(c, b.right.span, "the slice end must be an integer, found %s", type_name(hi.type))
        return invalid()
    }
    if types.is_untyped(lo.type) && !convert(c, &lo, types.t_s64, b.left) {
        return invalid()
    }
    if types.is_untyped(hi.type) && !convert(c, &hi, types.t_s64, b.right) {
        return invalid()
    }
    inclusive := b.op == .Dot_Dot_Eq

    t  := x.type
    tu := types.underlying(t)
    #partial switch tu.kind {
    case .Array:
        if lo.mode == .Const && hi.mode == .Const {
            lv, hv := lo.value.(i128), hi.value.(i128)
            bad := lv < 0 || lv > hv || (inclusive ? hv >= i128(tu.len) : hv > i128(tu.len))
            if bad {
                error(c, b.span, "the slice range %v%s%v is out of range 0..<%d", lv, inclusive ? "..=" : "..<", hv, tu.len)
                return invalid()
            }
        }
        return {mode = .Value, type = types.slice_of(&c.out.table, tu.elem)}
    case .Slice, .Dynamic_Array:
        return {mode = .Value, type = types.slice_of(&c.out.table, tu.elem)}
    case .String, .Untyped_String:
        if x.mode == .Const && types.is_untyped(t) {
            finalize(c, &x, v.expr)
        }
        return {mode = .Value, type = types.t_string}
    case .Pointer:
        if types.is_type_value(t) {
            break
        }
        if tu.elem == types.t_void {
            error(c, v.expr.span, "cannot slice *void")
            return invalid()
        }
        return {mode = .Value, type = types.slice_of(&c.out.table, tu.elem)}
    }
    error(c, v.expr.span, "cannot slice a value of type %s", type_name(t))
    return invalid()
}

@(private)
check_selector :: proc(c: ^Checker, v: ^ast.Selector) -> Operand {
    field, is_ident := v.field.derived.(^ast.Ident)
    if !is_ident {
        not_supported(c, v.field, "this kind of field name")
        return invalid()
    }
    saved_base := c.selector_base
    c.selector_base = v.expr
    x := check_expr(c, v.expr, nil)
    c.selector_base = saved_base
    if x.mode == .Invalid {
        return invalid()
    }
    if x.type == types.t_caller_scope {
        return check_caller_scope_member(c, v, field)
    }
    if x.mode == .Module {
        e, ok := x.mod.export_scope.entities[field.name]
        if !ok {
            if can_wait_for_module_member(c, x.mod) {
                yield_module_member(c, x.mod, field.name)
                return invalid()
            }
            error(c, field.span, "module '%s' has no exported member '%s'", x.mod.name, field.name)
            return invalid()
        }
        if is_overloadable(e) && x.mod.open_producers > 0 && !c.final_pass && !c.producers_blocked {
            yield_module_member(c, x.mod, field.name)
            return invalid()
        }
        c.out.uses[field] = e
        op := entity_operand(c, e, field)
        c.out.module_selectors[v] = c.out.uses[field]
        return op
    }
    if x.mode == .Type {
        if types.underlying(x.type).kind == .Enum {
            return enum_member(c, x.type, field)
        }
        error(c, v.span, "%s has no member '%s'", type_name(x.type), field.name)
        return invalid()
    }
    if !use_as_value(c, &x, v.expr) || is_bad(x) {
        return invalid()
    }

    t    := x.type
    tu   := types.underlying(t)
    mode := x.mode == .Var ? Mode.Var : Mode.Value
    // One pointer level is dereferenced: p.x for p: *S, *U, ~S or ~U.
    if tu.kind == .Pointer && types.is_record(tu.elem) {
        t = tu.elem
        tu = types.underlying(t)
        mode = .Var
    } else if tu.kind == .Relative_Ptr && types.is_record(tu.elem) {
        if x.mode != .Var {
            error(c, v.expr.span, "a relative pointer must be in memory to resolve its address")
            return invalid()
        }
        t = tu.elem
        tu = types.underlying(t)
        mode = .Var
    }
    #partial switch tu.kind {
    case .Struct, .Union:
        if !check_opaque_use(c, tu, v.span) {
            return invalid()
        }
        if !tu.complete {
            if !c.final_pass {
                yield_type_complete(c, tu)
                return invalid()
            }
            return invalid()
        }
        if path, ft, found := lookup_struct_field(tu, field.name); found {
            c.out.selector_paths[v] = path
            for step in path {
                if step.deref {
                    mode = .Var
                    break
                }
            }
            return {mode = mode, type = ft}
        }
    case .String, .Untyped_String, .Slice, .Dynamic_Array:
        if x.mode == .Const && t.kind == .Untyped_String && field.name == "Count" {
            return {mode = .Const, type = types.t_untyped_int, value = i128(len(x.value.(string)))}
        }
        if x.mode == .Const {
            finalize(c, &x, v.expr)
            mode = .Value
        }
        if tu.kind == .String || tu.kind == .Untyped_String {
            mode = .Value
        }
        switch field.name {
        case "Count":
            return {mode = mode, type = types.t_s64}
        case "Data":
            elem := (tu.kind == .Slice || tu.kind == .Dynamic_Array) ? tu.elem : types.t_u8
            return {mode = mode, type = types.pointer_to(&c.out.table, elem)}
        case "Allocated":
            if tu.kind == .Dynamic_Array {
                return {mode = mode, type = types.t_s64}
            }
        case "Allocator":
            if tu.kind == .Dynamic_Array {
                e := memory_entity(c, "Allocator", v.span)
                if e == nil || e.kind != .Type {
                    return invalid()
                }
                return {mode = mode, type = e.type}
            }
        }
    case .Array:
        switch field.name {
        case "Count":
            if may_have_side_effects(c, v.expr) {
                return {mode = .Value, type = types.t_s64}
            }
            return {mode = .Const, type = types.t_untyped_int, value = i128(tu.len)}
        case "Data":
            if x.mode == .Var {
                note_change(c, v.expr)
                return {mode = .Value, type = types.pointer_to(&c.out.table, tu.elem)}
            }
            error(c, v.span, "'.data' needs an array in a variable")
            return invalid()
        }
    }
    error(c, field.span, "%s has no field '%s'", type_name(t), field.name)
    return invalid()
}

// True when evaluating n may run a call, trap, or depend on a pointer dereference.
@(private)
may_have_side_effects :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    if n == nil {
        return false
    }
    if _, is_const := c.out.values[n]; is_const {
        return false
    }
    if _, is_op := c.out.operator_calls[n]; is_op {
        return true
    }
    #partial switch v in n.derived {
    case ^ast.Basic_Lit:
        return false
    case ^ast.Ident:
        if e, ok := c.out.uses[v]; ok && e.kind == .Field_Alias {
            if e.using_base_deref {
                return true
            }
            for step in e.using_steps {
                if step.deref {
                    return true
                }
            }
        }
        return false
    case ^ast.Paren:
        return may_have_side_effects(c, v.expr)
    case ^ast.Selector:
        if _, is_mod := c.out.module_selectors[v]; is_mod {
            return false
        }
        if base := c.out.expr_types[v.expr]; base != nil && base.kind == .Pointer {
            return true
        }
        if path, ok := c.out.selector_paths[v]; ok {
            for step in path {
                if step.deref {
                    return true
                }
            }
        }
        return may_have_side_effects(c, v.expr)
    case ^ast.Compound_Lit:
        for elem in v.elems {
            e := elem
            if fv, named := elem.derived.(^ast.Field_Value); named {
                e = fv.value
            }
            if may_have_side_effects(c, e) {
                return true
            }
        }
        return false
    case ^ast.Ifx:
        if v.is_static {
            if taken, ok := c.out.static_ifs[v]; ok {
                return may_have_side_effects(c, taken ? v.then_expr : v.else_expr)
            }
            return false
        }
        return may_have_side_effects(c, v.cond) || may_have_side_effects(c, v.then_expr) || may_have_side_effects(c, v.else_expr)
    case ^ast.Cast:
        return may_have_side_effects(c, v.expr)
    case ^ast.Unary:
        return may_have_side_effects(c, v.expr)
    case ^ast.Binary:
        #partial switch v.op {
        case .Slash, .Percent, .Shl, .Shr:
            return true
        }
        return may_have_side_effects(c, v.left) || may_have_side_effects(c, v.right)
    }
    return true
}

@(private)
enum_member :: proc(c: ^Checker, t: ^types.Type, name: ^ast.Ident) -> Operand {
    tu := types.underlying(t)
    for m in tu.members {
        if m.name == name.name {
            return {mode = .Const, type = t, value = m.value}
        }
    }
    error(c, name.span, "%s has no member '%s'", type_name(t), name.name)
    return invalid()
}

@(private)
check_compound :: proc(c: ^Checker, v: ^ast.Compound_Lit, expected: ^types.Type) -> Operand {
    t: ^types.Type
    if v.type != nil {
        t = check_type(c, v.type)
    } else {
        t = expected
    }
    if t == nil {
        if v.is_array && len(v.elems) > 0 {
            return infer_array_lit(c, v)
        }
        error(c, v.span, "the type of the literal is not known: write T.%s...%s", v.is_array ? "[" : "{", v.is_array ? "]" : "}")
        check_elems(c, v.elems)
        return invalid()
    }
    if t.kind == .Invalid || !check_opaque_use(c, t, v.span) {
        check_elems(c, v.elems)
        return invalid()
    }
    tu := types.underlying(t)

    if v.is_array {
        if tu.kind != .Array {
            error(c, v.span, "an array literal .[...] needs an array type, found %s", type_name(t))
            check_elems(c, v.elems)
            return invalid()
        }
        if len(v.elems) > tu.len {
            error(c, v.span, "too many elements: %s has %d", type_name(t), tu.len)
        }
        for elem in v.elems {
            if _, named := elem.derived.(^ast.Field_Value); named {
                not_supported(c, elem, "a named array element")
                continue
            }
            x := check_expr(c, elem, tu.elem)
            convert(c, &x, tu.elem, elem)
        }
        return {mode = .Value, type = t}
    }

    if !types.is_record(tu) {
        error(c, v.span, "a literal %s needs a struct type, found %s", ".{...}", type_name(t))
        check_elems(c, v.elems)
        return invalid()
    }
    if !tu.complete {
        if !c.final_pass {
            yield_type_complete(c, tu)
            return invalid()
        }
        return invalid()
    }
    named := len(v.elems) > 0
    if named {
        _, named = v.elems[0].derived.(^ast.Field_Value)
    }
    if tu.kind == .Union && len(v.elems) > 0 && !named {
        error(c, v.span, "a union literal needs named fields: write %s.{{ field = value }}", type_name(t))
        check_elems(c, v.elems)
        return invalid()
    }
    if !named && len(v.elems) > len(tu.fields) {
        error(c, v.span, "too many values: %s has %d fields", type_name(t), len(tu.fields))
    }
    seen          := make([dynamic][]Field_Step, context.temp_allocator)
    union_top_idx := -1
    for elem, i in v.elems {
        fv, is_named := elem.derived.(^ast.Field_Value)
        if is_named != named {
            error(c, elem.span, "use names for all values or for none")
            continue
        }
        if !named {
            if i < len(tu.fields) {
                x := check_expr(c, elem, tu.fields[i].type)
                convert(c, &x, tu.fields[i].type, elem)
            }
            continue
        }
        name            := fv.name.derived.(^ast.Ident)
        path, ft, found := lookup_struct_field(tu, name.name)
        if !found {
            error(c, name.span, "%s has no field '%s'", type_name(t), name.name)
            check_expr(c, fv.value, nil)
            continue
        }
        has_deref := false
        for step in path {
            if step.deref {
                has_deref = true
                break
            }
        }
        if has_deref {
            error(c, name.span, "cannot initialize field '%s' through a 'using' pointer in a struct literal", name.name)
            check_expr(c, fv.value, nil)
            continue
        }
        if tu.kind == .Union {
            if union_top_idx < 0 {
                union_top_idx = path[0].index
            } else if path[0].index != union_top_idx {
                error(c, name.span, "cannot initialize more than one field of union %s", type_name(t))
                check_expr(c, fv.value, nil)
                continue
            }
        }
        for prev in seen {
            if paths_overlap(prev, path) {
                error(c, name.span, "the field '%s' has a value already", name.name)
                break
            }
        }
        append(&seen, path)
        c.out.compound_paths[fv] = path
        x := check_expr(c, fv.value, ft)
        convert(c, &x, ft, fv.value)
    }
    return {mode = .Value, type = t}
}

// .[a, b, c] without a type: the first element gives the element type.
@(private)
infer_array_lit :: proc(c: ^Checker, v: ^ast.Compound_Lit) -> Operand {
    first := check_expr(c, v.elems[0], nil)
    if !use_as_value(c, &first, v.elems[0]) || !check_no_copy(c, &first, v.elems[0]) || is_bad(first) {
        check_elems(c, v.elems[1:])
        return invalid()
    }
    finalize(c, &first, v.elems[0])
    elem := first.type
    for e in v.elems[1:] {
        x := check_expr(c, e, elem)
        convert(c, &x, elem, e)
    }
    return {mode = .Value, type = types.array_of(&c.out.table, elem, len(v.elems))}
}

@(private)
check_elems :: proc(c: ^Checker, elems: []^ast.Node) {
    for e in elems {
        if fv, ok := e.derived.(^ast.Field_Value); ok {
            check_expr(c, fv.value, nil)
        } else {
            check_expr(c, e, nil)
        }
    }
}

@(private)
check_ifx :: proc(c: ^Checker, v: ^ast.Ifx, expected: ^types.Type) -> Operand {
    if v.is_static {
        taken, ok := check_static_cond(c, v.cond)
        if !ok {
            return invalid()
        }
        c.out.static_ifs[v] = taken
        chosen := taken ? v.then_expr : v.else_expr
        return check_expr(c, chosen, expected)
    }
    if sw, is_switch := v.cond.derived.(^ast.Switch); is_switch {
        return check_switch_ifx(c, v, sw, expected)
    }
    if v.then_expr == nil {
        x, y := check_pair(c, v.cond, v.else_expr, expected)
        if !unify(c, &x, &y, v.cond, v.else_expr, v) {
            return invalid()
        }
        if types.is_untyped(x.type) {
            target := expected if expected != nil else types.default_type(x.type)
            if !convert(c, &x, target, v.cond) | !convert(c, &y, target, v.else_expr) {
                return invalid()
            }
        }
        if !is_truthy_type(x.type) {
            error(c, v.cond.span, "'ifx' cannot test %s for zero, null or empty", type_name(x.type))
            return invalid()
        }
        if !c.yielded {
            if v.hint != .None {
                c.out.branch_hints[v] = v.hint
            } else if expr_always_calls_cold(c, v.else_expr) {
                c.out.branch_hints[v] = .Likely
            }
        }
        return {mode = .Value, type = x.type}
    }
    check_cond(c, v.cond)
    x, y := check_pair(c, v.then_expr, v.else_expr, expected)
    if !unify(c, &x, &y, v.then_expr, v.else_expr, v) {
        return invalid()
    }
    if !check_no_copy(c, &x, v.then_expr) | !check_no_copy(c, &y, v.else_expr) {
        return invalid()
    }
    if types.is_untyped(x.type) {
        target := expected if expected != nil else types.default_type(x.type)
        if !convert(c, &x, target, v.then_expr) | !convert(c, &y, target, v.else_expr) {
            return invalid()
        }
    }
    if !c.yielded {
        check_ifx_warnings(c, v)
        if v.hint != .None {
            c.out.branch_hints[v] = v.hint
        } else {
            then_cold := expr_always_calls_cold(c, v.then_expr)
            else_cold := expr_always_calls_cold(c, v.else_expr)
            if then_cold && !else_cold {
                c.out.branch_hints[v] = .Unlikely
            } else if !then_cold && else_cold {
                c.out.branch_hints[v] = .Likely
            }
        }
    }
    return {mode = .Value, type = x.type}
}

@(private)
is_truthy_type :: proc(t: ^types.Type) -> bool {
    if types.is_type_value(t) {
        return false
    }
    #partial switch types.underlying(t).kind {
    case .Bool, .Int, .Float, .Pointer, .Relative_Ptr, .Proc, .Enum, .String, .Slice, .Dynamic_Array, .Untyped_Bool, .Untyped_Int, .Untyped_Float, .Untyped_String, .Untyped_Null:
        return true
    }
    return false
}

@(private)
merge_types :: proc(c: ^Checker, a, b: ^types.Type, span: source.Span) -> (^types.Type, bool) {
    if a == b {
        return a, true
    }
    au, bu := types.is_untyped(a), types.is_untyped(b)
    switch {
    case au && bu:
        if types.is_numeric(a) && types.is_numeric(b) {
            return types.t_untyped_float, true
        }
    case au:
        return b, true
    case bu:
        return a, true
    case types.can_convert_implicit(a, b):
        return b, true
    case types.can_convert_implicit(b, a):
        return a, true
    }
    error(c, span, "mismatched types %s and %s", type_name(a), type_name(b))
    return nil, false
}

@(private)
check_switch_ifx :: proc(c: ^Checker, v: ^ast.Ifx, sw: ^ast.Switch, expected: ^types.Type) -> Operand {
    check_switch_header(c, sw, is_expr = true)
    n := len(sw.cases)
    if n == 0 {
        return invalid()
    }

    exprs := make([]^ast.Node, n, context.temp_allocator)
    ops   := make([]Operand, n, context.temp_allocator)
    done  := make([]bool, n, context.temp_allocator)

    for clause, i in sw.cases {
        if len(clause.body) == 0 {
            error(c, clause.span, "a case in 'ifx' must produce a value")
            done[i] = true
            ops[i] = invalid()
            continue
        }
        last := clause.body[len(clause.body) - 1]
        if es, is_es := last.derived.(^ast.Expr_Stmt); is_es {
            exprs[i] = es.expr
        } else {
            open_scope(c)
            check_stmt_list(c, clause.body)
            close_scope(c)
            error(c, last.span, "the last statement of a case in 'ifx' must be an expression")
            done[i] = true
            ops[i] = invalid()
        }
    }

    hint := expected
    for clause, i in sw.cases {
        if done[i] {
            continue
        }
        if hint == nil && len(clause.body) == 1 && needs_hint(exprs[i]) {
            continue
        }
        open_scope(c)
        check_stmt_list(c, clause.body[:len(clause.body) - 1])
        ops[i] = check_expr(c, exprs[i], hint)
        close_scope(c)
        done[i] = true
        if hint == nil {
            hint = typed_hint(ops[i], nil)
        }
    }
    for clause, i in sw.cases {
        if done[i] {
            continue
        }
        open_scope(c)
        check_stmt_list(c, clause.body[:len(clause.body) - 1])
        ops[i] = check_expr(c, exprs[i], hint)
        close_scope(c)
    }

    common: ^types.Type
    all_ok := true
    for _, i in sw.cases {
        if exprs[i] == nil {
            all_ok = false
            continue
        }
        if !use_as_value(c, &ops[i], exprs[i]) || is_bad(ops[i]) {
            all_ok = false
            continue
        }
        if common == nil {
            common = ops[i].type
            continue
        }
        next_t, ok := merge_types(c, common, ops[i].type, exprs[i].span)
        if !ok {
            all_ok = false
            continue
        }
        common = next_t
    }
    if !all_ok || common == nil {
        return invalid()
    }
    if types.is_untyped(common) {
        common = expected if expected != nil else types.default_type(common)
    }
    for _, i in sw.cases {
        if !convert(c, &ops[i], common, exprs[i]) {
            all_ok = false
        }
    }
    if !all_ok {
        return invalid()
    }
    if !c.yielded {
        for clause in sw.cases {
            if clause.hint != .None {
                c.out.branch_hints[clause] = clause.hint
            } else if stmts_always_call_cold(c, clause.body) {
                c.out.branch_hints[clause] = .Unlikely
            }
        }
    }
    return {mode = .Value, type = common}
}

@(private)
check_array_type :: proc(c: ^Checker, v: ^ast.Array_Type) -> Operand {
    elem := check_type(c, v.elem)
    if elem.kind == .Invalid || !check_opaque_use(c, elem, v.elem.span) {
        return invalid()
    }
    if v.is_dynamic {
        return {mode = .Type, type = types.dyn_array_of(&c.out.table, elem)}
    }
    if v.len == nil {
        return {mode = .Type, type = types.slice_of(&c.out.table, elem)}
    }
    n := check_expr(c, v.len, nil)
    if n.mode == .Invalid {
        return invalid()
    }
    if n.mode != .Const || !types.is_integer(n.type) {
        error(c, v.len.span, "the array length must be a constant integer")
        return invalid()
    }
    count := n.value.(i128)
    if count < 0 || count > i128(max(int)) {
        error(c, v.len.span, "the array length %v is out of range", count)
        return invalid()
    }
    if !elem.complete {
        if !is_active_type(c, elem) && !c.final_pass {
            yield_type_complete(c, elem)
            return invalid()
        }
        error(c, v.elem.span, "the %s %s contains itself", elem.kind == .Union ? "union" : "struct", type_name(elem))
        return invalid()
    }
    return {mode = .Type, type = types.array_of(&c.out.table, elem, int(count))}
}

@(private)
check_relative_ptr_type :: proc(c: ^Checker, v: ^ast.Relative_Ptr_Type) -> Operand {
    off := check_type(c, v.offset_type)
    if c.yielded {
        return invalid()
    }
    elem := check_type(c, v.elem)
    if c.yielded || off.kind == .Invalid || elem.kind == .Invalid {
        return invalid()
    }
    if off.kind != .Int || !off.signed {
        error(c, v.offset_type.span, "relative pointer offset type must be a signed integer, found %s", type_name(off))
        return invalid()
    }
    return {mode = .Type, type = types.relative_pointer_to(&c.out.table, elem, off)}
}

@(private)
is_active_type :: proc(c: ^Checker, t: ^types.Type) -> bool {
    for active in c.active_types {
        if active == t {
            return true
        }
    }
    return false
}

@(private)
Pending_Field_Default :: struct {
    index: int,
    expr:  ^ast.Node,
}

@(private)
is_const_default_expr :: proc(c: ^Checker, n: ^ast.Node, op: Operand) -> bool {
    if op.mode == .Invalid || op.mode == .Const || op.mode == .Type {
        return true
    }
    return is_const_default_node(c, n)
}

@(private)
is_const_default_node :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    if n == nil {
        return false
    }
    if n in c.out.values || n in c.out.type_values {
        return true
    }
    #partial switch v in n.derived {
    case ^ast.Paren:
        return is_const_default_node(c, v.expr)
    case ^ast.Ifx:
        if v.is_static {
            if taken, ok := c.out.static_ifs[v]; ok {
                return is_const_default_node(c, taken ? v.then_expr : v.else_expr)
            }
        }
        return false
    case ^ast.Proc_Lit:
        return true
    case ^ast.Ident:
        // A constant with #run data is not a constant value.
        e := c.out.uses[v]
        return e != nil && ((e.kind == .Const && e.run == nil) || e.kind == .Proc)
    case ^ast.Selector:
        e := c.out.module_selectors[v]
        return e != nil && ((e.kind == .Const && e.run == nil) || e.kind == .Proc)
    case ^ast.Compound_Lit:
        for elem in v.elems {
            val := elem
            if fv, named := elem.derived.(^ast.Field_Value); named {
                val = fv.value
            }
            if !is_const_default_node(c, val) {
                return false
            }
        }
        return true
    }
    return false
}

// True when n is a struct, union or array value made only of constants: a compound literal
// or the name of such a constant.
@(private)
is_aggregate_const :: proc(c: ^Checker, n: ^ast.Node, t: ^types.Type) -> bool {
    #partial switch types.underlying(t).kind {
    case .Struct, .Union, .Array:
        return is_const_default_node(c, n)
    }
    return false
}

// A struct or union declaration. e is the declared name; its type stub is set before the
// fields are checked, so a field can point to it and waiters can resolve *S / *U.
@(private)
check_struct_type :: proc(c: ^Checker, v: ^ast.Struct_Type, e: ^Entity) -> ^types.Type {
    if len(v.poly_params) > 0 {
        not_supported(c, v, "a polymorphic struct")
        return types.t_invalid
    }
    no_copy, c_layout := false, false
    for d in v.directives {
        switch {
        case d.name == "no_copy":
            no_copy = true
        case d.name == "c_layout" && v.is_union:
            emit_warning(c, .C_Layout_Union, d.span, "'#c_layout' has no effect on a union: a union already has the C layout")
        case d.name == "c_layout":
            c_layout = true
        case d.name == "opaque":
            error(c, d.span, "'#opaque' is only allowed on a member of an interface file (.smi): 'Name :: struct #opaque;'")
            return types.t_invalid
        case:
            not_supported(c, d, "#%s", d.name)
            return types.t_invalid
        }
    }
    if !v.has_body {
        not_supported(c, v, "a struct without a body")
        return types.t_invalid
    }
    t: ^types.Type
    if e != nil && e.type != nil {
        t = e.type
    } else {
        name := e != nil ? e.name : ""
        t = v.is_union ? types.new_union(&c.out.table, name) : types.new_struct(&c.out.table, name)
        t.symbol_name = nominal_symbol_name(c.module, name)
        record_type_instance(c, t, c.module)
        t.no_copy = no_copy
        t.file = c.file
        t.span = e != nil ? e.span : v.span
        if e != nil {
            t.is_file_private = e.is_file_private
            e.kind = .Type
            e.type = t
            wake_entity_waiters(c, e)
        }
    }

    append(&c.active_types, t)
    defer pop(&c.active_types)

    fields     := make([dynamic]types.Field)
    defaults   := make([dynamic]Pending_Field_Default, context.temp_allocator)
    used_names := make(map[string]bool, context.temp_allocator)
    check_struct_members(c, v.members, &fields, &defaults, &used_names, v.is_union, c_layout)
    if c.yielded {
        return types.t_invalid
    }
    if v.is_union {
        types.set_union_fields(t, fields[:])
    } else {
        types.set_fields(t, fields[:])
    }
    for def in defaults {
        c.out.field_defaults[{t, def.index}] = def.expr
    }
    wake_type_waiters(c, t)
    return t
}

@(private)
check_distinct_type :: proc(c: ^Checker, v: ^ast.Directive, name: string) -> ^types.Type {
    base := check_type(c, v.operand)
    if c.yielded || base.kind == .Invalid {
        return types.t_invalid
    }
    u := types.underlying(base)
    if !u.complete {
        if !is_active_type(c, u) && !c.final_pass {
            yield_type_complete(c, u)
            return types.t_invalid
        }
        error(c, v.operand.span, "the %s %s contains itself", u.kind == .Union ? "union" : "struct", type_name(u))
        return types.t_invalid
    }
    if u.kind == .Void {
        error(c, v.operand.span, "cannot make a distinct type from void")
        return types.t_invalid
    }
    dt := types.new_distinct(&c.out.table, name, base)
    dt.symbol_name = nominal_symbol_name(c.module, name)
    record_type_instance(c, dt, c.module)
    dt.file = c.file
    dt.span = v.span
    return dt
}

@(private)
incomplete_using_target :: proc(t: ^types.Type) -> ^types.Type {
    u := types.underlying(t)
    if u == nil {
        return nil
    }
    if (u.kind == .Struct || u.kind == .Union) && !u.complete {
        return u
    }
    if u.kind == .Pointer && u.elem != nil {
        eu := types.underlying(u.elem)
        if (eu.kind == .Struct || eu.kind == .Union) && !eu.complete {
            return eu
        }
    }
    return nil
}

@(private)
is_using_target_type :: proc(t: ^types.Type) -> bool {
    _, _, ok := unwrap_using_struct(t)
    return ok
}

// Unwraps S, U, *S or *U for `using`. Returns the record type and whether a pointer is dereferenced.
@(private)
unwrap_using_struct :: proc(t: ^types.Type) -> (s: ^types.Type, deref: bool, ok: bool) {
    u := types.underlying(t)
    if u == nil {
        return nil, false, false
    }
    if (u.kind == .Struct || u.kind == .Union) && u.complete {
        return u, false, true
    }
    if u.kind == .Pointer && u.elem != nil {
        eu := types.underlying(u.elem)
        if (eu.kind == .Struct || eu.kind == .Union) && eu.complete {
            return eu, true, true
        }
    }
    return nil, false, false
}

@(private)
lookup_struct_field :: proc(s: ^types.Type, name: string, allocator := context.allocator) -> ([]Field_Step, ^types.Type, bool) {
    for f, i in s.fields {
        if f.name == name {
            path := make([]Field_Step, 1, allocator)
            path[0] = {index = i, type = f.type, bit_offset = f.bit_offset, bit_size = f.bit_size}
            return path, f.type, true
        }
    }
    for f, i in s.fields {
        if !f.is_using {
            continue
        }
        sub, deref, ok := unwrap_using_struct(f.type)
        if !ok {
            continue
        }
        if sub_path, ft, found := lookup_struct_field(sub, name, context.temp_allocator); found {
            full := make([]Field_Step, 1 + len(sub_path), allocator)
            full[0] = {index = i, type = f.type, deref = deref}
            copy(full[1:], sub_path)
            return full, ft, true
        }
    }
    return nil, nil, false
}

@(private)
paths_overlap :: proc(a, b: []Field_Step) -> bool {
    n := min(len(a), len(b))
    for i in 0 ..< n {
        if a[i].index != b[i].index {
            return false
        }
    }
    return true
}

@(private)
collect_using_names :: proc(c: ^Checker, s: ^types.Type, used_names: ^map[string]bool, span: source.Span) {
    for f in s.fields {
        if f.name != "" {
            if used_names[f.name] {
                error(c, span, "field '%s' from 'using' collides with another field", f.name)
            } else {
                used_names[f.name] = true
            }
        }
        if f.is_using {
            if sub, _, ok := unwrap_using_struct(f.type); ok {
                collect_using_names(c, sub, used_names, span)
            }
        }
    }
}

@(private)
validate_using_type :: proc(c: ^Checker, ft: ^types.Type, span: source.Span) -> ^types.Type {
    if types.is_record(ft) && !ft.complete {
        if !is_active_type(c, ft) && !c.final_pass {
            yield_type_complete(c, ft)
            return types.t_invalid
        }
        error(c, span, "the %s %s contains itself", ft.kind == .Union ? "union" : "struct", type_name(ft))
        return types.t_invalid
    }
    if ft.kind == .Pointer && ft.elem != nil && types.is_record(ft.elem) && !ft.elem.complete {
        if !is_active_type(c, ft.elem) && !c.final_pass {
            yield_type_complete(c, ft.elem)
            return types.t_invalid
        }
        error(c, span, "cannot 'using' incomplete %s %s", ft.elem.kind == .Union ? "union" : "struct", type_name(ft.elem))
        return types.t_invalid
    }
    if ft.kind != .Invalid && !is_using_target_type(ft) {
        error(c, span, "'using' requires a struct or pointer to struct, found %s", type_name(ft))
        return types.t_invalid
    }
    return ft
}

@(private)
check_using_field_type :: proc(c: ^Checker, type_node: ^ast.Node) -> ^types.Type {
    ft := check_type(c, type_node)
    if c.yielded {
        return types.t_invalid
    }
    return validate_using_type(c, ft, type_node.span)
}

@(private)
validate_field_type :: proc(c: ^Checker, ft: ^types.Type, span: source.Span) -> ^types.Type {
    if types.is_record(ft) && !ft.complete {
        if !is_active_type(c, ft) && !c.final_pass {
            yield_type_complete(c, ft)
            return types.t_invalid
        }
        error(c, span, "the %s %s contains itself", ft.kind == .Union ? "union" : "struct", type_name(ft))
        return types.t_invalid
    }
    if ft.kind == .Void {
        error(c, span, "a field cannot have the type void")
        return types.t_invalid
    }
    return ft
}

@(private)
check_field_default :: proc(c: ^Checker, val_node: ^ast.Node, declared: ^types.Type, is_using: bool) -> (ft: ^types.Type, ok: bool) {
    op := check_expr(c, val_node, declared)
    if c.yielded {
        return types.t_invalid, false
    }
    if declared != nil {
        if !convert(c, &op, declared, val_node) {
            return declared, false
        }
        if !is_const_default_expr(c, val_node, op) {
            error(c, val_node.span, "a default value for a field must be a constant")
            return declared, false
        }
        return declared, true
    }
    if !use_as_value(c, &op, val_node) || is_bad(op) {
        return types.t_invalid, false
    }
    if op.type.kind == .Untyped_Null {
        error(c, val_node.span, "'null' needs a type")
        return types.t_invalid, false
    }
    finalize(c, &op, val_node)
    inferred := is_using ? validate_using_type(c, op.type, val_node.span) : validate_field_type(c, op.type, val_node.span)
    if c.yielded {
        return types.t_invalid, false
    }
    if !is_const_default_expr(c, val_node, op) {
        error(c, val_node.span, "a default value for a field must be a constant")
        return inferred, false
    }
    return inferred, inferred.kind != .Invalid
}

@(private)
check_struct_using :: proc(c: ^Checker, u: ^ast.Using, fields: ^[dynamic]types.Field, defaults: ^[dynamic]Pending_Field_Default, used_names: ^map[string]bool, is_union: bool) {
    #partial switch s in u.stmt.derived {
    case ^ast.Decl:
        if s.is_constant {
            error(c, u.span, "a %s field cannot be a constant", is_union ? "union" : "struct")
            return
        }
        if len(s.directives) > 0 {
            not_supported(c, s.directives[0], "this directive")
        }
        if len(s.values) > 0 && is_union {
            error(c, s.values[0].span, "a union field cannot have a default value")
        } else if len(s.values) > 0 && len(s.values) != len(s.names) {
            error(c, s.span, "%d names but %d values", len(s.names), len(s.values))
        }
        declared: ^types.Type
        if s.type != nil {
            declared = check_using_field_type(c, s.type)
            if c.yielded {
                return
            }
        }
        for name_node, idx in s.names {
            name, ok := name_node.derived.(^ast.Ident)
            if !ok {
                not_supported(c, name_node, "this kind of name")
                continue
            }
            ft      := declared
            has_def := false
            def_node: ^ast.Node
            if !is_union && idx < len(s.values) {
                def_node = s.values[idx]
                inferred, def_ok := check_field_default(c, def_node, declared, is_using = true)
                if c.yielded {
                    return
                }
                ft = inferred
                has_def = def_ok
            } else if ft == nil {
                error(c, name.span, "'%s' needs a type or a value", name.name)
                ft = types.t_invalid
            }
            if used_names[name.name] {
                error(c, name.span, "the field '%s' is declared more than once", name.name)
            } else {
                used_names[name.name] = true
            }
            if sub, _, sub_ok := unwrap_using_struct(ft); sub_ok {
                collect_using_names(c, sub, used_names, name.span)
            }
            field_idx := len(fields)
            append(fields, types.Field{name = name.name, type = ft, is_using = true, has_default = has_def, file = c.file, span = name.span})
            if has_def {
                append(defaults, Pending_Field_Default{index = field_idx, expr = def_node})
            }
        }
    case ^ast.Expr_Stmt:
        ft := check_using_field_type(c, s.expr)
        if c.yielded {
            return
        }
        if sub, _, sub_ok := unwrap_using_struct(ft); sub_ok {
            collect_using_names(c, sub, used_names, s.expr.span)
        }
        append(fields, types.Field{name = "", type = ft, is_using = true, file = c.file, span = s.expr.span})
    case:
        error(c, u.span, "expected a field declaration after 'using'")
    }
}

@(private)
check_struct_members :: proc(c: ^Checker, members: []^ast.Node, fields: ^[dynamic]types.Field, defaults: ^[dynamic]Pending_Field_Default, used_names: ^map[string]bool, is_union: bool, c_layout := false) {
    saved_file := c.file
    defer c.file = saved_file
    for m in members {
        if c.yielded {
            return
        }
        c.file = saved_file
        if len(c.out.node_files) > 0 {
            if f := c.out.node_files[m]; f != nil {
                c.file = f
            }
        }
        if es, is_es := m.derived.(^ast.Expr_Stmt); is_es {
            if dir, is_dir := es.expr.derived.(^ast.Directive); is_dir && dir.name == "insert" {
                if nodes, ok := insert_code(c, dir, expr = false); ok {
                    saved_origin := push_origin(c, .Insert, c.file, dir.span)
                    check_struct_members(c, nodes, fields, defaults, used_names, is_union, c_layout)
                    c.origin = saved_origin
                }
                continue
            }
        }
        if s, is_if := m.derived.(^ast.If); is_if && s.is_static {
            if _, is_switch := s.cond.derived.(^ast.Switch); is_switch {
                not_supported(c, s, "a static switch")
                continue
            }
            if taken, ok := check_static_cond(c, s.cond); ok {
                c.out.static_ifs[s] = taken
                branch := taken ? s.body : s.else_stmt
                if branch != nil {
                    if b, is_block := branch.derived.(^ast.Block); is_block {
                        check_struct_members(c, b.stmts, fields, defaults, used_names, is_union, c_layout)
                    } else {
                        check_struct_members(c, {branch}, fields, defaults, used_names, is_union, c_layout)
                    }
                }
            }
            continue
        }
        if u, is_using := m.derived.(^ast.Using); is_using {
            check_struct_using(c, u, fields, defaults, used_names, is_union)
            continue
        }
        d, is_decl := m.derived.(^ast.Decl)
        if !is_decl || d.is_constant {
            if _, is_bad_node := m.derived.(^ast.Bad); !is_bad_node {
                not_supported(c, m, "this %s member", is_union ? "union" : "struct")
            }
            continue
        }
        bits_dir: ^ast.Directive
        for dir in d.directives {
            if dir.name == "thread_local" {
                error(c, dir.span, "'#thread_local' is only allowed on a global variable, not on a %s member", is_union ? "union" : "struct")
            } else if dir.name != "bits" {
                not_supported(c, dir, "this directive")
            } else if bits_dir != nil {
                error(c, dir.span, "the field already has '#bits'")
            } else {
                bits_dir = dir
            }
        }
        if len(d.values) > 0 && is_union {
            error(c, d.values[0].span, "a union field cannot have a default value")
        } else if len(d.values) > 0 && len(d.values) != len(d.names) {
            error(c, d.span, "%d names but %d values", len(d.names), len(d.values))
        }
        declared: ^types.Type
        if d.type != nil {
            ft := check_type(c, d.type)
            if c.yielded {
                return
            }
            check_opaque_use(c, ft, d.type.span)
            declared = validate_field_type(c, ft, d.type.span)
            if c.yielded {
                return
            }
        }
        bit_size := 0
        if bits_dir != nil {
            bit_size = check_bits_directive(c, bits_dir, declared, is_union, c_layout)
            if c.yielded {
                return
            }
        }
        notes := check_notes(c, decl_note_nodes(d, nil))
        if c.yielded {
            return
        }
        for name_node, idx in d.names {
            name, ok := name_node.derived.(^ast.Ident)
            if !ok {
                not_supported(c, name_node, "this kind of name")
                continue
            }
            ft      := declared
            has_def := false
            def_node: ^ast.Node
            if !is_union && idx < len(d.values) {
                def_node = d.values[idx]
                inferred, def_ok := check_field_default(c, def_node, declared, is_using = false)
                if c.yielded {
                    return
                }
                ft = inferred
                has_def = def_ok
            } else if ft == nil {
                error(c, name.span, "'%s' needs a type or a value", name.name)
                ft = types.t_invalid
            }
            if used_names[name.name] {
                error(c, name.span, "the field '%s' is declared more than once", name.name)
            } else {
                used_names[name.name] = true
            }
            field_idx := len(fields)
            append(fields, types.Field{name = name.name, type = ft, has_default = has_def, bit_size = bit_size, notes = notes, file = c.file, span = name.span})
            if has_def {
                append(defaults, Pending_Field_Default{index = field_idx, expr = def_node})
            }
        }
    }
}

// The N of '#bits N' on a field of type t, or 0 after an error.
@(private)
check_bits_directive :: proc(c: ^Checker, d: ^ast.Directive, t: ^types.Type, is_union, c_layout: bool) -> int {
    if is_union {
        error(c, d.span, "a union field cannot have '#bits'")
        return 0
    }
    if !c_layout {
        error(c, d.span, "'#bits' is allowed only in a '#c_layout' struct")
        return 0
    }
    if t == nil {
        error(c, d.span, "a '#bits' field needs a type")
        return 0
    }
    if types.underlying(t).kind != .Int {
        if t.kind != .Invalid {
            error(c, d.span, "'#bits' needs an integer field, found %s", type_name(t))
        }
        return 0
    }
    if d.operand == nil {
        error(c, d.span, "'#bits' needs a bit count")
        return 0
    }
    n := check_expr(c, d.operand, nil)
    if c.yielded || n.mode == .Invalid {
        return 0
    }
    count, is_int := n.value.(i128)
    if n.mode != .Const || !is_int {
        error(c, d.operand.span, "the bit count must be a constant integer")
        return 0
    }
    if count < 1 || count > i128(t.size * 8) {
        error(c, d.operand.span, "the bit count must be in 1..%d for %s, found %v", t.size * 8, type_name(t), count)
        return 0
    }
    return int(count)
}

@(private)
check_enum_type :: proc(c: ^Checker, v: ^ast.Enum_Type, name: string) -> ^types.Type {
    backing := v.is_flags ? types.t_u64 : types.t_s64
    if v.backing != nil {
        backing = check_type(c, v.backing)
        if c.yielded {
            return types.t_invalid
        }
        if backing.kind != .Int {
            if backing.kind != .Invalid {
                error(c, v.backing.span, "the backing type of an enum must be an integer type, found %s", type_name(backing))
            }
            return types.t_invalid
        }
        if v.is_flags && backing.signed {
            error(c, v.backing.span, "the backing type of enum_flags must be an unsigned integer type, found %s", type_name(backing))
            return types.t_invalid
        }
    }

    _, hi := types.int_range(backing)
    // Earlier enum members are visible in later member value expressions (e.g. RW :: READ | WRITE;).
    open_scope(c)
    defer close_scope(c)

    members := make([dynamic]types.Enum_Member)
    next: i128 = v.is_flags ? 1 : 0
    next_overflow := false
    for m in v.members {
        member_name: ^ast.Ident
        value_node: ^ast.Node
        notes: []types.Note
        #partial switch s in m.derived {
        case ^ast.Expr_Stmt:
            member_name, _ = s.expr.derived.(^ast.Ident)
        case ^ast.Decl:
            if s.is_constant && len(s.names) == 1 && len(s.values) <= 1 && s.type == nil {
                member_name, _ = s.names[0].derived.(^ast.Ident)
                if len(s.values) == 1 {
                    value_node = s.values[0]
                }
                notes = check_notes(c, s.notes)
                if c.yielded {
                    return types.t_invalid
                }
            }
        case ^ast.Bad:
            continue
        }
        if member_name == nil {
            error(c, m.span, "expected an enum member: NAME; or NAME :: value;")
            continue
        }
        val: i128
        if value_node != nil {
            x := check_expr(c, value_node, backing)
            if c.yielded {
                return types.t_invalid
            }
            if x.mode == .Invalid {
                continue
            }
            if x.mode != .Const || !types.is_integer(x.type) {
                error(c, value_node.span, "the value of an enum member must be a constant integer")
                continue
            }
            if !convert(c, &x, backing, value_node) {
                continue
            }
            val = x.value.(i128)
            if v.is_flags {
                if val != 0 && (val & (val - 1)) == 0 && (next_overflow || val >= next) {
                    if val > (hi >> 1) {
                        next_overflow = true
                    } else {
                        next = val << 1
                        next_overflow = false
                    }
                }
            } else {
                if val == hi {
                    next_overflow = true
                } else {
                    next = val + 1
                    next_overflow = false
                }
            }
        } else {
            if next_overflow {
                error(c, m.span, "the constant %v does not fit in %s", v.is_flags ? hi + 1 : hi + 1, type_name(backing))
                continue
            }
            if _, ok := check_range(c, next, backing, m); !ok {
                continue
            }
            val = next
            if v.is_flags {
                if next > (hi >> 1) {
                    next_overflow = true
                } else {
                    next = next << 1
                }
            } else {
                if next == hi {
                    next_overflow = true
                } else {
                    next += 1
                }
            }
        }
        dup := false
        for prev in members {
            if prev.name == member_name.name {
                error(c, member_name.span, "the member '%s' is declared more than once", member_name.name)
                dup = true
                break
            }
        }
        append(&members, types.Enum_Member{name = member_name.name, value = val, notes = notes})
        if !dup {
            me := new(Entity)
            me.kind = .Const
            me.state = .Resolved
            me.name = member_name.name
            me.span = member_name.span
            me.file = c.file
            me.module = c.module
            me.type = backing
            me.value = val
            c.scope.entities[me.name] = me
        }
    }
    et := types.new_enum(&c.out.table, name, backing, members[:], is_flags = v.is_flags)
    et.symbol_name = nominal_symbol_name(c.module, name)
    record_type_instance(c, et, c.module)
    et.file = c.file
    et.span = v.span
    return et
}

// A call of a procedure that is not #c_call passes the context, so the caller must have one.
@(private)
check_call_has_context :: proc(c: ^Checker, v: ^ast.Call) {
    if c.proc_info != nil && !c.has_context {
        error(c, v.span, "this call needs a context, but a #c_call procedure has none; use push_context")
    }
}

@(private)
find_proc_directive :: proc(pt: ^ast.Proc_Type, name: string) -> ^ast.Directive {
    for d in pt.directives {
        if d.name == name {
            return d
        }
    }
    return nil
}

@(private)
has_proc_directive :: proc(pt: ^ast.Proc_Type, name: string) -> bool {
    return find_proc_directive(pt, name) != nil
}
