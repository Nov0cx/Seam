// Recursive descent parser. Binary expressions use precedence climbing.
package parser

import "core:fmt"
import "core:mem"
import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/source"

MAX_ERRORS :: 20

// Flags that depend on where an expression is. Parens, brackets and blocks reset them.
@(private)
Expr_Ctx :: struct {
    no_trailing:  bool, // in an if/for header "x {" starts the body, not a trailing block
    allow_switch: bool, // "x == {" starts a switch
    no_compound:  bool, // in "[N] T.{}" the literal belongs to the array type
    in_list:      bool, // in a list a "," never continues the results of a proc type
    in_type:      bool, // inside a type position: "(...)" is a proc type and never consumes a following "{"
}

@(private)
Parser :: struct {
    in_enum:     bool, // in the members of an enum: "NAME @note;" is a member with notes
    file:        ^source.Source_File,
    tokens:      []lexer.Token,
    i:           int,
    tok:         lexer.Token,
    prev:        lexer.Token,
    diags:       ^diag.Diagnostics,
    allocator:   mem.Allocator,
    ctx:         Expr_Ctx,
    error_count: int,
    need_sync:   bool, // an error happened; the statement list skips to the next statement
}

// Parses a file. Tokens and nodes live in allocator. Errors go to diags.
parse_file :: proc(file: ^source.Source_File, diags: ^diag.Diagnostics, allocator := context.allocator) -> ^ast.File {
    tokens := lexer.tokenize(file, diags, allocator)
    return parse_tokens(file, tokens, diags, allocator)
}

// Parses tokens produced by lexer.tokenize for file. Nodes live in allocator. Errors go to diags.
parse_tokens :: proc(file: ^source.Source_File, tokens: []lexer.Token, diags: ^diag.Diagnostics, allocator := context.allocator) -> ^ast.File {
    assert(len(tokens) > 0 && tokens[len(tokens) - 1].kind == .EOF)
    p := Parser{
        file      = file,
        tokens    = tokens,
        tok       = tokens[0],
        diags     = diags,
        allocator = allocator,
    }

    stmts := parse_stmt_list(&p, .EOF)
    root  := new_node(&p, ast.File, 0)
    root.span = {0, u32(len(file.text))}
    root.file = file
    root.stmts = stmts
    return root
}

// ---------------------------------------------------------------------------
// Tokens
// ---------------------------------------------------------------------------

@(private)
next :: proc(p: ^Parser) {
    p.prev = p.tok
    if p.i < len(p.tokens) - 1 {
        p.i += 1
    }
    p.tok = p.tokens[p.i]
}

@(private)
peek :: proc(p: ^Parser, n: int) -> lexer.Token_Kind {
    return p.tokens[min(p.i + n, len(p.tokens) - 1)].kind
}

@(private)
at :: proc(p: ^Parser, kind: lexer.Token_Kind) -> bool {
    return p.tok.kind == kind
}

@(private)
at_directive :: proc(p: ^Parser, name: string) -> bool {
    return p.tok.kind == .Directive && p.tok.text == name
}

@(private)
allow :: proc(p: ^Parser, kind: lexer.Token_Kind) -> bool {
    if p.tok.kind == kind {
        next(p)
        return true
    }
    return false
}

// True when the current token starts right where the previous one ends.
@(private)
adjacent :: proc(p: ^Parser) -> bool {
    return p.tok.lo == p.prev.hi
}

@(private)
expect :: proc(p: ^Parser, kind: lexer.Token_Kind, ctx := "") -> bool {
    if allow(p, kind) {
        return true
    }
    if ctx == "" {
        error(p, p.tok, "expected '%s', found %s", lexer.token_kind_string[kind], describe(p, p.tok))
    } else {
        error(p, p.tok, "expected '%s' %s, found %s", lexer.token_kind_string[kind], ctx, describe(p, p.tok))
    }
    return false
}

@(private)
describe :: proc(p: ^Parser, tok: lexer.Token) -> string {
    #partial switch tok.kind {
    case .EOF:
        return "end of file"
    case .String, .Raw_String:
        return "a string"
    case .Directive:
        return fmt.aprintf("'#%s'", tok.text, allocator = p.allocator)
    case .Note:
        return fmt.aprintf("'@%s'", tok.text, allocator = p.allocator)
    }
    return fmt.aprintf("'%s'", tok.text, allocator = p.allocator)
}

@(private)
error :: proc(p: ^Parser, tok: lexer.Token, format: string, args: ..any) {
    error_at(p, {tok.lo, max(tok.hi, tok.lo + 1)}, format, ..args)
}

@(private)
error_at :: proc(p: ^Parser, span: source.Span, format: string, args: ..any) {
    // One error per statement: the rest of it is skipped.
    if p.need_sync || p.error_count >= MAX_ERRORS {
        return
    }
    p.need_sync = true
    p.error_count += 1
    diag.error(p.diags, p.file, span, format, ..args)
    if p.error_count == MAX_ERRORS {
        diag.add(p.diags, .Note, p.file, span, "too many errors in this file; parsing stops here")
        p.i = len(p.tokens) - 1
        p.tok = p.tokens[p.i]
    }
}

// ---------------------------------------------------------------------------
// Nodes
// ---------------------------------------------------------------------------

