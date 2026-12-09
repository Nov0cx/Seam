// Deep AST cloning for polymorphic struct and procedure instantiation and for inserted code.
// Preserves source spans so diagnostics, IR and debug info point at the original source.
package ast

import "core:mem"

// Changes a clone. replace is called for each node of a ^Node slot or a []^Node list before it
// is cloned: it gives the nodes that take its place, or false to clone the node. In a slot
// (in_list false) it must give one node. ident is called for each cloned identifier.
Clone_Hook :: struct {
    replace: proc(data: rawptr, n: ^Node, in_list: bool) -> ([]^Node, bool),
    ident:   proc(data: rawptr, original, clone: ^Ident),
    // Called for each node that is copied, after its children.
    cloned:  proc(data: rawptr, original, clone: ^Node),
    data:    rawptr,
}

clone_node :: proc(n: ^Node, allocator := context.allocator, hook: ^Clone_Hook = nil) -> ^Node {
    if n == nil {
        return nil
    }
    if hook != nil && hook.replace != nil {
        if out, replaced := hook.replace(hook.data, n, false); replaced {
            assert(len(out) == 1)
            return out[0]
        }
    }
    return clone_node_only(n, allocator, hook)
}

@(private)
clone_node_only :: proc(n: ^Node, allocator: mem.Allocator, hook: ^Clone_Hook) -> ^Node {
    c := clone_by_kind(n, allocator, hook)
    if hook != nil && hook.cloned != nil && c != nil {
        hook.cloned(hook.data, n, c)
    }
    return c
}

