// Polymorphic structs, polymorphic procedures, call-site type inference,
// instance caching and stable instance names for IR and debug info.
package check

import "core:fmt"
import "core:strings"

import "seam:compiler/ast"
import "seam:compiler/diag"
import "seam:compiler/source"
import "seam:compiler/types"

MAX_POLY_INST_DEPTH :: 64

// A concrete compile-time argument to a polymorphic struct or procedure:
// a type (is_type == true), an interface instance (mod != nil) or a typed constant value.
Poly_Arg :: struct {
    is_type: bool,
    type:    ^types.Type,
    value:   Value,
    mod:     ^Module,
}

Poly_Struct_Param :: struct {
    name:         string,
    span:         source.Span,
    is_type:      bool,
    type:         ^types.Type, // concrete type for value params; nil when is_type or inferred from default
    default_node: ^ast.Node,
}

Poly_Struct_Instance :: struct {
    args: []Poly_Arg,
    type: ^types.Type,
}

Poly_Struct_Template :: struct {
    name:            string,
    node:            ^ast.Struct_Type,
    file:            ^source.Source_File,
    span:            source.Span,
    file_scope:      ^Scope,
    scope:           ^Scope,
    module:          ^Module,
    no_copy:         bool,
    c_layout:        bool,
    opaque:          bool, // the impl struct of a polymorphic opaque type of its interface
    is_file_private: bool,
    params:          []Poly_Struct_Param,
    instances:       [dynamic]Poly_Struct_Instance,
}

// Records which polymorphic struct template and arguments produced a concrete struct/union Type.
Poly_Struct_Origin :: struct {
    tmpl: ^Poly_Struct_Template,
    args: []Poly_Arg,
}

Poly_Proc_Instance :: struct {
    args: []Poly_Arg,
    info: ^Proc_Info,
}

Poly_Proc_Template :: struct {
    name:            string,
    lit:             ^ast.Proc_Lit,
    file:            ^source.Source_File,
    file_scope:      ^Scope,
    scope:           ^Scope,
    module:          ^Module,
    poly_names:      []string, // introduced polymorphic names in declaration order
    instances:       [dynamic]Poly_Proc_Instance,
    symbol_base:     string,      // base of the instance symbols when it differs from name (overloads and operators)
    canon_type:      ^types.Type, // the parameter types with placeholders for the polymorphic names (duplicate check)
    canon_done:      bool,
    modify:          ^ast.Directive, // #modify { }
    modify_runs:     [dynamic]^Run_Info,
    // The #modify of an interface procedure that the impl template inherits: its file and scopes.
    modify_from:     ^Poly_Proc_Template,
    // The interface names of the instance parameters '$G: X', in order. Only under intercept.
    instance_params: []string,
    is_exported:     bool,
}

@(private)
poly_arg_equal :: proc(a, b: Poly_Arg) -> bool {
    if a.is_type != b.is_type || a.type != b.type || a.mod != b.mod {
        return false
    }
    if a.is_type || a.mod != nil {
        return true
    }
    return a.value == b.value
}

@(private)
poly_args_equal :: proc(a, b: []Poly_Arg) -> bool {
    if len(a) != len(b) {
        return false
    }
    for i in 0 ..< len(a) {
        if !poly_arg_equal(a[i], b[i]) {
            return false
        }
    }
    return true
}

@(private)
sanitize_ident_chars :: proc(b: ^strings.Builder, s: string) {
    for i in 0 ..< len(s) {
        ch := s[i]
        if ('a' <= ch && ch <= 'z') || ('A' <= ch && ch <= 'Z') || ('0' <= ch && ch <= '9') || ch == '_' || ch == '.' || ch == '$' {
            strings.write_byte(b, ch)
        } else {
            strings.write_byte(b, '_')
        }
    }
}

@(private)
mangle_type :: proc(b: ^strings.Builder, t: ^types.Type) {
    if t == nil {
        strings.write_string(b, "invalid")
        return
    }
    if t.symbol_name != "" {
        strings.write_string(b, t.symbol_name)
        return
    }
    if t.name != "" {
        sanitize_ident_chars(b, t.name)
        return
    }
    #partial switch t.kind {
    case .Pointer:
        strings.write_string(b, "ptr$")
        mangle_type(b, t.elem)
    case .Relative_Ptr:
        strings.write_string(b, "rptr$")
        mangle_type(b, t.offset_type)
        strings.write_byte(b, '$')
        mangle_type(b, t.elem)
    case .Array:
        fmt.sbprintf(b, "arr%d$", t.len)
        mangle_type(b, t.elem)
    case .Slice:
        strings.write_string(b, "slice$")
        mangle_type(b, t.elem)
    case .Dynamic_Array:
        strings.write_string(b, "dyn$")
        mangle_type(b, t.elem)
    case .Tuple:
        fmt.sbprintf(b, "tuple%d", len(t.results))
        for rt in t.results {
            strings.write_byte(b, '$')
            mangle_type(b, rt)
        }
    case .Proc:
        fmt.sbprintf(b, "proc%d%s_%d", len(t.params), t.is_variadic ? "v" : "", len(t.results))
        for pt in t.params {
            strings.write_byte(b, '$')
            mangle_type(b, pt)
        }
        for rt in t.results {
            strings.write_byte(b, '$')
            mangle_type(b, rt)
        }
    case .Struct:
        strings.write_string(b, "struct")
    case .Union:
        strings.write_string(b, "union")
    case .Enum:
        strings.write_string(b, "enum")
    case .Distinct:
        strings.write_string(b, "distinct$")
        mangle_type(b, t.elem)
    case:
        fmt.sbprintf(b, "%v", t.kind)
    }
}

@(private)
mangle_poly_arg :: proc(b: ^strings.Builder, arg: Poly_Arg) {
    if arg.is_type {
        mangle_type(b, arg.type)
        return
    }
    if arg.mod != nil {
        strings.write_string(b, "inst$")
        sanitize_ident_chars(b, instance_display_name(arg.mod))
        return
    }
    switch v in arg.value {
    case i128:
        if v < 0 {
            strings.write_byte(b, 'n')
            // Format magnitude without overflowing min(i128).
            if v == min(i128) {
                strings.write_string(b, "170141183460469231731687303715884105728")
            } else {
                fmt.sbprintf(b, "%d", -v)
            }
        } else {
            fmt.sbprintf(b, "%d", v)
        }
    case f64:
        fmt.sbprintf(b, "f%016x", transmute(u64)v)
    case bool:
        strings.write_string(b, v ? "true" : "false")
    case string:
        fmt.sbprintf(b, "str%d_", len(v))
        for i in 0 ..< len(v) {
            ch := v[i]
            if ('a' <= ch && ch <= 'z') || ('A' <= ch && ch <= 'Z') || ('0' <= ch && ch <= '9') {
                strings.write_byte(b, ch)
            } else {
                fmt.sbprintf(b, "_%02x", ch)
            }
        }
    case:
        strings.write_string(b, "null")
    }
}

@(private)
display_poly_arg :: proc(b: ^strings.Builder, arg: Poly_Arg) {
    if arg.is_type {
        types.write(b, arg.type)
        return
    }
    if arg.mod != nil {
        strings.write_string(b, instance_display_name(arg.mod))
        return
    }
    switch v in arg.value {
    case i128:
        fmt.sbprintf(b, "%d", v)
    case f64:
        fmt.sbprintf(b, "%v", v)
    case bool:
        strings.write_string(b, v ? "true" : "false")
    case string:
        fmt.sbprintf(b, "%q", v)
    case:
        strings.write_string(b, "null")
    }
}

// Builds a stable IR/LLVM symbol name and a human-readable display name for an instance.
@(private)
format_instance_names :: proc(mod: ^Module, base: string, args: []Poly_Arg, allocator := context.allocator) -> (sym_name, disp_name: string) {
    sb := strings.builder_make(allocator)
    db := strings.builder_make(allocator)
    if mod != nil && !mod.is_root && mod.name != "" {
        sanitize_ident_chars(&sb, mod.name)
        strings.write_byte(&sb, '.')
        strings.write_string(&db, mod.name)
        strings.write_byte(&db, '.')
    }
    sanitize_ident_chars(&sb, base)
    strings.write_string(&db, base)

    strings.write_byte(&db, '(')
    for arg, i in args {
        strings.write_byte(&sb, '$')
        mangle_poly_arg(&sb, arg)
        if i > 0 {
            strings.write_string(&db, ", ")
        }
        display_poly_arg(&db, arg)
    }
    strings.write_byte(&db, ')')
    return strings.to_string(sb), strings.to_string(db)
}

