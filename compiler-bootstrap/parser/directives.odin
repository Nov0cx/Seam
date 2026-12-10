package parser

import "seam:compiler-bootstrap/ast"

// Directives that only stand as statements. Other directives are expressions.
// Returns false when the directive is an expression; the caller parses a simple statement.
@(private)
parse_directive_stmt :: proc(p: ^Parser) -> (^ast.Node, bool) {
    lo   := p.tok.lo
    name := p.tok.text
    switch name {
    case "if":
        next(p)
        return parse_if(p, lo, true), true

    case "scope_file", "scope_export":
        next(p)
        return new_directive(p, name, lo), true

    case "load", "where", "forward":
        next(p)
        operand := parse_expr(p)
        end_stmt(p)
        d := new_directive(p, name, lo)
        d.operand = operand
        return d, true

    case "assert":
        next(p)
        operand := parse_expr(p)
        args: []^ast.Node
        if allow(p, .Comma) {
            args = parse_expr_list(p)
        }
        end_stmt(p)
        d := new_directive(p, name, lo)
        d.operand, d.args = operand, args
        return d, true

    case "module_parameters":
        next(p)
        params: []^ast.Field
        if at(p, .Open_Paren) {
            params = parse_fields(p)
        } else {
            expect(p, .Open_Paren, "after '#module_parameters'")
        }
        end_stmt(p)
        d := new_directive(p, name, lo)
        d.params = params
        return d, true

    case "interface":
        // #interface "X" is an expression; #interface Name(params); declares one.
        if peek(p, 1) == .String {
            return nil, false
        }
        next(p)
        target := ident(p)
        params: []^ast.Field
        if at(p, .Open_Paren) {
            params = parse_fields(p)
        }
        end_stmt(p)
        d := new_directive(p, name, lo)
        d.target, d.params = target, params
        return d, true

    case "implements":
        // #implements Gfx, "trace"(inner: Gfx);
        next(p)
        target := parse_type(p)
        expect(p, .Comma, "after the interface name")
        operand := parse_operand(p)
        params: []^ast.Field
        if at(p, .Open_Paren) {
            params = parse_fields(p)
        }
        end_stmt(p)
        d := new_directive(p, name, lo)
        d.target, d.operand, d.params = target, operand, params
        return d, true

    case "add_context":
        next(p)
        operand := parse_simple_stmt(p)
        d       := new_directive(p, name, lo)
        d.operand = operand
        return d, true

    case "no_bounds_check":
        next(p)
        operand := parse_stmt(p)
        d       := new_directive(p, name, lo)
        d.operand = operand
        return d, true

    case "no_warnings":
        next(p)
        d := new_directive(p, name, lo)
        if at(p, .Open_Paren) {
            d.args = parse_args(p, .Open_Paren, .Close_Paren)
        }
        if allow(p, .Semicolon) {
            d.span.hi = p.prev.hi
            return d, true
        }
        d.operand = parse_stmt(p)
        d.span.hi = p.prev.hi
        return d, true

    case "probe", "on_unselect", "init", "deinit":
        next(p)
        operand := parse_expr(p)
        if _, ok := operand.derived.(^ast.Proc_Lit); !ok {
            end_stmt(p)
        }
        d := new_directive(p, name, lo)
        d.operand = operand
        return d, true

    case "export_instance":
        // #export_instance Gfx, prefix = "gfx_", header = "out/gfx.h";
        next(p)
        args := make_list(p, ^ast.Node)
        append(&args, parse_arg(p))
        for allow(p, .Comma) {
            append(&args, parse_arg(p))
        }
        end_stmt(p)
        d := new_directive(p, name, lo)
        d.args = args[:]
        return d, true
    }
    return nil, false
}

