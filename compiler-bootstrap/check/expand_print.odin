// Prints a checked Seam file after #insert, #expand macros, forExpansion and generated interfaces.
package check

import "core:fmt"
import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/types"

// Returns Seam source code of root after expanding #insert, #expand macros and static #if.
expand_to_string :: proc(root: ^ast.File, out: ^Checked_File, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    p := Expand_Printer{b = &b, out = out}
    if root != nil {
        write_stmt_list(&p, root.stmts, 0)
    }
    return strings.to_string(b)
}

@(private = "file")
Expand_Printer :: struct {
    b:   ^strings.Builder,
    out: ^Checked_File,
}

@(private = "file")
str :: proc(p: ^Expand_Printer, s: string) {
    strings.write_string(p.b, s)
}

@(private = "file")
indent :: proc(p: ^Expand_Printer, depth: int) {
    for _ in 0 ..< depth {
        str(p, "    ")
    }
}

@(private = "file")
write_stmt_list :: proc(p: ^Expand_Printer, stmts: []^ast.Node, depth: int) {
    for s in stmts {
        write_stmt(p, s, depth)
    }
}

@(private = "file")
write_stmt :: proc(p: ^Expand_Printer, n: ^ast.Node, depth: int) {
    if n == nil {
        return
    }
    #partial switch v in n.derived {
    case ^ast.Expr_Stmt:
        if d, is_dir := v.expr.derived.(^ast.Directive); is_dir && d.name == "insert" {
            if nodes, ok := p.out.inserts[d]; ok {
                write_stmt_list(p, nodes, depth)
                return
            }
        }
        if call, is_call := v.expr.derived.(^ast.Call); is_call {
            if exp := p.out.expansions[call]; exp != nil {
                write_expansion_block(p, exp, depth, inline = false)
                return
            }
        }
        indent(p, depth)
        write_expr(p, v.expr, depth)
        str(p, ";\n")
    case ^ast.Decl:
        indent(p, depth)
        write_decl(p, v, depth)
        if !decl_ends_with_brace(v) {
            str(p, ";")
        }
        str(p, "\n")
        // If this declares a polymorphic struct with #insert and it was instantiated,
        // print each expanded instantiation as a comment + struct body.
        if v.is_constant && len(v.values) == 1 {
            if st, is_st := v.values[0].derived.(^ast.Struct_Type); is_st && len(st.poly_params) > 0 {
                if tmpl := p.out.poly_structs[st]; tmpl != nil && struct_has_insert(st.members) {
                    for inst in tmpl.instances {
                        if inst.members == nil || inst.type == nil {
                            continue
                        }
                        indent(p, depth)
                        fmt.sbprintf(p.b, "// expanded: %s\n", inst.type.name)
                        indent(p, depth)
                        str(p, st.is_union ? "union {\n" : "struct {\n")
                        write_stmt_list(p, inst.members, depth + 1)
                        indent(p, depth)
                        str(p, "}\n")
                    }
                }
            }
        }
    case ^ast.Assign:
        indent(p, depth)
        write_expr_list(p, v.lhs, depth)
        str(p, " ")
        str(p, lexer.token_kind_string[v.op])
        str(p, " ")
        write_expr_list(p, v.rhs, depth)
        str(p, ";\n")
    case ^ast.Block:
        indent(p, depth)
        str(p, "{\n")
        write_stmt_list(p, v.stmts, depth + 1)
        indent(p, depth)
        str(p, "}\n")
    case ^ast.If:
        if v.is_static {
            if taken, evaluated := p.out.static_ifs[v]; evaluated {
                branch := taken ? v.body : v.else_stmt
                if branch != nil {
                    if b, is_blk := branch.derived.(^ast.Block); is_blk {
                        write_stmt_list(p, b.stmts, depth)
                    } else {
                        write_stmt(p, branch, depth)
                    }
                }
                return
            }
        }
        indent(p, depth)
        write_if(p, v, depth)
    case ^ast.For:
        if info, ok := p.out.fors[v]; ok && info.kind == .Expansion && info.call != nil {
            if exp := p.out.expansions[info.call]; exp != nil {
                write_expansion_block(p, exp, depth, inline = false)
                return
            }
        }
        indent(p, depth)
        str(p, "for ")
        if v.by_pointer {
            str(p, "* ")
        }
        if v.reverse {
            if v.reverse_if != nil {
                str(p, "<=")
                write_expr(p, v.reverse_if, depth)
                str(p, " ")
            } else {
                str(p, "< ")
            }
        }
        if len(v.names) > 0 {
            for name, i in v.names {
                if i > 0 {
                    str(p, ", ")
                }
                write_expr(p, name, depth)
            }
            str(p, ": ")
        }
        write_expr(p, v.iter, depth)
        write_body(p, v.body, depth)
    case ^ast.Return:
        indent(p, depth)
        str(p, "return")
        if len(v.results) > 0 {
            str(p, " ")
            write_expr_list(p, v.results, depth)
        }
        str(p, ";\n")
    case ^ast.Defer:
        indent(p, depth)
        str(p, v.is_err ? "errdefer " : "defer ")
        write_inline_stmt(p, v.stmt, depth)
    case ^ast.Branch:
        indent(p, depth)
        str(p, v.kind == .Break ? "break;\n" : "continue;\n")
    case ^ast.Using:
        indent(p, depth)
        str(p, "using ")
        write_inline_stmt(p, v.stmt, depth)
    case ^ast.Push_Context:
        indent(p, depth)
        str(p, "push_context ")
        write_expr(p, v.expr, depth)
        write_body(p, v.body, depth)
    case ^ast.Backtick_Stmt:
        indent(p, depth)
        str(p, "`")
        write_inline_stmt(p, v.stmt, depth)
    case ^ast.Directive:
        if v.name == "insert" {
            if nodes, ok := p.out.inserts[v]; ok {
                write_stmt_list(p, nodes, depth)
                return
            }
        }
        indent(p, depth)
        write_directive(p, v, depth)
        if v.block == nil && (v.operand == nil || !node_is_stmt(v.operand)) {
            str(p, ";")
        }
        str(p, "\n")
    case ^ast.Bad:
        indent(p, depth)
        str(p, "/* bad */;\n")
    case:
        indent(p, depth)
        write_expr(p, n, depth)
        str(p, ";\n")
    }
}

