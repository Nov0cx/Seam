// Interface files (.smi), impls, static binding at the import and the members of an interface instance.
package check

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// The implicit parameter of every interface that names the impl.
IMPL_PARAM :: "impl"

// An interface file: the name and the parameters of #interface.
Interface_Schema :: struct {
    name:               string, // the name of the module folder
    dir:                string, // the module folder, which holds the impls
    entry_file:         ^source.Source_File,
    root:               ^ast.File, // the syntax tree for the first instance; kept read-only for lazy info and shared-type analysis
    root_used:          bool,
    directive_span:     source.Span,
    params:             []Module_Param,
    independent:        Shared_Independent, // shared declarations that are one per interface (lazy, built on 2nd instance)
    independent_built:  bool,
    unknown_dep:        map[string]bool,    // by shared declaration with unknown names: whether they depend on the instance
    required_consts:    map[string]bool,    // by constant whose value is checked: whether it is a required constant (a type)
    shared_types:       map[string]^Entity, // their entities in the first instance that declares them
    instance_count:     int,
    first_any_instance: ^Module,
    first_instance:     ^Module,
    info:               ^Interface_Info, // typeInfo(#interface "X") (lazy)
    pending_inserts:    [dynamic]Pending_Interface_Insert,
}

// The entry file of an impl: the name and the parameters of #implements.
Impl_Schema :: struct {
    name:           string,
    entry_file:     ^source.Source_File,
    root:           ^ast.File,
    directive_span: source.Span,
    params:         []Module_Param,
}

// Resolves #import "X"(impl = "Y", ...) of an interface module and returns the interface instance.
@(private)
resolve_interface_import :: proc(c: ^Checker, d: ^ast.Directive, mod_name, smi_path: string) -> ^Module {
    schema, smi_canon := load_interface_schema(c, mod_name, smi_path, d.span)
    if schema == nil {
        return nil
    }

    // The impl: a constant string, given by name.
    impl_node: ^ast.Node
    for arg in d.args {
        fv, is_named := arg.derived.(^ast.Field_Value)
        if !is_named {
            continue
        }
        if id, is_ident := fv.name.derived.(^ast.Ident); is_ident && id.name == IMPL_PARAM {
            impl_node = fv.value
            break
        }
    }
    if impl_node == nil {
        error(c, d.span, "the interface '%s' needs an impl: '#import \"%s\"(impl = \"Name\")'", mod_name, mod_name)
        return nil
    }
    op := check_expr(c, impl_node, types.t_string)
    if c.yielded || op.mode == .Invalid {
        return nil
    }
    impl_name, is_str := op.value.(string)
    if op.mode != .Const || !is_str {
        error(c, impl_node.span, "the impl of an interface must be a constant string, such as \"Null\"")
        return nil
    }
    impl_path, impl_found := find_impl_entry(schema.dir, impl_name)
    if !impl_found {
        names := list_impls(schema.dir)
        if len(names) == 0 {
            error(c, impl_node.span, "the interface '%s' has no impl '%s'; its folder has no impls", mod_name, impl_name)
        } else {
            error(c, impl_node.span, "the interface '%s' has no impl '%s'; its impls are: %s", mod_name, impl_name, strings.join(names, ", ", context.temp_allocator))
        }
        return nil
    }
    impl_file, impl_canon, impl_err := load_source_cached(c, impl_path)
    if impl_err != nil {
        error(c, impl_node.span, "cannot read the impl '%s' of the interface '%s'", impl_name, mod_name)
        return nil
    }
    impl_schema := impl_schema_of(c, schema, impl_file, impl_canon, impl_name)
    if impl_schema == nil {
        return nil
    }

    // The arguments: the interface parameters, impl, then the impl parameters.
    params := make([dynamic]Module_Param, context.temp_allocator)
    append(&params, ..schema.params)
    append(&params, Module_Param{name = IMPL_PARAM, type = types.t_string})
    append(&params, ..impl_schema.params)
    values, mods, args_ok := check_import_args(c, d, mod_name, Module_Schema{params = params[:]})
    if c.yielded || !args_ok {
        return nil
    }

    key := import_key(c, instance_key(fmt.tprintf("%s|%s", smi_canon, impl_canon), params[:], values, mods))
    if cached, exists := cached_import(c, d, key); exists {
        return cached
    }
    if c.import_depth >= MAX_IMPORT_DEPTH {
        error(c, d.span, "module import depth limit exceeded while importing '%s'", mod_name)
        return nil
    }
    co   := importer_check_only(c)
    inst := make_instance(c, schema, impl_schema, mod_name, smi_canon, impl_canon, values, mods, d, c.file, co, importer_implicit(c))
    cache_import(c, d, key, inst)
    if co != nil || inst.implicit {
        load_instance(c, inst, values, mods)
        return inst
    }
    n := len(schema.params)
    append(&c.instances, Instance_Record{inst = inst, smi_canon = smi_canon, values = values[:n], mods = mods[:n]})
    load_instance(c, inst, values, mods)
    if c.intercept {
        append(&c.new_instances, instance_event(inst))
    }
    return inst
}

// An instance of schema bound to impl_schema, imported by d in file. A check-only instance
// (checkAllImplementations) has check_only.
@(private = "file")
make_instance :: proc(c: ^Checker, schema: ^Interface_Schema, impl_schema: ^Impl_Schema, mod_name, smi_canon, impl_canon: string, values: []Value, mods: []^Module, d: ^ast.Directive, file: ^source.Source_File, check_only: ^Check_Only, implicit := false) -> ^Module {
    inst := new_module(c, mod_name, smi_canon, is_root = false)
    inst.iface = schema
    inst.check_only = check_only
    schema.instance_count += 1
    if schema.first_any_instance == nil {
        schema.first_any_instance = inst
    }
    if schema.first_instance == nil && check_only == nil && !implicit {
        schema.first_instance = inst
    }
    impl := new_module(c, fmt.tprintf("%s.%s", mod_name, impl_schema.name), impl_canon, is_root = false)
    impl.instance = inst
    impl.impl_schema = impl_schema
    impl.import_dir = d
    impl.import_file = file
    impl.check_only = check_only
    inst.implicit = implicit
    impl.implicit = inst.implicit
    inst.impl_mod = impl
    return inst
}

// Declares the interface file and the impl of inst with the arguments values: the interface
// parameters, impl, then the impl parameters.
@(private = "file")
load_instance :: proc(c: ^Checker, inst: ^Module, values: []Value, mods: []^Module) {
    schema, impl := inst.iface, inst.impl_mod
    impl_schema := impl.impl_schema
    c.import_depth += 1
    defer c.import_depth -= 1
    saved_diags := c.diags
    c.diags = c.out_diags
    defer c.diags = saved_diags
    n := len(schema.params)
    iface_root: ^ast.File
    if !schema.root_used {
        iface_root = schema.root
        schema.root_used = true
    }
    load_module(c, inst, schema.entry_file, iface_root, Module_Schema{params = schema.params, entry_file = schema.entry_file}, values[:n], mods[:n])
    impl_root := impl_schema.root
    impl_schema.root = nil
    load_module(c, impl, impl_schema.entry_file, impl_root, Module_Schema{params = impl_schema.params, entry_file = impl_schema.entry_file}, values[n + 1:], mods[n + 1:])
}

// The .InterfaceInstance message of inst.
@(private = "file")
instance_event :: proc(inst: ^Module) -> Instance_Event {
    impl := inst.impl_mod
    return {
        iface_name = inst.iface.name,
        impl_name  = impl.impl_schema.name,
        args       = instance_args(inst),
        file       = impl.import_file,
        span       = impl.import_dir.span,
        instance   = inst,
    }
}