@(private)
nominal_symbol_name :: proc(mod: ^Module, name: string, allocator := context.allocator) -> string {
    if name == "" || mod == nil || mod.is_root || mod.name == "" {
        return ""
    }
    b := strings.builder_make(allocator)
    sanitize_ident_chars(&b, mod.name)
    strings.write_byte(&b, '.')
    sanitize_ident_chars(&b, name)
    return strings.to_string(b)
}

// True when a type expression AST contains any $T node.
@(private)
ast_contains_poly :: proc(n: ^ast.Node) -> bool {
    if n == nil {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Poly:
        return true
    case ^ast.Paren:
        return ast_contains_poly(v.expr)
    case ^ast.Unary:
        return ast_contains_poly(v.expr)
    case ^ast.Binary:
        return ast_contains_poly(v.left) || ast_contains_poly(v.right)
    case ^ast.Array_Type:
        return ast_contains_poly(v.len) || ast_contains_poly(v.elem)
    case ^ast.Relative_Ptr_Type:
        return ast_contains_poly(v.offset_type) || ast_contains_poly(v.elem)
    case ^ast.Variadic_Type:
        return ast_contains_poly(v.elem)
    case ^ast.Call:
        if ast_contains_poly(v.expr) {
            return true
        }
        for arg in v.args {
            if fv, named := arg.derived.(^ast.Field_Value); named {
                if ast_contains_poly(fv.value) {
                    return true
                }
            } else if ast_contains_poly(arg) {
                return true
            }
        }
    case ^ast.Proc_Type:
        for f in v.params {
            if f.is_poly || ast_contains_poly(f.type) {
                return true
            }
        }
        for f in v.results {
            if f.is_poly || ast_contains_poly(f.type) {
                return true
            }
        }
    }
    return false
}

// True when a procedure signature introduces any polymorphic parameter ($T or $T: Type / $N: int).
@(private)
is_poly_proc_type :: proc(pt: ^ast.Proc_Type) -> bool {
    for f in pt.params {
        if f.is_poly || ast_contains_poly(f.type) {
            return true
        }
    }
    return false
}

// Collects all $Name nodes in n in left-to-right order.
@(private)
collect_poly_nodes :: proc(n: ^ast.Node, out: ^[dynamic]^ast.Poly) {
    if n == nil {
        return
    }
    #partial switch v in n.derived {
    case ^ast.Poly:
        append(out, v)
    case ^ast.Paren:
        collect_poly_nodes(v.expr, out)
    case ^ast.Unary:
        collect_poly_nodes(v.expr, out)
    case ^ast.Binary:
        collect_poly_nodes(v.left, out)
        collect_poly_nodes(v.right, out)
    case ^ast.Array_Type:
        collect_poly_nodes(v.len, out)
        collect_poly_nodes(v.elem, out)
    case ^ast.Relative_Ptr_Type:
        collect_poly_nodes(v.offset_type, out)
        collect_poly_nodes(v.elem, out)
    case ^ast.Variadic_Type:
        collect_poly_nodes(v.elem, out)
    case ^ast.Call:
        collect_poly_nodes(v.expr, out)
        for arg in v.args {
            if fv, named := arg.derived.(^ast.Field_Value); named {
                collect_poly_nodes(fv.value, out)
            } else {
                collect_poly_nodes(arg, out)
            }
        }
    case ^ast.Proc_Type:
        for f in v.params {
            collect_poly_nodes(f.type, out)
        }
        for f in v.results {
            collect_poly_nodes(f.type, out)
        }
    }
}

// Creates a polymorphic struct or union template from an ast.Struct_Type with poly_params.
@(private)
make_poly_struct_template :: proc(c: ^Checker, v: ^ast.Struct_Type, name: string) -> ^Poly_Struct_Template {
    no_copy, c_layout := false, false
    for d in v.directives {
        switch {
        case d.name == "no_copy":
            no_copy = true
        case d.name == "c_layout" && v.is_union:
            emit_warning(c, .C_Layout_Union, d.span, "'#c_layout' has no effect on a union: a union already has the C layout")
        case d.name == "c_layout":
            c_layout = true
        case:
            not_supported(c, d, "#%s", d.name)
            return nil
        }
    }
    if !v.has_body {
        not_supported(c, v, "a struct without a body")
        return nil
    }

    params := make([]Poly_Struct_Param, len(v.poly_params))
    seen   := make(map[string]bool, context.temp_allocator)
    for f, i in v.poly_params {
        if f.is_using {
            error(c, f.span, "'using' is not allowed on a polymorphic struct parameter")
        }
        if f.name == nil {
            error(c, f.span, "a polymorphic struct parameter must have a name")
            continue
        }
        if seen[f.name.name] {
            error(c, f.name.span, "polymorphic parameter '%s' is declared more than once", f.name.name)
        } else {
            seen[f.name.name] = true
        }
        spec := Poly_Struct_Param{
            name         = f.name.name,
            span         = f.name.span,
            default_node = f.default_value,
        }
        if f.type != nil {
            pt := check_type(c, f.type)
            if c.yielded {
                return nil
            }
            if pt == types.t_type {
                spec.is_type = true
            } else if pt.kind != .Invalid {
                spec.type = pt
            }
        }
        params[i] = spec
    }

    tmpl := new(Poly_Struct_Template)
    tmpl.name = name != "" ? name : (v.is_union ? "union" : "struct")
    tmpl.node = v
    tmpl.file = c.file
    tmpl.span = v.span
    tmpl.file_scope = c.file_scope
    tmpl.scope = c.scope
    tmpl.module = c.module
    tmpl.no_copy = no_copy
    tmpl.c_layout = c_layout
    tmpl.params = params
    tmpl.instances = make([dynamic]Poly_Struct_Instance)
    return tmpl
}

