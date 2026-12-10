// Turns source text into tokens.
package lexer

import "core:unicode"
import "core:unicode/utf8"

import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"

@(private)
Lexer :: struct {
    file:   ^source.Source_File,
    text:   string,
    pos:    int,
    diags:  ^diag.Diagnostics,
    tokens: [dynamic]Token,
}

// Returns all tokens of the file. The last token is EOF.
// Errors go to diags; the lexer continues after an error.
tokenize :: proc(file: ^source.Source_File, diags: ^diag.Diagnostics, allocator := context.allocator) -> []Token {
    l := Lexer{
        file   = file,
        text   = file.text,
        diags  = diags,
        tokens = make([dynamic]Token, 0, len(file.text) / 4 + 1, allocator),
    }
    for {
        tok := next_token(&l)
        append(&l.tokens, tok)
        if tok.kind == .EOF {
            break
        }
    }
    return l.tokens[:]
}

@(private)
error :: proc(l: ^Lexer, lo, hi: int, format: string, args: ..any) {
    diag.error(l.diags, l.file, {u32(lo), u32(hi)}, format, ..args)
}

@(private)
peek :: proc(l: ^Lexer, offset := 0) -> byte {
    i := l.pos + offset
    return l.text[i] if i < len(l.text) else 0
}

@(private)
is_ident_start :: proc(r: rune) -> bool {
    return r == '_' || (r < utf8.RUNE_SELF ? ('a' <= r && r <= 'z') || ('A' <= r && r <= 'Z') : unicode.is_letter(r))
}

@(private)
is_ident_char :: proc(r: rune) -> bool {
    return is_ident_start(r) || ('0' <= r && r <= '9') || (r >= utf8.RUNE_SELF && unicode.is_digit(r))
}

@(private)
rune_at :: proc(l: ^Lexer, pos: int) -> (rune, int) {
    if pos >= len(l.text) {
        return 0, 0
    }
    b := l.text[pos]
    if b < utf8.RUNE_SELF {
        return rune(b), 1
    }
    return utf8.decode_rune_in_string(l.text[pos:])
}

@(private)
skip_ident :: proc(l: ^Lexer) {
    for l.pos < len(l.text) {
        r, w := rune_at(l, l.pos)
        if !is_ident_char(r) {
            break
        }
        l.pos += w
    }
}

// Skips spaces, line breaks and comments.
@(private)
skip_trivia :: proc(l: ^Lexer) {
    for l.pos < len(l.text) {
        switch l.text[l.pos] {
        case ' ', '\t', '\r', '\n':
            l.pos += 1
        case '/':
            switch peek(l, 1) {
            case '/':
                for l.pos < len(l.text) && l.text[l.pos] != '\n' {
                    l.pos += 1
                }
            case '*':
                skip_block_comment(l)
            case:
                return
            }
        case:
            return
        }
    }
}

// Block comments nest.
@(private)
skip_block_comment :: proc(l: ^Lexer) {
    start := l.pos
    depth := 0
    for l.pos < len(l.text) {
        if l.text[l.pos] == '/' && peek(l, 1) == '*' {
            depth += 1
            l.pos += 2
        } else if l.text[l.pos] == '*' && peek(l, 1) == '/' {
            depth -= 1
            l.pos += 2
            if depth == 0 {
                return
            }
        } else {
            l.pos += 1
        }
    }
    error(l, start, start + 2, "block comment is not terminated")
}

@(private)
next_token :: proc(l: ^Lexer) -> Token {
    skip_trivia(l)
    start := l.pos
    if l.pos >= len(l.text) {
        return {.EOF, u32(start), u32(start), ""}
    }

    kind := Token_Kind.Invalid
    c    := l.text[l.pos]
    switch c {
    case '0' ..= '9':
        kind = scan_number(l)
    case '"':
        kind = scan_string(l)
    case '#':
        l.pos += 1
        name_start := l.pos
        skip_ident(l)
        if l.pos == name_start {
            error(l, start, start + 1, "expected a directive name after '#'")
            return {.Invalid, u32(start), u32(l.pos), l.text[start:l.pos]}
        }
        name := l.text[name_start:l.pos]
        if name == "string" {
            return scan_raw_string(l, start)
        }
        return {.Directive, u32(start), u32(l.pos), name}
    case '@':
        l.pos += 1
        name_start := l.pos
        skip_ident(l)
        if l.pos == name_start {
            error(l, start, start + 1, "expected a note name after '@'")
            return {.Invalid, u32(start), u32(l.pos), l.text[start:l.pos]}
        }
        return {.Note, u32(start), u32(l.pos), l.text[name_start:l.pos]}
    case:
        r, w := rune_at(l, l.pos)
        if is_ident_start(r) {
            l.pos += w
            skip_ident(l)
            text      := l.text[start:l.pos]
            kw, is_kw := keyword_kind(text)
            return {is_kw ? kw : .Ident, u32(start), u32(l.pos), text}
        }
        kind = scan_operator(l)
        if kind == .Invalid {
            l.pos += max(w, 1)
            error(l, start, l.pos, "unexpected character '%s'", l.text[start:l.pos])
        }
    }
    return {kind, u32(start), u32(l.pos), l.text[start:l.pos]}
}