@(private)
clone_by_kind :: proc(n: ^Node, allocator: mem.Allocator, hook: ^Clone_Hook) -> ^Node {
    switch v in n.derived {
    case ^File:
        c := new_node(File, v.span, allocator)
        c.file = v.file
        c.stmts = clone_nodes(v.stmts, allocator, hook)
        return c
    case ^Bad:
        return new_node(Bad, v.span, allocator)
    case ^Ident:
        return clone_ident(v, allocator, hook)
    case ^Basic_Lit:
        c := new_node(Basic_Lit, v.span, allocator)
        c.kind = v.kind
        c.text = v.text
        return c
    case ^Unary:
        c := new_node(Unary, v.span, allocator)
        c.op = v.op
        c.expr = clone_node(v.expr, allocator, hook)
        return c
    case ^Binary:
        c := new_node(Binary, v.span, allocator)
        c.op = v.op
        c.left = clone_node(v.left, allocator, hook)
        c.right = clone_node(v.right, allocator, hook)
        return c
    case ^Paren:
        c := new_node(Paren, v.span, allocator)
        c.expr = clone_node(v.expr, allocator, hook)
        return c
    case ^Call:
        c := new_node(Call, v.span, allocator)
        c.expr = clone_node(v.expr, allocator, hook)
        c.args = clone_nodes(v.args, allocator, hook)
        c.trailing = clone_block(v.trailing, allocator, hook)
        return c
    case ^Field_Value:
        c := new_node(Field_Value, v.span, allocator)
        c.name = clone_node(v.name, allocator, hook)
        c.value = clone_node(v.value, allocator, hook)
        return c
    case ^Spread:
        c := new_node(Spread, v.span, allocator)
        c.expr = clone_node(v.expr, allocator, hook)
        return c
    case ^Index:
        c := new_node(Index, v.span, allocator)
        c.expr = clone_node(v.expr, allocator, hook)
        c.index = clone_node(v.index, allocator, hook)
        return c
    case ^Selector:
        c := new_node(Selector, v.span, allocator)
        c.expr = clone_node(v.expr, allocator, hook)
        c.field = clone_node(v.field, allocator, hook)
        return c
    case ^Deref:
        c := new_node(Deref, v.span, allocator)
        c.expr = clone_node(v.expr, allocator, hook)
        return c
    case ^Or_Branch:
        c := new_node(Or_Branch, v.span, allocator)
        c.kind = v.kind
        c.expr = clone_node(v.expr, allocator, hook)
        return c
    case ^Or_Else:
        c := new_node(Or_Else, v.span, allocator)
        c.expr = clone_node(v.expr, allocator, hook)
        c.fallback = clone_node(v.fallback, allocator, hook)
        return c
    case ^Implicit_Selector:
        c := new_node(Implicit_Selector, v.span, allocator)
        c.name = clone_ident(v.name, allocator, hook)
        return c
    case ^Compound_Lit:
        c := new_node(Compound_Lit, v.span, allocator)
        c.type = clone_node(v.type, allocator, hook)
        c.elems = clone_nodes(v.elems, allocator, hook)
        c.is_array = v.is_array
        return c
    case ^Cast:
        c := new_node(Cast, v.span, allocator)
        c.type = clone_node(v.type, allocator, hook)
        c.expr = clone_node(v.expr, allocator, hook)
        return c
    case ^Ifx:
        c := new_node(Ifx, v.span, allocator)
        c.cond = clone_node(v.cond, allocator, hook)
        c.then_expr = clone_node(v.then_expr, allocator, hook)
        c.else_expr = clone_node(v.else_expr, allocator, hook)
        c.is_static = v.is_static
        c.hint = v.hint
        return c
    case ^Switch:
        c := new_node(Switch, v.span, allocator)
        c.subject = clone_node(v.subject, allocator, hook)
        c.cases = clone_cases(v.cases, allocator, hook)
        c.is_complete = v.is_complete
        return c
    case ^Proc_Lit:
        return clone_proc_lit(v, allocator, hook)
    case ^Proc_Type:
        return clone_proc_type(v, allocator, hook)
    case ^Struct_Type:
        c := new_node(Struct_Type, v.span, allocator)
        c.is_union = v.is_union
        c.poly_params = clone_fields(v.poly_params, allocator, hook)
        c.directives = clone_directives(v.directives, allocator, hook)
        c.members = clone_nodes(v.members, allocator, hook)
        c.has_body = v.has_body
        return c
    case ^Enum_Type:
        c := new_node(Enum_Type, v.span, allocator)
        c.is_flags = v.is_flags
        c.backing = clone_node(v.backing, allocator, hook)
        c.members = clone_nodes(v.members, allocator, hook)
        return c
    case ^Array_Type:
        c := new_node(Array_Type, v.span, allocator)
        c.len = clone_node(v.len, allocator, hook)
        c.is_dynamic = v.is_dynamic
        c.elem = clone_node(v.elem, allocator, hook)
        return c
    case ^Relative_Ptr_Type:
        c := new_node(Relative_Ptr_Type, v.span, allocator)
        c.offset_type = clone_node(v.offset_type, allocator, hook)
        c.elem = clone_node(v.elem, allocator, hook)
        return c
    case ^Variadic_Type:
        c := new_node(Variadic_Type, v.span, allocator)
        c.elem = clone_node(v.elem, allocator, hook)
        return c
    case ^Poly:
        c := new_node(Poly, v.span, allocator)
        c.name = clone_ident(v.name, allocator, hook)
        return c
    case ^Directive:
        return clone_directive(v, allocator, hook)
    case ^Block:
        return clone_block(v, allocator, hook)
    case ^Expr_Stmt:
        c := new_node(Expr_Stmt, v.span, allocator)
        c.expr = clone_node(v.expr, allocator, hook)
        return c
    case ^Decl:
        c := new_node(Decl, v.span, allocator)
        c.names = clone_nodes(v.names, allocator, hook)
        c.type = clone_node(v.type, allocator, hook)
        c.values = clone_nodes(v.values, allocator, hook)
        c.is_constant = v.is_constant
        c.directives = clone_directives(v.directives, allocator, hook)
        c.notes = clone_notes(v.notes, allocator, hook)
        return c
    case ^Assign:
        c := new_node(Assign, v.span, allocator)
        c.op = v.op
        c.lhs = clone_nodes(v.lhs, allocator, hook)
        c.rhs = clone_nodes(v.rhs, allocator, hook)
        return c
    case ^If:
        c := new_node(If, v.span, allocator)
        c.cond = clone_node(v.cond, allocator, hook)
        c.body = clone_node(v.body, allocator, hook)
        c.else_stmt = clone_node(v.else_stmt, allocator, hook)
        c.is_static = v.is_static
        c.hint = v.hint
        return c
    case ^Case_Clause:
        return clone_case(v, allocator, hook)
    case ^For:
        c := new_node(For, v.span, allocator)
        c.names = clone_idents(v.names, allocator, hook)
        c.by_pointer = v.by_pointer
        c.reverse = v.reverse
        c.reverse_if = clone_node(v.reverse_if, allocator, hook)
        c.iter = clone_node(v.iter, allocator, hook)
        c.body = clone_node(v.body, allocator, hook)
        return c
    case ^Return:
        c := new_node(Return, v.span, allocator)
        c.results = clone_nodes(v.results, allocator, hook)
        return c
    case ^Defer:
        c := new_node(Defer, v.span, allocator)
        c.stmt = clone_node(v.stmt, allocator, hook)
        c.is_err = v.is_err
        return c
    case ^Branch:
        c := new_node(Branch, v.span, allocator)
        c.kind = v.kind
        return c
    case ^Using:
        c := new_node(Using, v.span, allocator)
        c.stmt = clone_node(v.stmt, allocator, hook)
        return c
    case ^Push_Context:
        c := new_node(Push_Context, v.span, allocator)
        c.expr = clone_node(v.expr, allocator, hook)
        c.body = clone_block(v.body, allocator, hook)
        return c
    case ^Backtick_Stmt:
        c := new_node(Backtick_Stmt, v.span, allocator)
        c.stmt = clone_node(v.stmt, allocator, hook)
        return c
    case ^Field:
        return clone_field(v, allocator, hook)
    case ^Note:
        return clone_note(v, allocator, hook)
    case ^Type_Ref:
        c := new_node(Type_Ref, v.span, allocator)
        c.type = v.type
        return c
    }
    return nil
}