// Evaluates a polymorphic struct instantiation such as Typed_Buffer(s32) or Fixed_Vec(u8, 16).
@(private)
check_poly_struct_inst :: proc(c: ^Checker, call: ^ast.Call, tmpl: ^Poly_Struct_Template) -> Operand {
    if call.trailing != nil {
        not_supported(c, call.trailing, "a trailing block")
        return invalid()
    }
    num_params := len(tmpl.params)
    arg_nodes  := make([]^ast.Node, num_params, context.temp_allocator)
    filled     := make([]bool, num_params, context.temp_allocator)
    seen_named := false
    pos_idx    := 0
    ok         := true

    for arg in call.args {
        if fv, is_named := arg.derived.(^ast.Field_Value); is_named {
            seen_named = true
            name := fv.name.derived.(^ast.Ident)
            pi   := -1
            for p, idx in tmpl.params {
                if p.name == name.name {
                    pi = idx
                    break
                }
            }
            if pi < 0 {
                error(c, name.span, "polymorphic %s '%s' has no parameter '%s'", tmpl.node.is_union ? "union" : "struct", tmpl.name, name.name)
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
            filled[pi] = true
            arg_nodes[pi] = fv.value
            continue
        }
        if seen_named {
            error(c, arg.span, "a positional argument cannot follow a named argument")
            check_call_arg_fallback(c, arg)
            ok = false
            continue
        }
        if _, is_sp := arg.derived.(^ast.Spread); is_sp {
            error(c, arg.span, "cannot spread arguments into a polymorphic %s", tmpl.node.is_union ? "union" : "struct")
            check_call_arg_fallback(c, arg)
            ok = false
            continue
        }
        if pos_idx >= num_params {
            error(c, call.span, "too many arguments for '%s': expected %d, found %d", tmpl.name, num_params, len(call.args))
            check_expr(c, arg, nil)
            ok = false
            break
        }
        filled[pos_idx] = true
        arg_nodes[pos_idx] = arg
        pos_idx += 1
    }

    if !ok {
        return invalid()
    }

    // Build concrete Poly_Arg values in parameter order (evaluating defaults in template scope with earlier bindings).
    resolved   := make([]Poly_Arg, num_params)
    inst_scope := new_scope(tmpl.scope)

    for p, i in tmpl.params {
        if filled[i] {
            node        := arg_nodes[i]
            arg, arg_ok := eval_poly_param_arg(c, node, p)
            if c.yielded {
                return invalid()
            }
            if !arg_ok {
                return invalid()
            }
            resolved[i] = arg
        } else if p.default_node != nil {
            saved := c.ctx
            c.file = tmpl.file
            c.file_scope = tmpl.file_scope
            c.scope = inst_scope
            c.module = tmpl.module
            c.proc_info = nil
            c.loop_depth = 0
            c.defer_depth = 0
            def_clone   := ast.clone_node(p.default_node, hook = hygiene_hook(c))
            arg, arg_ok := eval_poly_param_arg(c, def_clone, p)
            c.ctx = saved
            if c.yielded {
                return invalid()
            }
            if !arg_ok {
                return invalid()
            }
            resolved[i] = arg
        } else {
            if seen_named {
                error(c, call.span, "missing argument for parameter '%s' of '%s'", p.name, tmpl.name)
            } else {
                error(c, call.span, "too few arguments for '%s': expected %d, found %d", tmpl.name, num_params, pos_idx)
            }
            return invalid()
        }
        bind_poly_entity(inst_scope, p.name, p.span, tmpl.file, tmpl.module, resolved[i])
    }

    inst_t := instantiate_poly_struct(c, tmpl, resolved, inst_scope, c.file, call.span)
    if c.yielded || inst_t == nil || inst_t.kind == .Invalid {
        return invalid()
    }
    return {mode = .Type, type = inst_t}
}

@(private)
eval_poly_param_arg :: proc(c: ^Checker, node: ^ast.Node, p: Poly_Struct_Param) -> (Poly_Arg, bool) {
    if p.is_type {
        t := check_type(c, node)
        if c.yielded || t.kind == .Invalid {
            return {}, false
        }
        return {is_type = true, type = t}, true
    }
    if p.type != nil {
        op := check_expr(c, node, p.type)
        if c.yielded || op.mode == .Invalid {
            return {}, false
        }
        if op.mode != .Const {
            error(c, node.span, "polymorphic argument for '%s' must be a compile-time constant", p.name)
            return {}, false
        }
        if !convert(c, &op, p.type, node) {
            return {}, false
        }
        return {is_type = false, type = op.type, value = op.value}, true
    }
    // Untyped parameter (e.g. $T := s64 or $N := 16): accepts either a type or a constant.
    op := check_expr(c, node, nil)
    if c.yielded || op.mode == .Invalid {
        return {}, false
    }
    if op.mode == .Type {
        return {is_type = true, type = op.type}, true
    }
    if op.mode == .Const {
        if op.type.kind == .Untyped_Null {
            error(c, node.span, "'null' needs a type")
            return {}, false
        }
        finalize(c, &op, node)
        return {is_type = false, type = op.type, value = op.value}, true
    }
    error(c, node.span, "polymorphic argument for '%s' must be a type or compile-time constant", p.name)
    return {}, false
}

@(private)
bind_poly_entity :: proc(scope: ^Scope, name: string, span: source.Span, file: ^source.Source_File, mod: ^Module, arg: Poly_Arg) {
    e := new(Entity)
    e.state = .Resolved
    e.name = name
    e.span = span
    e.file = file
    e.module = mod
    e.type = arg.type
    if arg.is_type {
        e.kind = .Type
    } else if arg.mod != nil {
        e.kind = .Module
        e.mod = arg.mod
        e.type = types.t_void
    } else {
        e.kind = .Const
        e.value = arg.value
    }
    scope.entities[name] = e
}

@(private)
instantiate_poly_struct :: proc(c: ^Checker, tmpl: ^Poly_Struct_Template, args: []Poly_Arg, inst_scope: ^Scope, call_file: ^source.Source_File, call_span: source.Span) -> ^types.Type {
    if !check_opaque_args(c, args, call_span) {
        return types.t_invalid
    }
    existing: ^types.Type
    for inst in tmpl.instances {
        if poly_args_equal(inst.args, args) {
            existing = inst.type
            break
        }
    }
    if existing != nil {
        if existing.complete || is_active_type(c, existing) {
            return existing
        }
        // Previously yielded while laying out fields: reuse the same stub and finish it now.
    }

    if c.poly_struct_depth >= MAX_POLY_INST_DEPTH {
        error(c, call_span, "polymorphic struct instantiation depth limit exceeded for '%s'", tmpl.name)
        return types.t_invalid
    }
    c.poly_struct_depth += 1
    defer c.poly_struct_depth -= 1

    sym_name, disp_name := format_instance_names(tmpl.module, tmpl.name, args)
    t                   := existing
    if t == nil {
        t = tmpl.node.is_union ? types.new_union(&c.out.table, disp_name) : types.new_struct(&c.out.table, disp_name)
        t.symbol_name = sym_name
        record_type_instance(c, t, tmpl.module)
        t.no_copy = tmpl.no_copy
        t.is_file_private = tmpl.is_file_private
        if tmpl.opaque {
            t.opaque_owner = tmpl.module
        }
        t.file = tmpl.file
        t.span = tmpl.span
        append(&tmpl.instances, Poly_Struct_Instance{args = args, type = t})
        c.poly_struct_origins[t] = Poly_Struct_Origin{tmpl = tmpl, args = args}
    }

    append(&c.active_types, t)
    defer pop(&c.active_types)

    saved          := c.ctx
    saved_poly_sig := c.in_poly_sig
    c.file = tmpl.file
    c.file_scope = tmpl.file_scope
    c.scope = inst_scope
    c.module = tmpl.module
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0
    c.in_poly_sig = false
    defer {
        c.ctx = saved
        c.in_poly_sig = saved_poly_sig
    }

    err_before     := c.diags.error_count
    cloned_members := ast.clone_nodes(tmpl.node.members, hook = hygiene_hook(c))
    fields         := make([dynamic]types.Field)
    defaults       := make([dynamic]Pending_Field_Default, context.temp_allocator)
    used_names     := make(map[string]bool, context.temp_allocator)
    check_struct_members(c, cloned_members, &fields, &defaults, &used_names, tmpl.node.is_union, tmpl.c_layout)
    if c.yielded {
        return types.t_invalid
    }
    if c.diags.error_count > err_before && call_file != nil {
        diag.add(c.diags, .Note, call_file, call_span, "in instantiation of '%s'", disp_name)
    }
    if tmpl.node.is_union {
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

// The interface names of the instance parameters '$G: X' of lit, for the Typechecked event. Errors
// are dropped: the calls report them. Can yield.
@(private)
template_instance_params :: proc(c: ^Checker, lit: ^ast.Proc_Lit) -> []string {
    names := make([dynamic]string)
    for f in lit.type.params {
        if !f.is_poly || f.type == nil || ast_contains_poly(f.type) {
            continue
        }
        trial           := begin_trial(c, nil)
        iface, is_iface := poly_param_interface(c, f.type)
        end_trial(c, trial)
        if c.yielded {
            delete(names)
            return nil
        }
        if is_iface {
            append(&names, iface.name)
        }
    }
    return names[:]
}

// Creates a polymorphic procedure template from an ast.Proc_Lit whose signature contains $.
@(private)
make_poly_proc_template :: proc(c: ^Checker, lit: ^ast.Proc_Lit, name: string) -> ^Poly_Proc_Template {
    pt := lit.type
    force_inline_dir: ^ast.Directive
    cold_dir: ^ast.Directive
    modify_dir: ^ast.Directive
    for d in pt.directives {
        switch d.name {
        case "no_bounds_check", "no_warnings":
        case "force_inline":
            force_inline_dir = d
        case "cold":
            cold_dir = d
        case "symmetric", "c_call", "compile_time":
        case "expand":
            check_macro_directives(c, pt)
        case "modify":
            if modify_dir != nil {
                error(c, d.span, "a procedure can have only one '#modify'")
            }
            modify_dir = d
        case "default", "optional", "required_if", "creates", "borrows", "destroys":
            if c.module == nil || c.module.iface == nil {
                not_supported(c, d, "this procedure directive")
            }
        case "foreign":
            error(c, d.span, "a #foreign procedure cannot have a body")
        case "export":
            error(c, d.span, "a polymorphic procedure cannot be #export")
        case:
            not_supported(c, d, "this procedure directive")
        }
    }
    if force_inline_dir != nil && cold_dir != nil {
        err_dir := cold_dir.span.lo > force_inline_dir.span.lo ? cold_dir : force_inline_dir
        error(c, err_dir.span, "'#force_inline' and '#cold' cannot be used together")
    }

    poly_names := make([dynamic]string)
    seen       := make(map[string]bool, context.temp_allocator)
    param_seen := make(map[string]bool, context.temp_allocator)

    for f, i in pt.params {
        if f.name == nil {
            error(c, f.span, "a procedure parameter must have a name")
        } else if param_seen[f.name.name] {
            error(c, f.name.span, "'%s' is declared more than once in this scope", f.name.name)
        } else {
            param_seen[f.name.name] = true
        }
        if f.type != nil {
            if vt, is_var := f.type.derived.(^ast.Variadic_Type); is_var {
                if vt.elem == nil {
                    not_supported(c, vt, "C variadic '..'")
                } else if i != len(pt.params) - 1 {
                    error(c, f.span, "a variadic parameter must be the last parameter")
                }
                if f.default_value != nil {
                    error(c, f.default_value.span, "a variadic parameter cannot have a default value")
                }
                if f.is_using {
                    error(c, f.span, "'using' cannot be used on a variadic parameter")
                }
                if f.is_poly {
                    error(c, f.span, "a variadic parameter cannot be a compile-time '$%s' parameter", f.name != nil ? f.name.name : "")
                }
            }
        }
        if f.is_poly {
            if f.is_using {
                error(c, f.span, "'using' cannot be used on a compile-time polymorphic parameter")
            }
            if f.name != nil {
                if seen[f.name.name] {
                    error(c, f.name.span, "polymorphic parameter '$%s' is already introduced", f.name.name)
                } else {
                    seen[f.name.name] = true
                    append(&poly_names, f.name.name)
                }
            }
        }
        nodes := make([dynamic]^ast.Poly, context.temp_allocator)
        collect_poly_nodes(f.type, &nodes)
        for pn in nodes {
            if seen[pn.name.name] {
                error(c, pn.span, "polymorphic parameter '$%s' is already introduced; write '%s' to reuse it", pn.name.name, pn.name.name)
            } else {
                seen[pn.name.name] = true
                append(&poly_names, pn.name.name)
            }
        }
    }

    for f in pt.results {
        if f.is_poly {
            error(c, f.span, "polymorphic parameter '$%s' can only be introduced in procedure parameters", f.name != nil ? f.name.name : "")
        }
        nodes := make([dynamic]^ast.Poly, context.temp_allocator)
        collect_poly_nodes(f.type, &nodes)
        for pn in nodes {
            error(c, pn.span, "polymorphic parameter '$%s' can only be introduced in procedure parameters; write '%s' to reuse it", pn.name.name, pn.name.name)
        }
    }

    tmpl := new(Poly_Proc_Template)
    tmpl.name = name != "" ? name : "lit"
    tmpl.lit = lit
    tmpl.modify = modify_dir
    tmpl.modify_runs = make([dynamic]^Run_Info)
    tmpl.file = c.file
    tmpl.file_scope = c.file_scope
    tmpl.scope = c.scope
    tmpl.module = c.module
    tmpl.poly_names = poly_names[:]
    tmpl.instances = make([dynamic]Poly_Proc_Instance)
    return tmpl
}

@(private)
is_poly_name :: proc(tmpl: ^Poly_Proc_Template, name: string) -> bool {
    for pn in tmpl.poly_names {
        if pn == name {
            return true
        }
    }
    return false
}

@(private)
Template_Arg :: struct {
    present:        bool,
    is_spread_elem: bool,
    spread_node:    ^ast.Node,
    expr:           ^ast.Node,
    checked:        bool,
    op:             Operand,
    arg_order:      int, // index in call.args for evaluation order
}

@(private)
Deferred_Untyped :: struct {
    poly_name: string,
    op:        Operand,
    node:      ^ast.Node,
}

// Typechecks a call to a polymorphic procedure: infers $T arguments, instantiates (or reuses cached),
// and checks runtime arguments against the concrete signature.
@(private)
check_poly_proc_call :: proc(c: ^Checker, v: ^ast.Call, tmpl: ^Poly_Proc_Template) -> Operand {
    if v.trailing != nil {
        not_supported(c, v.trailing, "a trailing block")
        return invalid()
    }
    if !has_proc_directive(tmpl.lit.type, "c_call") {
        check_call_has_context(c, v)
    }

    pt         := tmpl.lit.type
    num_params := len(pt.params)
    var_idx    := -1
    if num_params > 0 && pt.params[num_params - 1].type != nil {
        if _, is_var := pt.params[num_params - 1].type.derived.(^ast.Variadic_Type); is_var {
            var_idx = num_params - 1
        }
    }
    fixed_count := var_idx >= 0 ? num_params - 1 : num_params

    // Step 1: Map call arguments to template parameter indices.
    mapped       := make([]Template_Arg, num_params, context.temp_allocator)
    var_elems    := make([dynamic]^ast.Node, context.temp_allocator)
    var_elem_ops := make([dynamic]Operand, context.temp_allocator)
    var_elem_chk := make([dynamic]bool, context.temp_allocator)
    var_spread: ^ast.Node
    var_spread_op: Operand
    var_spread_chk := false
    seen_named     := false
    pos_idx        := 0
    ok             := true

    // Track evaluation order of call arguments (needed for Step 4 Call_Plan).
    Order_Item :: struct {
        kind:       Call_Arg_Kind,
        expr:       ^ast.Node,
        tmpl_param: int,
        spread_len: int,
    }
    order_items := make([dynamic]Order_Item, context.temp_allocator)

    for arg, arg_i in v.args {
        if fv, is_named := arg.derived.(^ast.Field_Value); is_named {
            seen_named = true
            name := fv.name.derived.(^ast.Ident)
            pi   := find_param_index(pt.params, name.name)
            if pi < 0 {
                error(c, name.span, "procedure '%s' has no parameter '%s'", tmpl.name, name.name)
                check_expr(c, fv.value, nil)
                ok = false
                continue
            }
            if pt.params[pi].type != nil && is_caller_context_syntax(pt.params[pi].type) {
                error(c, fv.span, "the call passes no argument for the #caller_context parameter '%s'", name.name)
                check_expr(c, fv.value, nil)
                ok = false
                continue
            }
            if mapped[pi].present {
                error(c, name.span, "parameter '%s' is specified more than once", name.name)
                check_expr(c, fv.value, nil)
                ok = false
                continue
            }
            mapped[pi].present = true
            mapped[pi].arg_order = arg_i
            if pi == var_idx {
                if sp, is_sp := fv.value.derived.(^ast.Spread); is_sp {
                    var_spread = sp.expr
                } else {
                    append(&var_elems, fv.value)
                    append(&var_elem_ops, Operand{})
                    append(&var_elem_chk, false)
                }
                continue
            }
            mapped[pi].expr = fv.value
            if !pt.params[pi].is_poly {
                append(&order_items, Order_Item{kind = .Expr, expr = fv.value, tmpl_param = pi})
            }
            continue
        }

        if seen_named {
            error(c, arg.span, "a positional argument cannot follow a named argument")
            check_call_arg_fallback(c, arg)
            ok = false
            continue
        }

        if sp, is_spread := arg.derived.(^ast.Spread); is_spread {
            if var_idx >= 0 && pos_idx == fixed_count {
                if len(var_elems) > 0 || var_spread != nil {
                    error(c, sp.span, "cannot mix spread and individual arguments for a variadic parameter")
                    check_expr(c, sp.expr, nil)
                    ok = false
                    continue
                }
                var_spread = sp.expr
                mapped[var_idx].present = true
                continue
            }
            x := check_expr(c, sp.expr, nil)
            if c.yielded {
                return invalid()
            }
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
                if pt.params[pi].is_poly {
                    error(c, sp.span, "cannot spread into compile-time parameter '$%s'", pt.params[pi].name.name)
                    ok = false
                    break
                }
                mapped[pi] = {
                    present        = true,
                    is_spread_elem = true,
                    spread_node    = sp.expr,
                    expr           = sp.expr,
                    checked        = true,
                    op             = {mode = .Value, type = xu.elem},
                    arg_order      = arg_i,
                }
            }
            append(&order_items, Order_Item{kind = .Spread_Fixed, expr = sp.expr, tmpl_param = pos_idx, spread_len = xu.len})
            pos_idx += xu.len
            continue
        }

        if var_idx >= 0 && pos_idx >= fixed_count {
            if var_spread != nil {
                error(c, arg.span, "cannot mix spread and individual arguments for a variadic parameter")
                check_expr(c, arg, nil)
                ok = false
                continue
            }
            append(&var_elems, arg)
            append(&var_elem_ops, Operand{})
            append(&var_elem_chk, false)
            mapped[var_idx].present = true
            continue
        }

        for pos_idx < fixed_count && pt.params[pos_idx].type != nil && is_caller_context_syntax(pt.params[pos_idx].type) {
            pos_idx += 1
        }
        if pos_idx >= fixed_count {
            error(c, v.span, "too many arguments: expected %d, found %d", num_params, len(v.args))
            check_expr(c, arg, nil)
            ok = false
            break
        }
        mapped[pos_idx].present = true
        mapped[pos_idx].expr = arg
        mapped[pos_idx].arg_order = arg_i
        if !pt.params[pos_idx].is_poly {
            append(&order_items, Order_Item{kind = .Expr, expr = arg, tmpl_param = pos_idx})
        }
        pos_idx += 1
    }

    if ok {
        for pi in 0 ..< fixed_count {
            if mapped[pi].present {
                continue
            }
            if pt.params[pi].default_value != nil || pt.params[pi].type != nil && is_caller_context_syntax(pt.params[pi].type) {
                continue
            }
            if seen_named && pt.params[pi].name != nil {
                error(c, v.span, "missing argument for parameter '%s'", pt.params[pi].name.name)
            } else if var_idx >= 0 {
                error(c, v.span, "too few arguments: expected at least %d, found %d", fixed_count, pos_idx)
                break
            } else {
                error(c, v.span, "too few arguments: expected %d, found %d", num_params, pos_idx)
                break
            }
            ok = false
        }
    }
    if !ok {
        return invalid()
    }

    // Step 2: Infer polymorphic bindings.
    bindings := make(map[string]Poly_Arg, context.temp_allocator)
    deferred := make([dynamic]Deferred_Untyped, context.temp_allocator)

    // Pass 2a: Explicit compile-time parameters ($T: Type, $N: int, $x: $T).
    for f, pi in pt.params {
        if !f.is_poly || !mapped[pi].present {
            continue
        }
        arg_node      := mapped[pi].expr
        is_type_param := false
        param_const_t: ^types.Type
        if f.type != nil && !ast_contains_poly(f.type) {
            saved := c.ctx
            c.file = tmpl.file
            c.file_scope = tmpl.file_scope
            c.scope = tmpl.scope
            c.module = tmpl.module
            c.proc_info = nil
            iface, is_iface := poly_param_interface(c, f.type)
            pt_t: ^types.Type
            if !is_iface && !c.yielded {
                pt_t = check_type(c, f.type)
            }
            c.ctx = saved
            if c.yielded {
                return invalid()
            }
            if is_iface {
                mod, mod_ok := check_poly_instance_arg(c, arg_node, f.name.name, iface)
                if c.yielded || !mod_ok {
                    return invalid()
                }
                bindings[f.name.name] = {mod = mod}
                continue
            }
            if pt_t == types.t_type {
                is_type_param = true
            } else if pt_t.kind != .Invalid {
                param_const_t = pt_t
            }
        }
        if is_type_param {
            t := check_type(c, arg_node)
            if c.yielded || t.kind == .Invalid {
                return invalid()
            }
            bindings[f.name.name] = {is_type = true, type = t}
        } else {
            op := check_expr(c, arg_node, param_const_t)
            if c.yielded || op.mode == .Invalid {
                return invalid()
            }
            if f.type == nil && op.mode == .Type {
                bindings[f.name.name] = {is_type = true, type = op.type}
            } else {
                if op.mode != .Const {
                    error(c, arg_node.span, "argument for compile-time parameter '$%s' must be a constant", f.name.name)
                    return invalid()
                }
                if param_const_t != nil {
                    if !convert(c, &op, param_const_t, arg_node) {
                        return invalid()
                    }
                } else {
                    if op.type.kind == .Untyped_Null {
                        error(c, arg_node.span, "'null' needs a type")
                        return invalid()
                    }
                    finalize(c, &op, arg_node)
                }
                bindings[f.name.name] = {is_type = false, type = op.type, value = op.value}
                if f.type != nil && ast_contains_poly(f.type) {
                    if !match_type_pattern(c, tmpl, f.type, op.type, &bindings, arg_node.span, report_err = true) {
                        return invalid()
                    }
                }
            }
        }
    }

    // Pass 2b: Runtime parameters whose types contain $ or reference unbound poly names.
    for pi in 0 ..< fixed_count {
        f := pt.params[pi]
        if f.is_poly || !mapped[pi].present || f.type == nil {
            continue
        }
        has_poly  := ast_contains_poly(f.type)
        uses_poly := has_poly || type_mentions_poly(f.type, tmpl)
        if !uses_poly {
            continue
        }
        arg_node := mapped[pi].expr
        // Skip hint-dependent args (like .{...}, .ENUM, xx) if this param doesn't introduce $.
        if !mapped[pi].checked && !has_poly && needs_hint(arg_node) {
            continue
        }
        if !mapped[pi].checked {
            mapped[pi].op = check_expr(c, arg_node, nil)
            mapped[pi].checked = true
            if c.yielded {
                return invalid()
            }
        }
        op := mapped[pi].op
        if !use_as_value(c, &op, arg_node) || is_bad(op) {
            mapped[pi].op = invalid()
            return invalid()
        }
        mapped[pi].op = op
        if types.is_untyped(op.type) {
            if op.type.kind == .Untyped_Null {
                if has_poly {
                    error(c, arg_node.span, "'null' cannot infer polymorphic type for parameter '%s'", f.name.name)
                    return invalid()
                }
                continue
            }
            if pn, ok_pn := direct_poly_var_name(f.type, tmpl); ok_pn {
                append(&deferred, Deferred_Untyped{poly_name = pn, op = op, node = arg_node})
                continue
            }
            // Untyped literal passed to composite pattern like *$T or [] $T: cannot match.
            if has_poly {
                error(c, arg_node.span, "cannot infer polymorphic type for parameter '%s' from %s", f.name.name, type_name(op.type))
                return invalid()
            }
            continue
        }
        if !match_type_pattern(c, tmpl, f.type, op.type, &bindings, arg_node.span, report_err = has_poly) {
            return invalid()
        }
    }

    // Pass 2b (variadic): infer from variadic spread or variadic elements if needed.
    if var_idx >= 0 {
        vt        := pt.params[var_idx].type.derived.(^ast.Variadic_Type)
        has_poly  := ast_contains_poly(vt.elem)
        uses_poly := has_poly || type_mentions_poly(vt.elem, tmpl)
        if uses_poly {
            if var_spread != nil {
                var_spread_op = check_expr(c, var_spread, nil)
                var_spread_chk = true
                if c.yielded {
                    return invalid()
                }
                if !use_as_value(c, &var_spread_op, var_spread) || is_bad(var_spread_op) {
                    return invalid()
                }
                su := types.underlying(var_spread_op.type)
                if su.kind == .Slice || su.kind == .Dynamic_Array || su.kind == .Array {
                    if !match_type_pattern(c, tmpl, vt.elem, su.elem, &bindings, var_spread.span, report_err = has_poly) {
                        return invalid()
                    }
                } else {
                    error(c, var_spread.span, "cannot spread %s into variadic parameter; expected a slice or array", type_name(var_spread_op.type))
                    return invalid()
                }
            } else {
                for elem_node, j in var_elems {
                    if !has_poly && needs_hint(elem_node) {
                        continue
                    }
                    op := check_expr(c, elem_node, nil)
                    var_elem_ops[j] = op
                    var_elem_chk[j] = true
                    if c.yielded {
                        return invalid()
                    }
                    if !use_as_value(c, &op, elem_node) || is_bad(op) {
                        var_elem_ops[j] = invalid()
                        return invalid()
                    }
                    var_elem_ops[j] = op
                    if types.is_untyped(op.type) {
                        if op.type.kind != .Untyped_Null {
                            if pn, ok_pn := direct_poly_var_name(vt.elem, tmpl); ok_pn {
                                append(&deferred, Deferred_Untyped{poly_name = pn, op = op, node = elem_node})
                            }
                        }
                        continue
                    }
                    if !match_type_pattern(c, tmpl, vt.elem, op.type, &bindings, elem_node.span, report_err = has_poly) {
                        return invalid()
                    }
                }
            }
        }
    }

    // Pass 2c: Resolve any deferred untyped arguments (e.g. max_val(1, 2) -> s64, max_val(1, 2.5) -> f32).
    for d in deferred {
        if _, already := bindings[d.poly_name]; already {
            continue
        }
        // Check all deferred entries for this same poly_name: float beats int.
        chosen := types.default_type(d.op.type)
        for other in deferred {
            if other.poly_name != d.poly_name {
                continue
            }
            if other.op.type.kind == .Untyped_Float && chosen == types.t_s64 {
                chosen = types.t_f32
            }
        }
        bindings[d.poly_name] = {is_type = true, type = chosen}
    }

    // Pass 2d: Fill any unbound poly params from default values of omitted parameters (e.g. $T: Type = s64).
    for f, pi in pt.params {
        if mapped[pi].present || f.default_value == nil {
            continue
        }
        if f.is_poly {
            if _, already := bindings[f.name.name]; already {
                continue
            }
            inst_scope := make_poly_binding_scope(tmpl, bindings)
            saved      := c.ctx
            c.file = tmpl.file
            c.file_scope = tmpl.file_scope
            c.scope = inst_scope
            c.module = tmpl.module
            c.proc_info = nil
            def_clone := ast.clone_node(f.default_value, hook = hygiene_hook(c))
            spec      := Poly_Struct_Param{name = f.name.name, span = f.name.span}
            if f.type != nil {
                pt_t := check_type(c, f.type)
                if !c.yielded {
                    if pt_t == types.t_type {
                        spec.is_type = true
                    } else if pt_t.kind != .Invalid {
                        spec.type = pt_t
                    }
                }
            }
            arg, arg_ok := eval_poly_param_arg(c, def_clone, spec)
            c.ctx = saved
            if c.yielded {
                return invalid()
            }
            if !arg_ok {
                return invalid()
            }
            bindings[f.name.name] = arg
        } else if f.type != nil && ast_contains_poly(f.type) {
            inst_scope := make_poly_binding_scope(tmpl, bindings)
            saved      := c.ctx
            c.file = tmpl.file
            c.file_scope = tmpl.file_scope
            c.scope = inst_scope
            c.module = tmpl.module
            c.proc_info = nil
            def_clone := ast.clone_node(f.default_value, hook = hygiene_hook(c))
            op        := check_expr(c, def_clone, nil)
            c.ctx = saved
            if c.yielded {
                return invalid()
            }
            if use_as_value(c, &op, def_clone) && !is_bad(op) {
                if types.is_untyped(op.type) && op.type.kind != .Untyped_Null {
                    op.type = types.default_type(op.type)
                }
                if !types.is_untyped(op.type) {
                    match_type_pattern(c, tmpl, f.type, op.type, &bindings, v.span, report_err = false)
                }
            }
        }
    }

    // Pass 2e: Build ordered concrete Poly_Arg slice in template declaration order.
    ordered_args := make([]Poly_Arg, len(tmpl.poly_names))
    for pname, i in tmpl.poly_names {
        arg, found := bindings[pname]
        if !found {
            error(c, v.span, "cannot infer polymorphic parameter '$%s' for '%s'", pname, tmpl.name)
            return invalid()
        }
        ordered_args[i] = arg
    }

    if !resolve_impl_template_member(c, tmpl) {
        return invalid()
    }
    if tmpl.modify != nil {
        modified, accepted := apply_modify(c, tmpl, ordered_args, v.span)
        if !accepted {
            return invalid()
        }
        ordered_args = modified
    }

    // Step 3: Instantiate (or hit cache for) the concrete procedure. An overload trial only checks the signature.
    conc_pt: ^types.Type
    if c.speculative > 0 {
        conc_pt = poly_instance_signature(c, tmpl, ordered_args)
        if c.yielded || conc_pt.kind != .Proc {
            return invalid()
        }
    } else {
        inst_info := instantiate_poly_proc(c, tmpl, ordered_args, c.file, v.span)
        if c.yielded || inst_info == nil {
            return invalid()
        }
        c.out.poly_calls[v] = inst_info.lit
        conc_pt = inst_info.type
    }

    // Step 4: Check runtime arguments against the concrete signature and build Call_Plan.
    runtime_idx := make([]int, num_params, context.temp_allocator)
    ri          := 0
    for f, pi in pt.params {
        if f.is_poly {
            runtime_idx[pi] = -1
        } else {
            runtime_idx[pi] = ri
            ri += 1
        }
    }

    conc_var_idx    := var_idx >= 0 ? runtime_idx[var_idx] : -1
    conc_var_elem_t := conc_var_idx >= 0 ? conc_pt.params[conc_var_idx].elem : nil
    evals           := make([dynamic]Call_Eval)
    defaults        := make([dynamic]int)
    final_var_elems := make([dynamic]^ast.Node)
    final_var_spread: ^ast.Node
    call_ok := true

    for item in order_items {
        r_pi := runtime_idx[item.tmpl_param]
        switch item.kind {
        case .Expr:
            target_t := conc_pt.params[r_pi]
            op: Operand
            if mapped[item.tmpl_param].checked {
                op = mapped[item.tmpl_param].op
            } else {
                op = check_expr(c, item.expr, target_t)
                if c.yielded {
                    return invalid()
                }
            }
            if !convert_arg(c, v, &op, target_t, item.expr) {
                call_ok = false
            }
            append(&evals, Call_Eval{kind = .Expr, expr = item.expr, param_index = r_pi})
        case .Spread_Fixed:
            elem_t := mapped[item.tmpl_param].op.type
            for k in 0 ..< item.spread_len {
                target_t := conc_pt.params[r_pi + k]
                if !types.can_convert_implicit(elem_t, target_t) {
                    mismatch(c, item.expr.span, elem_t, target_t)
                    call_ok = false
                    break
                }
            }
            append(&evals, Call_Eval{kind = .Spread_Fixed, expr = item.expr, param_index = r_pi, spread_len = item.spread_len})
        }
    }

    for pi in 0 ..< fixed_count {
        if pt.params[pi].is_poly || mapped[pi].present || pt.params[pi].default_value == nil {
            continue
        }
        append(&defaults, runtime_idx[pi])
    }

    if conc_var_idx >= 0 {
        if var_spread != nil {
            op := var_spread_chk ? var_spread_op : check_expr(c, var_spread, nil)
            if c.yielded {
                return invalid()
            }
            if use_as_value(c, &op, var_spread) && !is_bad(op) {
                su := types.underlying(op.type)
                if (su.kind == .Slice || su.kind == .Dynamic_Array || su.kind == .Array) && su.elem == conc_var_elem_t {
                    final_var_spread = var_spread
                } else if su.kind == .Slice || su.kind == .Dynamic_Array || su.kind == .Array {
                    mismatch(c, var_spread.span, op.type, types.slice_of(&c.out.table, conc_var_elem_t))
                    call_ok = false
                } else {
                    error(c, var_spread.span, "cannot spread %s into variadic parameter '..%s'; expected a slice or array", type_name(op.type), type_name(conc_var_elem_t))
                    call_ok = false
                }
            } else {
                call_ok = false
            }
        } else {
            for elem_node, j in var_elems {
                op: Operand
                if var_elem_chk[j] {
                    op = var_elem_ops[j]
                } else {
                    op = check_expr(c, elem_node, conc_var_elem_t)
                    if c.yielded {
                        return invalid()
                    }
                }
                if !convert_arg(c, v, &op, conc_var_elem_t, elem_node) {
                    call_ok = false
                }
                append(&final_var_elems, elem_node)
            }
        }
    }

    if call_ok {
        c.out.call_plans[v] = Call_Plan{
            evals           = evals[:],
            defaults        = defaults[:],
            variadic_param  = conc_var_idx,
            variadic_spread = final_var_spread,
            variadic_elems  = final_var_elems[:],
        }
    }

    switch len(conc_pt.results) {
    case 0:
        return {mode = .No_Value}
    case 1:
        return {mode = .Value, type = conc_pt.results[0]}
    }
    return {mode = .Value, type = types.tuple(&c.out.table, conc_pt.results)}
}

@(private)
make_poly_binding_scope :: proc(tmpl: ^Poly_Proc_Template, bindings: map[string]Poly_Arg) -> ^Scope {
    s := new_scope(tmpl.scope)
    for name, arg in bindings {
        bind_poly_entity(s, name, tmpl.lit.span, tmpl.file, tmpl.module, arg)
    }
    return s
}

// True when a type expression mentions any poly parameter name of tmpl (either $T or T).
@(private)
type_mentions_poly :: proc(n: ^ast.Node, tmpl: ^Poly_Proc_Template) -> bool {
    if n == nil {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Poly:
        return true
    case ^ast.Ident:
        return is_poly_name(tmpl, v.name)
    case ^ast.Paren:
        return type_mentions_poly(v.expr, tmpl)
    case ^ast.Unary:
        return type_mentions_poly(v.expr, tmpl)
    case ^ast.Binary:
        return type_mentions_poly(v.left, tmpl) || type_mentions_poly(v.right, tmpl)
    case ^ast.Array_Type:
        return type_mentions_poly(v.len, tmpl) || type_mentions_poly(v.elem, tmpl)
    case ^ast.Relative_Ptr_Type:
        return type_mentions_poly(v.offset_type, tmpl) || type_mentions_poly(v.elem, tmpl)
    case ^ast.Variadic_Type:
        return type_mentions_poly(v.elem, tmpl)
    case ^ast.Call:
        if type_mentions_poly(v.expr, tmpl) {
            return true
        }
        for arg in v.args {
            if fv, named := arg.derived.(^ast.Field_Value); named {
                if type_mentions_poly(fv.value, tmpl) {
                    return true
                }
            } else if type_mentions_poly(arg, tmpl) {
                return true
            }
        }
    case ^ast.Proc_Type:
        for f in v.params {
            if type_mentions_poly(f.type, tmpl) {
                return true
            }
        }
        for f in v.results {
            if type_mentions_poly(f.type, tmpl) {
                return true
            }
        }
    }
    return false
}

// If pattern is directly $T or T (a poly variable name of tmpl), returns its name.
@(private)
direct_poly_var_name :: proc(n: ^ast.Node, tmpl: ^Poly_Proc_Template) -> (string, bool) {
    cur := n
    for cur != nil {
        #partial switch v in cur.derived {
        case ^ast.Paren:
            cur = v.expr
        case ^ast.Poly:
            return v.name.name, true
        case ^ast.Ident:
            if is_poly_name(tmpl, v.name) {
                return v.name, true
            }
            return "", false
        case:
            return "", false
        }
    }
    return "", false
}

// Resolves a polymorphic struct template reference inside a parameter pattern (e.g. Typed_Buffer or Mod.Typed_Buffer).
@(private)
resolve_pattern_poly_struct :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, n: ^ast.Node, bindings: ^map[string]Poly_Arg) -> ^Poly_Struct_Template {
    #partial switch v in n.derived {
    case ^ast.Ident:
        res := lookup(tmpl.scope, v.name)
        if res.entity != nil {
            if res.entity.owner == nil && res.entity.state != .Resolved && !c.final_pass {
                yield_entity(c, res.entity)
                return nil
            }
            if res.entity.kind == .Poly_Struct {
                return res.entity.poly_struct
            }
        }
    case ^ast.Selector:
        mod_ident, is_mod   := v.expr.derived.(^ast.Ident)
        field_ident, is_fld := v.field.derived.(^ast.Ident)
        if is_mod && is_fld {
            if arg, bound := bindings[mod_ident.name]; bound && arg.mod != nil {
                // An instance parameter '$G: X': G.Name
                me, ok := arg.mod.export_scope.entities[field_ident.name]
                if !ok {
                    return nil
                }
                if me.owner == nil && me.state != .Resolved && !c.final_pass {
                    yield_entity(c, me)
                    return nil
                }
                return me.kind == .Poly_Struct ? me.poly_struct : nil
            }
            res := lookup(tmpl.scope, mod_ident.name)
            if res.entity != nil {
                if res.entity.owner == nil && res.entity.state != .Resolved && !c.final_pass {
                    yield_entity(c, res.entity)
                    return nil
                }
                if res.entity.kind == .Module && res.entity.mod != nil {
                    if me, ok := res.entity.mod.export_scope.entities[field_ident.name]; ok {
                        if me.owner == nil && me.state != .Resolved && !c.final_pass {
                            yield_entity(c, me)
                            return nil
                        }
                        if me.kind == .Poly_Struct {
                            return me.poly_struct
                        }
                    }
                }
            }
        }
    }
    return nil
}

