// Deep AST cloning for polymorphic struct and procedure instantiation.
// Preserves source spans so diagnostics, IR and debug info point at the original source.
package ast

clone_node :: proc(n: ^Node, allocator := context.allocator) -> ^Node {
    if n == nil {
        return nil
    }
    switch v in n.derived {
    case ^File:
        c := new_node(File, v.span, allocator)
        c.file = v.file
        c.stmts = clone_nodes(v.stmts, allocator)
        return c
    case ^Bad:
        return new_node(Bad, v.span, allocator)
    case ^Ident:
        return clone_ident(v, allocator)
    case ^Basic_Lit:
        c := new_node(Basic_Lit, v.span, allocator)
        c.kind = v.kind
        c.text = v.text
        return c
    case ^Unary:
        c := new_node(Unary, v.span, allocator)
        c.op = v.op
        c.expr = clone_node(v.expr, allocator)
        return c
    case ^Binary:
        c := new_node(Binary, v.span, allocator)
        c.op = v.op
        c.left = clone_node(v.left, allocator)
        c.right = clone_node(v.right, allocator)
        return c
    case ^Paren:
        c := new_node(Paren, v.span, allocator)
        c.expr = clone_node(v.expr, allocator)
        return c
    case ^Call:
        c := new_node(Call, v.span, allocator)
        c.expr = clone_node(v.expr, allocator)
        c.args = clone_nodes(v.args, allocator)
        c.trailing = clone_block(v.trailing, allocator)
        return c
    case ^Field_Value:
        c := new_node(Field_Value, v.span, allocator)
        c.name = clone_node(v.name, allocator)
        c.value = clone_node(v.value, allocator)
        return c
    case ^Spread:
        c := new_node(Spread, v.span, allocator)
        c.expr = clone_node(v.expr, allocator)
        return c
    case ^Index:
        c := new_node(Index, v.span, allocator)
        c.expr = clone_node(v.expr, allocator)
        c.index = clone_node(v.index, allocator)
        return c
    case ^Selector:
        c := new_node(Selector, v.span, allocator)
        c.expr = clone_node(v.expr, allocator)
        c.field = clone_node(v.field, allocator)
        return c
    case ^Deref:
        c := new_node(Deref, v.span, allocator)
        c.expr = clone_node(v.expr, allocator)
        return c
    case ^Or_Branch:
        c := new_node(Or_Branch, v.span, allocator)
        c.kind = v.kind
        c.expr = clone_node(v.expr, allocator)
        return c
    case ^Or_Else:
        c := new_node(Or_Else, v.span, allocator)
        c.expr = clone_node(v.expr, allocator)
        c.fallback = clone_node(v.fallback, allocator)
        return c
    case ^Implicit_Selector:
        c := new_node(Implicit_Selector, v.span, allocator)
        c.name = clone_ident(v.name, allocator)
        return c
    case ^Compound_Lit:
        c := new_node(Compound_Lit, v.span, allocator)
        c.type = clone_node(v.type, allocator)
        c.elems = clone_nodes(v.elems, allocator)
        c.is_array = v.is_array
        return c
    case ^Cast:
        c := new_node(Cast, v.span, allocator)
        c.type = clone_node(v.type, allocator)
        c.expr = clone_node(v.expr, allocator)
        return c
    case ^Ifx:
        c := new_node(Ifx, v.span, allocator)
        c.cond = clone_node(v.cond, allocator)
        c.then_expr = clone_node(v.then_expr, allocator)
        c.else_expr = clone_node(v.else_expr, allocator)
        c.is_static = v.is_static
        c.hint = v.hint
        return c
    case ^Switch:
        c := new_node(Switch, v.span, allocator)
        c.subject = clone_node(v.subject, allocator)
        c.cases = clone_cases(v.cases, allocator)
        c.is_complete = v.is_complete
        return c
    case ^Proc_Lit:
        return clone_proc_lit(v, allocator)
    case ^Proc_Type:
        return clone_proc_type(v, allocator)
    case ^Struct_Type:
        c := new_node(Struct_Type, v.span, allocator)
        c.is_union = v.is_union
        c.poly_params = clone_fields(v.poly_params, allocator)
        c.directives = clone_directives(v.directives, allocator)
        c.members = clone_nodes(v.members, allocator)
        c.has_body = v.has_body
        return c
    case ^Enum_Type:
        c := new_node(Enum_Type, v.span, allocator)
        c.is_flags = v.is_flags
        c.backing = clone_node(v.backing, allocator)
        c.members = clone_nodes(v.members, allocator)
        return c
    case ^Array_Type:
        c := new_node(Array_Type, v.span, allocator)
        c.len = clone_node(v.len, allocator)
        c.is_dynamic = v.is_dynamic
        c.elem = clone_node(v.elem, allocator)
        return c
    case ^Relative_Ptr_Type:
        c := new_node(Relative_Ptr_Type, v.span, allocator)
        c.offset_type = clone_node(v.offset_type, allocator)
        c.elem = clone_node(v.elem, allocator)
        return c
    case ^Variadic_Type:
        c := new_node(Variadic_Type, v.span, allocator)
        c.elem = clone_node(v.elem, allocator)
        return c
    case ^Poly:
        c := new_node(Poly, v.span, allocator)
        c.name = clone_ident(v.name, allocator)
        return c
    case ^Directive:
        return clone_directive(v, allocator)
    case ^Block:
        return clone_block(v, allocator)
    case ^Expr_Stmt:
        c := new_node(Expr_Stmt, v.span, allocator)
        c.expr = clone_node(v.expr, allocator)
        return c
    case ^Decl:
        c := new_node(Decl, v.span, allocator)
        c.names = clone_nodes(v.names, allocator)
        c.type = clone_node(v.type, allocator)
        c.values = clone_nodes(v.values, allocator)
        c.is_constant = v.is_constant
        c.directives = clone_directives(v.directives, allocator)
        c.notes = clone_notes(v.notes, allocator)
        return c
    case ^Assign:
        c := new_node(Assign, v.span, allocator)
        c.op = v.op
        c.lhs = clone_nodes(v.lhs, allocator)
        c.rhs = clone_nodes(v.rhs, allocator)
        return c
    case ^If:
        c := new_node(If, v.span, allocator)
        c.cond = clone_node(v.cond, allocator)
        c.body = clone_node(v.body, allocator)
        c.else_stmt = clone_node(v.else_stmt, allocator)
        c.is_static = v.is_static
        c.hint = v.hint
        return c
    case ^Case_Clause:
        return clone_case(v, allocator)
    case ^For:
        c := new_node(For, v.span, allocator)
        c.names = clone_idents(v.names, allocator)
        c.by_pointer = v.by_pointer
        c.reverse = v.reverse
        c.reverse_if = clone_node(v.reverse_if, allocator)
        c.iter = clone_node(v.iter, allocator)
        c.body = clone_node(v.body, allocator)
        return c
    case ^Return:
        c := new_node(Return, v.span, allocator)
        c.results = clone_nodes(v.results, allocator)
        return c
    case ^Defer:
        c := new_node(Defer, v.span, allocator)
        c.stmt = clone_node(v.stmt, allocator)
        c.is_err = v.is_err
        return c
    case ^Branch:
        c := new_node(Branch, v.span, allocator)
        c.kind = v.kind
        return c
    case ^Using:
        c := new_node(Using, v.span, allocator)
        c.stmt = clone_node(v.stmt, allocator)
        return c
    case ^Push_Context:
        c := new_node(Push_Context, v.span, allocator)
        c.expr = clone_node(v.expr, allocator)
        c.body = clone_block(v.body, allocator)
        return c
    case ^Backtick_Stmt:
        c := new_node(Backtick_Stmt, v.span, allocator)
        c.stmt = clone_node(v.stmt, allocator)
        return c
    case ^Field:
        return clone_field(v, allocator)
    case ^Note:
        return clone_note(v, allocator)
    }
    return nil
}