// A node whose span runs from lo to the end of the previous token.
@(private)
new_node :: proc(p: ^Parser, $T: typeid, lo: u32) -> ^T {
    return ast.new_node(T, {lo, max(lo, p.prev.hi)}, p.allocator)
}

@(private)
make_list :: proc(p: ^Parser, $T: typeid) -> [dynamic]T {
    return make([dynamic]T, p.allocator)
}

@(private)
bad :: proc(p: ^Parser, lo: u32) -> ^ast.Node {
    return new_node(p, ast.Bad, lo)
}

@(private)
ident :: proc(p: ^Parser) -> ^ast.Ident {
    tok := p.tok
    if !at(p, .Ident) {
        error(p, tok, "expected an identifier, found %s", describe(p, tok))
        n := ast.new_node(ast.Ident, {tok.lo, tok.lo}, p.allocator)
        n.name = "_"
        return n
    }
    next(p)
    n := new_node(p, ast.Ident, tok.lo)
    n.name = tok.text
    return n
}

// ---------------------------------------------------------------------------
// Statements
// ---------------------------------------------------------------------------

// Statements up to end (not consumed). In a switch, a "case" also ends the list.
@(private)
parse_stmt_list :: proc(p: ^Parser, end: lexer.Token_Kind, stop_at_case := false) -> []^ast.Node {
    list := make_list(p, ^ast.Node)
    for !at(p, end) && !at(p, .EOF) && !(stop_at_case && at(p, .Case)) {
        if allow(p, .Semicolon) {
            continue
        }
        start    := p.i
        start_lo := p.tok.lo
        stmt     := parse_stmt(p)
        if stmt != nil {
            append(&list, stmt)
        }
        if p.need_sync {
            p.need_sync = false
            if p.prev.kind != .Semicolon {
                sync(p, start_lo)
            }
        }
        if p.i == start {
            next(p)
        }
    }
    return list[:]
}

// Skips to the end of the statement that starts at stmt_lo: after the next ';',
// before a '}' that closes the enclosing block, or before a token on a later
// line that is not indented more than the statement.
@(private)
sync :: proc(p: ^Parser, stmt_lo: u32) {
    p.need_sync = false
    start := source.line_col(p.file, stmt_lo)
    depth := 0
    for !at(p, .EOF) {
        if lc := source.line_col(p.file, p.tok.lo); lc.line > start.line && lc.col <= start.col {
            return
        }
        #partial switch p.tok.kind {
        case .Open_Brace, .Open_Paren, .Open_Bracket:
            depth += 1
        case .Close_Brace, .Close_Paren, .Close_Bracket:
            if depth == 0 {
                if at(p, .Close_Brace) {
                    return
                }
            } else {
                depth -= 1
                if depth == 0 && at(p, .Close_Brace) {
                    next(p)
                    return
                }
            }
        case .Semicolon:
            if depth == 0 {
                next(p)
                return
            }
        }
        next(p)
    }
}

// A statement ends with ';' unless it ends with a block.
@(private)
end_stmt :: proc(p: ^Parser) {
    if allow(p, .Semicolon) || p.prev.kind == .Close_Brace {
        return
    }
    error(p, p.tok, "expected ';' after the statement, found %s", describe(p, p.tok))
}

@(private)
parse_stmt :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    if p.in_enum && at(p, .Ident) && peek(p, 1) == .Note {
        // NAME @note; becomes a constant declaration without a value.
        n := new_node(p, ast.Decl, lo)
        n.names = make([]^ast.Node, 1, p.allocator)
        n.names[0] = ident(p)
        n.is_constant = true
        notes := make_list(p, ^ast.Note)
        for at(p, .Note) {
            append(&notes, parse_note(p))
        }
        n.notes = notes[:]
        n.span = {lo, p.prev.hi}
        end_stmt(p)
        return n
    }
    #partial switch p.tok.kind {
    case .Open_Brace:
        return parse_block(p)
    case .If:
        next(p)
        return parse_if(p, lo, false)
    case .For:
        return parse_for(p)
    case .Return:
        next(p)
        n := new_node(p, ast.Return, lo)
        if !at(p, .Semicolon) && !at(p, .Close_Brace) {
            n.results = parse_expr_list(p)
        }
        end_stmt(p)
        n.span.hi = p.prev.hi
        return n
    case .Defer, .Errdefer:
        is_err := p.tok.kind == .Errdefer
        next(p)
        stmt := parse_stmt(p)
        n    := new_node(p, ast.Defer, lo)
        n.stmt = stmt
        n.is_err = is_err
        return n
    case .Break, .Continue:
        kind := p.tok.kind
        next(p)
        n := new_node(p, ast.Branch, lo)
        n.kind = kind
        end_stmt(p)
        return n
    case .Using:
        next(p)
        stmt := parse_simple_stmt(p)
        n    := new_node(p, ast.Using, lo)
        n.stmt = stmt
        return n
    case .Push_Context:
        next(p)
        expr := parse_header(p)
        body := parse_block(p)
        n    := new_node(p, ast.Push_Context, lo)
        n.expr, n.body = expr, body
        return n
    case .Backtick:
        if k := peek(p, 1); k == .Defer || k == .Return {
            next(p)
            stmt := parse_stmt(p)
            n    := new_node(p, ast.Backtick_Stmt, lo)
            n.stmt = stmt
            return n
        }
    case .Directive:
        if stmt, ok := parse_directive_stmt(p); ok {
            return stmt
        }
    case .Case:
        error(p, p.tok, "'case' outside of a switch")
        return bad(p, lo)
    case .Operator:
        return parse_operator_decl(p)
    }
    return parse_simple_stmt(p)
}

