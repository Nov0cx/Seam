// Shared types of an interface: one type per interface, unless the declaration depends on the instance.
package check

import "seam:compiler/ast"
import "seam:compiler/source"
import "seam:compiler/types"

// The top-level declarations of an interface file whose shared types are one per interface:
// name -> span of the declaration. Found once from the syntax tree of the file.
@(private)
Shared_Independent :: map[string]source.Span

// Finds the declarations of the interface file root that do not depend on the instance. A declaration
// depends on the instance when it names a parameter, 'impl', a procedure, an opaque type, a required
// constant or a declaration that depends on the instance. A declaration in a top-level '#if' depends on
// the instance. After a top-level '#load' or '#insert', or a bare '#import' that depends on the instance,
// a name that the file does not declare and that is not in universe also depends on it.
@(private)
find_independent_decls :: proc(root: ^ast.File, params: []Module_Param, universe: ^Scope) -> Shared_Independent {
    decls := make(map[string]^ast.Node, context.temp_allocator) // name -> value
    spans := make(map[string]source.Span, context.temp_allocator)
    dep   := make(map[string]bool, context.temp_allocator)
    for p in params {
        dep[p.name] = true
    }
    dep[IMPL_PARAM] = true
    unknown_dep := false
    imports     := make([dynamic]^ast.Directive, context.temp_allocator)

    for stmt in root.stmts {
        #partial switch s in stmt.derived {
        case ^ast.Decl:
            if !s.is_constant || len(s.names) != len(s.values) {
                for n in s.names {
                    if id, ok := n.derived.(^ast.Ident); ok {
                        dep[id.name] = true
                    }
                }
                continue
            }
            for n, i in s.names {
                id, ok := n.derived.(^ast.Ident)
                if !ok {
                    continue
                }
                if id.name in decls {
                    dep[id.name] = true // an overload set: procedures
                    continue
                }
                decls[id.name] = s.values[i]
                spans[id.name] = s.span
                if !shared_value_kind(s.values[i]) {
                    dep[id.name] = true
                }
            }
        case ^ast.If:
            mark_declared_names(stmt, &dep)
        case ^ast.Directive:
            if s.name == "load" || s.name == "insert" {
                unknown_dep = true
            }
        case ^ast.Expr_Stmt:
            if d, ok := s.expr.derived.(^ast.Directive); ok {
                if d.name == "load" || d.name == "insert" {
                    unknown_dep = true
                } else if d.name == "import" {
                    append(&imports, d)
                }
            }
        }
    }
    // A bare import whose arguments name a parameter or a declaration of the file.
    for d in imports {
        names := make([dynamic]string, context.temp_allocator)
        collect_names(d, &names)
        for n in names {
            if dep[n] || n in decls {
                unknown_dep = true
            }
        }
    }

    // The names that each declaration refers to.
    refs := make(map[string][]string, context.temp_allocator)
    for name, value in decls {
        names := make([dynamic]string, context.temp_allocator)
        collect_names(value, &names)
        refs[name] = names[:]
    }
    changed := true
    for changed {
        changed = false
        for name, names in refs {
            if dep[name] {
                continue
            }
            for n in names {
                is_dep := dep[n] || (unknown_dep && !(n in decls) && !(n in universe.entities))
                if is_dep {
                    dep[name] = true
                    changed = true
                    break
                }
            }
        }
    }

    out := make(Shared_Independent)
    for name, span in spans {
        if !dep[name] {
            out[name] = span
        }
    }
    return out
}

// True for a constant value that is a shared declaration when its names do not depend on the
// instance: a struct or union with a body, an enum, '#type', a literal or an expression of constants.
// Other values (a type expression is a required constant, a procedure, an opaque type) depend on it.
@(private = "file")
shared_value_kind :: proc(v: ^ast.Node) -> bool {
    #partial switch n in v.derived {
    case ^ast.Struct_Type:
        return n.has_body
    case ^ast.Enum_Type, ^ast.Basic_Lit, ^ast.Compound_Lit, ^ast.Binary, ^ast.Cast, ^ast.Paren, ^ast.Ifx:
        return true
    case ^ast.Unary:
        return n.op != .Star && n.op != .Tilde
    case ^ast.Directive:
        return n.name == "type" || n.name == "import" || n.name == "interface"
    }
    return false
}

// Marks the names that the declarations under n declare.
@(private = "file")
mark_declared_names :: proc(n: ^ast.Node, dep: ^map[string]bool) {
    if n == nil {
        return
    }
    #partial switch s in n.derived {
    case ^ast.Decl:
        for name in s.names {
            if id, ok := name.derived.(^ast.Ident); ok {
                dep[id.name] = true
            }
        }
    case ^ast.If:
        mark_declared_names(s.body, dep)
        mark_declared_names(s.else_stmt, dep)
    case ^ast.Block:
        for stmt in s.stmts {
            mark_declared_names(stmt, dep)
        }
    }
}