// Structural unification of a parameter type pattern against a concrete argument type.
@(private)
match_type_pattern :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, pattern: ^ast.Node, actual: ^types.Type, bindings: ^map[string]Poly_Arg, span: source.Span, report_err: bool) -> bool {
    if pattern == nil || actual == nil || actual.kind == .Invalid {
        return true
    }
    #partial switch v in pattern.derived {
    case ^ast.Paren:
        return match_type_pattern(c, tmpl, v.expr, actual, bindings, span, report_err)
    case ^ast.Poly:
        return bind_inferred_arg(c, bindings, v.name.name, {is_type = true, type = actual}, span, report_err)
    case ^ast.Ident:
        if is_poly_name(tmpl, v.name) {
            if _, exists := bindings[v.name]; !exists {
                bindings[v.name] = {is_type = true, type = actual}
            }
        }
        return true
    case ^ast.Unary:
        if v.op == .Star {
            if actual.kind == .Pointer || actual.kind == .Relative_Ptr {
                return match_type_pattern(c, tmpl, v.expr, actual.elem, bindings, span, report_err)
            }
            if report_err {
                error(c, span, "cannot match %s against pointer parameter pattern", type_name(actual))
            }
            return false
        }
        if v.op == .Tilde {
            if actual.kind == .Relative_Ptr && actual.offset_type == types.t_s32 {
                return match_type_pattern(c, tmpl, v.expr, actual.elem, bindings, span, report_err)
            }
            if report_err {
                error(c, span, "cannot match %s against relative pointer parameter pattern", type_name(actual))
            }
            return false
        }
    case ^ast.Relative_Ptr_Type:
        if actual.kind == .Relative_Ptr {
            if !match_type_pattern(c, tmpl, v.offset_type, actual.offset_type, bindings, span, report_err) {
                return false
            }
            return match_type_pattern(c, tmpl, v.elem, actual.elem, bindings, span, report_err)
        }
        if report_err {
            error(c, span, "cannot match %s against relative pointer parameter pattern", type_name(actual))
        }
        return false
    case ^ast.Array_Type:
        if v.is_dynamic {
            if actual.kind == .Dynamic_Array {
                return match_type_pattern(c, tmpl, v.elem, actual.elem, bindings, span, report_err)
            }
            if report_err {
                error(c, span, "cannot match %s against dynamic array parameter pattern", type_name(actual))
            }
            return false
        }
        if v.len == nil {
            // Slice pattern [] $T accepts both [] T and [..] T (dynamic array converts to slice).
            if actual.kind == .Slice || actual.kind == .Dynamic_Array {
                return match_type_pattern(c, tmpl, v.elem, actual.elem, bindings, span, report_err)
            }
            if report_err {
                error(c, span, "cannot match %s against slice parameter pattern", type_name(actual))
            }
            return false
        }
        if actual.kind == .Array {
            if pn, is_poly := v.len.derived.(^ast.Poly); is_poly {
                if !bind_inferred_arg(c, bindings, pn.name.name, {is_type = false, type = types.t_s64, value = i128(actual.len)}, span, report_err) {
                    return false
                }
            } else if id, is_id := v.len.derived.(^ast.Ident); is_id && is_poly_name(tmpl, id.name) {
                if _, exists := bindings[id.name]; !exists {
                    bindings[id.name] = {is_type = false, type = types.t_s64, value = i128(actual.len)}
                }
            }
            return match_type_pattern(c, tmpl, v.elem, actual.elem, bindings, span, report_err)
        }
        if report_err {
            error(c, span, "cannot match %s against fixed array parameter pattern", type_name(actual))
        }
        return false
    case ^ast.Call:
        pst := resolve_pattern_poly_struct(c, tmpl, v.expr, bindings)
        if pst == nil {
            return true
        }
        origin, has_origin := c.poly_struct_origins[actual]
        if !has_origin || origin.tmpl != pst {
            if report_err {
                error(c, span, "cannot match %s against polymorphic %s '%s'", type_name(actual), pst.node.is_union ? "union" : "struct", pst.name)
            }
            return false
        }
        for pat_arg, i in v.args {
            val_node := pat_arg
            param_i  := i
            if fv, is_named := pat_arg.derived.(^ast.Field_Value); is_named {
                name := fv.name.derived.(^ast.Ident)
                param_i = -1
                for p, idx in pst.params {
                    if p.name == name.name {
                        param_i = idx
                        break
                    }
                }
                val_node = fv.value
            }
            if param_i < 0 || param_i >= len(origin.args) {
                continue
            }
            actual_arg := origin.args[param_i]
            if pn, is_poly := val_node.derived.(^ast.Poly); is_poly {
                if !bind_inferred_arg(c, bindings, pn.name.name, actual_arg, span, report_err) {
                    return false
                }
            } else if id, is_id := val_node.derived.(^ast.Ident); is_id && is_poly_name(tmpl, id.name) {
                if _, exists := bindings[id.name]; !exists {
                    bindings[id.name] = actual_arg
                }
            } else if actual_arg.is_type {
                if !match_type_pattern(c, tmpl, val_node, actual_arg.type, bindings, span, report_err) {
                    return false
                }
            }
        }
        return true
    case ^ast.Proc_Type:
        if actual.kind != .Proc || len(v.params) != len(actual.params) || len(v.results) != len(actual.results) {
            if report_err {
                error(c, span, "cannot match %s against procedure parameter pattern", type_name(actual))
            }
            return false
        }
        for pf, i in v.params {
            if !match_type_pattern(c, tmpl, pf.type, actual.params[i], bindings, span, report_err) {
                return false
            }
        }
        for rf, i in v.results {
            if !match_type_pattern(c, tmpl, rf.type, actual.results[i], bindings, span, report_err) {
                return false
            }
        }
        return true
    }
    return true
}