@(private = "file")
write_inline_stmt :: proc(p: ^Expand_Printer, n: ^ast.Node, depth: int) {
    if n == nil {
        str(p, ";\n")
        return
    }
    #partial switch v in n.derived {
    case ^ast.Block:
        str(p, "{\n")
        write_stmt_list(p, v.stmts, depth + 1)
        indent(p, depth)
        str(p, "}\n")
    case ^ast.Expr_Stmt:
        if call, is_call := v.expr.derived.(^ast.Call); is_call {
            if exp := p.out.expansions[call]; exp != nil {
                str(p, "{\n")
                write_expansion_contents(p, exp, depth + 1)
                indent(p, depth)
                str(p, "}\n")
                return
            }
        }
        write_expr(p, v.expr, depth)
        str(p, ";\n")
    case ^ast.Decl:
        write_decl(p, v, depth)
        if !decl_ends_with_brace(v) {
            str(p, ";")
        }
        str(p, "\n")
    case ^ast.Assign:
        write_expr_list(p, v.lhs, depth)
        str(p, " ")
        str(p, lexer.token_kind_string[v.op])
        str(p, " ")
        write_expr_list(p, v.rhs, depth)
        str(p, ";\n")
    case ^ast.Return:
        str(p, "return")
        if len(v.results) > 0 {
            str(p, " ")
            write_expr_list(p, v.results, depth)
        }
        str(p, ";\n")
    case ^ast.Defer:
        str(p, v.is_err ? "errdefer " : "defer ")
        write_inline_stmt(p, v.stmt, depth)
    case ^ast.Branch:
        str(p, v.kind == .Break ? "break;\n" : "continue;\n")
    case:
        write_expr(p, n, depth)
        str(p, ";\n")
    }
}

@(private = "file")
write_expansion_block :: proc(p: ^Expand_Printer, exp: ^Expansion, depth: int, inline: bool) {
    if !inline {
        indent(p, depth)
    }
    str(p, "{\n")
    write_expansion_contents(p, exp, depth + 1)
    indent(p, depth)
    str(p, inline ? "}" : "}\n")
}