// The schema of the impl name of schema in impl_file, extracted once. nil when its #implements
// line has errors; they go to the diagnostics of the check.
@(private)
impl_schema_of :: proc(c: ^Checker, schema: ^Interface_Schema, impl_file: ^source.Source_File, impl_canon, name: string) -> ^Impl_Schema {
    impl_schema, has_impl := c.impl_schemas[impl_canon]
    if !has_impl {
        saved_diags := c.diags
        c.diags = c.out_diags
        impl_schema = extract_impl_schema(c, impl_file, schema, name)
        c.diags = saved_diags
        c.impl_schemas[impl_canon] = impl_schema
    }
    return impl_schema
}

// The instance of the impl name with the interface arguments of rec and the defaults of the impl
// parameters: an instance of the program, a check-only instance made before, or a new check-only
// instance. nil when the impl cannot be read, its #implements line has errors, or a parameter has
// no default. The diagnostics of a check-only instance wait in its Check_Only.
@(private)
default_args_instance :: proc(c: ^Checker, rec: Instance_Record, name: string) -> ^Module {
    schema           := rec.inst.iface
    bound            := rec.inst.impl_mod
    impl_path, found := find_impl_entry(schema.dir, name)
    if !found {
        return nil
    }
    impl_file, impl_canon, err := load_source_cached(c, impl_path)
    if err != nil {
        return nil
    }
    impl_schema := impl_schema_of(c, schema, impl_file, impl_canon, name)
    if impl_schema == nil {
        return nil
    }
    params := make([dynamic]Module_Param, context.temp_allocator)
    values := make([dynamic]Value)
    mods   := make([dynamic]^Module)
    append(&params, ..schema.params)
    append(&values, ..rec.values)
    append(&mods, ..rec.mods)
    append(&params, Module_Param{name = IMPL_PARAM, type = types.t_string})
    append(&values, strings.clone(name))
    append(&mods, nil)
    for p in impl_schema.params {
        if !p.has_default {
            delete(values)
            delete(mods)
            return nil
        }
        append(&params, p)
        append(&values, p.default_val)
        append(&mods, nil)
    }
    key := instance_key(fmt.tprintf("%s|%s", rec.smi_canon, impl_canon), params[:], values[:], mods[:])
    if inst, exists := c.module_cache[key]; exists {
        return inst
    }
    if inst, exists := c.check_only_cache[key]; exists {
        return inst
    }
    co := new(Check_Only)
    co.diags = {list = make([dynamic]diag.Diagnostic, c.out_diags.allocator), allocator = c.out_diags.allocator}
    co.smi_file = schema.entry_file
    inst := make_instance(c, schema, impl_schema, schema.name, rec.smi_canon, impl_canon, values[:], mods[:], bound.import_dir, bound.import_file, co)
    co.impl = inst.impl_mod
    c.check_only_cache[key] = inst
    saved_out := c.out_diags
    c.out_diags = &co.diags
    load_instance(c, inst, values[:], mods[:])
    c.out_diags = saved_out
    return inst
}

// checkAllImplementations: each impl of the interface of each instance, other than the bound impl,
// with the interface arguments of the instance and the defaults of the impl parameters. An impl
// with a parameter without a default is not checked. The diagnostics of these instances wait in
// their Check_Only until flush_check_all.
@(private)
add_check_all_instances :: proc(c: ^Checker) {
    count := len(c.instances)
    for ri in 0 ..< count {
        rec := c.instances[ri]
        for name in list_impls(rec.inst.iface.dir) {
            if name == rec.inst.impl_mod.impl_schema.name {
                continue
            }
            inst := default_args_instance(c, rec, name)
            if inst == nil || inst.check_only == nil || inst.check_only.in_check_all {
                continue
            }
            inst.check_only.in_check_all = true
            append(&c.check_all, inst.check_only)
        }
    }
}

// Adds the diagnostics of the check-only instances to the diagnostics of the check. An impl whose
// #where is false gives none. A diagnostic that the program or an impl gives for more than one
// instance is added once. A diagnostic in the interface file gets a note at the impl.
@(private)
flush_check_all :: proc(c: ^Checker) {
    Seen :: struct {
        file:    ^source.Source_File,
        lo:      u32,
        message: string,
    }
    seen := make(map[Seen]bool, context.temp_allocator)
    for d in c.out_diags.list {
        seen[{d.file, d.span.lo, d.message}] = true
    }
    for co in c.check_all {
        keep   := false
        in_smi := false
        add_impl_note :: proc(c: ^Checker, co: ^Check_Only) {
            schema := co.impl.impl_schema
            diag.add(c.out_diags, .Note, schema.entry_file, schema.directive_span, "with the impl '%s' (checkAllImplementations)", schema.name)
        }
        for d in co.diags.list {
            if d.severity != .Note {
                if in_smi {
                    add_impl_note(c, co)
                }
                key := Seen{d.file, d.span.lo, d.message}
                keep = !co.where_false && !(key in seen)
                in_smi = keep && d.file == co.smi_file
                seen[key] = true
                if keep && d.severity == .Error {
                    c.out_diags.error_count += 1
                } else if keep && d.severity == .Warning {
                    c.out_diags.warning_count += 1
                }
            }
            if keep {
                append(&c.out_diags.list, d)
            }
        }
        if in_smi {
            add_impl_note(c, co)
        }
        clear(&co.diags.list)
    }
    clear(&c.check_all)
}

// The schema of the interface file smi_path, extracted once. nil after an error at span, or
// when the file has errors.
@(private = "file")
load_interface_schema :: proc(c: ^Checker, mod_name, smi_path: string, span: source.Span) -> (^Interface_Schema, string) {
    smi_file, smi_canon, load_err := load_source_cached(c, smi_path)
    if load_err != nil {
        error(c, span, "cannot read the interface '%s'", mod_name)
        return nil, smi_canon
    }
    if schema, has_schema := c.interface_schemas[smi_canon]; has_schema {
        return schema, smi_canon
    }
    if c.open_schemas[smi_canon] {
        error(c, span, "the interface '%s' takes an instance of itself through its parameters", mod_name)
        return nil, smi_canon
    }
    c.open_schemas[smi_canon] = true
    saved_diags := c.diags
    c.diags = c.out_diags
    schema := extract_interface_schema(c, smi_file)
    c.diags = saved_diags
    delete_key(&c.open_schemas, smi_canon)
    c.interface_schemas[smi_canon] = schema
    return schema, smi_canon
}

// The schema of the interface module name. nil after an error at span.
@(private = "file")
interface_schema_of :: proc(c: ^Checker, name: string, span: source.Span) -> ^Interface_Schema {
    path, is_iface, found := find_module_entry(c, name)
    if !found {
        error(c, span, "cannot find the interface '%s'", name)
        return nil
    }
    if !is_iface {
        error(c, span, "'%s' is a module, not an interface: its folder has no '%s.smi'", name, os.base(name))
        return nil
    }
    schema, _ := load_interface_schema(c, name, path, span)
    return schema
}

// #interface "X": the interface itself.
@(private)
check_interface_value :: proc(c: ^Checker, d: ^ast.Directive) -> Operand {
    name, ok := extract_string_lit(c, d.operand, "#interface")
    if !ok {
        return invalid()
    }
    schema := interface_schema_of(c, name, d.span)
    if schema == nil {
        return invalid()
    }
    return {mode = .Interface, iface = schema}
}