clone_nodes :: proc(list: []^Node, allocator := context.allocator) -> []^Node {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Node, len(list), allocator)
    for n, i in list {
        out[i] = clone_node(n, allocator)
    }
    return out
}

clone_ident :: proc(v: ^Ident, allocator := context.allocator) -> ^Ident {
    if v == nil {
        return nil
    }
    c := new_node(Ident, v.span, allocator)
    c.name = v.name
    c.backtick = v.backtick
    return c
}

clone_idents :: proc(list: []^Ident, allocator := context.allocator) -> []^Ident {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Ident, len(list), allocator)
    for id, i in list {
        out[i] = clone_ident(id, allocator)
    }
    return out
}

clone_block :: proc(v: ^Block, allocator := context.allocator) -> ^Block {
    if v == nil {
        return nil
    }
    c := new_node(Block, v.span, allocator)
    c.stmts = clone_nodes(v.stmts, allocator)
    return c
}

clone_field :: proc(v: ^Field, allocator := context.allocator) -> ^Field {
    if v == nil {
        return nil
    }
    c := new_node(Field, v.span, allocator)
    c.name = clone_ident(v.name, allocator)
    c.is_poly = v.is_poly
    c.is_using = v.is_using
    c.type = clone_node(v.type, allocator)
    c.default_value = clone_node(v.default_value, allocator)
    return c
}