@(private)
bind_inferred_arg :: proc(c: ^Checker, bindings: ^map[string]Poly_Arg, name: string, arg: Poly_Arg, span: source.Span, report_err: bool) -> bool {
    if prev, exists := bindings[name]; exists {
        if !poly_arg_equal(prev, arg) {
            if report_err {
                error(c, span, "conflicting bindings for polymorphic parameter '$%s'", name)
            }
            return false
        }
        return true
    }
    bindings[name] = arg
    return true
}

// Checks the signature of an instance: binds the polymorphic names and removes the compile-time parameters from pt.
@(private)
check_instance_signature :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, args: []Poly_Arg, pt: ^ast.Proc_Type) -> (^types.Type, ^Scope) {
    inst_scope := new_scope(tmpl.scope)
    for name, i in tmpl.poly_names {
        bind_poly_entity(inst_scope, name, tmpl.lit.span, tmpl.file, tmpl.module, args[i])
    }
    runtime_fields := make([dynamic]^ast.Field)
    for f in pt.params {
        if !f.is_poly {
            append(&runtime_fields, f)
        }
    }
    pt.params = runtime_fields[:]

    saved          := c.ctx
    saved_poly_sig := c.in_poly_sig
    c.file = tmpl.file
    c.file_scope = tmpl.file_scope
    c.scope = inst_scope
    c.module = tmpl.module
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0
    c.in_poly_sig = true
    defer {
        c.ctx = saved
        c.in_poly_sig = saved_poly_sig
    }
    return check_proc_type(c, pt, is_def = true), inst_scope
}