// The entry file of impl name in the interface folder dir: <dir>/<name>.sm or <dir>/<name>/<name>.sm.
@(private)
find_impl_entry :: proc(dir, name: string) -> (string, bool) {
    if name == "" || strings.contains_any(name, "/\\:") || name == "." || name == ".." {
        return "", false
    }
    if cand, err := os.join_path({dir, fmt.tprintf("%s.sm", name)}, context.temp_allocator); err == nil && is_regular_file(cand) {
        return strings.clone(cand), true
    }
    if cand, err := os.join_path({dir, name, fmt.tprintf("%s.sm", name)}, context.temp_allocator); err == nil && is_regular_file(cand) {
        return strings.clone(cand), true
    }
    return "", false
}

// The names of the impls in the interface folder dir, sorted. In context.temp_allocator.
@(private)
list_impls :: proc(dir: string) -> []string {
    names        := make([dynamic]string, context.temp_allocator)
    entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
    if err != nil {
        return names[:]
    }
    for info in entries {
        if info.type == .Directory {
            if cand, jerr := os.join_path({info.fullpath, fmt.tprintf("%s.sm", info.name)}, context.temp_allocator); jerr == nil && is_regular_file(cand) {
                append(&names, info.name)
            }
        } else if strings.has_suffix(info.name, ".sm") {
            append(&names, info.name[:len(info.name) - len(".sm")])
        }
    }
    slice.sort(names[:])
    return names[:]
}

// The first statement of a file, or nil.
@(private = "file")
first_stmt :: proc(root: ^ast.File) -> ^ast.Node {
    return len(root.stmts) > 0 ? root.stmts[0] : nil
}

// n when it is the directive #name, else nil.
@(private = "file")
first_directive :: proc(n: ^ast.Node, name: string) -> ^ast.Directive {
    if n == nil {
        return nil
    }
    d, is_dir := n.derived.(^ast.Directive)
    return is_dir && d.name == name ? d : nil
}

// Parses an interface file and checks its #interface directive. nil when it has errors.
@(private)
extract_interface_schema :: proc(c: ^Checker, file: ^source.Source_File) -> ^Interface_Schema {
    saved := c.ctx
    defer c.ctx = saved
    c.file = file
    c.file_scope = c.universe
    c.scope = c.universe
    c.module = nil
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0

    dir  := os.dir(file.path)
    name := os.base(file.path)
    name = name[:len(name) - len(".smi")]
    root := parse_file_timed(c, file)

    if sibling, err := os.join_path({dir, fmt.tprintf("%s.sm", name)}, context.temp_allocator); err == nil && is_regular_file(sibling) {
        diag.error(c.diags, file, {}, "the module folder '%s' has both '%s.smi' and '%s.sm'; a module is an interface or a module, not both", name, name, name)
        return nil
    }
    first := first_stmt(root)
    d     := first_directive(first, "interface")
    if d == nil {
        diag.error(c.diags, file, first != nil ? first.span : {}, "an interface file must start with '#interface %s;'", name)
        return nil
    }
    if id, is_ident := d.target.derived.(^ast.Ident); !is_ident || id.name != name {
        error(c, d.target.span, "the interface in '%s.smi' must have the name of its folder: '#interface %s'", name, name)
        return nil
    }

    fields := make([dynamic]^ast.Field, context.temp_allocator)
    for f in d.params {
        if f.name != nil && f.name.name == IMPL_PARAM {
            error(c, f.name.span, "'impl' is the parameter that binds the impl of every interface; use another name")
            continue
        }
        append(&fields, f)
    }
    params := make([dynamic]Module_Param)
    check_param_fields(c, file, fields[:], &params, Param_Interfaces{root = root, own = name})

    s := new(Interface_Schema)
    s^ = {
        name           = strings.clone(name),
        dir            = strings.clone(dir),
        entry_file     = file,
        root           = root,
        directive_span = d.span,
        params         = params[:],
    }
    return s
}

// How check_param_fields finds interface-typed parameters of an interface or impl file.
@(private)
Param_Interfaces :: struct {
    root:       ^ast.File,         // the file; nil for a module without interface parameters
    own:        string,            // the name of the interface of the file
    own_schema: ^Interface_Schema, // an impl: the type 'own' names its interface; nil in the interface file
}

// The interface of a parameter type t: '#interface "X"', a name that the file declares as one,
// or in an impl the name of its interface. is_iface is false for other types; schema is nil
// after an error.
@(private)
param_interface :: proc(c: ^Checker, t: ^ast.Node, pi: Param_Interfaces) -> (schema: ^Interface_Schema, is_iface: bool) {
    if t == nil || pi.root == nil {
        return nil, false
    }
    #partial switch v in t.derived {
    case ^ast.Directive:
        if v.name == "interface" {
            return param_interface_named(c, v, pi), true
        }
    case ^ast.Ident:
        for stmt in pi.root.stmts {
            decl, is_decl := stmt.derived.(^ast.Decl)
            if !is_decl || !decl.is_constant || len(decl.names) != len(decl.values) {
                continue
            }
            for n, i in decl.names {
                if id, ok := n.derived.(^ast.Ident); ok && id.name == v.name {
                    dir, is_dir := decl.values[i].derived.(^ast.Directive)
                    if !is_dir || dir.name != "interface" {
                        return nil, false
                    }
                    return param_interface_named(c, dir, pi), true
                }
            }
        }
        if v.name == pi.own {
            if pi.own_schema == nil {
                error(c, t.span, "the interface '%s' cannot take an instance of itself", pi.own)
            }
            return pi.own_schema, true
        }
    }
    return nil, false
}

@(private = "file")
param_interface_named :: proc(c: ^Checker, d: ^ast.Directive, pi: Param_Interfaces) -> ^Interface_Schema {
    name, ok := extract_string_lit(c, d.operand, "#interface")
    if !ok {
        return nil
    }
    if name == pi.own {
        if pi.own_schema == nil {
            error(c, d.span, "the interface '%s' cannot take an instance of itself", pi.own)
        }
        return pi.own_schema
    }
    return interface_schema_of(c, name, d.span)
}

// Parses the entry file of an impl and checks its #implements directive. nil when it has errors.
@(private)
extract_impl_schema :: proc(c: ^Checker, file: ^source.Source_File, iface: ^Interface_Schema, impl_name: string) -> ^Impl_Schema {
    saved := c.ctx
    defer c.ctx = saved
    c.file = file
    c.file_scope = c.universe
    c.scope = c.universe
    c.module = nil
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0

    root  := parse_file_timed(c, file)
    first := first_stmt(root)
    d     := first_directive(first, "implements")
    if d == nil {
        diag.error(c.diags, file, first != nil ? first.span : {}, "the entry file of an impl must start with '#implements %s, \"%s\";'", iface.name, impl_name)
        return nil
    }
    if id, is_ident := d.target.derived.(^ast.Ident); !is_ident || id.name != iface.name {
        error(c, d.target.span, "this impl is in the folder of the interface '%s': '#implements %s, \"%s\";'", iface.name, iface.name, impl_name)
        return nil
    }
    name, ok := extract_string_lit(c, d.operand, "#implements")
    if !ok {
        return nil
    }
    if name != impl_name {
        error(c, d.operand.span, "the impl name must be \"%s\", the name of its file or folder", impl_name)
        return nil
    }

    fields := make([dynamic]^ast.Field, context.temp_allocator)
    for f in d.params {
        if f.name != nil {
            clash := f.name.name == IMPL_PARAM
            for p in iface.params {
                clash ||= p.name == f.name.name
            }
            if clash {
                error(c, f.name.span, "the impl parameter '%s' has the name of a parameter of the interface '%s'", f.name.name, iface.name)
                continue
            }
        }
        append(&fields, f)
    }
    params := make([dynamic]Module_Param)
    check_param_fields(c, file, fields[:], &params, Param_Interfaces{root = root, own = iface.name, own_schema = iface})

    s := new(Impl_Schema)
    s^ = {
        name           = strings.clone(name),
        entry_file     = file,
        root           = root,
        directive_span = d.span,
        params         = params[:],
    }
    return s
}

