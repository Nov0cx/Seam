// typeInfo(#interface "X") and typeInfo(instance): what the lowering writes as TypeInfoInterface and
// TypeInfoInterfaceInstance.
package check

import "core:fmt"
import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

Interface_Proc_Kind :: enum u32 {
    Required,
    Default,
    Optional,
    Compile_Time,
}

Interface_Lifecycle :: enum u32 {
    None,
    Creates,
    Borrows,
    Destroys,
}

// An interface as its file declares it. The notes of the procedures and which constants are required
// come from the first instance (complete_interface_info).
Interface_Info :: struct {
    name:     string,
    params:   []Interface_Param_Info,
    procs:    []Interface_Proc_Info,
    consts:   []Interface_Const_Info,
    types:    []Interface_Type_Info,
    impls:    []string,
    complete: bool,
}

Interface_Param_Info :: struct {
    name:           string,
    type:           ^types.Type, // nil for an instance parameter
    interface_name: string,      // the interface of an instance parameter
}

Interface_Proc_Info :: struct {
    name:          string,
    kind:          Interface_Proc_Kind,
    signature:     string, // the source text of the signature without its directives
    param_names:   []string,
    lifecycle:     Interface_Lifecycle,
    lifecycle_arg: string,
    notes:         []types.Note,
    conditional:   bool,        // declared inside a top-level '#if'
    span:          source.Span, // the declaration
}

Interface_Const_Info :: struct {
    name:        string,
    required:    bool,
    text:        string, // the source text after '::'
    conditional: bool,
    span:        source.Span,
}

Interface_Type_Info :: struct {
    name:        string,
    opaque:      bool,
    conditional: bool,
}

// An interface instance: the import arguments and the required constants of the bound impl.
Instance_Info :: struct {
    iface:     ^Interface_Info,
    impl_name: string,
    args:      []Instance_Arg_Info,
    consts:    []^Entity,
}

Instance_Arg_Info :: struct {
    name:  string,
    value: string,
}

// An interface instance that an import made, for the .InterfaceInstance message.
Instance_Event :: struct {
    iface_name: string,
    impl_name:  string,
    args:       []Instance_Arg_Info,
    file:       ^source.Source_File, // the import
    span:       source.Span,
    instance:   ^Module, // for implementationsOf
}

// An instance made by an import, for checkAllImplementations: its interface arguments.
@(private)
Instance_Record :: struct {
    inst:      ^Module,
    smi_canon: string,
    values:    []Value,
    mods:      []^Module,
}

// An instance of checkAllImplementations or implementationsOf, with the modules that its impl
// imports. Its diagnostics wait here until the check is done.
@(private)
Check_Only :: struct {
    diags:        diag.Diagnostics,
    smi_file:     ^source.Source_File,
    impl:         ^Module, // the impl whose #where decides where_false
    where_false:  bool,    // the tasks of these modules are not run
    in_check_all: bool,    // in Checker.check_all
}

// The argument of typeInfo for an interface or an instance: one of the two is set.
Interface_Type_Info_Use :: struct {
    iface:    ^Interface_Info,
    instance: ^Instance_Info,
}

// The interface info from the top-level declarations of the interface file root.
@(private)
make_interface_info :: proc(c: ^Checker, file: ^source.Source_File, root: ^ast.File, name, dir: string, params: []Module_Param) -> ^Interface_Info {
    info := new(Interface_Info)
    info.name = strings.clone(name)

    ps := make([]Interface_Param_Info, len(params))
    for p, i in params {
        ps[i] = {name = p.name, type = p.iface == nil ? p.type : nil}
        if p.iface != nil {
            ps[i].interface_name = p.iface.name
        }
    }
    info.params = ps

    lists := Member_Lists{
        procs  = make([dynamic]Interface_Proc_Info),
        consts = make([dynamic]Interface_Const_Info),
        types  = make([dynamic]Interface_Type_Info),
    }
    add_member_infos(file, root.stmts, false, &lists)
    procs, consts, tys := lists.procs, lists.consts, lists.types
    info.procs = procs[:]
    info.consts = consts[:]
    info.types = tys[:]

    impls := list_impls(dir)
    info.impls = make([]string, len(impls))
    for impl, i in impls {
        info.impls[i] = strings.clone(impl)
    }
    return info
}

@(private = "file")
Member_Lists :: struct {
    procs:  [dynamic]Interface_Proc_Info,
    consts: [dynamic]Interface_Const_Info,
    types:  [dynamic]Interface_Type_Info,
}