// The concrete procedure type of an instance without the instance. Overload trials use it,
// so a member that is not selected has no instance and no checked body.
@(private)
poly_instance_signature :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, args: []Poly_Arg) -> ^types.Type {
    for inst in tmpl.instances {
        if poly_args_equal(inst.args, args) {
            return inst.info.type
        }
    }
    pt   := ast.clone_node(tmpl.lit.type, hook = hygiene_hook(c)).derived.(^ast.Proc_Type)
    t, _ := check_instance_signature(c, tmpl, args, pt)
    return t
}

// Instantiates (or returns cached) concrete Proc_Info for a polymorphic procedure template.
@(private)
instantiate_poly_proc :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, args: []Poly_Arg, call_file: ^source.Source_File, call_span: source.Span) -> ^Proc_Info {
    if !check_opaque_args(c, args, call_span) {
        return nil
    }
    for inst in tmpl.instances {
        if poly_args_equal(inst.args, args) {
            if inst.info.check_only != nil && caller_check_only(c) == nil {
                clear_check_only(inst.info)
            }
            return inst.info
        }
    }

    next_depth := c.proc_info != nil ? c.proc_info.poly_depth + 1 : 1
    if next_depth > MAX_POLY_INST_DEPTH {
        error(c, call_span, "polymorphic instantiation depth limit exceeded for '%s'", tmpl.name)
        return nil
    }

    // Clone the template AST and remove compile-time ($T: Type / $N: int) parameters from runtime params.
    inst_lit            := ast.clone_proc_lit(tmpl.lit, hook = hygiene_hook(c))
    sym_name, disp_name := format_instance_names(tmpl.module, tmpl.name, args)
    if tmpl.symbol_base != "" {
        sym_name, _ = format_instance_names(tmpl.module, tmpl.symbol_base, args)
    }
    err_before        := c.diags.error_count
    ptype, inst_scope := check_instance_signature(c, tmpl, args, inst_lit.type)
    if c.yielded {
        return nil
    }
    if tmpl.is_exported {
        saved_file := c.file
        c.file = tmpl.file
        allowed := make(map[^types.Type]bool, context.temp_allocator)
        for arg in args {
            if arg.is_type {
                collect_file_private_types(c, arg.type, &allowed)
            }
        }
        check_exported_proc_results(c, inst_lit.type, ptype, &allowed)
        c.file = saved_file
    }
    if c.diags.error_count > err_before && call_file != nil {
        diag.add(c.diags, .Note, call_file, call_span, "in instantiation of '%s'", disp_name)
    }

    info := new(Proc_Info)
    info.lit = inst_lit
    info.file = tmpl.file
    info.file_scope = tmpl.file_scope
    info.scope = inst_scope
    info.module = tmpl.module
    info.type = ptype
    info.instance_name = sym_name
    info.display_name = disp_name
    info.poly_depth = next_depth
    info.inst_file = call_file
    info.inst_span = call_span
    mark_check_only(c, info)

    for d in inst_lit.type.directives {
        switch d.name {
        case "no_bounds_check":
            info.no_bounds_check = true
        case "no_warnings":
            info.suppressed_warnings += parse_no_warnings(c, d)
        case "force_inline":
            info.force_inline = true
        case "cold":
            info.cold = true
        case "compile_time":
            info.compile_time = true
        case "expand":
            info.is_macro = true
        }
    }

    params := make([]^Entity, len(inst_lit.type.params))
    for f, i in inst_lit.type.params {
        if f.name == nil {
            continue
        }
        e := new(Entity)
        e.kind = .Var
        e.state = .Resolved
        e.name = f.name.name
        e.key = ident_key(c, f.name)
        e.span = f.name.span
        e.file = tmpl.file
        e.module = tmpl.module
        e.type = info.type.params[i] if i < len(info.type.params) else types.t_invalid
        e.owner = inst_lit
        c.out.defs[f.name] = e
        params[i] = e
    }
    info.params = params

    // Cache before enqueuing body so recursive calls to the same instance hit the cache immediately.
    append(&tmpl.instances, Poly_Proc_Instance{args = args, info = info})
    c.out.lits[inst_lit] = info
    if info.is_macro {
        info.body_state = .Done
        return info
    }
    enqueue_proc_body(c, info)
    return info
}