// An error in file at span, also outside the current file. Nothing while the task yields.
@(private = "file")
error_in :: proc(c: ^Checker, file: ^source.Source_File, span: source.Span, format: string, args: ..any) {
    if !c.yielded {
        diag.error(c.diags, file, span, format, ..args)
    }
}

@(private = "file")
note_in :: proc(c: ^Checker, file: ^source.Source_File, span: source.Span, format: string, args: ..any) {
    if !c.yielded {
        diag.add(c.diags, .Note, file, span, format, ..args)
    }
}

// Resolves a top-level constant of an interface file. False when it is a shared member that
// resolve_constant checks as usual.
@(private)
resolve_interface_member :: proc(c: ^Checker, e: ^Entity, d: ^ast.Decl) -> bool {
    if e.name == "_" {
        return false
    }
    value := d.values[e.index]
    #partial switch v in value.derived {
    case ^ast.Proc_Type:
        resolve_member_proc(c, e, v, nil)
        return true
    case ^ast.Proc_Lit:
        if find_proc_directive(v.type, "default") == nil {
            error(c, e.span, "a procedure of an interface has no body, or it is '#default'")
            return false
        }
        ie, ok := find_impl_member(c, e, accept_stub = false)
        if !ok {
            return true
        }
        if ie != nil && (ie.kind == .Overload_Set || e.overload_set != nil) && !is_poly_proc_type(v.type) {
            // The impl overrides the default with the procedure of the same type.
            t := check_proc_type(c, v.type, is_def = true)
            if c.yielded {
                return true
            }
            ie, ok = pick_impl_proc(c, ie, t)
            if !ok {
                return true
            }
        } else if ie != nil && (ie.kind == .Overload_Set || e.overload_set != nil) {
            // The errors of the signature come where the procedure is resolved.
            trial := begin_trial(c, nil)
            itmpl := make_poly_proc_template(c, v, e.name)
            end_trial(c, trial)
            if c.yielded {
                return true
            }
            ie, ok = pick_impl_poly_proc(c, ie, e, itmpl)
            if !ok {
                return true
            }
        }
        if ie == nil {
            return false // the default body is the procedure
        }
        resolve_member_proc(c, e, v.type, ie)
        return true
    case ^ast.Struct_Type:
        if !v.has_body {
            resolve_member_opaque(c, e, v)
            return true
        }
    case ^ast.Directive:
        if v.name == "signature" {
            error(c, v.span, "'#signature' is only allowed in an impl")
            e.type = types.t_invalid
            return true
        }
    case ^ast.Enum_Type, ^ast.Basic_Lit, ^ast.Compound_Lit:
    case:
        // A type that is not a struct, enum or union literal: a required constant.
        op := check_expr(c, value, nil)
        if c.yielded {
            return true
        }
        e.module.iface.required_consts[e.name] = op.mode == .Type
        if op.mode == .Type {
            resolve_member_const(c, e, op.type)
            return true
        }
    }
    check_shared_member(c, e)
    return false
}

// The impl declaration with the name of the interface member e. ok is false when the task
// yields or the declaration has an error; ie is nil when the impl does not declare the name.
// With accept_stub, a type that is still being declared is enough.
@(private = "file")
find_impl_member :: proc(c: ^Checker, e: ^Entity, accept_stub: bool) -> (ie: ^Entity, ok: bool) {
    impl  := e.module.impl_mod
    found := false
    ie, found = impl.export_scope.entities[e.name]
    if !found {
        if impl.open_producers > 0 && !c.final_pass {
            yield_module_member(c, impl, e.name)
            return nil, false
        }
        return nil, true
    }
    if ie.kind == .Overload_Set {
        return ie, true // pick_impl_proc selects the member by type
    }
    if ie.state != .Resolved && !(accept_stub && ie.kind == .Type && ie.type != nil) {
        if !c.final_pass {
            yield_entity(c, ie)
        } else {
            e.type = types.t_invalid
        }
        return nil, false
    }
    if ie.type == nil || ie.type.kind == .Invalid {
        e.type = types.t_invalid
        return nil, false
    }
    return ie, true
}

@(private = "file")
report_missing_member :: proc(c: ^Checker, e: ^Entity, what: string) {
    impl := e.module.impl_mod
    error_in(c, impl.impl_schema.entry_file, impl.impl_schema.directive_span, "the impl '%s' of the interface '%s' does not declare the %s '%s'", impl.impl_schema.name, e.module.iface.name, what, e.name)
    note_in(c, e.file, e.span, "'%s' is declared here", e.name)
    e.type = types.t_invalid
}

// An impl cannot declare a shared member of its interface.
@(private = "file")
check_shared_member :: proc(c: ^Checker, e: ^Entity) {
    impl := e.module.impl_mod
    if ie, found := impl.export_scope.entities[e.name]; found {
        at := ie.kind == .Overload_Set ? ie.overloads[0] : ie
        error_in(c, at.file, at.span, "'%s' is a shared member of the interface '%s'; an impl cannot declare it", e.name, e.module.iface.name)
        note_in(c, e.file, e.span, "'%s' is declared here", e.name)
    }
}

// X :: T; in an interface: the impl gives a constant that converts to T.
@(private = "file")
resolve_member_const :: proc(c: ^Checker, e: ^Entity, t: ^types.Type) {
    e.type = t
    if t.kind == .Invalid {
        return
    }
    ie, ok := find_impl_member(c, e, accept_stub = false)
    if !ok {
        return
    }
    if ie == nil {
        report_missing_member(c, e, "constant")
        return
    }
    if ie.kind != .Const || ie.run != nil || ie.decl == nil {
        error_in(c, ie.file, ie.span, "'%s' in the impl '%s' must be a constant of type %s", e.name, e.module.impl_mod.impl_schema.name, type_name(t))
        note_in(c, e.file, e.span, "the interface '%s' declares it here", e.module.iface.name)
        e.type = types.t_invalid
        return
    }
    if ie.aggregate {
        // No conversion: the impl constant has the type of the interface constant.
        if ie.type != t {
            error_in(c, ie.file, ie.span, "'%s' in the impl '%s' has the type %s; the interface '%s' declares %s", e.name, e.module.impl_mod.impl_schema.name, type_name(ie.type), e.module.iface.name, type_name(t))
            note_in(c, e.file, e.span, "'%s' is declared here", e.name)
            e.type = types.t_invalid
            return
        }
        e.aggregate = true
        e.const_impl = ie
        return
    }
    op         := Operand{mode = .Const, type = ie.type, value = ie.value}
    saved_file := c.file
    c.file = ie.file
    converted := convert(c, &op, t, ie.decl.values[ie.index])
    c.file = saved_file
    if !converted {
        note_in(c, e.file, e.span, "the interface '%s' declares '%s' with type %s", e.module.iface.name, e.name, type_name(t))
        e.type = types.t_invalid
        return
    }
    e.value = op.value
}

// X :: struct #opaque; in an interface: the impl declares the struct or union.
@(private = "file")
resolve_member_opaque :: proc(c: ^Checker, e: ^Entity, v: ^ast.Struct_Type) {
    e.kind = .Type
    if !has_struct_directive(v, "opaque") {
        error(c, v.span, "a struct without a body in an interface must be '#opaque': 'struct #opaque;'")
        e.type = types.t_invalid
        return
    }
    if len(v.poly_params) > 0 {
        resolve_member_poly_opaque(c, e, v)
        return
    }
    ie, ok := find_impl_member(c, e, accept_stub = true)
    if !ok {
        return
    }
    if ie == nil {
        report_missing_member(c, e, "opaque type")
        return
    }
    if ie.kind != .Type || (ie.type.kind != .Struct && ie.type.kind != .Union) || !is_struct_decl(ie) {
        error_in(c, ie.file, ie.span, "'%s' in the impl '%s' must be a struct or union: the interface '%s' declares an opaque type", e.name, e.module.impl_mod.impl_schema.name, e.module.iface.name)
        note_in(c, e.file, e.span, "'%s' is declared here", e.name)
        e.type = types.t_invalid
        return
    }
    ie.type.opaque_owner = e.module.impl_mod
    e.type = ie.type
}