// operator <op> :: (params) -> R { ... }. The name is an Ident "operator<op>", for example "operator+" or "operator[]=".
@(private)
parse_operator_decl :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    next(p)
    op_tok := p.tok
    text   := ""
    #partial switch op_tok.kind {
    case .Plus, .Minus, .Slash, .Percent, .Amp, .Pipe, .Caret, .Shl, .Shr, .Tilde, .Eq_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq, .Plus_Eq, .Minus_Eq, .Star_Eq, .Slash_Eq, .Percent_Eq, .Amp_Eq, .Pipe_Eq, .Caret_Eq, .Shl_Eq, .Shr_Eq:
        text = lexer.token_kind_string[op_tok.kind]
        next(p)
    case .Star:
        next(p)
        text = "*"
        if allow(p, .Open_Bracket) {
            expect(p, .Close_Bracket)
            text = "*[]"
        }
    case .Open_Bracket:
        next(p)
        expect(p, .Close_Bracket)
        text = "[]"
        if allow(p, .Eq) {
            text = "[]="
        }
    case .Not_Eq:
        error(p, op_tok, "'operator !=' cannot be declared: 'operator ==' gives '!='")
        next(p)
    case .Eq, .Amp_Amp, .Pipe_Pipe, .Bang:
        error(p, op_tok, "the operator '%s' cannot be overloaded", op_tok.text)
        next(p)
    case:
        error(p, op_tok, "expected an operator after 'operator', found %s", describe(p, op_tok))
    }
    name := new_node(p, ast.Ident, op_tok.lo)
    name.name = text == "" ? "_" : strings.concatenate({"operator", text}, p.allocator)
    if !at(p, .Colon_Colon) {
        error(p, p.tok, "expected '::' after 'operator %s', found %s", text, describe(p, p.tok))
        return bad(p, lo)
    }
    names := make([]^ast.Node, 1, p.allocator)
    names[0] = name
    decl := parse_decl(p, lo, names)
    end_stmt(p)
    return decl
}

// Declaration, assignment or expression statement.
@(private)
parse_simple_stmt :: proc(p: ^Parser) -> ^ast.Node {
    lo  := p.tok.lo
    lhs := parse_expr_list(p)

    #partial switch p.tok.kind {
    case .Colon_Colon, .Colon_Eq, .Colon:
        decl := parse_decl(p, lo, lhs)
        end_stmt(p)
        return decl
    }

    if lexer.is_assign_op(p.tok.kind) {
        op := p.tok.kind
        next(p)
        rhs := parse_expr_list(p)
        n   := new_node(p, ast.Assign, lo)
        n.op, n.lhs, n.rhs = op, lhs, rhs
        end_stmt(p)
        return n
    }

    if len(lhs) > 1 {
        error(p, p.tok, "expected ':=', '::' or '=' after a list of expressions, found %s", describe(p, p.tok))
    }
    n := new_node(p, ast.Expr_Stmt, lo)
    n.expr = lhs[0]
    end_stmt(p)
    return n
}

// a :: v, a := v, a : T, a : T = v, a : T : v. A field has '#bits N' after the type:
// a : T #bits N = v. The current token is the first ':'.
@(private)
parse_decl :: proc(p: ^Parser, lo: u32, names: []^ast.Node) -> ^ast.Decl {
    for name in names {
        if !is_decl_name(name) {
            error_at(p, name.span, "expected a name on the left side of a declaration")
        }
    }
    type: ^ast.Node
    values: []^ast.Node
    is_constant := false
    directives  := make_list(p, ^ast.Directive)
    if allow(p, .Colon_Colon) {
        is_constant = true
        values = parse_expr_list(p)
    } else if allow(p, .Colon_Eq) {
        values = parse_expr_list(p)
    } else {
        expect(p, .Colon)
        type = parse_type(p)
        for {
            if at_directive(p, "bits") {
                append(&directives, parse_bits_directive(p))
            } else if at_directive(p, "thread_local") {
                append(&directives, parse_flag_directive(p))
            } else {
                break
            }
        }
        if allow(p, .Colon) {
            is_constant = true
            values = parse_expr_list(p)
        } else if allow(p, .Eq) {
            values = parse_expr_list(p)
        }
    }

    notes := make_list(p, ^ast.Note)
    for {
        if at_directive(p, "bits") {
            error(p, p.tok, "'#bits' goes after the type: name: T #bits N = value")
            parse_bits_directive(p)
        } else if at_directive(p, "thread_local") {
            error(p, p.tok, "'#thread_local' goes after the type: name: T #thread_local = value")
            next(p)
        } else if at(p, .Note) {
            append(&notes, parse_note(p))
        } else {
            break
        }
    }

    n := new_node(p, ast.Decl, lo)
    n.names, n.type, n.values, n.is_constant = names, type, values, is_constant
    n.directives, n.notes = directives[:], notes[:]
    return n
}

