// Lifecycle directives of interface procedures: #creates, #creates(when = flag), #borrows, #destroys(param).
package check

import "core:slice"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"

// True for the names of the lifecycle directives.
@(private)
is_lifecycle_directive :: proc(name: string) -> bool {
    return name == "creates" || name == "destroys" || name == "borrows"
}

// The lifecycle directives of every interface, checked on the procedures of its first instance.
// An interface procedure that returns a pointer to an opaque type of the interface has #creates or
// #borrows; each type that a procedure creates has exactly one #destroys procedure.
@(private)
check_lifecycle_directives :: proc(c: ^Checker) {
    schemas := make([dynamic]^Interface_Schema, context.temp_allocator)
    for _, s in c.interface_schemas {
        if s != nil && s.first_instance != nil {
            append(&schemas, s)
        }
    }
    slice.sort_by(schemas[:], proc(a, b: ^Interface_Schema) -> bool {
        return a.entry_file.path < b.entry_file.path
    })
    for s in schemas {
        check_instance_lifecycle(c, s.first_instance)
    }
}

@(private = "file")
Lifecycle_Proc :: struct {
    e:  ^Entity,
    pt: ^ast.Proc_Type,
}

@(private = "file")
check_instance_lifecycle :: proc(c: ^Checker, inst: ^Module) {
    opaque := make(map[string]bool, context.temp_allocator)
    procs  := make([dynamic]Lifecycle_Proc, context.temp_allocator)
    for _, e in inst.export_scope.entities {
        list := []^Entity{e}
        if e.kind == .Overload_Set {
            list = e.overloads[:]
        }
        for m in list {
            if m.decl == nil || m.owner != nil || m.index >= len(m.decl.values) || m.module != inst {
                continue
            }
            #partial switch v in m.decl.values[m.index].derived {
            case ^ast.Struct_Type:
                if !v.has_body {
                    opaque[m.name] = true
                }
            case ^ast.Proc_Type:
                append(&procs, Lifecycle_Proc{m, v})
            case ^ast.Proc_Lit:
                append(&procs, Lifecycle_Proc{m, v.type})
            }
        }
    }
    slice.sort_by(procs[:], proc(a, b: Lifecycle_Proc) -> bool {
        if a.e.file != b.e.file {
            return a.e.file.path < b.e.file.path
        }
        return a.e.span.lo < b.e.span.lo
    })

    creators   := make(map[string]Lifecycle_Proc, context.temp_allocator)
    destroyers := make(map[string]Lifecycle_Proc, context.temp_allocator)
    created    := make([dynamic]string, context.temp_allocator)
    for p in procs {
        e, pt := p.e, p.pt
        file     := e.file
        creates  := find_proc_directive(pt, "creates")
        borrows  := find_proc_directive(pt, "borrows")
        destroys := find_proc_directive(pt, "destroys")
        result   := len(pt.results) > 0 ? opaque_pointer_name(pt.results[0].type, opaque) : ""
        if creates != nil && borrows != nil {
            diag.error(c.diags, file, borrows.span, "'%s' cannot have both '#creates' and '#borrows'", e.name)
        }
        if result != "" && creates == nil && borrows == nil {
            diag.error(c.diags, file, e.span, "'%s' returns a pointer to the opaque type '%s': it needs '#creates' (a new object) or '#borrows' (an existing object)", e.name, result)
        }
        for n in ([2]^ast.Directive{creates, borrows}) {
            if n != nil && result == "" {
                diag.error(c.diags, file, n.span, "'#%s' is only for a procedure that returns a pointer to an opaque type of the interface", n.name)
            }
        }
        if creates != nil {
            check_creates_args(c, file, creates, pt)
            if result != "" && !(result in creators) {
                creators[result] = p
                append(&created, result)
            }
        }
        if borrows != nil && len(borrows.args) > 0 {
            diag.error(c.diags, file, borrows.args[0].span, "'#borrows' takes no arguments")
        }
        if destroys != nil {
            name := destroyed_type(c, file, destroys, pt, opaque)
            if name == "" {
                continue
            }
            if prev, has_prev := destroyers[name]; has_prev {
                diag.error(c.diags, file, destroys.span, "the opaque type '%s' has more than one '#destroys' procedure", name)
                diag.add(c.diags, .Note, prev.e.file, prev.e.span, "'%s' destroys it already", prev.e.name)
                continue
            }
            destroyers[name] = p
        }
    }
    for name in created {
        if !(name in destroyers) {
            p := creators[name]
            diag.error(c.diags, p.e.file, p.e.span, "'%s' creates objects of the opaque type '%s', but no procedure of the interface has '#destroys' for it", p.e.name, name)
        }
    }
}

// The name of the opaque type in '*Name' or '*Name(args)', or "".
@(private = "file")
opaque_pointer_name :: proc(t: ^ast.Node, opaque: map[string]bool) -> string {
    if t == nil {
        return ""
    }
    u, is_unary := t.derived.(^ast.Unary)
    if !is_unary || u.op != .Star {
        return ""
    }
    base := u.expr
    if call, is_call := base.derived.(^ast.Call); is_call {
        base = call.expr
    }
    if id, is_ident := base.derived.(^ast.Ident); is_ident && opaque[id.name] {
        return id.name
    }
    return ""
}

// #creates or #creates(when = flag): flag is a bool result of the procedure.
@(private = "file")
check_creates_args :: proc(c: ^Checker, file: ^source.Source_File, n: ^ast.Directive, pt: ^ast.Proc_Type) {
    for a in n.args {
        fv, named := a.derived.(^ast.Field_Value)
        key: ^ast.Ident
        if named {
            key, _ = fv.name.derived.(^ast.Ident)
        }
        if key == nil || key.name != "when" {
            diag.error(c.diags, file, a.span, "'#creates' takes only 'when = flag', where flag is a bool result")
            continue
        }
        flag, is_ident := fv.value.derived.(^ast.Ident)
        found          := false
        if is_ident {
            for f in pt.results {
                if f.name != nil && f.name.name == flag.name {
                    t, is_type := f.type.derived.(^ast.Ident)
                    found = is_type && t.name == "bool"
                }
            }
        }
        if !found {
            diag.error(c.diags, file, fv.value.span, "'when' names a result of type bool of the procedure")
        }
    }
}

// #destroys(param): param is a pointer to an opaque type of the interface. Gives the type name, or "".
@(private = "file")
destroyed_type :: proc(c: ^Checker, file: ^source.Source_File, n: ^ast.Directive, pt: ^ast.Proc_Type, opaque: map[string]bool) -> string {
    if len(n.args) != 1 {
        diag.error(c.diags, file, n.span, "'#destroys' takes the name of the parameter that it destroys: '#destroys(buffer)'")
        return ""
    }
    id, is_ident := n.args[0].derived.(^ast.Ident)
    if !is_ident {
        diag.error(c.diags, file, n.args[0].span, "'#destroys' takes the name of the parameter that it destroys: '#destroys(buffer)'")
        return ""
    }
    for f in pt.params {
        if f.name == nil || f.name.name != id.name {
            continue
        }
        name := opaque_pointer_name(f.type, opaque)
        if name == "" {
            diag.error(c.diags, file, id.span, "the parameter '%s' is not a pointer to an opaque type of the interface", id.name)
        }
        return name
    }
    diag.error(c.diags, file, id.span, "the procedure has no parameter '%s'", id.name)
    return ""
}