@(private = "file")
is_struct_decl :: proc(e: ^Entity) -> bool {
    if e.decl == nil || e.index >= len(e.decl.values) {
        return false
    }
    s, ok := e.decl.values[e.index].derived.(^ast.Struct_Type)
    return ok && s.has_body && len(s.poly_params) == 0
}

@(private = "file")
has_struct_directive :: proc(v: ^ast.Struct_Type, name: string) -> bool {
    for d in v.directives {
        if d.name == name {
            return true
        }
    }
    return false
}

// X :: struct($T: Type) #opaque; in an interface: the impl declares the polymorphic struct or
// union with the same parameters. Each of its instances is opaque.
@(private = "file")
resolve_member_poly_opaque :: proc(c: ^Checker, e: ^Entity, v: ^ast.Struct_Type) {
    ie, ok := find_impl_member(c, e, accept_stub = false)
    if !ok {
        return
    }
    if ie == nil {
        report_missing_member(c, e, "opaque type")
        return
    }
    impl_name := e.module.impl_mod.impl_schema.name
    if ie.kind != .Poly_Struct || ie.poly_struct == nil || !ie.poly_struct.node.has_body {
        error_in(c, ie.file, ie.span, "'%s' in the impl '%s' must be a polymorphic struct or union: the interface '%s' declares a polymorphic opaque type", e.name, impl_name, e.module.iface.name)
        note_in(c, e.file, e.span, "'%s' is declared here", e.name)
        e.type = types.t_invalid
        return
    }
    tmpl := ie.poly_struct
    same := len(tmpl.params) == len(v.poly_params)
    for f, i in v.poly_params {
        if !same {
            break
        }
        p := tmpl.params[i]
        if f.name == nil || f.name.name != p.name {
            same = false
            break
        }
        is_type := false
        pt: ^types.Type
        if f.type != nil {
            t := check_type(c, f.type)
            if c.yielded {
                return
            }
            if t == types.t_type {
                is_type = true
            } else {
                pt = t
            }
        }
        same = is_type == p.is_type && pt == p.type && same_default(c, e.file, f.default_value, tmpl.file, p.default_node)
    }
    if !same {
        error_in(c, ie.file, ie.span, "'%s' in the impl '%s' must have the parameters of the polymorphic opaque type of the interface '%s'", e.name, impl_name, e.module.iface.name)
        note_in(c, e.file, e.span, "'%s' is declared here", e.name)
        e.type = types.t_invalid
        return
    }
    tmpl.opaque = true
    e.kind = .Poly_Struct
    e.poly_struct = tmpl
    e.type = types.t_void
}

// True when e is a struct of an impl that its interface declares with #opaque.
@(private)
is_impl_opaque :: proc(e: ^Entity) -> bool {
    inst := e.module != nil ? e.module.instance : nil
    if inst == nil || e.is_file_private {
        return false
    }
    me, found := inst.export_scope.entities[e.name]
    if !found || me.decl == nil || me.index >= len(me.decl.values) {
        return false
    }
    s, ok := me.decl.values[me.index].derived.(^ast.Struct_Type)
    return ok && !s.has_body
}

// Marks the struct of an impl as opaque when its interface declares it with #opaque.
@(private)
mark_impl_opaque :: proc(e: ^Entity, t: ^types.Type) {
    if (t.kind == .Struct || t.kind == .Union) && is_impl_opaque(e) {
        t.opaque_owner = e.module
    }
}

// f :: (sig); or f :: (sig) #default { } that the impl overrides, #optional or #compile_time.
// ie is the impl procedure when the caller found it.
@(private = "file")
resolve_member_proc :: proc(c: ^Checker, e: ^Entity, pt: ^ast.Proc_Type, ie: ^Entity) {
    ie := ie
    e.kind = .Proc
    for d in pt.directives {
        switch d.name {
        case "foreign", "compiler", "intrinsic", "export", "c_variadic", "expand":
            error(c, d.span, "'#%s' is not allowed on a procedure of an interface", d.name)
            e.type = types.t_invalid
            return
        }
    }
    if is_poly_proc_type(pt) {
        resolve_member_poly_proc(c, e, pt, ie)
        return
    }
    if ie == nil && e.overload_set == nil && !wait_impl_member_ready(c, e) {
        return
    }
    t := check_proc_type(c, pt, is_def = true)
    if c.yielded {
        return
    }
    e.type = t
    if t.kind == .Invalid {
        return
    }
    check_duplicate_overload(c, e)
    optional    := find_proc_directive(pt, "optional")
    required_if := find_proc_directive(pt, "required_if")
    required    := false
    if required_if != nil {
        if optional == nil {
            error(c, required_if.span, "'#required_if' needs '#optional'")
        }
        flag, ok := check_required_if(c, required_if)
        if c.yielded {
            return
        }
        required = ok && flag
    }
    by_type := e.overload_set != nil
    if ie == nil {
        ok: bool
        ie, ok = find_impl_member(c, e, accept_stub = false)
        if !ok {
            return
        }
        if ie != nil && (ie.kind == .Overload_Set || by_type) {
            by_type = true
            ie, ok = pick_impl_proc(c, ie, t)
            if !ok {
                return
            }
        }
    }
    if ie == nil {
        if optional == nil && by_type {
            impl := e.module.impl_mod
            error_in(c, impl.impl_schema.entry_file, impl.impl_schema.directive_span, "the impl '%s' of the interface '%s' does not declare '%s' with the type %s", impl.impl_schema.name, e.module.iface.name, e.name, type_name(t))
            note_in(c, e.file, e.span, "'%s' is declared here", e.name)
            e.type = types.t_invalid
            return
        }
        if optional == nil {
            report_missing_member(c, e, "procedure")
            return
        }
        if required {
            impl := e.module.impl_mod
            error_in(c, impl.impl_schema.entry_file, impl.impl_schema.directive_span, "the impl '%s' of the interface '%s' does not declare '%s', which is required when its '#required_if' condition is true", impl.impl_schema.name, e.module.iface.name, e.name)
            note_in(c, e.file, required_if.span, "the condition is here")
        }
        e.missing_optional = true
        return
    }
    if ie.kind != .Proc || ie.proc_lit == nil {
        if ie.kind == .Poly_Proc {
            not_supported(c, pt, "a polymorphic impl of an interface procedure")
        } else {
            error_in(c, ie.file, ie.span, "'%s' in the impl '%s' must be a procedure: the interface '%s' declares a procedure", e.name, e.module.impl_mod.impl_schema.name, e.module.iface.name)
            note_in(c, e.file, e.span, "'%s' is declared here", e.name)
        }
        e.type = types.t_invalid
        return
    }
    if !check_member_signature(c, e, pt, t, ie) {
        e.type = types.t_invalid
        return
    }
    e.proc_lit = ie.proc_lit
}