// A directive without an operand, such as #thread_local. The current token is the directive.
@(private)
parse_flag_directive :: proc(p: ^Parser) -> ^ast.Directive {
    d_lo := p.tok.lo
    name := p.tok.text
    next(p)
    d := new_node(p, ast.Directive, d_lo)
    d.name = name
    return d
}

// #bits N. The current token is the directive.
@(private)
parse_bits_directive :: proc(p: ^Parser) -> ^ast.Directive {
    d_lo := p.tok.lo
    next(p)
    operand := parse_unary(p)
    d       := new_node(p, ast.Directive, d_lo)
    d.name, d.operand = "bits", operand
    return d
}

@(private)
is_decl_name :: proc(n: ^ast.Node) -> bool {
    #partial switch v in n.derived {
    case ^ast.Ident:
        return true
    case ^ast.Unary:
        return v.op == .Backtick
    case ^ast.Directive:
        return v.name == "unquote"
    }
    return false
}

@(private)
parse_block :: proc(p: ^Parser) -> ^ast.Block {
    lo    := p.tok.lo
    saved := p.ctx
    p.ctx = {}
    defer p.ctx = saved

    if !expect(p, .Open_Brace) {
        n := new_node(p, ast.Block, lo)
        return n
    }
    stmts := parse_stmt_list(p, .Close_Brace)
    expect(p, .Close_Brace, "to close the block")
    n := new_node(p, ast.Block, lo)
    n.stmts = stmts
    return n
}

// Body of if and for: a block, "then stmt" or one statement.
@(private)
parse_body :: proc(p: ^Parser) -> ^ast.Node {
    if at(p, .Open_Brace) {
        return parse_block(p)
    }
    allow(p, .Then)
    return parse_stmt(p)
}

// Condition of if, for and push_context.
@(private)
parse_header :: proc(p: ^Parser, allow_switch := false) -> ^ast.Node {
    saved := p.ctx
    p.ctx = {no_trailing = true, allow_switch = allow_switch}
    defer p.ctx = saved
    return parse_expr(p)
}

// "if" or "#if" is consumed.
@(private)
parse_if :: proc(p: ^Parser, lo: u32, is_static: bool) -> ^ast.Node {
    is_complete  := false
    complete_tok := p.tok
    hint         := ast.Branch_Hint.None
    hint_tok: lexer.Token
    if !is_static && at_directive(p, "complete") {
        is_complete = true
        next(p)
    } else if !is_static && (at_directive(p, "likely") || at_directive(p, "unlikely")) {
        hint_tok = p.tok
        hint = p.tok.text == "likely" ? .Likely : .Unlikely
        next(p)
    }
    cond := parse_header(p, allow_switch = true)
    n    := new_node(p, ast.If, lo)
    n.cond, n.is_static, n.hint = cond, is_static, hint
    if sw, is_switch := cond.derived.(^ast.Switch); is_switch {
        sw.is_complete = is_complete
        if hint != .None {
            error(p, hint_tok, "'#%s' is not allowed on a switch; put it on a 'case' instead", hint_tok.text)
        }
        return n
    }
    if is_complete {
        error(p, complete_tok, "'#complete' is only allowed on a switch")
    }
    n.body = parse_body(p)
    if allow(p, .Else) {
        n.else_stmt = parse_stmt(p)
    }
    n.span.hi = p.prev.hi
    return n
}

@(private)
parse_for :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    next(p)
    n := ast.new_node(ast.For, {}, p.allocator)
    for {
        if allow(p, .Star) {
            n.by_pointer = true
        } else if allow(p, .Lt) {
            n.reverse = true
        } else if allow(p, .Lt_Eq) {
            saved := p.ctx
            p.ctx = {no_trailing = true}
            n.reverse_if = parse_unary(p)
            p.ctx = saved
        } else {
            break
        }
    }

    // for it_name: iter, for name, index_name: iter
    if at(p, .Ident) && peek(p, 1) == .Colon {
        names := make([]^ast.Ident, 1, p.allocator)
        names[0] = ident(p)
        next(p)
        n.names = names
    } else if at(p, .Ident) && peek(p, 1) == .Comma && peek(p, 2) == .Ident && peek(p, 3) == .Colon {
        names := make([]^ast.Ident, 2, p.allocator)
        names[0] = ident(p)
        next(p)
        names[1] = ident(p)
        next(p)
        n.names = names
    }
    n.iter = parse_header(p)
    n.body = parse_body(p)
    n.span = {lo, p.prev.hi}
    return n
}

// x == { case a; ...; case; ... }. The "==" is consumed; the current token is '{'.
@(private)
parse_switch :: proc(p: ^Parser, subject: ^ast.Node) -> ^ast.Node {
    saved := p.ctx
    p.ctx = {}
    defer p.ctx = saved

    expect(p, .Open_Brace)
    cases := make_list(p, ^ast.Case_Clause)
    for !at(p, .Close_Brace) && !at(p, .EOF) {
        if allow(p, .Semicolon) {
            continue
        }
        lo := p.tok.lo
        if !expect(p, .Case, "in a switch") {
            sync(p, lo)
            continue
        }
        hint := ast.Branch_Hint.None
        if at_directive(p, "likely") {
            hint = .Likely
            next(p)
        } else if at_directive(p, "unlikely") {
            hint = .Unlikely
            next(p)
        }
        values: []^ast.Node
        if !at(p, .Semicolon) {
            values = parse_expr_list(p)
        }
        expect(p, .Semicolon, "after the case values")
        body := parse_stmt_list(p, .Close_Brace, stop_at_case = true)
        c    := new_node(p, ast.Case_Clause, lo)
        c.hint, c.values, c.body = hint, values, body
        append(&cases, c)
    }
    expect(p, .Close_Brace, "to close the switch")
    n := new_node(p, ast.Switch, subject.span.lo)
    n.subject, n.cases = subject, cases[:]
    return n
}

