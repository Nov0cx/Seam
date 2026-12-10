package ast

import "core:fmt"
import "core:strings"

import "seam:compiler-bootstrap/lexer"

// Writes the tree as S-expressions. Expressions stay on one line; blocks put
// each statement on its own line.
to_string :: proc(n: ^Node, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    p := Printer{&b}
    if file, ok := n.derived.(^File); ok {
        for stmt in file.stmts {
            write(&p, stmt, 0)
            strings.write_byte(&b, '\n')
        }
    } else {
        write(&p, n, 0)
    }
    return strings.to_string(b)
}

@(private)
Printer :: struct {
    b: ^strings.Builder,
}

@(private)
op_text :: proc(op: lexer.Token_Kind) -> string {
    return lexer.token_kind_string[op]
}

@(private)
str :: proc(p: ^Printer, s: string) {
    strings.write_string(p.b, s)
}

@(private)
newline :: proc(p: ^Printer, depth: int) {
    strings.write_byte(p.b, '\n')
    for _ in 0 ..< depth {
        str(p, "    ")
    }
}

// Writes " x" for each node; nil prints as "_".
@(private)
items :: proc(p: ^Printer, nodes: []^Node, depth: int) {
    for n in nodes {
        str(p, " ")
        write(p, n, depth)
    }
}

@(private)
item :: proc(p: ^Printer, n: ^Node, depth: int) {
    str(p, " ")
    write(p, n, depth)
}

@(private)
group :: proc(p: ^Printer, nodes: []^Node, depth: int) {
    str(p, " (")
    for n, i in nodes {
        if i > 0 {
            str(p, " ")
        }
        write(p, n, depth)
    }
    str(p, ")")
}

@(private)
fields :: proc(p: ^Printer, list: []^Field, depth: int) {
    str(p, " (")
    for f, i in list {
        if i > 0 {
            str(p, " ")
        }
        write(p, f, depth)
    }
    str(p, ")")
}

@(private)
stmts :: proc(p: ^Printer, list: []^Node, depth: int) {
    for s in list {
        newline(p, depth + 1)
        write(p, s, depth + 1)
    }
}