// A polymorphic procedure of an interface: the member is the polymorphic procedure of the impl,
// made for each set of polymorph arguments in the impl. The impl procedure has the signature of the
// interface and inherits its #modify. ie is the impl procedure when the caller found it.
@(private = "file")
resolve_member_poly_proc :: proc(c: ^Checker, e: ^Entity, pt: ^ast.Proc_Type, ie: ^Entity) {
    ie := ie
    if ie == nil && e.overload_set == nil && !wait_impl_member_ready(c, e) {
        return
    }
    lit := ast.new_node(ast.Proc_Lit, pt.span, c.parse_allocator)
    lit.type = pt
    itmpl := make_poly_proc_template(c, lit, e.name)
    if c.yielded {
        return
    }
    optional    := find_proc_directive(pt, "optional")
    required_if := find_proc_directive(pt, "required_if")
    required    := false
    if required_if != nil {
        if optional == nil {
            error(c, required_if.span, "'#required_if' needs '#optional'")
        }
        flag, ok := check_required_if(c, required_if)
        if c.yielded {
            return
        }
        required = ok && flag
    }
    if ie == nil {
        ok: bool
        ie, ok = find_impl_member(c, e, accept_stub = false)
        if !ok {
            return
        }
    }
    by_signature := e.overload_set != nil || ie != nil && ie.kind == .Overload_Set
    declared     := ie
    if by_signature && ie != nil {
        ok: bool
        ie, ok = pick_impl_poly_proc(c, ie, e, itmpl)
        if !ok {
            return
        }
    }
    impl := e.module.impl_mod
    if ie == nil {
        if optional == nil && by_signature {
            error_in(c, impl.impl_schema.entry_file, impl.impl_schema.directive_span, "the impl '%s' of the interface '%s' does not declare '%s' with the signature %s", impl.impl_schema.name, e.module.iface.name, e.name, node_text(e.file, pt))
            note_in(c, e.file, e.span, "'%s' is declared here", e.name)
            if declared != nil {
                at := declared.kind == .Overload_Set ? declared.overloads[0] : declared
                note_in(c, at.file, at.span, "'%s' of the impl has other parameter types", e.name)
            }
            e.type = types.t_invalid
            return
        }
        if optional == nil {
            report_missing_member(c, e, "procedure")
            return
        }
        if required {
            error_in(c, impl.impl_schema.entry_file, impl.impl_schema.directive_span, "the impl '%s' of the interface '%s' does not declare '%s', which is required when its '#required_if' condition is true", impl.impl_schema.name, e.module.iface.name, e.name)
            note_in(c, e.file, required_if.span, "the condition is here")
        }
        e.kind = .Proc
        e.type = types.t_invalid
        e.missing_optional = true
        return
    }
    if ie.kind != .Poly_Proc || ie.poly_proc == nil {
        error_in(c, ie.file, ie.span, "'%s' in the impl '%s' must be a polymorphic procedure: the interface '%s' declares one", e.name, impl.impl_schema.name, e.module.iface.name)
        note_in(c, e.file, e.span, "'%s' is declared here", e.name)
        e.type = types.t_invalid
        return
    }
    ptmpl := ie.poly_proc
    ok    := check_poly_member_signature(c, e, itmpl, ie)
    if c.yielded {
        return
    }
    if ptmpl.modify != nil && ptmpl.modify_from == nil {
        error_in(c, ie.file, ptmpl.modify.span, "'%s' in the impl '%s' cannot have '#modify': only the interface '%s' gives the '#modify' of its procedures", e.name, impl.impl_schema.name, e.module.iface.name)
        ok = false
    }
    if !ok {
        e.type = types.t_invalid
        return
    }
    if set := e.overload_set; set != nil {
        for other in set.overloads {
            if other != e && other.state == .Resolved && other.kind == .Poly_Proc && other.poly_proc == ptmpl {
                error(c, e.span, "'%s' has two polymorphic procedures with the same parameter types in the interface '%s': an impl cannot give one procedure for each", e.name, e.module.iface.name)
                note_in(c, other.file, other.span, "the other procedure is here")
                e.type = types.t_invalid
                return
            }
        }
    }
    if itmpl.modify != nil {
        ptmpl.modify = itmpl.modify
        ptmpl.modify_from = itmpl
    }
    e.kind = .Poly_Proc
    e.poly_proc = ptmpl
    e.type = types.t_void
}

// A call of the polymorphic impl procedure tmpl needs the #modify of its interface procedure:
// resolves the interface member first, which installs it. False when the task yields.
@(private)
resolve_impl_template_member :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template) -> bool {
    inst := tmpl.module != nil ? tmpl.module.instance : nil
    if inst == nil {
        return true
    }
    ie, found := tmpl.module.export_scope.entities[tmpl.name]
    if !found {
        return true
    }
    own := ie.kind == .Poly_Proc && ie.poly_proc == tmpl
    if ie.kind == .Overload_Set {
        for m in ie.overloads {
            own ||= m.kind == .Poly_Proc && m.poly_proc == tmpl
        }
    }
    me: ^Entity
    me, found = inst.export_scope.entities[tmpl.name]
    if !own || !found {
        return true
    }
    members := me.kind == .Overload_Set ? me.overloads[:] : []^Entity{me}
    for m in members {
        if m.state == .Resolved || m == c.active_entity || c.final_pass {
            continue
        }
        yield_entity(c, m)
        return false
    }
    return true
}

// The polymorphic impl procedure ie has the signature of the interface template itmpl: the same
// polymorph names, parameter and result names and types, and default values. Errors point at the impl.
@(private = "file")
check_poly_member_signature :: proc(c: ^Checker, e: ^Entity, itmpl: ^Poly_Proc_Template, ie: ^Entity) -> bool {
    ptmpl := ie.poly_proc
    pt, ipt := itmpl.lit.type, ptmpl.lit.type
    impl_name := e.module.impl_mod.impl_schema.name
    iface     := e.module.iface.name
    same      := len(pt.params) == len(ipt.params) && len(pt.results) == len(ipt.results) && len(itmpl.poly_names) == len(ptmpl.poly_names)
    for i in 0 ..< len(itmpl.poly_names) {
        if !same {
            break
        }
        same = itmpl.poly_names[i] == ptmpl.poly_names[i]
    }
    if same {
        ie_entity := new(Entity, context.temp_allocator)
        ie_entity^ = {kind = .Poly_Proc, poly_proc = itmpl}
        it, iok := overload_params(c, ie_entity)
        if c.yielded {
            return false
        }
        pt_, pok := overload_params(c, ie)
        if c.yielded {
            return false
        }
        if iok && pok {
            same = it == pt_
        } else {
            for list, k in ([2][]^ast.Field{pt.params, pt.results}) {
                other := k == 0 ? ipt.params : ipt.results
                for f, i in list {
                    g := other[i]
                    if f.is_poly != g.is_poly || (f.type == nil) != (g.type == nil) || f.type != nil && strip_space(node_text(e.file, f.type)) != strip_space(node_text(ie.file, g.type)) {
                        same = false
                    }
                }
            }
        }
    }
    if !same {
        error_in(c, ie.file, ie.span, "'%s' in the impl '%s' does not have the signature of the polymorphic procedure of the interface '%s'", e.name, impl_name, iface)
        note_in(c, e.file, e.span, "the interface declares '%s' here", e.name)
        return false
    }
    ok := true
    for f, i in pt.params {
        g := ipt.params[i]
        if field_name(f) != field_name(g) || f.is_poly != g.is_poly {
            error_in(c, ie.file, g.span, "parameter %d of '%s' is '%s' in the impl '%s' and '%s' in the interface '%s'", i + 1, e.name, field_name(g), impl_name, field_name(f), iface)
            ok = false
        } else if !same_default(c, e.file, f.default_value, ie.file, g.default_value) {
            error_in(c, ie.file, g.span, "the default value of the parameter '%s' of '%s' in the impl '%s' is not the one of the interface '%s'", field_name(g), e.name, impl_name, iface)
            ok = false
        }
    }
    for f, i in pt.results {
        g := ipt.results[i]
        if field_name(f) != field_name(g) {
            error_in(c, ie.file, g.span, "result %d of '%s' is '%s' in the impl '%s' and '%s' in the interface '%s'", i + 1, e.name, field_name(g), impl_name, field_name(f), iface)
            ok = false
        }
    }
    if !ok {
        note_in(c, e.file, e.span, "the interface declares '%s' here", e.name)
    }
    return ok
}