// ---------------------------------------------------------------------------
// Expressions
// ---------------------------------------------------------------------------

@(private)
parse_expr_list :: proc(p: ^Parser) -> []^ast.Node {
    list := make_list(p, ^ast.Node)
    append(&list, parse_expr(p))
    for allow(p, .Comma) {
        append(&list, parse_expr(p))
    }
    return list[:]
}

@(private)
parse_expr :: proc(p: ^Parser) -> ^ast.Node {
    return parse_binary(p, 1)
}

// Higher binds tighter. 0: not a binary operator.
@(private)
binary_precedence :: proc(kind: lexer.Token_Kind) -> int {
    #partial switch kind {
    case .Dot_Dot_Lt, .Dot_Dot_Eq, .Dot_Dot:
        return 1
    case .Or_Else:
        return 2
    case .Pipe_Pipe:
        return 3
    case .Amp_Amp:
        return 4
    case .Eq_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq:
        return 5
    case .Plus, .Minus, .Pipe, .Caret:
        return 6
    case .Star, .Slash, .Percent, .Amp, .Shl, .Shr:
        return 7
    }
    return 0
}

@(private)
parse_binary :: proc(p: ^Parser, min_prec: int) -> ^ast.Node {
    left := parse_unary(p)
    for {
        prec := binary_precedence(p.tok.kind)
        if prec == 0 || prec < min_prec {
            return left
        }
        op := p.tok
        if op.kind == .Dot_Dot {
            error(p, op, "a range needs '..<' (end excluded) or '..=' (end included)")
        }
        next(p)
        if op.kind == .Eq_Eq && p.ctx.allow_switch && at(p, .Open_Brace) {
            return parse_switch(p, left)
        }
        if op.kind == .Or_Else {
            // Right-associative: a or_else b or_else c -> a or_else (b or_else c).
            right := parse_binary(p, prec)
            n     := new_node(p, ast.Or_Else, left.span.lo)
            n.expr, n.fallback = left, right
            left = n
            continue
        }
        right := parse_binary(p, prec + 1)
        n     := new_node(p, ast.Binary, left.span.lo)
        n.op, n.left, n.right = op.kind, left, right
        left = n
    }
}

@(private)
parse_unary :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    #partial switch p.tok.kind {
    case .Minus, .Bang, .Star, .Xx:
        op := p.tok.kind
        next(p)
        expr := parse_unary(p)
        n    := new_node(p, ast.Unary, lo)
        n.op, n.expr = op, expr
        return n
    case .Tilde:
        next(p)
        if at(p, .Ident) && is_rel_ptr_offset_name(p.tok.text) && starts_rel_ptr_elem(peek(p, 1)) {
            off  := ident(p)
            elem := parse_unary(p)
            n    := new_node(p, ast.Relative_Ptr_Type, lo)
            n.offset_type, n.elem = off, elem
            return n
        }
        expr := parse_unary(p)
        n    := new_node(p, ast.Unary, lo)
        n.op, n.expr = .Tilde, expr
        return n
    case .Cast:
        next(p)
        expect(p, .Open_Paren, "after 'cast'")
        saved := p.ctx
        p.ctx = {in_list = true}
        type := parse_type(p)
        p.ctx = saved
        expect(p, .Close_Paren, "after the type of the cast")
        expr := parse_unary(p)
        n    := new_node(p, ast.Cast, lo)
        n.type, n.expr = type, expr
        return n
    case .Dollar:
        next(p)
        name := ident(p)
        n    := new_node(p, ast.Poly, lo)
        n.name = name
        return n
    case .Dot_Dot:
        next(p)
        n := ast.new_node(ast.Variadic_Type, {}, p.allocator)
        if starts_operand(p.tok.kind) {
            n.elem = parse_unary(p)
        }
        n.span = {lo, p.prev.hi}
        return n
    }
    return parse_postfix(p, parse_operand(p))
}

@(private)
starts_operand :: proc(kind: lexer.Token_Kind) -> bool {
    #partial switch kind {
    case .Ident, .Int, .Float, .String, .Raw_String, .Directive, .Open_Paren, .Open_Bracket, .Dot, .Star, .Tilde, .Dollar, .Backtick, .Struct, .Union, .Enum, .Enum_Flags:
        return true
    }
    return false
}

@(private)
is_rel_ptr_offset_name :: proc(name: string) -> bool {
    switch name {
    case "s8", "s16", "s32", "s64", "int", "u8", "u16", "u32", "u64":
        return true
    }
    return false
}