// Directives that are expressions. The current token is the directive.
@(private)
parse_directive_expr :: proc(p: ^Parser) -> ^ast.Node {
    lo   := p.tok.lo
    tok  := p.tok
    name := tok.text
    next(p)
    d := ast.new_node(ast.Directive, {}, p.allocator)
    d.name = name

    switch name {
    case "run":
        // #run expr, #run { }, #run -> T { }
        if allow(p, .Arrow) {
            d.result = parse_type(p)
            d.block = parse_block(p)
        } else if at(p, .Open_Brace) {
            d.block = parse_block(p)
        } else {
            saved := p.ctx
            p.ctx.in_type = false
            d.operand = parse_unary(p)
            p.ctx = saved
        }

    case "code":
        if at(p, .Open_Brace) {
            d.block = parse_block(p)
        } else {
            saved := p.ctx
            p.ctx.in_type = false
            d.operand = parse_unary(p)
            p.ctx = saved
        }

    case "insert":
        // #insert(remove = { ... }) body
        if at(p, .Open_Paren) && adjacent(p) {
            d.args = parse_args(p, .Open_Paren, .Close_Paren)
        }
        d.operand = parse_unary(p)

    case "unquote", "exists", "compiles":
        d.args = parse_args(p, .Open_Paren, .Close_Paren)

    case "procedure_name":
        if at(p, .Open_Paren) && adjacent(p) {
            d.args = parse_args(p, .Open_Paren, .Close_Paren)
        }

    case "caller_location", "caller_scope", "filepath", "file", "line":

    case "char", "plugin", "library", "system_library", "interface":
        d.operand = parse_string(p)

    case "import":
        // #import "X", #import "X"(P = v), with #distinct after it
        d.operand = parse_string(p)
        if at(p, .Open_Paren) {
            d.args = parse_args(p, .Open_Paren, .Close_Paren)
        }
        if at_directive(p, "distinct") {
            next(p)
            d.flag = true
        }

    case "type":
        // #type T, #type,distinct T
        if allow(p, .Comma) {
            if at(p, .Ident) && p.tok.text == "distinct" {
                next(p)
                d.flag = true
            } else {
                error(p, p.tok, "expected 'distinct' after '#type,', found %s", describe(p, p.tok))
            }
        }
        d.operand = parse_type(p)

    case "dynamic":
        d.operand = parse_unary(p)

    case "force_inline", "tail":
        // At a call site: #force_inline f(x), return #tail f(x)
        d.operand = parse_unary(p)
        if _, ok := d.operand.derived.(^ast.Call); !ok {
            error_at(p, d.operand.span, "expected a call after '#%s'", name)
        }

    case "procedure_of_call":
        // #procedure_of_call f(x): the overload that the call selects, without a call
        d.operand = parse_unary(p)
        if _, ok := d.operand.derived.(^ast.Call); !ok {
            error_at(p, d.operand.span, "expected a call after '#procedure_of_call'")
        }

    case "signature":
        d.block = parse_block(p)

    case "if":
        // #if cond then a else b
        n := ast.new_node(ast.Ifx, {}, p.allocator)
        n.is_static = true
        n.cond = parse_header(p)
        expect(p, .Then, "in '#if' expression")
        n.then_expr = parse_expr(p)
        expect(p, .Else, "in '#if' expression")
        n.else_expr = parse_expr(p)
        n.span = {lo, p.prev.hi}
        return n

    case "likely", "unlikely":
        error(p, tok, "'#%s' is only allowed before an 'if' condition or a 'case' label", name)

    case "cold":
        error(p, tok, "'#cold' is only allowed on a procedure")

    case:
        error(p, tok, "unknown directive '#%s'", name)
    }
    d.span = {lo, p.prev.hi}
    return d
}

@(private)
parse_string :: proc(p: ^Parser) -> ^ast.Node {
    if !at(p, .String) {
        error(p, p.tok, "expected a string, found %s", describe(p, p.tok))
        return bad(p, p.tok.lo)
    }
    return parse_operand(p)
}

@(private)
new_directive :: proc(p: ^Parser, name: string, lo: u32) -> ^ast.Directive {
    d := new_node(p, ast.Directive, lo)
    d.name = name
    return d
}

// Directives after the signature of a procedure.
@(private)
is_proc_directive :: proc(name: string) -> bool {
    switch name {
    case "expand", "c_call", "default", "optional", "required_if", "compile_time", "compiler", "intrinsic", "c_variadic", "foreign", "modify", "export", "no_context", "static", "force_inline", "no_bounds_check", "no_warnings", "cold", "symmetric", "creates", "borrows", "destroys":
        return true
    }
    return false
}

@(private)
parse_proc_directive :: proc(p: ^Parser) -> ^ast.Directive {
    lo   := p.tok.lo
    name := p.tok.text
    next(p)
    d := ast.new_node(ast.Directive, {}, p.allocator)
    d.name = name
    switch name {
    case "required_if":
        d.operand = parse_unary(p)
    case "foreign":
        // #foreign lib, #foreign lib "symbol"
        d.target = ident(p)
        if at(p, .String) {
            d.operand = parse_operand(p)
        }
    case "export":
        if at(p, .String) {
            d.operand = parse_operand(p)
        }
    case "modify":
        d.block = parse_block(p)
    case "creates", "borrows", "destroys", "no_warnings":
        // #creates(when = ok), #destroys(buffer), #no_warnings("unused_param")
        if at(p, .Open_Paren) {
            d.args = parse_args(p, .Open_Paren, .Close_Paren)
        }
    }
    d.span = {lo, p.prev.hi}
    return d
}

// Directives after "struct".
@(private)
is_struct_directive :: proc(name: string) -> bool {
    switch name {
    case "opaque", "c_layout", "no_copy", "align":
        return true
    }
    return false
}

@(private)
parse_struct_directive :: proc(p: ^Parser) -> ^ast.Directive {
    lo   := p.tok.lo
    name := p.tok.text
    next(p)
    args: []^ast.Node
    if name == "align" {
        args = parse_args(p, .Open_Paren, .Close_Paren)
    }
    d := new_directive(p, name, lo)
    d.args = args
    return d
}