// The polymorphic procedure of the impl declaration ie (a procedure or an overload set) with the
// parameter types of the interface template itmpl, or nil. Without canonical parameter types the
// signature text decides. ok is false when the task yields.
@(private = "file")
pick_impl_poly_proc :: proc(c: ^Checker, ie: ^Entity, e: ^Entity, itmpl: ^Poly_Proc_Template) -> (^Entity, bool) {
    members := []^Entity{ie}
    if ie.kind == .Overload_Set {
        list, ok := resolve_overloads(c, ie.overloads[:])
        if !ok {
            return nil, false
        }
        members = list
    }
    it_entity := Entity{
        kind      = .Poly_Proc,
        poly_proc = itmpl,
    }
    it, it_ok := overload_params(c, &it_entity)
    if c.yielded {
        return nil, false
    }
    for m in members {
        if m.kind != .Poly_Proc || m.poly_proc == nil || !same_poly_positions(&it_entity, m) {
            continue
        }
        if !it_ok {
            if same_params_text(e.file, itmpl.lit.type, m.file, m.poly_proc.lit.type) {
                return m, true
            }
            continue
        }
        mt, m_ok := overload_params(c, m)
        if c.yielded {
            return nil, false
        }
        if m_ok && mt.is_variadic == it.is_variadic && same_types(mt.params, it.params) {
            return m, true
        }
    }
    return nil, true
}

// True when the parameters of two procedure types have the same compile-time flags and type text.
@(private = "file")
same_params_text :: proc(file: ^source.Source_File, pt: ^ast.Proc_Type, other_file: ^source.Source_File, other: ^ast.Proc_Type) -> bool {
    if len(pt.params) != len(other.params) {
        return false
    }
    for f, i in pt.params {
        g := other.params[i]
        if f.is_poly != g.is_poly || (f.type == nil) != (g.type == nil) || f.type != nil && strip_space(node_text(file, f.type)) != strip_space(node_text(other_file, g.type)) {
            return false
        }
    }
    return true
}

// The procedure of the impl declaration ie (a procedure or an overload set) with the type t, or
// nil. Other procedures with the name are private to the impl. ok is false when the task yields.
@(private = "file")
pick_impl_proc :: proc(c: ^Checker, ie: ^Entity, t: ^types.Type) -> (^Entity, bool) {
    if ie.kind != .Overload_Set {
        return ie.type == t ? ie : nil, true
    }
    members, ok := resolve_overloads(c, ie.overloads[:])
    if !ok {
        return nil, false
    }
    for m in members {
        if m.kind == .Proc && m.type == t {
            return m, true
        }
    }
    return nil, true
}

// #required_if FLAG: a constant bool.
@(private = "file")
check_required_if :: proc(c: ^Checker, d: ^ast.Directive) -> (bool, bool) {
    if d.operand == nil {
        return false, false
    }
    x := check_expr(c, d.operand, types.t_bool)
    if !use_as_value(c, &x, d.operand) || is_bad(x) {
        return false, false
    }
    if x.mode != .Const || !types.is_boolean(x.type) {
        error(c, d.operand.span, "'#required_if' needs a constant bool, such as a required constant of the interface")
        return false, false
    }
    convert(c, &x, types.t_bool, d.operand)
    return x.value.(bool), true
}

// Yields early when a non-overloaded impl member is not ready yet, before checking the interface signature.
@(private = "file")
wait_impl_member_ready :: proc(c: ^Checker, e: ^Entity) -> bool {
    impl      := e.module.impl_mod
    ie, found := impl.export_scope.entities[e.name]
    if !found {
        if impl.open_producers > 0 && !c.final_pass {
            yield_module_member(c, impl, e.name)
            return false
        }
        return true
    }
    if ie.kind == .Overload_Set {
        return true
    }
    if ie.state != .Resolved && !c.final_pass {
        yield_entity(c, ie)
        return false
    }
    return true
}

@(private = "file")
is_signature_impl :: proc(ie: ^Entity) -> bool {
    if ie.decl == nil || ie.index >= len(ie.decl.values) {
        return false
    }
    d, ok := ie.decl.values[ie.index].derived.(^ast.Directive)
    return ok && d.name == "signature"
}

// The impl procedure ie has exactly the signature of the interface procedure: types, names,
// default values and #compile_time. Errors point at the impl.
@(private = "file")
check_member_signature :: proc(c: ^Checker, e: ^Entity, pt: ^ast.Proc_Type, t: ^types.Type, ie: ^Entity) -> bool {
    ipt       := ie.proc_lit.type
    impl_name := e.module.impl_mod.impl_schema.name
    iface     := e.module.iface.name
    ok        := true
    if has_invalid_part(t) {
        return false // the interface declaration has an error
    }
    if ie.type != t {
        error_in(c, ie.file, ie.span, "'%s' in the impl '%s' has the type %s; the interface '%s' declares %s", e.name, impl_name, type_name(ie.type), iface, type_name(t))
        ok = false
    } else if is_signature_impl(ie) {
        return true
    } else {
        for f, i in pt.params {
            if i >= len(ipt.params) {
                break
            }
            g := ipt.params[i]
            if field_name(f) != field_name(g) {
                error_in(c, ie.file, g.span, "parameter %d of '%s' is '%s' in the impl '%s' and '%s' in the interface '%s'", i + 1, e.name, field_name(g), impl_name, field_name(f), iface)
                ok = false
            } else if !same_default(c, e.file, f.default_value, ie.file, g.default_value) {
                error_in(c, ie.file, g.span, "the default value of the parameter '%s' of '%s' in the impl '%s' is not the one of the interface '%s'", field_name(g), e.name, impl_name, iface)
                ok = false
            }
        }
        for f, i in pt.results {
            if i >= len(ipt.results) {
                break
            }
            g := ipt.results[i]
            if field_name(f) != field_name(g) {
                error_in(c, ie.file, g.span, "result %d of '%s' is '%s' in the impl '%s' and '%s' in the interface '%s'", i + 1, e.name, field_name(g), impl_name, field_name(f), iface)
                ok = false
            }
        }
        if has_proc_directive(pt, "compile_time") != is_compile_time_lit(ie.proc_lit) {
            if has_proc_directive(pt, "compile_time") {
                error_in(c, ie.file, ie.span, "'%s' in the impl '%s' must be '#compile_time', as in the interface '%s'", e.name, impl_name, iface)
            } else {
                error_in(c, ie.file, ie.span, "'%s' in the impl '%s' cannot be '#compile_time': the interface '%s' declares a procedure for runtime", e.name, impl_name, iface)
            }
            ok = false
        }
    }
    if !ok {
        note_in(c, e.file, e.span, "the interface declares '%s' here", e.name)
    }
    return ok
}

// True when a parameter or result type of the procedure type t is invalid or points to an invalid type.
@(private = "file")
has_invalid_part :: proc(t: ^types.Type) -> bool {
    for list in ([2][]^types.Type{t.params, t.results}) {
        for p in list {
            for x := p; x != nil; x = x.elem {
                if x.kind == .Invalid {
                    return true
                }
                if x.kind != .Pointer && x.kind != .Slice && x.kind != .Array && x.kind != .Dynamic_Array {
                    break
                }
            }
        }
    }
    return false
}