@(private)
starts_rel_ptr_elem :: proc(kind: lexer.Token_Kind) -> bool {
    #partial switch kind {
    case .Ident, .Star, .Open_Bracket, .Tilde, .Dollar, .Struct, .Union, .Enum, .Enum_Flags, .Open_Paren, .Directive:
        return true
    }
    return false
}

@(private)
parse_operand :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    #partial switch p.tok.kind {
    case .Ident:
        return ident(p)
    case .Int, .Float, .String, .Raw_String, .True, .False, .Null:
        tok := p.tok
        next(p)
        n := new_node(p, ast.Basic_Lit, lo)
        n.kind, n.text = tok.kind, tok.text
        return n
    case .Open_Paren:
        if is_proc_start(p) {
            return parse_proc(p)
        }
        next(p)
        saved := p.ctx
        p.ctx = {}
        expr := parse_expr(p)
        p.ctx = saved
        expect(p, .Close_Paren)
        n := new_node(p, ast.Paren, lo)
        n.expr = expr
        return n
    case .Dot:
        next(p)
        #partial switch p.tok.kind {
        case .Ident:
            name := ident(p)
            n    := new_node(p, ast.Implicit_Selector, lo)
            n.name = name
            return n
        case .Open_Brace, .Open_Bracket:
            return parse_compound(p, lo, nil)
        }
        error(p, p.tok, "expected a name, '{' or '[' after '.', found %s", describe(p, p.tok))
        return bad(p, lo)
    case .Open_Bracket:
        return parse_array_type(p)
    case .Open_Brace:
        return parse_block(p)
    case .Struct, .Union:
        return parse_struct(p)
    case .Enum, .Enum_Flags:
        return parse_enum(p)
    case .Ifx:
        return parse_ifx(p)
    case .Directive:
        return parse_directive_expr(p)
    case .Backtick:
        next(p)
        if at(p, .Ident) {
            n := ident(p)
            n.backtick = true
            n.span.lo = lo
            return n
        }
        expr := parse_operand(p)
        n    := new_node(p, ast.Unary, lo)
        n.op, n.expr = .Backtick, expr
        return n
    }
    error(p, p.tok, "expected an expression, found %s", describe(p, p.tok))
    return bad(p, lo)
}

@(private)
parse_postfix :: proc(p: ^Parser, operand: ^ast.Node) -> ^ast.Node {
    x  := operand
    lo := operand.span.lo
    for {
        #partial switch p.tok.kind {
        case .Open_Paren:
            args := parse_args(p, .Open_Paren, .Close_Paren)
            n    := new_node(p, ast.Call, lo)
            n.expr, n.args = x, args
            x = n
        case .Open_Bracket:
            next(p)
            saved := p.ctx
            p.ctx = {}
            index := parse_expr(p)
            p.ctx = saved
            expect(p, .Close_Bracket)
            n := new_node(p, ast.Index, lo)
            n.expr, n.index = x, index
            x = n
        case .Dot:
            #partial switch peek(p, 1) {
            case .Ident:
                next(p)
                field := ident(p)
                n     := new_node(p, ast.Selector, lo)
                n.expr, n.field = x, field
                x = n
            case .Directive:
                next(p)
                field := parse_directive_expr(p)
                n     := new_node(p, ast.Selector, lo)
                n.expr, n.field = x, field
                x = n
            case .Star:
                next(p)
                next(p)
                n := new_node(p, ast.Deref, lo)
                n.expr = x
                x = n
            case .Open_Brace, .Open_Bracket:
                if p.ctx.no_compound {
                    return x
                }
                dot_lo := p.tok.lo
                next(p)
                x = parse_compound(p, dot_lo, x)
                x.span.lo = lo
            case:
                next(p)
                error(p, p.tok, "expected a name, '*', '{' or '[' after '.', found %s", describe(p, p.tok))
                return x
            }
        case .Or_Return, .Or_Break:
            kind := p.tok.kind
            next(p)
            n := new_node(p, ast.Or_Branch, lo)
            n.kind, n.expr = kind, x
            x = n
        case .Open_Brace:
            if p.ctx.no_trailing || !accepts_trailing_block(x) {
                return x
            }
            body          := parse_block(p)
            call, is_call := x.derived.(^ast.Call)
            if !is_call {
                call = new_node(p, ast.Call, lo)
                call.expr = x
            }
            call.trailing = body
            call.span.hi = p.prev.hi
            x = call
        case:
            return x
        }
    }
}

// f(x) { } and f { } call a macro with a trailing block.
@(private)
accepts_trailing_block :: proc(x: ^ast.Node) -> bool {
    #partial switch v in x.derived {
    case ^ast.Ident, ^ast.Selector:
        return true
    case ^ast.Call:
        return v.trailing == nil
    }
    return false
}

// Arguments of a call, a directive or a literal. The current token is open.
@(private)
parse_args :: proc(p: ^Parser, open, close: lexer.Token_Kind) -> []^ast.Node {
    saved := p.ctx
    p.ctx = {in_list = true}
    defer p.ctx = saved

    expect(p, open)
    list := make_list(p, ^ast.Node)
    for !at(p, close) && !at(p, .EOF) {
        append(&list, parse_arg(p))
        if !allow(p, .Comma) {
            break
        }
    }
    expect(p, close)
    return list[:]
}