@(private = "file")
write_expansion_contents :: proc(p: ^Expand_Printer, exp: ^Expansion, depth: int) {
    if plan, ok := p.out.call_plans[exp.call]; ok {
        for param, i in exp.params {
            if param == nil || param.kind != .Var {
                continue
            }
            arg := plan_arg(plan, i)
            if arg == nil {
                continue
            }
            indent(p, depth)
            str(p, param.name)
            str(p, " := ")
            write_expr(p, arg, depth)
            str(p, ";\n")
        }
    }
    write_stmt_list(p, exp.body, depth)
}

@(private = "file")
write_if :: proc(p: ^Expand_Printer, v: ^ast.If, depth: int) {
    str(p, v.is_static ? "#if " : "if ")
    write_hint(p, v.hint)
    if sw, is_sw := v.cond.derived.(^ast.Switch); is_sw {
        if sw.is_complete {
            str(p, "#complete ")
        }
        write_expr(p, sw.subject, depth)
        str(p, " == {\n")
        for cc in sw.cases {
            indent(p, depth + 1)
            write_hint(p, cc.hint)
            str(p, "case")
            if len(cc.values) > 0 {
                str(p, " ")
                write_expr_list(p, cc.values, depth + 1)
            }
            str(p, ";\n")
            write_stmt_list(p, cc.body, depth + 2)
        }
        indent(p, depth)
        str(p, "}\n")
        return
    }
    write_expr(p, v.cond, depth)
    if v.else_stmt == nil {
        write_body(p, v.body, depth)
        return
    }
    if b, is_blk := v.body.derived.(^ast.Block); is_blk {
        str(p, " {\n")
        write_stmt_list(p, b.stmts, depth + 1)
        indent(p, depth)
        str(p, "} else ")
    } else {
        str(p, "\n")
        write_stmt(p, v.body, depth + 1)
        indent(p, depth)
        str(p, "else ")
    }
    if elif, is_elif := v.else_stmt.derived.(^ast.If); is_elif {
        write_if(p, elif, depth)
    } else if eb, is_eb := v.else_stmt.derived.(^ast.Block); is_eb {
        str(p, "{\n")
        write_stmt_list(p, eb.stmts, depth + 1)
        indent(p, depth)
        str(p, "}\n")
    } else {
        write_inline_stmt(p, v.else_stmt, depth)
    }
}

@(private = "file")
write_body :: proc(p: ^Expand_Printer, body: ^ast.Node, depth: int) {
    if body == nil {
        str(p, " {}\n")
        return
    }
    if b, is_blk := body.derived.(^ast.Block); is_blk {
        str(p, " {\n")
        write_stmt_list(p, b.stmts, depth + 1)
        indent(p, depth)
        str(p, "}\n")
        return
    }
    str(p, " ")
    write_inline_stmt(p, body, depth)
}

@(private = "file")
write_decl :: proc(p: ^Expand_Printer, v: ^ast.Decl, depth: int) {
    write_expr_list(p, v.names, depth)
    if v.is_constant {
        if v.type != nil {
            str(p, ": ")
            write_expr(p, v.type, depth)
            str(p, " : ")
        } else {
            str(p, " :: ")
        }
        write_expr_list(p, v.values, depth)
    } else if v.type != nil && len(v.values) > 0 {
        str(p, ": ")
        write_expr(p, v.type, depth)
        str(p, " = ")
        write_expr_list(p, v.values, depth)
    } else if v.type != nil {
        str(p, ": ")
        write_expr(p, v.type, depth)
    } else if len(v.values) > 0 {
        str(p, " := ")
        write_expr_list(p, v.values, depth)
    } else {
        str(p, ":")
    }
    for d in v.directives {
        str(p, " ")
        write_directive(p, d, depth)
    }
    for note in v.notes {
        str(p, " ")
        write_note(p, note, depth)
    }
}