// The check-only instance whose code is being checked, or nil for code of the program.
@(private)
caller_check_only :: proc(c: ^Checker) -> ^Check_Only {
    if c.proc_info != nil && c.proc_info.check_only != nil {
        return c.proc_info.check_only
    }
    return c.module != nil ? c.module.check_only : nil
}

// Marks info, a procedure of a module of the program that check-only code makes, as check-only.
@(private)
mark_check_only :: proc(c: ^Checker, info: ^Proc_Info) {
    co := caller_check_only(c)
    if co == nil || info.module == nil || info.module.check_only != nil {
        return
    }
    info.check_only = co
    if c.proc_info != nil && c.proc_info.check_only != nil {
        append(&c.proc_info.made, info)
    }
}

// The program uses info: it and the procedures that its body made are lowered.
@(private)
clear_check_only :: proc(info: ^Proc_Info) {
    if info.check_only == nil {
        return
    }
    info.check_only = nil
    for m in info.made {
        clear_check_only(m)
    }
}

// The interface of a parameter type '$G: X' when X names an interface. is_iface is false for other types.
@(private = "file")
poly_param_interface :: proc(c: ^Checker, t: ^ast.Node) -> (iface: ^Interface_Schema, is_iface: bool) {
    #partial switch v in t.derived {
    case ^ast.Directive:
        if v.name != "interface" {
            return nil, false
        }
    case ^ast.Ident, ^ast.Selector:
    case:
        return nil, false
    }
    op := check_expr(c, t, nil)
    if c.yielded || op.mode != .Interface {
        return nil, false
    }
    return op.iface, true
}

// The argument of an instance parameter '$G: X': an instance of the interface X.
@(private = "file")
check_poly_instance_arg :: proc(c: ^Checker, node: ^ast.Node, name: string, iface: ^Interface_Schema) -> (^Module, bool) {
    op := check_expr(c, node, nil)
    if c.yielded || op.mode == .Invalid {
        return nil, false
    }
    if op.mode != .Module || op.mod.iface == nil {
        error(c, node.span, "the parameter '$%s' needs an instance of the interface '%s', such as '#import \"%s\"(impl = \"Name\")'", name, iface.name, iface.name)
        return nil, false
    }
    if op.mod.iface != iface {
        error(c, node.span, "the parameter '$%s' needs an instance of the interface '%s', not of '%s'", name, iface.name, op.mod.iface.name)
        return nil, false
    }
    return op.mod, true
}

// The name of an interface instance in symbols and messages: the interface and the impl.
@(private)
instance_display_name :: proc(m: ^Module) -> string {
    if m.impl_mod != nil {
        return m.impl_mod.name
    }
    return m.name
}