// Adds the constant declarations of stmts to lists, also those inside top-level '#if' (conditional).
// A constant whose value has the form of a type is required until complete_interface_info decides.
@(private = "file")
add_member_infos :: proc(file: ^source.Source_File, stmts: []^ast.Node, conditional: bool, lists: ^Member_Lists) {
    for stmt in stmts {
        #partial switch s in stmt.derived {
        case ^ast.If:
            if !s.is_static {
                continue
            }
            for branch in ([2]^ast.Node{s.body, s.else_stmt}) {
                if branch == nil {
                    continue
                }
                if b, is_block := branch.derived.(^ast.Block); is_block {
                    add_member_infos(file, b.stmts, true, lists)
                } else {
                    add_member_infos(file, {branch}, true, lists)
                }
            }
            continue
        case ^ast.Decl:
        case:
            continue
        }
        d := stmt.derived.(^ast.Decl)
        if !d.is_constant || len(d.names) != len(d.values) {
            continue
        }
        for n, i in d.names {
            id, ok := n.derived.(^ast.Ident)
            if !ok || id.name == "_" {
                continue
            }
            value := d.values[i]
            #partial switch v in value.derived {
            case ^ast.Proc_Type:
                append(&lists.procs, proc_info_of(file, id.name, v, false, conditional, d.span))
            case ^ast.Proc_Lit:
                append(&lists.procs, proc_info_of(file, id.name, v.type, true, conditional, d.span))
            case ^ast.Struct_Type:
                append(&lists.types, Interface_Type_Info{name = id.name, opaque = !v.has_body, conditional = conditional})
            case ^ast.Enum_Type:
                append(&lists.types, Interface_Type_Info{name = id.name, conditional = conditional})
            case ^ast.Directive:
                if v.name == "type" {
                    append(&lists.types, Interface_Type_Info{name = id.name, conditional = conditional})
                }
            case ^ast.Ident, ^ast.Selector, ^ast.Array_Type, ^ast.Relative_Ptr_Type:
                append(&lists.consts, Interface_Const_Info{name = id.name, required = true, text = source_text(file, value), conditional = conditional, span = d.span})
            case ^ast.Unary:
                append(&lists.consts, Interface_Const_Info{name = id.name, required = v.op == .Star || v.op == .Tilde, text = source_text(file, value), conditional = conditional, span = d.span})
            case:
                append(&lists.consts, Interface_Const_Info{name = id.name, text = source_text(file, value), conditional = conditional, span = d.span})
            }
        }
    }
}

// Adds declarations produced by '#insert' in the first instance of an interface to its Interface_Info.
@(private)
add_inserted_interface_info :: proc(c: ^Checker, inst: ^Module, nodes: []^ast.Node, conditional: bool) {
    info  := inst.iface.info
    lists := Member_Lists{
        procs  = make([dynamic]Interface_Proc_Info, len(info.procs)),
        consts = make([dynamic]Interface_Const_Info, len(info.consts)),
        types  = make([dynamic]Interface_Type_Info, len(info.types)),
    }
    copy(lists.procs[:], info.procs)
    copy(lists.consts[:], info.consts)
    copy(lists.types[:], info.types)
    for stmt in nodes {
        f := inst.iface.entry_file
        if nf := c.out.node_files[stmt]; nf != nil {
            f = nf
        }
        add_member_infos(f, {stmt}, conditional, &lists)
    }
    info.procs = lists.procs[:]
    info.consts = lists.consts[:]
    info.types = lists.types[:]
}

// Takes the notes of the procedures and which constants are required from the first instance of
// the interface s, whose members are checked. ok is false when the task yields or an error is
// reported at span.
@(private)
complete_interface_info :: proc(c: ^Checker, s: ^Interface_Schema, span: source.Span) -> bool {
    info := s.info
    if info.complete {
        return true
    }
    inst := s.first_instance
    if inst == nil {
        error(c, span, "typeInfo of the interface '%s' needs an import of it that binds an impl", s.name)
        return false
    }
    if inst.open_producers > 0 && !c.final_pass {
        yield_module_member(c, inst, "")
        return false
    }
    for &p in info.procs {
        m := member_at(inst, p.name, p.span)
        if m == nil {
            continue
        }
        if m.state != .Resolved && !c.final_pass {
            yield_entity(c, m)
            return false
        }
        p.notes = m.notes
    }
    for &k in info.consts {
        m := member_at(inst, k.name, k.span)
        if m == nil {
            continue
        }
        if m.state != .Resolved && !c.final_pass {
            yield_entity(c, m)
            return false
        }
        if required, decided := s.required_consts[k.name]; decided {
            k.required = required
        }
    }
    info.complete = true
    return true
}