@(private = "file")
write_expr :: proc(p: ^Expand_Printer, n: ^ast.Node, depth: int) {
    if n == nil {
        return
    }
    switch v in n.derived {
    case ^ast.File:
        write_stmt_list(p, v.stmts, depth)
    case ^ast.Bad:
        str(p, "/* bad */")
    case ^ast.Ident:
        if v.backtick {
            str(p, "`")
        }
        str(p, v.name)
    case ^ast.Basic_Lit:
        if v.kind == .Raw_String {
            fmt.sbprintf(p.b, "%q", v.text)
        } else {
            str(p, v.text)
        }
    case ^ast.Unary:
        str(p, lexer.token_kind_string[v.op])
        if v.op == .Xx {
            str(p, " ")
        }
        write_expr(p, v.expr, depth)
    case ^ast.Binary:
        write_expr(p, v.left, depth)
        if v.op == .Dot_Dot_Lt || v.op == .Dot_Dot_Eq || v.op == .Dot_Dot {
            str(p, lexer.token_kind_string[v.op])
        } else {
            str(p, " ")
            str(p, lexer.token_kind_string[v.op])
            str(p, " ")
        }
        write_expr(p, v.right, depth)
    case ^ast.Paren:
        str(p, "(")
        write_expr(p, v.expr, depth)
        str(p, ")")
    case ^ast.Call:
        if exp := p.out.expansions[v]; exp != nil {
            write_expansion_block(p, exp, depth, inline = true)
            return
        }
        write_expr(p, v.expr, depth)
        if v.trailing == nil || len(v.args) > 0 {
            str(p, "(")
            write_expr_list(p, v.args, depth)
            str(p, ")")
        }
        if v.trailing != nil {
            str(p, " {\n")
            write_stmt_list(p, v.trailing.stmts, depth + 1)
            indent(p, depth)
            str(p, "}")
        }
    case ^ast.Field_Value:
        write_expr(p, v.name, depth)
        str(p, " = ")
        write_expr(p, v.value, depth)
    case ^ast.Spread:
        str(p, "..")
        write_expr(p, v.expr, depth)
    case ^ast.Index:
        write_expr(p, v.expr, depth)
        str(p, "[")
        write_expr(p, v.index, depth)
        str(p, "]")
    case ^ast.Selector:
        write_expr(p, v.expr, depth)
        str(p, ".")
        write_expr(p, v.field, depth)
    case ^ast.Deref:
        write_expr(p, v.expr, depth)
        str(p, ".*")
    case ^ast.Or_Branch:
        write_expr(p, v.expr, depth)
        str(p, " ")
        str(p, lexer.token_kind_string[v.kind])
    case ^ast.Or_Else:
        write_expr(p, v.expr, depth)
        str(p, " or_else ")
        write_expr(p, v.fallback, depth)
    case ^ast.Implicit_Selector:
        str(p, ".")
        write_expr(p, v.name, depth)
    case ^ast.Compound_Lit:
        if v.type != nil {
            write_expr(p, v.type, depth)
        }
        str(p, v.is_array ? ".[" : ".{")
        write_expr_list(p, v.elems, depth)
        str(p, v.is_array ? "]" : "}")
    case ^ast.Cast:
        str(p, "cast(")
        write_expr(p, v.type, depth)
        str(p, ") ")
        write_expr(p, v.expr, depth)
    case ^ast.Ifx:
        str(p, v.is_static ? "#ifx " : "ifx ")
        write_hint(p, v.hint)
        write_expr(p, v.cond, depth)
        str(p, " then ")
        write_expr(p, v.then_expr, depth)
        if v.else_expr != nil {
            str(p, " else ")
            write_expr(p, v.else_expr, depth)
        }
    case ^ast.Switch:
        if v.is_complete {
            str(p, "#complete ")
        }
        write_expr(p, v.subject, depth)
    case ^ast.Proc_Lit:
        write_proc_type(p, v.type, depth)
        if v.body != nil {
            str(p, " {\n")
            write_stmt_list(p, v.body.stmts, depth + 1)
            indent(p, depth)
            str(p, "}")
        }
    case ^ast.Proc_Type:
        write_proc_type(p, v, depth)
    case ^ast.Struct_Type:
        str(p, v.is_union ? "union" : "struct")
        if len(v.poly_params) > 0 {
            str(p, " (")
            write_fields(p, v.poly_params, depth)
            str(p, ")")
        }
        for d in v.directives {
            str(p, " ")
            write_directive(p, d, depth)
        }
        if v.has_body {
            str(p, " {\n")
            write_stmt_list(p, v.members, depth + 1)
            indent(p, depth)
            str(p, "}")
        }
    case ^ast.Enum_Type:
        str(p, v.is_flags ? "enum_flags" : "enum")
        if v.backing != nil {
            str(p, " ")
            write_expr(p, v.backing, depth)
        }
        str(p, " {\n")
        write_stmt_list(p, v.members, depth + 1)
        indent(p, depth)
        str(p, "}")
    case ^ast.Array_Type:
        str(p, "[")
        if v.is_dynamic {
            str(p, "..")
        } else if v.len != nil {
            write_expr(p, v.len, depth)
        }
        str(p, "] ")
        write_expr(p, v.elem, depth)
    case ^ast.Relative_Ptr_Type:
        str(p, "~")
        if v.offset_type != nil {
            write_expr(p, v.offset_type, depth)
            str(p, " ")
        }
        write_expr(p, v.elem, depth)
    case ^ast.Variadic_Type:
        str(p, "..")
        write_expr(p, v.elem, depth)
    case ^ast.Poly:
        str(p, "$")
        write_expr(p, v.name, depth)
    case ^ast.Directive:
        if v.name == "insert" {
            if nodes, ok := p.out.inserts[v]; ok && len(nodes) == 1 {
                write_expr(p, nodes[0], depth)
                return
            }
        }
        write_directive(p, v, depth)
    case ^ast.Block:
        str(p, "{\n")
        write_stmt_list(p, v.stmts, depth + 1)
        indent(p, depth)
        str(p, "}")
    case ^ast.Expr_Stmt:
        write_expr(p, v.expr, depth)
    case ^ast.Decl:
        write_decl(p, v, depth)
    case ^ast.Assign:
        write_expr_list(p, v.lhs, depth)
        str(p, " ")
        str(p, lexer.token_kind_string[v.op])
        str(p, " ")
        write_expr_list(p, v.rhs, depth)
    case ^ast.If:
        write_if(p, v, depth)
    case ^ast.Case_Clause:
        str(p, "case ")
        write_expr_list(p, v.values, depth)
    case ^ast.For:
        write_stmt(p, n, depth)
    case ^ast.Return:
        str(p, "return")
        if len(v.results) > 0 {
            str(p, " ")
            write_expr_list(p, v.results, depth)
        }
    case ^ast.Defer:
        str(p, v.is_err ? "errdefer " : "defer ")
        write_expr(p, v.stmt, depth)
    case ^ast.Branch:
        str(p, v.kind == .Break ? "break" : "continue")
    case ^ast.Using:
        str(p, "using ")
        write_expr(p, v.stmt, depth)
    case ^ast.Push_Context:
        str(p, "push_context ")
        write_expr(p, v.expr, depth)
    case ^ast.Backtick_Stmt:
        str(p, "`")
        write_expr(p, v.stmt, depth)
    case ^ast.Field:
        write_field(p, v, depth)
    case ^ast.Note:
        write_note(p, v, depth)
    case ^ast.Type_Ref:
        str(p, types.to_string((^types.Type)(v.type), context.temp_allocator))
    }
}