// x, name = x, ..x. In #insert(break = break) the name and the value
// can be "break" or "continue".
@(private)
parse_arg :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    #partial switch p.tok.kind {
    case .Dot_Dot:
        next(p)
        expr := parse_expr(p)
        n    := new_node(p, ast.Spread, lo)
        n.expr = expr
        return n
    case .Ident, .Break, .Continue:
        #partial switch peek(p, 1) {
        case .Eq:
            name_tok := p.tok
            next(p)
            next(p)
            name := ast.new_node(ast.Ident, {name_tok.lo, name_tok.hi}, p.allocator)
            name.name = name_tok.text
            value := parse_arg_value(p)
            n     := new_node(p, ast.Field_Value, lo)
            n.name, n.value = name, value
            return n
        }
    }
    return parse_arg_value(p)
}

@(private)
parse_arg_value :: proc(p: ^Parser) -> ^ast.Node {
    if at(p, .Dot_Dot) {
        lo := p.tok.lo
        next(p)
        expr := parse_expr(p)
        n    := new_node(p, ast.Spread, lo)
        n.expr = expr
        return n
    }
    if at(p, .Break) || at(p, .Continue) {
        lo   := p.tok.lo
        kind := p.tok.kind
        next(p)
        n := new_node(p, ast.Branch, lo)
        n.kind = kind
        return n
    }
    return parse_expr(p)
}

// The current token is '{' or '[' after the '.'.
@(private)
parse_compound :: proc(p: ^Parser, lo: u32, type: ^ast.Node) -> ^ast.Node {
    is_array := at(p, .Open_Bracket)
    elems    := parse_args(p, .Open_Bracket if is_array else .Open_Brace, .Close_Bracket if is_array else .Close_Brace)
    n        := new_node(p, ast.Compound_Lit, lo)
    n.type, n.elems, n.is_array = type, elems, is_array
    return n
}

// A type: an expression without binary operators. "T {" never starts a trailing block.
@(private)
parse_type :: proc(p: ^Parser) -> ^ast.Node {
    saved := p.ctx
    p.ctx.no_trailing = true
    p.ctx.allow_switch = false
    p.ctx.in_type = true
    defer p.ctx = saved
    return parse_unary(p)
}

// [N] T, [] T, [..] T
@(private)
parse_array_type :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    next(p)
    n := ast.new_node(ast.Array_Type, {}, p.allocator)
    if allow(p, .Dot_Dot) {
        n.is_dynamic = true
    } else if !at(p, .Close_Bracket) {
        saved := p.ctx
        p.ctx = {}
        n.len = parse_expr(p)
        p.ctx = saved
    }
    expect(p, .Close_Bracket, "after the array length")

    saved := p.ctx
    p.ctx.no_compound = true
    p.ctx.no_trailing = true
    p.ctx.in_type = true
    n.elem = parse_unary(p)
    p.ctx = saved

    n.span = {lo, p.prev.hi}
    return n
}

// "ifx cond then a else b", "ifx a else b" and "ifx x == { case ... }".
@(private)
parse_ifx :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    next(p)
    is_complete  := false
    complete_tok := p.tok
    hint         := ast.Branch_Hint.None
    hint_tok: lexer.Token
    if at_directive(p, "complete") {
        is_complete = true
        next(p)
    } else if at_directive(p, "likely") || at_directive(p, "unlikely") {
        hint_tok = p.tok
        hint = p.tok.text == "likely" ? .Likely : .Unlikely
        next(p)
    }
    cond := parse_header(p, allow_switch = true)
    n    := ast.new_node(ast.Ifx, {}, p.allocator)
    n.cond = cond
    n.hint = hint
    if sw, is_switch := cond.derived.(^ast.Switch); is_switch {
        sw.is_complete = is_complete
        if hint != .None {
            error(p, hint_tok, "'#%s' is not allowed on a switch; put it on a 'case' instead", hint_tok.text)
        }
    } else {
        if is_complete {
            error(p, complete_tok, "'#complete' is only allowed on a switch")
        }
        if allow(p, .Then) {
            n.then_expr = parse_expr(p)
        }
        if expect(p, .Else, "in 'ifx'") {
            n.else_expr = parse_expr(p)
        }
    }
    n.span = {lo, p.prev.hi}
    return n
}

// ---------------------------------------------------------------------------
// Procedures and types
// ---------------------------------------------------------------------------

// At '(': a procedure when in a type position, when the list is empty,
// when it starts like a named parameter, or when followed after its matching ')'
// by '->' or a procedure directive.
@(private)
is_proc_start :: proc(p: ^Parser) -> bool {
    if p.ctx.in_type {
        return true
    }
    #partial switch peek(p, 1) {
    case .Close_Paren, .Dollar, .Using, .Dot_Dot:
        return true
    case .Ident:
        k := peek(p, 2)
        if k == .Colon || k == .Colon_Eq {
            return true
        }
    }
    return has_proc_trailer_after_parens(p)
}

@(private)
has_proc_trailer_after_parens :: proc(p: ^Parser) -> bool {
    depth := 0
    for j := p.i; j < len(p.tokens); j += 1 {
        #partial switch p.tokens[j].kind {
        case .Open_Paren:
            depth += 1
        case .Close_Paren:
            depth -= 1
            if depth == 0 {
                if j + 1 >= len(p.tokens) {
                    return false
                }
                next_tok := p.tokens[j + 1]
                return next_tok.kind == .Arrow || (next_tok.kind == .Directive && is_proc_directive(next_tok.text))
            }
        case .EOF:
            return false
        }
    }
    return false
}