@(private = "file")
field_name :: proc(f: ^ast.Field) -> string {
    return f.name != nil ? f.name.name : ""
}

// Two parameter defaults are the same: both absent, the same constant, or the same text.
@(private = "file")
same_default :: proc(c: ^Checker, file_a: ^source.Source_File, a: ^ast.Node, file_b: ^source.Source_File, b: ^ast.Node) -> bool {
    if a == nil || b == nil {
        return a == b
    }
    va, has_a := c.out.values[a]
    vb, has_b := c.out.values[b]
    if has_a && has_b {
        return va == vb
    }
    return strip_space(node_text(file_a, a)) == strip_space(node_text(file_b, b))
}

@(private = "file")
node_text :: proc(file: ^source.Source_File, n: ^ast.Node) -> string {
    text := file.text
    if int(n.span.hi) > len(text) || n.span.lo > n.span.hi {
        return ""
    }
    return text[n.span.lo:n.span.hi]
}

@(private = "file")
strip_space :: proc(s: string) -> string {
    b := strings.builder_make(context.temp_allocator)
    for ch in transmute([]byte)s {
        if ch != ' ' && ch != '\t' && ch != '\r' && ch != '\n' {
            strings.write_byte(&b, ch)
        }
    }
    return strings.to_string(b)
}

// f :: #signature { ... } in an impl: a procedure with the signature of the interface procedure f.
@(private)
signature_lit :: proc(c: ^Checker, e: ^Entity, sd: ^ast.Directive) -> ^ast.Proc_Lit {
    if lit, ok := c.signature_lits[sd]; ok {
        return lit
    }
    inst := e.module != nil ? e.module.instance : nil
    if inst == nil || e.owner != nil || e.is_file_private {
        error(c, sd.span, "'#signature' is only allowed for a procedure of the interface in an impl")
        return nil
    }
    if inst.open_producers > 0 && !c.final_pass {
        yield_module_member(c, inst, e.name)
        return nil
    }
    pt: ^ast.Proc_Type
    if me, found := inst.export_scope.entities[e.name]; found && me.kind == .Overload_Set {
        error(c, sd.span, "'%s' is overloaded in the interface '%s'; '#signature' is not allowed for an overloaded procedure. Write the signature", e.name, inst.iface.name)
        return nil
    } else if found && me.decl != nil && me.index < len(me.decl.values) {
        #partial switch v in me.decl.values[me.index].derived {
        case ^ast.Proc_Type:
            pt = v
        case ^ast.Proc_Lit:
            pt = v.type
        }
    }
    if pt == nil {
        error(c, sd.span, "'%s' is not a procedure of the interface '%s'", e.name, inst.iface.name)
        return nil
    }
    sig  := ast.clone_node(pt, c.parse_allocator).derived.(^ast.Proc_Type)
    // The member directives stay in the interface. The names point at #signature.
    dirs := make([dynamic]^ast.Directive, c.parse_allocator)
    for d in sig.directives {
        switch d.name {
        case "default", "optional", "required_if", "modify":
        case:
            append(&dirs, d)
        }
    }
    sig.directives = dirs[:]
    sig.span = sd.span
    for list in ([2][]^ast.Field{sig.params, sig.results}) {
        for f in list {
            f.span = sd.span
            if f.name != nil {
                f.name.span = sd.span
            }
        }
    }
    lit := ast.new_node(ast.Proc_Lit, sd.span, c.parse_allocator)
    lit.type = sig
    lit.body = sd.block
    c.signature_lits[sd] = lit
    return lit
}

// #where cond; in an impl: the impl can be bound only when cond is true.
@(private)
check_where :: proc(c: ^Checker, pr: Pending_Run) {
    d := pr.directive
    if d.operand == nil {
        return
    }
    x := check_expr(c, d.operand, types.t_bool)
    if !use_as_value(c, &x, d.operand) || is_bad(x) {
        return
    }
    if x.mode != .Const || !types.is_boolean(x.type) {
        error(c, d.operand.span, "the condition of '#where' must be a constant bool")
        return
    }
    convert(c, &x, types.t_bool, d.operand)
    impl := pr.module
    if x.value.(bool) {
        impl.where_true += 1
        return
    }
    impl.where_false = true
    if co := impl.check_only; co != nil && co.impl == impl {
        co.where_false = true
        return
    }
    error_in(c, impl.import_file, impl.import_dir.span, "the impl '%s' of the interface '%s' cannot be bound here: its '#where' condition is false", impl.impl_schema.name, impl.instance.iface.name)
    note_in(c, pr.file, d.span, "the condition is here")
}

// #exists(name) or #exists(Module.name): a constant bool.
@(private)
check_exists :: proc(c: ^Checker, d: ^ast.Directive) -> Operand {
    if len(d.args) != 1 {
        error(c, d.span, "'#exists' takes one name")
        return invalid()
    }
    e: ^Entity
    #partial switch v in d.args[0].derived {
    case ^ast.Ident:
        res := lookup(c.scope, v.name)
        if res.ambiguous {
            return {mode = .Const, type = types.t_bool, value = true}
        }
        if res.entity == nil && can_wait_for_name(c) {
            yield_name(c, c.scope, v.name)
            return invalid()
        }
        e = res.entity
    case ^ast.Selector:
        field, is_ident := v.field.derived.(^ast.Ident)
        x               := check_expr(c, v.expr, nil)
        if x.mode == .Invalid {
            return invalid()
        }
        if x.mode != .Module || !is_ident {
            error(c, d.args[0].span, "'#exists' takes a name or a module member, such as 'Gfx.drawMeshTasks'")
            return invalid()
        }
        found: bool
        e, found = x.mod.export_scope.entities[field.name]
        if !found && can_wait_for_module_member(c, x.mod) {
            yield_module_member(c, x.mod, field.name)
            return invalid()
        }
    case:
        error(c, d.args[0].span, "'#exists' takes a name or a module member, such as 'Gfx.drawMeshTasks'")
        return invalid()
    }
    if e != nil && e.state != .Resolved && is_optional_member(e) {
        if !c.final_pass {
            yield_entity(c, e)
            return invalid()
        }
    }
    return {mode = .Const, type = types.t_bool, value = e != nil && !e.missing_optional}
}

// True for an #optional procedure of an interface instance.
@(private = "file")
is_optional_member :: proc(e: ^Entity) -> bool {
    if e.module == nil || e.module.iface == nil || e.decl == nil || e.index >= len(e.decl.values) {
        return false
    }
    pt, ok := e.decl.values[e.index].derived.(^ast.Proc_Type)
    return ok && has_proc_directive(pt, "optional")
}

// Code outside the impl uses an opaque interface type only through pointers. Polymorphic code
// is checked at the call: a type argument of a call outside the impl cannot be opaque.
@(private)
check_opaque_use :: proc(c: ^Checker, t: ^types.Type, span: source.Span) -> bool {
    if t == nil || t.opaque_owner == nil || t.opaque_owner == rawptr(c.module) || in_poly_instance(c) {
        return true
    }
    error(c, span, "%s is an opaque type of an interface: code outside its impl can only use a pointer to it", type_name(t))
    return false
}

@(private)
check_opaque_args :: proc(c: ^Checker, args: []Poly_Arg, span: source.Span) -> bool {
    for arg in args {
        if arg.is_type && !check_opaque_use(c, arg.type, span) {
            return false
        }
    }
    return true
}

// True while the checker is in the signature or body of a polymorphic instance.
@(private = "file")
in_poly_instance :: proc(c: ^Checker) -> bool {
    return c.in_poly_sig || c.poly_struct_depth > 0 || c.proc_info != nil && c.proc_info.poly_depth > 0
}
