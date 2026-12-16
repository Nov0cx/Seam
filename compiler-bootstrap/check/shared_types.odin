// Shared types of an interface: one type per interface, unless the declaration depends on the instance.
package check

import "core:slice"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// A top-level declaration of an interface file whose shared type is one per interface, unless a
// name in unknown depends on the instance.
@(private)
Shared_Decl :: struct {
    span:    source.Span,
    // After a '#load' or a bare '#import': the names, also through other declarations of the file,
    // that the file does not declare. The instance decides them (unknown_names_depend).
    unknown: []string,
}

// The top-level declarations of an interface file whose shared types are one per interface, by name.
// Found once from the syntax tree of the file.
@(private)
Shared_Independent :: map[string]Shared_Decl

// Finds the declarations of the interface file root that do not depend on the instance. A declaration
// depends on the instance when it names a parameter, 'impl', a procedure, an opaque type, a required
// constant or a declaration that depends on the instance. A declaration in a top-level '#if' depends on
// the instance. After a '#load', a bare '#import' or a top-level '#insert', a name that the file does
// not declare and that is not in universe is in the unknown list of the declaration and decided in the
// instance.
@(private)
find_independent_decls :: proc(root: ^ast.File, params: []Module_Param, universe: ^Scope) -> Shared_Independent {
    decls := make(map[string]^ast.Node, context.temp_allocator) // name -> value
    spans := make(map[string]source.Span, context.temp_allocator)
    dep   := make(map[string]bool, context.temp_allocator)
    for p in params {
        dep[p.name] = true
    }
    dep[IMPL_PARAM] = true
    undecided := false // after #load, a bare #import or #insert: the instance decides unknown names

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
            undecided ||= s.name == "load" || s.name == "insert"
        case ^ast.Expr_Stmt:
            if d, ok := s.expr.derived.(^ast.Directive); ok {
                undecided ||= d.name == "load" || d.name == "import" || d.name == "insert"
            }
        }
    }
    is_unknown :: proc(n: string, decls: map[string]^ast.Node, dep: map[string]bool, universe: ^Scope) -> bool {
        return !dep[n] && !(n in decls) && !(n in universe.entities)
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
                if dep[n] {
                    dep[name] = true
                    changed = true
                    break
                }
            }
        }
    }

    // The unknown names of each declaration, also through the declarations it names.
    unknown := make(map[string]map[string]bool, context.temp_allocator)
    if undecided {
        for name, names in refs {
            set := make(map[string]bool, context.temp_allocator)
            for n in names {
                if is_unknown(n, decls, dep, universe) {
                    set[n] = true
                }
            }
            unknown[name] = set
        }
        changed = true
        for changed {
            changed = false
            for name, names in refs {
                set := &unknown[name]
                for n in names {
                    if n == name || !(n in unknown) {
                        continue
                    }
                    for u in unknown[n] {
                        if !(u in set^) {
                            set^[u] = true
                            changed = true
                        }
                    }
                }
            }
        }
    }

    out := make(Shared_Independent)
    for name, span in spans {
        if dep[name] {
            continue
        }
        list := make([dynamic]string, 0, len(unknown[name]))
        for u in unknown[name] {
            append(&list, u)
        }
        slice.sort(list[:])
        out[name] = {span, list[:]}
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
    case ^ast.File, ^ast.Bad, ^ast.Basic_Lit, ^ast.Implicit_Selector, ^ast.Poly, ^ast.Branch, ^ast.Type_Ref:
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
    s := e.module.iface
    if s.instance_count <= 1 {
        return false
    }
    if e.in_static_if {
        return false
    }
    #partial switch v in d.values[e.index].derived {
    case ^ast.Struct_Type:
        if !v.has_body {
            return false
        }
    case ^ast.Enum_Type:
    case ^ast.Directive:
        if v.name != "type" || !v.flag {
            return false
        }
    case:
        return false
    }
    if e.insert_dir != nil {
        // A type produced by a top-level '#insert' in the interface file is shared across
        // instances unless the '#insert' operand or the declaration itself depends on the instance.
        names := make([dynamic]string, context.temp_allocator)
        collect_names(e.insert_dir.operand, &names)
        collect_names(d.values[e.index], &names)
        dep, ok := unknown_names_depend(c, e, names[:])
        if !ok {
            return true
        }
        if dep {
            return false
        }
    } else {
        if !s.independent_built {
            s.independent = find_independent_decls(s.root, s.params, c.universe)
            s.independent_built = true
        }
        sd, independent := s.independent[e.name]
        if !independent || e.file != s.entry_file || d.span != sd.span {
            return false
        }
        if len(sd.unknown) > 0 {
            dep, decided := s.unknown_dep[e.name]
            if !decided {
                ok: bool
                dep, ok = unknown_names_depend(c, e, sd.unknown)
                if !ok {
                    return true
                }
                s.unknown_dep[e.name] = dep
            }
            if dep {
                return false
            }
        }
    }
    first, has_first := s.shared_types[e.name]
    if !has_first {
        if s.first_any_instance != nil && e.module != s.first_any_instance && (s.first_any_instance.check_only == nil || !s.first_any_instance.check_only.where_false) {
            if first0, found0 := s.first_any_instance.export_scope.entities[e.name]; found0 && first0 != e {
                s.shared_types[e.name] = first0
                first, has_first = first0, true
            }
        }
        if !has_first {
            s.shared_types[e.name] = e
            return false
        }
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

// True when a name of the shared declaration e that its interface file does not declare depends on
// the instance. ok is false when the task yields.
@(private = "file")
unknown_names_depend :: proc(c: ^Checker, e: ^Entity, names: []string) -> (dep: bool, ok: bool) {
    visited := make(map[^Entity]bool, context.temp_allocator)
    for n in names {
        if name_depends(c, e.module, e.scope, n, &visited) or_return {
            return true, true
        }
    }
    return false, true
}

// The name, looked up from scope in the interface instance inst, depends on the instance:
// - a parameter, 'impl', a declaration in a top-level '#if' or a member of the interface;
// - a declaration of a '#load' file of the interface that names such a name;
// - a name of another module that a bare '#import' brings, when the arguments of the import name
//   such a name.
// Other names (other modules, universe) do not. ok is false when the task yields.
@(private = "file")
name_depends :: proc(c: ^Checker, inst: ^Module, scope: ^Scope, name: string, visited: ^map[^Entity]bool) -> (dep: bool, ok: bool) {
    s := inst.iface
    if name == IMPL_PARAM {
        return true, true
    }
    for p in s.params {
        if p.name == name {
            return true, true
        }
    }
    r   := lookup(scope, name)
    ent := r.entity
    if ent == nil {
        if inst.open_producers > 0 && !c.final_pass {
            yield_module_member(c, inst, name)
            return false, false
        }
        return false, true
    }
    if r.ambiguous {
        return true, true
    }
    if ent.module == nil {
        return false, true
    }
    if visited[ent] {
        return false, true
    }
    visited[ent] = true
    if ent.module != inst {
        tr := import_tracker_of(scope, inst, ent.module)
        if tr == nil || tr.directive == nil {
            return false, true
        }
        names := make([dynamic]string, context.temp_allocator)
        collect_list(tr.directive.args, &names)
        for n in names {
            if name_depends(c, inst, tr.scope, n, visited) or_return {
                return true, true
            }
        }
        return false, true
    }
    d := ent.decl
    if d == nil || ent.in_static_if || ent.kind == .Overload_Set {
        return true, true
    }
    if ent.insert_dir == nil && ent.file == s.entry_file {
        sd, independent := s.independent[ent.name]
        if !independent || d.span != sd.span {
            return true, true
        }
        for n in sd.unknown {
            if name_depends(c, inst, ent.scope, n, visited) or_return {
                return true, true
            }
        }
        return false, true
    }
    // A declaration of a #load file or an #insert in the interface.
    if !d.is_constant || ent.index >= len(d.values) || !shared_value_kind(d.values[ent.index]) {
        return true, true
    }
    names := make([dynamic]string, context.temp_allocator)
    if ent.insert_dir != nil {
        collect_names(ent.insert_dir.operand, &names)
    }
    collect_names(d.values[ent.index], &names)
    for n in names {
        if name_depends(c, inst, ent.scope, n, visited) or_return {
            return true, true
        }
    }
    return false, true
}

// The tracker of the bare import of m that scope or the instance inst sees.
@(private = "file")
import_tracker_of :: proc(scope: ^Scope, inst: ^Module, m: ^Module) -> ^Tracked_Import {
    for sc := scope; sc != nil; sc = sc.parent {
        if tr := sc.import_trackers[m]; tr != nil {
            return tr
        }
    }
    return inst.export_scope.import_trackers[m]
}