@(private = "file")
write_proc_type :: proc(p: ^Expand_Printer, v: ^ast.Proc_Type, depth: int) {
    str(p, "(")
    write_fields(p, v.params, depth)
    str(p, ")")
    if len(v.results) > 0 {
        str(p, " -> ")
        if len(v.results) == 1 && v.results[0].name == nil {
            write_field(p, v.results[0], depth)
        } else {
            str(p, "(")
            write_fields(p, v.results, depth)
            str(p, ")")
        }
    }
    for d in v.directives {
        str(p, " ")
        write_directive(p, d, depth)
    }
    for note in v.notes {
        str(p, " ")
        write_note(p, note, depth)
    }
}

@(private = "file")
write_directive :: proc(p: ^Expand_Printer, v: ^ast.Directive, depth: int) {
    str(p, "#")
    str(p, v.name)
    if v.name == "assert" {
        if v.operand != nil {
            str(p, " ")
            write_expr(p, v.operand, depth)
        }
        if len(v.args) > 0 {
            str(p, ", ")
            write_expr_list(p, v.args, depth)
        }
        return
    }
    if v.name == "import" {
        if v.operand != nil {
            str(p, " ")
            write_expr(p, v.operand, depth)
        }
        if len(v.args) > 0 {
            str(p, "(")
            write_expr_list(p, v.args, depth)
            str(p, ")")
        }
        if v.flag {
            str(p, " #distinct")
        }
        return
    }
    if v.name == "type" && v.flag {
        str(p, ",distinct")
    }
    if v.target != nil {
        str(p, " ")
        write_expr(p, v.target, depth)
    }
    if len(v.params) > 0 {
        str(p, "(")
        write_fields(p, v.params, depth)
        str(p, ")")
    }
    if len(v.args) > 0 {
        if v.name == "implements" {
            str(p, ", ")
            write_expr_list(p, v.args, depth)
        } else {
            str(p, "(")
            write_expr_list(p, v.args, depth)
            str(p, ")")
        }
    }
    if v.result != nil {
        str(p, " -> ")
        write_expr(p, v.result, depth)
    }
    if v.operand != nil {
        str(p, " ")
        write_expr(p, v.operand, depth)
    }
    if v.block != nil {
        str(p, " {\n")
        write_stmt_list(p, v.block.stmts, depth + 1)
        indent(p, depth)
        str(p, "}")
    }
}