@(private)
scan_operator :: proc(l: ^Lexer) -> Token_Kind {
    c  := l.text[l.pos]
    n  := peek(l, 1)
    n2 := peek(l, 2)

    // Two- and three-byte operators.
    kind  := Token_Kind.Invalid
    width := 2
    switch c {
    case ':':
        switch n {
        case ':':
            kind = .Colon_Colon
        case '=':
            kind = .Colon_Eq
        }
    case '.':
        if n == '.' {
            switch n2 {
            case '<':
                kind, width = .Dot_Dot_Lt, 3
            case '=':
                kind, width = .Dot_Dot_Eq, 3
            case:
                kind = .Dot_Dot
            }
        }
    case '-':
        switch n {
        case '>':
            kind = .Arrow
        case '=':
            kind = .Minus_Eq
        }
    case '=':
        if n == '=' do kind = .Eq_Eq
    case '!':
        if n == '=' do kind = .Not_Eq
    case '<':
        switch {
        case n == '<' && n2 == '=':
            kind, width = .Shl_Eq, 3
        case n == '<':
            kind = .Shl
        case n == '=':
            kind = .Lt_Eq
        }
    case '>':
        switch {
        case n == '>' && n2 == '=':
            kind, width = .Shr_Eq, 3
        case n == '>':
            kind = .Shr
        case n == '=':
            kind = .Gt_Eq
        }
    case '&':
        switch n {
        case '&':
            kind = .Amp_Amp
        case '=':
            kind = .Amp_Eq
        }
    case '|':
        switch n {
        case '|':
            kind = .Pipe_Pipe
        case '=':
            kind = .Pipe_Eq
        }
    case '+':
        if n == '=' do kind = .Plus_Eq
    case '*':
        if n == '=' do kind = .Star_Eq
    case '/':
        if n == '=' do kind = .Slash_Eq
    case '%':
        if n == '=' do kind = .Percent_Eq
    case '^':
        if n == '=' do kind = .Caret_Eq
    }
    if kind != .Invalid {
        l.pos += width
        return kind
    }

    switch c {
    case '(':
        kind = .Open_Paren
    case ')':
        kind = .Close_Paren
    case '{':
        kind = .Open_Brace
    case '}':
        kind = .Close_Brace
    case '[':
        kind = .Open_Bracket
    case ']':
        kind = .Close_Bracket
    case ',':
        kind = .Comma
    case ';':
        kind = .Semicolon
    case ':':
        kind = .Colon
    case '.':
        kind = .Dot
    case '$':
        kind = .Dollar
    case '`':
        kind = .Backtick
    case '=':
        kind = .Eq
    case '<':
        kind = .Lt
    case '>':
        kind = .Gt
    case '+':
        kind = .Plus
    case '-':
        kind = .Minus
    case '*':
        kind = .Star
    case '/':
        kind = .Slash
    case '%':
        kind = .Percent
    case '&':
        kind = .Amp
    case '|':
        kind = .Pipe
    case '^':
        kind = .Caret
    case '~':
        kind = .Tilde
    case '!':
        kind = .Bang
    case:
        return .Invalid
    }
    l.pos += 1
    return kind
}

@(private)
is_digit_of_base :: proc(c: byte, base: int) -> bool {
    switch base {
    case 2:
        return c == '0' || c == '1'
    case 8:
        return '0' <= c && c <= '7'
    case 10:
        return '0' <= c && c <= '9'
    case 16:
        return ('0' <= c && c <= '9') || ('a' <= c && c <= 'f') || ('A' <= c && c <= 'F')
    }
    return false
}

