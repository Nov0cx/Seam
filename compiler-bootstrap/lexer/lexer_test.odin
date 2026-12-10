package lexer

import "core:testing"

import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"

@(private = "file")
Lexed :: struct {
    tokens: []Token,
    diags:  diag.Diagnostics,
}

@(private = "file")
lex :: proc(text: string) -> (result: Lexed) {
    file := source.make_file("test.sm", text, context.temp_allocator)
    diag.init(&result.diags, context.temp_allocator)
    result.tokens = tokenize(file, &result.diags, context.temp_allocator)
    return
}

@(private = "file")
expect_kinds :: proc(t: ^testing.T, text: string, kinds: ..Token_Kind, loc := #caller_location) {
    defer free_all(context.temp_allocator)
    r := lex(text)
    testing.expect_value(t, r.diags.error_count, 0, loc)
    if !testing.expect_value(t, len(r.tokens), len(kinds) + 1, loc) {
        return
    }
    for kind, i in kinds {
        testing.expect_value(t, r.tokens[i].kind, kind, loc)
    }
}

@(private = "file")
expect_error_at :: proc(t: ^testing.T, text: string, offset: u32, loc := #caller_location) {
    defer free_all(context.temp_allocator)
    r := lex(text)
    if testing.expect_value(t, r.diags.error_count, 1, loc) {
        testing.expect_value(t, r.diags.list[0].span.lo, offset, loc)
    }
}

@(test)
numbers :: proc(t: ^testing.T) {
    expect_kinds(t, "1_000_000 0xEDB8_8320 0b1010 0o17", .Int, .Int, .Int, .Int)
    expect_kinds(t, "0.5 9.81 1e-3 2E+8", .Float, .Float, .Float, .Float)
    // A range is not a float.
    expect_kinds(t, "0..<n", .Int, .Dot_Dot_Lt, .Ident)
    expect_kinds(t, "0..=255", .Int, .Dot_Dot_Eq, .Int)
    expect_kinds(t, "f(..args) [..] T", .Ident, .Open_Paren, .Dot_Dot, .Ident, .Close_Paren, .Open_Bracket, .Dot_Dot, .Close_Bracket, .Ident)
    expect_kinds(t, "x.0", .Ident, .Dot, .Int)
    expect_error_at(t, "a := 12abc;", 5)
    expect_error_at(t, "0x;", 0)
    expect_error_at(t, "1e+;", 1)
}

@(test)
operators :: proc(t: ^testing.T) {
    expect_kinds(t, "A :: b", .Ident, .Colon_Colon, .Ident)
    expect_kinds(t, "a : : b", .Ident, .Colon, .Colon, .Ident)
    expect_kinds(t, "A := b", .Ident, .Colon_Eq, .Ident)
    expect_kinds(t, "x <<= 1 >>= <= <<", .Ident, .Shl_Eq, .Int, .Shr_Eq, .Lt_Eq, .Shl)
    expect_kinds(t, "p.* = .{}", .Ident, .Dot, .Star, .Eq, .Dot, .Open_Brace, .Close_Brace)
    expect_kinds(t, "a -> ..", .Ident, .Arrow, .Dot_Dot)
    expect_kinds(t, "`ok $T", .Backtick, .Ident, .Dollar, .Ident)
    expect_error_at(t, "a ? b", 2)
}

@(test)
identifiers_and_keywords :: proc(t: ^testing.T) {
    expect_kinds(t, "if ifx enum_flags proc while push_context", .If, .Ifx, .Enum_Flags, .Ident, .Ident, .Push_Context)
    expect_kinds(t, "defer errdefer or_return or_else or_break", .Defer, .Errdefer, .Or_Return, .Or_Else, .Or_Break)
    expect_kinds(t, "GRÖSSE_1 :: 2;", .Ident, .Colon_Colon, .Int, .Semicolon)
    defer free_all(context.temp_allocator)
    r := lex("#import @creates(x)")
    testing.expect_value(t, r.tokens[0].text, "import")
    testing.expect_value(t, r.tokens[1].kind, Token_Kind.Note)
    testing.expect_value(t, r.tokens[1].text, "creates")
}

@(test)
comments :: proc(t: ^testing.T) {
    expect_kinds(t, "a /* x /* nested */ y */ b // c\nd", .Ident, .Ident, .Ident)
    expect_kinds(t, "a / b", .Ident, .Slash, .Ident)
    expect_error_at(t, "a /* x /* y */", 2)
}

@(test)
strings :: proc(t: ^testing.T) {
    expect_kinds(t, `"a \"b\" \\" c`, .String, .Ident)
    expect_error_at(t, "x := \"abc\ny := 1;", 5)
    expect_error_at(t, "x := \"abc", 5)
}

@(test)
raw_strings :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    text := "f(#string DONE\n    a \"q\"\n  DONEX\n    DONE, 1);"
    r    := lex(text)
    testing.expect_value(t, r.diags.error_count, 0)
    testing.expect_value(t, r.tokens[2].kind, Token_Kind.Raw_String)
    // "DONEX" does not end the string: the delimiter must be a whole word.
    testing.expect_value(t, r.tokens[2].text, "    a \"q\"\n  DONEX")
    testing.expect_value(t, r.tokens[3].kind, Token_Kind.Comma)

    crlf := lex("#string X\r\nline\r\nX;")
    testing.expect_value(t, crlf.tokens[0].text, "line")

    expect_error_at(t, "x := #string END\nabc\n", 5)
}