@(private = "file")
write_field :: proc(p: ^Expand_Printer, f: ^ast.Field, depth: int) {
    if f.is_using {
        str(p, "using ")
    }
    if f.name != nil {
        if f.is_poly {
            str(p, "$")
        }
        write_expr(p, f.name, depth)
        if f.type != nil && f.default_value != nil {
            str(p, ": ")
            write_expr(p, f.type, depth)
            str(p, " = ")
            write_expr(p, f.default_value, depth)
        } else if f.type != nil {
            str(p, ": ")
            write_expr(p, f.type, depth)
        } else if f.default_value != nil {
            str(p, " := ")
            write_expr(p, f.default_value, depth)
        }
    } else if f.type != nil {
        write_expr(p, f.type, depth)
    }
}

@(private = "file")
write_fields :: proc(p: ^Expand_Printer, list: []^ast.Field, depth: int) {
    for f, i in list {
        if i > 0 {
            str(p, ", ")
        }
        write_field(p, f, depth)
    }
}

@(private = "file")
write_note :: proc(p: ^Expand_Printer, n: ^ast.Note, depth: int) {
    str(p, "@")
    str(p, n.name)
    if len(n.args) > 0 {
        str(p, "(")
        write_expr_list(p, n.args, depth)
        str(p, ")")
    }
}

@(private = "file")
write_expr_list :: proc(p: ^Expand_Printer, list: []^ast.Node, depth: int) {
    for n, i in list {
        if i > 0 {
            str(p, ", ")
        }
        write_expr(p, n, depth)
    }
}

@(private = "file")
write_hint :: proc(p: ^Expand_Printer, hint: ast.Branch_Hint) {
    switch hint {
    case .None:
    case .Likely:
        str(p, "#likely ")
    case .Unlikely:
        str(p, "#unlikely ")
    }
}

@(private = "file")
decl_ends_with_brace :: proc(v: ^ast.Decl) -> bool {
    if !v.is_constant || len(v.values) != 1 || len(v.directives) > 0 || len(v.notes) > 0 {
        return false
    }
    #partial switch val in v.values[0].derived {
    case ^ast.Proc_Lit:
        return val.body != nil
    case ^ast.Struct_Type:
        return val.has_body
    case ^ast.Enum_Type:
        return true
    }
    return false
}

@(private = "file")
node_is_stmt :: proc(n: ^ast.Node) -> bool {
    #partial switch _ in n.derived {
    case ^ast.Block, ^ast.If, ^ast.For, ^ast.Push_Context:
        return true
    }
    return false
}

@(private = "file")
struct_has_insert :: proc(members: []^ast.Node) -> bool {
    for m in members {
        if m == nil {
            continue
        }
        if es, is_es := m.derived.(^ast.Expr_Stmt); is_es {
            if d, is_dir := es.expr.derived.(^ast.Directive); is_dir && d.name == "insert" {
                return true
            }
        }
    }
    return false
}