@(private)
write :: proc(p: ^Printer, n: ^Node, depth: int) {
    if n == nil {
        str(p, "_")
        return
    }
    switch v in n.derived {
    case ^File:
        str(p, "(file")
        stmts(p, v.stmts, depth)
        str(p, ")")
    case ^Bad:
        str(p, "(bad)")
    case ^Ident:
        if v.backtick {
            str(p, "`")
        }
        str(p, v.name)
    case ^Basic_Lit:
        if v.kind == .Raw_String {
            fmt.sbprintf(p.b, "#string%q", v.text)
        } else {
            str(p, v.text)
        }
    case ^Unary:
        fmt.sbprintf(p.b, "(%s", op_text(v.op))
        item(p, v.expr, depth)
        str(p, ")")
    case ^Binary:
        fmt.sbprintf(p.b, "(%s", op_text(v.op))
        item(p, v.left, depth)
        item(p, v.right, depth)
        str(p, ")")
    case ^Paren:
        str(p, "(paren")
        item(p, v.expr, depth)
        str(p, ")")
    case ^Call:
        str(p, "(call")
        item(p, v.expr, depth)
        items(p, v.args, depth)
        if v.trailing != nil {
            item(p, v.trailing, depth)
        }
        str(p, ")")
    case ^Field_Value:
        str(p, "(=")
        item(p, v.name, depth)
        item(p, v.value, depth)
        str(p, ")")
    case ^Spread:
        str(p, "(..")
        item(p, v.expr, depth)
        str(p, ")")
    case ^Index:
        str(p, "(index")
        item(p, v.expr, depth)
        item(p, v.index, depth)
        str(p, ")")
    case ^Selector:
        str(p, "(.")
        item(p, v.expr, depth)
        item(p, v.field, depth)
        str(p, ")")
    case ^Deref:
        str(p, "(.*")
        item(p, v.expr, depth)
        str(p, ")")
    case ^Or_Branch:
        fmt.sbprintf(p.b, "(%s", op_text(v.kind))
        item(p, v.expr, depth)
        str(p, ")")
    case ^Or_Else:
        str(p, "(or_else")
        item(p, v.expr, depth)
        item(p, v.fallback, depth)
        str(p, ")")
    case ^Implicit_Selector:
        str(p, ".")
        str(p, v.name.name)
    case ^Compound_Lit:
        str(p, v.is_array ? "(.[]" : "(.{}")
        item(p, v.type, depth)
        items(p, v.elems, depth)
        str(p, ")")
    case ^Cast:
        str(p, "(cast")
        item(p, v.type, depth)
        item(p, v.expr, depth)
        str(p, ")")
    case ^Ifx:
        if v.is_static {
            str(p, "(#if")
        } else {
            switch v.hint {
            case .None:
                str(p, "(ifx")
            case .Likely:
                str(p, "(ifx #likely")
            case .Unlikely:
                str(p, "(ifx #unlikely")
            }
        }
        item(p, v.cond, depth)
        item(p, v.then_expr, depth)
        item(p, v.else_expr, depth)
        str(p, ")")
    case ^Switch:
        str(p, v.is_complete ? "(switch #complete" : "(switch")
        item(p, v.subject, depth)
        for c in v.cases {
            newline(p, depth + 1)
            write(p, c, depth + 1)
        }
        str(p, ")")
    case ^Proc_Lit:
        str(p, "(proc")
        write_proc_type(p, v.type, depth)
        item(p, v.body, depth)
        str(p, ")")
    case ^Proc_Type:
        str(p, "(proc-type")
        write_proc_type(p, v, depth)
        str(p, ")")
    case ^Struct_Type:
        str(p, v.is_union ? "(union" : "(struct")
        if len(v.poly_params) > 0 {
            fields(p, v.poly_params, depth)
        }
        for d in v.directives {
            item(p, d, depth)
        }
        if v.has_body {
            stmts(p, v.members, depth)
        }
        str(p, ")")
    case ^Enum_Type:
        str(p, v.is_flags ? "(enum_flags" : "(enum")
        item(p, v.backing, depth)
        stmts(p, v.members, depth)
        str(p, ")")
    case ^Array_Type:
        switch {
        case v.is_dynamic:
            str(p, "([..]")
        case v.len == nil:
            str(p, "([]")
        case:
            str(p, "([")
            write(p, v.len, depth)
            str(p, "]")
        }
        item(p, v.elem, depth)
        str(p, ")")
    case ^Relative_Ptr_Type:
        str(p, "(~")
        item(p, v.offset_type, depth)
        item(p, v.elem, depth)
        str(p, ")")
    case ^Variadic_Type:
        str(p, "(..")
        if v.elem != nil {
            item(p, v.elem, depth)
        }
        str(p, ")")
    case ^Poly:
        str(p, "$")
        str(p, v.name.name)
    case ^Directive:
        str(p, "(#")
        str(p, v.name)
        if v.target != nil {
            item(p, v.target, depth)
        }
        if v.operand != nil {
            item(p, v.operand, depth)
        }
        if v.args != nil {
            group(p, v.args, depth)
        }
        if v.params != nil {
            fields(p, v.params, depth)
        }
        if v.result != nil {
            str(p, " ->")
            item(p, v.result, depth)
        }
        if v.block != nil {
            item(p, v.block, depth)
        }
        if v.flag {
            str(p, " #distinct")
        }
        str(p, ")")
    case ^Block:
        str(p, "(block")
        stmts(p, v.stmts, depth)
        str(p, ")")
    case ^Expr_Stmt:
        write(p, v.expr, depth)
    case ^Decl:
        switch {
        case v.is_constant:
            str(p, "(::")
        case v.values == nil:
            str(p, "(:")
        case:
            str(p, "(:=")
        }
        group(p, v.names, depth)
        item(p, v.type, depth)
        items(p, v.values, depth)
        for d in v.directives {
            item(p, d, depth)
        }
        for note in v.notes {
            item(p, note, depth)
        }
        str(p, ")")
    case ^Assign:
        fmt.sbprintf(p.b, "(%s", op_text(v.op))
        group(p, v.lhs, depth)
        group(p, v.rhs, depth)
        str(p, ")")
    case ^If:
        if v.is_static {
            str(p, "(#if")
        } else {
            switch v.hint {
            case .None:
                str(p, "(if")
            case .Likely:
                str(p, "(if #likely")
            case .Unlikely:
                str(p, "(if #unlikely")
            }
        }
        item(p, v.cond, depth)
        if v.body != nil {
            item(p, v.body, depth)
        }
        if v.else_stmt != nil {
            str(p, " else")
            item(p, v.else_stmt, depth)
        }
        str(p, ")")
    case ^Case_Clause:
        switch v.hint {
        case .None:
            str(p, "(case")
        case .Likely:
            str(p, "(case #likely")
        case .Unlikely:
            str(p, "(case #unlikely")
        }
        group(p, v.values, depth)
        stmts(p, v.body, depth)
        str(p, ")")
    case ^For:
        str(p, "(for")
        if v.by_pointer {
            str(p, " *")
        }
        if v.reverse {
            str(p, " <")
        }
        if v.reverse_if != nil {
            str(p, " <=")
            item(p, v.reverse_if, depth)
        }
        if len(v.names) > 0 {
            str(p, " (")
            for name, i in v.names {
                if i > 0 {
                    str(p, " ")
                }
                str(p, name.name)
            }
            str(p, ")")
        }
        item(p, v.iter, depth)
        item(p, v.body, depth)
        str(p, ")")
    case ^Return:
        str(p, "(return")
        items(p, v.results, depth)
        str(p, ")")
    case ^Defer:
        str(p, v.is_err ? "(errdefer" : "(defer")
        item(p, v.stmt, depth)
        str(p, ")")
    case ^Branch:
        str(p, op_text(v.kind))
    case ^Using:
        str(p, "(using")
        item(p, v.stmt, depth)
        str(p, ")")
    case ^Push_Context:
        str(p, "(push_context")
        item(p, v.expr, depth)
        item(p, v.body, depth)
        str(p, ")")
    case ^Backtick_Stmt:
        str(p, "(`")
        item(p, v.stmt, depth)
        str(p, ")")
    case ^Field:
        str(p, "(")
        if v.is_using {
            str(p, "using ")
        }
        if v.is_poly {
            str(p, "$")
        }
        if v.name != nil {
            str(p, v.name.name)
        } else {
            str(p, "_")
        }
        item(p, v.type, depth)
        if v.default_value != nil {
            str(p, " =")
            item(p, v.default_value, depth)
        }
        str(p, ")")
    case ^Note:
        str(p, "@")
        str(p, v.name)
        if v.args != nil {
            group(p, v.args, depth)
        }
    case ^Type_Ref:
        str(p, "(type)")
    }
}

@(private)
write_proc_type :: proc(p: ^Printer, t: ^Proc_Type, depth: int) {
    fields(p, t.params, depth)
    str(p, " ->")
    fields(p, t.results, depth)
    for d in t.directives {
        item(p, d, depth)
    }
    for note in t.notes {
        item(p, note, depth)
    }
}