// Collects the names that n refers to. Field names, member names of selectors and named
// arguments are not references. More names than the references is safe: a name can only
// make a declaration depend on the instance.
@(private = "file")
collect_names :: proc(n: ^ast.Node, out: ^[dynamic]string) {
    if n == nil {
        return
    }
    switch v in n.derived {
    case ^ast.File, ^ast.Bad, ^ast.Basic_Lit, ^ast.Implicit_Selector, ^ast.Poly, ^ast.Branch:
    case ^ast.Ident:
        append(out, v.name)
    case ^ast.Unary:
        collect_names(v.expr, out)
    case ^ast.Binary:
        collect_names(v.left, out)
        collect_names(v.right, out)
    case ^ast.Paren:
        collect_names(v.expr, out)
    case ^ast.Call:
        collect_names(v.expr, out)
        collect_list(v.args, out)
        collect_names(v.trailing, out)
    case ^ast.Field_Value:
        collect_names(v.value, out)
    case ^ast.Spread:
        collect_names(v.expr, out)
    case ^ast.Index:
        collect_names(v.expr, out)
        collect_names(v.index, out)
    case ^ast.Selector:
        collect_names(v.expr, out)
    case ^ast.Deref:
        collect_names(v.expr, out)
    case ^ast.Or_Branch:
        collect_names(v.expr, out)
    case ^ast.Or_Else:
        collect_names(v.expr, out)
        collect_names(v.fallback, out)
    case ^ast.Compound_Lit:
        collect_names(v.type, out)
        collect_list(v.elems, out)
    case ^ast.Cast:
        collect_names(v.type, out)
        collect_names(v.expr, out)
    case ^ast.Ifx:
        collect_names(v.cond, out)
        collect_names(v.then_expr, out)
        collect_names(v.else_expr, out)
    case ^ast.Switch:
        collect_names(v.subject, out)
        for cc in v.cases {
            collect_names(cc, out)
        }
    case ^ast.Proc_Lit:
        collect_names(v.type, out)
        collect_names(v.body, out)
    case ^ast.Proc_Type:
        for f in v.params {
            collect_names(f, out)
        }
        for f in v.results {
            collect_names(f, out)
        }
        for d in v.directives {
            collect_names(d, out)
        }
    case ^ast.Struct_Type:
        for f in v.poly_params {
            collect_names(f, out)
        }
        for d in v.directives {
            collect_names(d, out)
        }
        collect_list(v.members, out)
    case ^ast.Enum_Type:
        collect_names(v.backing, out)
        for m in v.members {
            if _, is_name := m.derived.(^ast.Expr_Stmt); !is_name {
                collect_names(m, out)
            }
        }
    case ^ast.Array_Type:
        collect_names(v.len, out)
        collect_names(v.elem, out)
    case ^ast.Relative_Ptr_Type:
        collect_names(v.offset_type, out)
        collect_names(v.elem, out)
    case ^ast.Variadic_Type:
        collect_names(v.elem, out)
    case ^ast.Directive:
        collect_names(v.target, out)
        collect_list(v.args, out)
        for f in v.params {
            collect_names(f, out)
        }
        collect_names(v.operand, out)
        collect_names(v.block, out)
        collect_names(v.result, out)
    case ^ast.Block:
        collect_list(v.stmts, out)
    case ^ast.Expr_Stmt:
        collect_names(v.expr, out)
    case ^ast.Decl:
        collect_names(v.type, out)
        collect_list(v.values, out)
        for d in v.directives {
            collect_names(d, out)
        }
        for nt in v.notes {
            collect_names(nt, out)
        }
    case ^ast.Assign:
        collect_list(v.lhs, out)
        collect_list(v.rhs, out)
    case ^ast.If:
        collect_names(v.cond, out)
        collect_names(v.body, out)
        collect_names(v.else_stmt, out)
    case ^ast.Case_Clause:
        collect_list(v.values, out)
        collect_list(v.body, out)
    case ^ast.For:
        collect_names(v.reverse_if, out)
        collect_names(v.iter, out)
        collect_names(v.body, out)
    case ^ast.Return:
        collect_list(v.results, out)
    case ^ast.Defer:
        collect_names(v.stmt, out)
    case ^ast.Using:
        collect_names(v.stmt, out)
    case ^ast.Push_Context:
        collect_names(v.expr, out)
        collect_names(v.body, out)
    case ^ast.Backtick_Stmt:
        collect_names(v.stmt, out)
    case ^ast.Field:
        collect_names(v.type, out)
        collect_names(v.default_value, out)
    case ^ast.Note:
        collect_list(v.args, out)
    }
}

@(private = "file")
collect_list :: proc(list: []^ast.Node, out: ^[dynamic]string) {
    for n in list {
        collect_names(n, out)
    }
}

// A shared type of an interface instance that is one per interface takes the type of the first
// instance. True when e is resolved here or the task yields; false when resolve_constant checks
// the declaration.
@(private)
resolve_shared_type :: proc(c: ^Checker, e: ^Entity, d: ^ast.Decl) -> bool {
    s                 := e.module.iface
    span, independent := s.independent[e.name]
    if !independent || e.file != s.entry_file || d.span != span {
        return false
    }
    #partial switch v in d.values[e.index].derived {
    case ^ast.Struct_Type, ^ast.Enum_Type:
    case ^ast.Directive:
        if v.name != "type" || !v.flag {
            return false
        }
    case:
        return false
    }
    first, has_first := s.shared_types[e.name]
    if !has_first {
        s.shared_types[e.name] = e
        return false
    }
    if first == e {
        return false
    }
    if first.state != .Resolved {
        if !c.final_pass {
            yield_entity(c, first)
        } else {
            e.type = types.t_invalid
        }
        return true
    }
    e.kind = first.kind
    e.type = first.type
    e.poly_struct = first.poly_struct
    return true
}