// The member of the instance inst with the name that the declaration at span declares, or nil
// when the instance does not have it (a declaration inside a false '#if').
@(private = "file")
member_at :: proc(inst: ^Module, name: string, span: source.Span) -> ^Entity {
    e, found := inst.export_scope.entities[name]
    if !found {
        return nil
    }
    if e.kind == .Overload_Set {
        for m in e.overloads {
            if m.decl != nil && m.decl.span == span {
                return m
            }
        }
        return nil
    }
    return e.decl != nil && e.decl.span == span ? e : nil
}

@(private = "file")
proc_info_of :: proc(file: ^source.Source_File, name: string, pt: ^ast.Proc_Type, has_body: bool, conditional: bool, span: source.Span) -> Interface_Proc_Info {
    p := Interface_Proc_Info{name = name, conditional = conditional, span = span}
    switch {
    case has_body:
        p.kind = .Default
    case find_proc_directive(pt, "compile_time") != nil:
        p.kind = .Compile_Time
    case find_proc_directive(pt, "optional") != nil:
        p.kind = .Optional
    }

    // The signature ends where its first directive or note starts.
    end := pt.span.hi
    for d in pt.directives {
        end = min(end, d.span.lo)
    }
    for n in pt.notes {
        end = min(end, n.span.lo)
    }
    p.signature = strings.trim_space(string(file.text[pt.span.lo:end]))

    names := make([]string, len(pt.params))
    for f, i in pt.params {
        if f.name != nil {
            names[i] = f.name.name
        }
    }
    p.param_names = names

    if d := find_proc_directive(pt, "creates"); d != nil {
        p.lifecycle = .Creates
        for a in d.args {
            if fv, named := a.derived.(^ast.Field_Value); named {
                if flag, is_ident := fv.value.derived.(^ast.Ident); is_ident {
                    p.lifecycle_arg = flag.name
                }
            }
        }
    } else if find_proc_directive(pt, "borrows") != nil {
        p.lifecycle = .Borrows
    } else if dd := find_proc_directive(pt, "destroys"); dd != nil {
        p.lifecycle = .Destroys
        if len(dd.args) == 1 {
            if param, is_ident := dd.args[0].derived.(^ast.Ident); is_ident {
                p.lifecycle_arg = param.name
            }
        }
    }
    return p
}

@(private = "file")
source_text :: proc(file: ^source.Source_File, n: ^ast.Node) -> string {
    return strings.trim_space(string(file.text[n.span.lo:n.span.hi]))
}

// The instance info of inst. ok is false when the task yields for a required constant.
@(private)
instance_info_of :: proc(c: ^Checker, inst: ^Module) -> (^Instance_Info, bool) {
    if inst.type_info != nil {
        return inst.type_info, true
    }
    if !complete_interface_info(c, inst.iface, {}) {
        return nil, false
    }
    iface  := inst.iface.info
    consts := make([dynamic]^Entity)
    for ci in iface.consts {
        if !ci.required {
            continue
        }
        e, found := inst.export_scope.entities[ci.name]
        if !found || e.kind != .Const {
            continue
        }
        if e.state != .Resolved {
            if !c.final_pass {
                yield_entity(c, e)
                delete(consts)
                return nil, false
            }
            continue
        }
        if e.type != nil && e.type.kind != .Invalid {
            append(&consts, e)
        }
    }

    info := new(Instance_Info)
    info^ = {iface = iface, impl_name = inst.impl_mod.impl_schema.name, args = instance_args(inst), consts = consts[:]}
    inst.type_info = info
    return info, true
}

// The arguments of inst as text: the interface parameters, then the impl parameters.
@(private)
instance_args :: proc(inst: ^Module) -> []Instance_Arg_Info {
    impl := inst.impl_mod
    args := make([dynamic]Instance_Arg_Info)
    for p in inst.iface.params {
        append(&args, Instance_Arg_Info{name = p.name, value = param_value_text(inst, p.name)})
    }
    for p in impl.impl_schema.params {
        append(&args, Instance_Arg_Info{name = p.name, value = param_value_text(impl, p.name)})
    }
    return args[:]
}

// The value of the parameter name of mod as text: a constant, or 'Interface.Impl' for an instance.
@(private = "file")
param_value_text :: proc(mod: ^Module, name: string) -> string {
    e, found := mod.export_scope.entities[name]
    if !found {
        return ""
    }
    if e.kind == .Module && e.mod != nil {
        return strings.clone(instance_display_name(e.mod))
    }
    switch v in e.value {
    case string:
        return fmt.aprintf("%q", v)
    case i128:
        return fmt.aprintf("%d", v)
    case f64:
        return fmt.aprintf("%v", v)
    case bool:
        return v ? "true" : "false"
    }
    return "null"
}
