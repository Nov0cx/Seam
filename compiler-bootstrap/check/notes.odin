// Notes: @name and @name(args) on declarations, struct and union fields and enum members.
package check

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/types"

// The notes of a declaration: the notes after it, and the notes after a procedure type in its
// type or value ('f :: () -> int @note { }', 'field: () -> int @note;').
@(private)
decl_note_nodes :: proc(d: ^ast.Decl, value: ^ast.Node) -> []^ast.Note {
    pt: ^ast.Proc_Type
    if value != nil {
        #partial switch v in value.derived {
        case ^ast.Proc_Lit:
            pt = v.type
        case ^ast.Proc_Type:
            pt = v // a procedure of an interface
        }
    }
    if pt == nil && d.type != nil {
        pt, _ = d.type.derived.(^ast.Proc_Type)
    }
    if pt == nil || len(pt.notes) == 0 {
        return d.notes
    }
    if len(d.notes) == 0 {
        return pt.notes
    }
    all := make([]^ast.Note, len(d.notes) + len(pt.notes), context.temp_allocator)
    copy(all, pt.notes)
    copy(all[len(pt.notes):], d.notes)
    return all
}

// Checks the arguments of notes. Each argument is a constant expression, positional or name = value.
// An untyped constant gets its default type.
@(private)
check_notes :: proc(c: ^Checker, notes: []^ast.Note) -> []types.Note {
    if len(notes) == 0 {
        return nil
    }
    out := make([]types.Note, len(notes))
    for n, i in notes {
        args := make([dynamic]types.Note_Arg, 0, len(n.args))
        for a in n.args {
            name       := ""
            value_node := a
            if fv, named := a.derived.(^ast.Field_Value); named {
                name = fv.name.derived.(^ast.Ident).name
                for prev in args {
                    if prev.name == name {
                        error(c, fv.name.span, "the note argument '%s' is given more than once", name)
                    }
                }
                value_node = fv.value
            }
            op := check_expr(c, value_node, nil)
            if c.yielded {
                return nil
            }
            if op.mode == .Invalid {
                continue
            }
            if op.mode != .Const {
                error(c, value_node.span, "a note argument must be a constant expression")
                continue
            }
            t := types.default_type(op.type)
            if !convert(c, &op, t, value_node) {
                continue
            }
            append(&args, types.Note_Arg{name = name, type = t, value = op.value})
        }
        out[i] = {name = n.name, args = args[:]}
    }
    return out
}

// Checks the notes of a declared entity. A struct, union, enum or distinct type that the
// declaration makes gets the notes too.
@(private)
check_entity_notes :: proc(c: ^Checker, e: ^Entity, d: ^ast.Decl) {
    value := e.index < len(d.values) ? d.values[e.index] : nil
    nodes := decl_note_nodes(d, value)
    if len(nodes) == 0 {
        return
    }
    e.notes = check_notes(c, nodes)
    if c.yielded || e.kind != .Type || value == nil {
        return
    }
    #partial switch v in value.derived {
    case ^ast.Struct_Type, ^ast.Enum_Type:
        e.type.notes = e.notes
    case ^ast.Directive:
        if v.name == "type" && v.flag {
            e.type.notes = e.notes
        }
    }
}