// Procedure literal, or procedure type when no body follows.
@(private)
parse_proc :: proc(p: ^Parser) -> ^ast.Node {
    lo   := p.tok.lo
    type := parse_proc_type(p)
    if p.ctx.in_type || !at(p, .Open_Brace) {
        return type
    }
    body := parse_block(p)
    n    := new_node(p, ast.Proc_Lit, lo)
    n.type, n.body = type, body
    return n
}

@(private)
parse_proc_type :: proc(p: ^Parser) -> ^ast.Proc_Type {
    lo := p.tok.lo
    n  := ast.new_node(ast.Proc_Type, {}, p.allocator)
    n.params = parse_fields(p, allow_unnamed = true)
    if allow(p, .Arrow) {
        n.results = parse_results(p)
    }

    directives := make_list(p, ^ast.Directive)
    notes      := make_list(p, ^ast.Note)
    for {
        if at(p, .Directive) && is_proc_directive(p.tok.text) {
            append(&directives, parse_proc_directive(p))
        } else if at(p, .Note) {
            append(&notes, parse_note(p))
        } else {
            break
        }
    }
    n.directives, n.notes = directives[:], notes[:]
    n.span = {lo, p.prev.hi}
    return n
}

// Parameter list: (a: T, b := v, $T: Type, using x: T, args: ..Any) or unnamed (T, U) in proc types.
@(private)
parse_fields :: proc(p: ^Parser, allow_unnamed := false) -> []^ast.Field {
    saved := p.ctx
    p.ctx = {in_list = true}
    defer p.ctx = saved

    expect(p, .Open_Paren)
    list := make_list(p, ^ast.Field)
    for !at(p, .Close_Paren) && !at(p, .EOF) {
        lo       := p.tok.lo
        f        := ast.new_node(ast.Field, {}, p.allocator)
        is_named := at(p, .Using) || at(p, .Dollar) || (at(p, .Ident) && (peek(p, 1) == .Colon || peek(p, 1) == .Colon_Eq))
        if is_named || !allow_unnamed {
            f.is_using = allow(p, .Using)
            f.is_poly = allow(p, .Dollar)
            f.name = ident(p)
            if allow(p, .Colon_Eq) {
                f.default_value = parse_expr(p)
            } else if expect(p, .Colon, "after the parameter name") {
                f.type = parse_type(p)
                if allow(p, .Eq) {
                    f.default_value = parse_expr(p)
                }
            }
        } else {
            f.type = parse_type(p)
        }
        f.span = {lo, p.prev.hi}
        append(&list, f)
        if !allow(p, .Comma) {
            break
        }
    }
    expect(p, .Close_Paren, "to close the parameter list")
    return list[:]
}

// -> T, -> name: T, -> T, ok: bool. A list only outside of other lists.
@(private)
parse_results :: proc(p: ^Parser) -> []^ast.Field {
    list := make_list(p, ^ast.Field)
    for {
        lo := p.tok.lo
        f  := ast.new_node(ast.Field, {}, p.allocator)
        if at(p, .Ident) && peek(p, 1) == .Colon {
            f.name = ident(p)
            next(p)
        }
        f.type = parse_type(p)
        f.span = {lo, p.prev.hi}
        append(&list, f)
        if p.ctx.in_list || !allow(p, .Comma) {
            break
        }
    }
    return list[:]
}

// struct ($T: Type) #directives { members }, struct #opaque;
@(private)
parse_struct :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    n  := ast.new_node(ast.Struct_Type, {}, p.allocator)
    n.is_union = at(p, .Union)
    next(p)
    if at(p, .Open_Paren) {
        n.poly_params = parse_fields(p)
    }
    directives := make_list(p, ^ast.Directive)
    for at(p, .Directive) && is_struct_directive(p.tok.text) {
        append(&directives, parse_struct_directive(p))
    }
    n.directives = directives[:]
    if at(p, .Open_Brace) {
        n.has_body = true
        n.members = parse_block(p).stmts
    }
    n.span = {lo, p.prev.hi}
    return n
}

// enum u16 { A; B :: 2; }
@(private)
parse_enum :: proc(p: ^Parser) -> ^ast.Node {
    lo := p.tok.lo
    n  := ast.new_node(ast.Enum_Type, {}, p.allocator)
    n.is_flags = at(p, .Enum_Flags)
    next(p)
    if !at(p, .Open_Brace) {
        n.backing = parse_type(p)
    }
    saved_in_enum := p.in_enum
    p.in_enum = true
    n.members = parse_block(p).stmts
    p.in_enum = saved_in_enum
    n.span = {lo, p.prev.hi}
    return n
}

// @name or @name(args)
@(private)
parse_note :: proc(p: ^Parser) -> ^ast.Note {
    lo   := p.tok.lo
    name := p.tok.text
    next(p)
    args: []^ast.Node
    if at(p, .Open_Paren) && adjacent(p) {
        args = parse_args(p, .Open_Paren, .Close_Paren)
    }
    n := new_node(p, ast.Note, lo)
    n.name, n.args = name, args
    return n
}