clone_nodes :: proc(list: []^Node, allocator := context.allocator, hook: ^Clone_Hook = nil) -> []^Node {
    if len(list) == 0 {
        return nil
    }
    if hook != nil && hook.replace != nil {
        out := make([dynamic]^Node, 0, len(list), allocator)
        for n in list {
            if n == nil {
                append(&out, nil)
            } else if nodes, replaced := hook.replace(hook.data, n, true); replaced {
                append(&out, ..nodes)
            } else {
                append(&out, clone_node_only(n, allocator, hook))
            }
        }
        return out[:]
    }
    out := make([]^Node, len(list), allocator)
    for n, i in list {
        out[i] = clone_node(n, allocator, hook)
    }
    return out
}

clone_ident :: proc(v: ^Ident, allocator := context.allocator, hook: ^Clone_Hook = nil) -> ^Ident {
    if v == nil {
        return nil
    }
    c := new_node(Ident, v.span, allocator)
    c.name = v.name
    c.backtick = v.backtick
    if hook != nil && hook.ident != nil {
        hook.ident(hook.data, v, c)
    }
    return c
}

clone_idents :: proc(list: []^Ident, allocator := context.allocator, hook: ^Clone_Hook = nil) -> []^Ident {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Ident, len(list), allocator)
    for id, i in list {
        out[i] = clone_ident(id, allocator, hook)
    }
    return out
}

clone_block :: proc(v: ^Block, allocator := context.allocator, hook: ^Clone_Hook = nil) -> ^Block {
    if v == nil {
        return nil
    }
    c := new_node(Block, v.span, allocator)
    c.stmts = clone_nodes(v.stmts, allocator, hook)
    return c
}