clone_fields :: proc(list: []^Field, allocator := context.allocator) -> []^Field {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Field, len(list), allocator)
    for f, i in list {
        out[i] = clone_field(f, allocator)
    }
    return out
}

clone_directive :: proc(v: ^Directive, allocator := context.allocator) -> ^Directive {
    if v == nil {
        return nil
    }
    c := new_node(Directive, v.span, allocator)
    c.name = v.name
    c.target = clone_node(v.target, allocator)
    c.args = clone_nodes(v.args, allocator)
    c.params = clone_fields(v.params, allocator)
    c.operand = clone_node(v.operand, allocator)
    c.block = clone_block(v.block, allocator)
    c.result = clone_node(v.result, allocator)
    c.flag = v.flag
    return c
}

clone_directives :: proc(list: []^Directive, allocator := context.allocator) -> []^Directive {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Directive, len(list), allocator)
    for d, i in list {
        out[i] = clone_directive(d, allocator)
    }
    return out
}

clone_note :: proc(v: ^Note, allocator := context.allocator) -> ^Note {
    if v == nil {
        return nil
    }
    c := new_node(Note, v.span, allocator)
    c.name = v.name
    c.args = clone_nodes(v.args, allocator)
    return c
}

clone_notes :: proc(list: []^Note, allocator := context.allocator) -> []^Note {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Note, len(list), allocator)
    for n, i in list {
        out[i] = clone_note(n, allocator)
    }
    return out
}

clone_case :: proc(v: ^Case_Clause, allocator := context.allocator) -> ^Case_Clause {
    if v == nil {
        return nil
    }
    c := new_node(Case_Clause, v.span, allocator)
    c.values = clone_nodes(v.values, allocator)
    c.body = clone_nodes(v.body, allocator)
    c.hint = v.hint
    return c
}

clone_cases :: proc(list: []^Case_Clause, allocator := context.allocator) -> []^Case_Clause {
    if len(list) == 0 {
        return nil
    }
    out := make([]^Case_Clause, len(list), allocator)
    for cc, i in list {
        out[i] = clone_case(cc, allocator)
    }
    return out
}

clone_proc_type :: proc(v: ^Proc_Type, allocator := context.allocator) -> ^Proc_Type {
    if v == nil {
        return nil
    }
    c := new_node(Proc_Type, v.span, allocator)
    c.params = clone_fields(v.params, allocator)
    c.results = clone_fields(v.results, allocator)
    c.directives = clone_directives(v.directives, allocator)
    c.notes = clone_notes(v.notes, allocator)
    return c
}

clone_proc_lit :: proc(v: ^Proc_Lit, allocator := context.allocator) -> ^Proc_Lit {
    if v == nil {
        return nil
    }
    c := new_node(Proc_Lit, v.span, allocator)
    c.type = clone_proc_type(v.type, allocator)
    c.body = clone_block(v.body, allocator)
    return c
}