// Digits with '_' separators. Returns the count of digits.
@(private)
skip_digits :: proc(l: ^Lexer, base: int) -> int {
    count := 0
    for l.pos < len(l.text) {
        c := l.text[l.pos]
        if is_digit_of_base(c, base) {
            count += 1
        } else if c != '_' {
            break
        }
        l.pos += 1
    }
    return count
}

@(private)
scan_number :: proc(l: ^Lexer) -> Token_Kind {
    start := l.pos
    kind  := Token_Kind.Int

    base := 10
    if l.text[l.pos] == '0' {
        switch peek(l, 1) {
        case 'x', 'X':
            base = 16
        case 'b', 'B':
            base = 2
        case 'o', 'O':
            base = 8
        }
    }
    if base != 10 {
        l.pos += 2
        if skip_digits(l, base) == 0 {
            error(l, start, l.pos, "expected digits after '%s'", l.text[start:l.pos])
        }
    } else {
        skip_digits(l, 10)
        // A '.' followed by a digit makes a float. "0..n" is a range.
        if peek(l) == '.' && '0' <= peek(l, 1) && peek(l, 1) <= '9' {
            kind = .Float
            l.pos += 1
            skip_digits(l, 10)
        }
        if c := peek(l); c == 'e' || c == 'E' {
            exp_start := l.pos
            kind = .Float
            l.pos += 1
            if s := peek(l); s == '+' || s == '-' {
                l.pos += 1
            }
            if skip_digits(l, 10) == 0 {
                error(l, exp_start, l.pos, "expected digits in the exponent")
            }
        }
    }

    // A number must not run into an identifier, as in "12abc" or "0x1g".
    if r, _ := rune_at(l, l.pos); is_ident_char(r) {
        skip_ident(l)
        error(l, start, l.pos, "invalid number '%s'", l.text[start:l.pos])
    }
    return kind
}

@(private)
scan_string :: proc(l: ^Lexer) -> Token_Kind {
    start := l.pos
    l.pos += 1
    for l.pos < len(l.text) {
        switch l.text[l.pos] {
        case '"':
            l.pos += 1
            return .String
        case '\\':
            l.pos += 2
        case '\n':
            error(l, start, l.pos, "string is not terminated")
            return .String
        case:
            l.pos += 1
        }
    }
    l.pos = len(l.text)
    error(l, start, l.pos, "string is not terminated")
    return .String
}

// #string DELIM, then the body from the next line up to a line whose first
// non-blank text is DELIM. The text after DELIM on that line is lexed as usual.
@(private)
scan_raw_string :: proc(l: ^Lexer, start: int) -> Token {
    for peek(l) == ' ' || peek(l) == '\t' {
        l.pos += 1
    }
    delim_start := l.pos
    skip_ident(l)
    delim := l.text[delim_start:l.pos]
    if delim == "" {
        error(l, start, l.pos, "expected a delimiter name after #string")
        return {.Raw_String, u32(start), u32(l.pos), ""}
    }

    // The body starts on the next line.
    for l.pos < len(l.text) && l.text[l.pos] != '\n' {
        l.pos += 1
    }
    l.pos += 1
    body_start := min(l.pos, len(l.text))

    line_start := body_start
    for line_start < len(l.text) {
        i := line_start
        for i < len(l.text) && (l.text[i] == ' ' || l.text[i] == '\t') {
            i += 1
        }
        end := i + len(delim)
        if end <= len(l.text) && l.text[i:end] == delim {
            if r, _ := rune_at(l, end); !is_ident_char(r) {
                body_end := line_start
                if body_end > body_start {
                    body_end -= 1 // drop the line break before the terminator
                    if body_end > body_start && l.text[body_end - 1] == '\r' {
                        body_end -= 1
                    }
                }
                l.pos = end
                return {.Raw_String, u32(start), u32(end), l.text[body_start:body_end]}
            }
        }
        for i < len(l.text) && l.text[i] != '\n' {
            i += 1
        }
        line_start = i + 1
    }

    l.pos = len(l.text)
    error(l, start, delim_start + len(delim), "#string is not terminated: no line starts with '%s'", delim)
    return {.Raw_String, u32(start), u32(l.pos), l.text[body_start:]}
}