clone_field :: proc(v: ^Field, allocator := context.allocator, hook: ^Clone_Hook = nil) -> ^Field {
    if v == nil {
        return nil
    }
    c := new_node(Field, v.span, allocator)
    c.name = clone_ident(v.name, allocator, hook)
    c.is_poly = v.is_poly
    c.is_using = v.is_using
    c.type = clone_node(v.type, allocator, hook)
    c.default_value = clone_node(v.default_value, allocator, hook)
    return c
}

clone_fields :: proc(list: []^Field, allocator := context.allocator, hook: ^Clone_Hook = nil) -> []^Field {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Field, len(list), allocator)
    for f, i in list {
        out[i] = clone_field(f, allocator, hook)
    }
    return out
}

clone_directive :: proc(v: ^Directive, allocator := context.allocator, hook: ^Clone_Hook = nil) -> ^Directive {
    if v == nil {
        return nil
    }
    c := new_node(Directive, v.span, allocator)
    c.name = v.name
    c.target = clone_node(v.target, allocator, hook)
    c.args = clone_nodes(v.args, allocator, hook)
    c.params = clone_fields(v.params, allocator, hook)
    c.operand = clone_node(v.operand, allocator, hook)
    c.block = clone_block(v.block, allocator, hook)
    c.result = clone_node(v.result, allocator, hook)
    c.flag = v.flag
    return c
}

clone_directives :: proc(list: []^Directive, allocator := context.allocator, hook: ^Clone_Hook = nil) -> []^Directive {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Directive, len(list), allocator)
    for d, i in list {
        out[i] = clone_directive(d, allocator, hook)
    }
    return out
}

clone_note :: proc(v: ^Note, allocator := context.allocator, hook: ^Clone_Hook = nil) -> ^Note {
    if v == nil {
        return nil
    }
    c := new_node(Note, v.span, allocator)
    c.name = v.name
    c.args = clone_nodes(v.args, allocator, hook)
    return c
}

clone_notes :: proc(list: []^Note, allocator := context.allocator, hook: ^Clone_Hook = nil) -> []^Note {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Note, len(list), allocator)
    for n, i in list {
        out[i] = clone_note(n, allocator, hook)
    }
    return out
}

clone_case :: proc(v: ^Case_Clause, allocator := context.allocator, hook: ^Clone_Hook = nil) -> ^Case_Clause {
    if v == nil {
        return nil
    }
    c := new_node(Case_Clause, v.span, allocator)
    c.values = clone_nodes(v.values, allocator, hook)
    c.body = clone_nodes(v.body, allocator, hook)
    c.hint = v.hint
    return c
}

clone_cases :: proc(list: []^Case_Clause, allocator := context.allocator, hook: ^Clone_Hook = nil) -> []^Case_Clause {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Case_Clause, len(list), allocator)
    for cc, i in list {
        out[i] = clone_case(cc, allocator, hook)
    }
    return out
}

clone_proc_type :: proc(v: ^Proc_Type, allocator := context.allocator, hook: ^Clone_Hook = nil) -> ^Proc_Type {
    if v == nil {
        return nil
    }
    c := new_node(Proc_Type, v.span, allocator)
    c.params = clone_fields(v.params, allocator, hook)
    c.results = clone_fields(v.results, allocator, hook)
    c.directives = clone_directives(v.directives, allocator, hook)
    c.notes = clone_notes(v.notes, allocator, hook)
    return c
}

clone_proc_lit :: proc(v: ^Proc_Lit, allocator := context.allocator, hook: ^Clone_Hook = nil) -> ^Proc_Lit {
    if v == nil {
        return nil
    }
    c := new_node(Proc_Lit, v.span, allocator)
    c.type = clone_proc_type(v.type, allocator, hook)
    c.body = clone_block(v.body, allocator, hook)
    return c
}
