package lexer

Token_Kind :: enum u8 {
    Invalid,
    EOF,

    Ident,
    Int,
    Float,
    String,     // text includes the quotes
    Raw_String, // #string DELIM ... DELIM; text is the body
    Directive,  // #name; text is the name
    Note,       // @name; text is the name

    // Punctuation
    Open_Paren,
    Close_Paren,
    Open_Brace,
    Close_Brace,
    Open_Bracket,
    Close_Bracket,
    Comma,
    Semicolon,
    Colon,
    Colon_Colon,
    Colon_Eq,
    Dot,
    Dot_Dot,
    Dot_Dot_Lt, // ..<
    Dot_Dot_Eq, // ..=
    Arrow,      // ->
    Dollar,
    Backtick,

    // Operators
    Eq,
    Eq_Eq,
    Not_Eq,
    Lt,
    Lt_Eq,
    Gt,
    Gt_Eq,
    Plus,
    Minus,
    Star,
    Slash,
    Percent,
    Amp,
    Pipe,
    Caret,
    Tilde,
    Bang,
    Amp_Amp,
    Pipe_Pipe,
    Shl,
    Shr,
    Plus_Eq,
    Minus_Eq,
    Star_Eq,
    Slash_Eq,
    Percent_Eq,
    Amp_Eq,
    Pipe_Eq,
    Caret_Eq,
    Shl_Eq,
    Shr_Eq,

    // Keywords
    If,
    Else,
    Then,
    Ifx,
    For,
    Return,
    Defer,
    Errdefer,
    Or_Return,
    Or_Else,
    Or_Break,
    Case,
    Break,
    Continue,
    Struct,
    Union,
    Enum,
    Enum_Flags,
    Using,
    Cast,
    Xx,
    Null,
    True,
    False,
    Push_Context,
    Operator,
}

Token :: struct {
    kind:   Token_Kind,
    lo, hi: u32,
    text:   string,
}

keyword_kind :: proc(text: string) -> (Token_Kind, bool) {
    switch text {
    case "if":
        return .If, true
    case "else":
        return .Else, true
    case "then":
        return .Then, true
    case "ifx":
        return .Ifx, true
    case "for":
        return .For, true
    case "return":
        return .Return, true
    case "defer":
        return .Defer, true
    case "errdefer":
        return .Errdefer, true
    case "or_return":
        return .Or_Return, true
    case "or_else":
        return .Or_Else, true
    case "or_break":
        return .Or_Break, true
    case "case":
        return .Case, true
    case "break":
        return .Break, true
    case "continue":
        return .Continue, true
    case "struct":
        return .Struct, true
    case "union":
        return .Union, true
    case "enum":
        return .Enum, true
    case "enum_flags":
        return .Enum_Flags, true
    case "using":
        return .Using, true
    case "cast":
        return .Cast, true
    case "xx":
        return .Xx, true
    case "null":
        return .Null, true
    case "true":
        return .True, true
    case "false":
        return .False, true
    case "push_context":
        return .Push_Context, true
    case "operator":
        return .Operator, true
    }
    return .Ident, false
}

token_kind_string := [Token_Kind]string{
    .Invalid       = "invalid",
    .EOF           = "end of file",
    .Ident         = "identifier",
    .Int           = "integer",
    .Float         = "float",
    .String        = "string",
    .Raw_String    = "#string",
    .Directive     = "directive",
    .Note          = "note",
    .Open_Paren    = "(",
    .Close_Paren   = ")",
    .Open_Brace    = "{",
    .Close_Brace   = "}",
    .Open_Bracket  = "[",
    .Close_Bracket = "]",
    .Comma         = ",",
    .Semicolon     = ";",
    .Colon         = ":",
    .Colon_Colon   = "::",
    .Colon_Eq      = ":=",
    .Dot           = ".",
    .Dot_Dot       = "..",
    .Dot_Dot_Lt    = "..<",
    .Dot_Dot_Eq    = "..=",
    .Arrow         = "->",
    .Dollar        = "$",
    .Backtick      = "`",
    .Eq            = "=",
    .Eq_Eq         = "==",
    .Not_Eq        = "!=",
    .Lt            = "<",
    .Lt_Eq         = "<=",
    .Gt            = ">",
    .Gt_Eq         = ">=",
    .Plus          = "+",
    .Minus         = "-",
    .Star          = "*",
    .Slash         = "/",
    .Percent       = "%",
    .Amp           = "&",
    .Pipe          = "|",
    .Caret         = "^",
    .Tilde         = "~",
    .Bang          = "!",
    .Amp_Amp       = "&&",
    .Pipe_Pipe     = "||",
    .Shl           = "<<",
    .Shr           = ">>",
    .Plus_Eq       = "+=",
    .Minus_Eq      = "-=",
    .Star_Eq       = "*=",
    .Slash_Eq      = "/=",
    .Percent_Eq    = "%=",
    .Amp_Eq        = "&=",
    .Pipe_Eq       = "|=",
    .Caret_Eq      = "^=",
    .Shl_Eq        = "<<=",
    .Shr_Eq        = ">>=",
    .If            = "if",
    .Else          = "else",
    .Then          = "then",
    .Ifx           = "ifx",
    .For           = "for",
    .Return        = "return",
    .Defer         = "defer",
    .Errdefer      = "errdefer",
    .Or_Return     = "or_return",
    .Or_Else       = "or_else",
    .Or_Break      = "or_break",
    .Case          = "case",
    .Break         = "break",
    .Continue      = "continue",
    .Struct        = "struct",
    .Union         = "union",
    .Enum          = "enum",
    .Enum_Flags    = "enum_flags",
    .Using         = "using",
    .Cast          = "cast",
    .Xx            = "xx",
    .Null          = "null",
    .True          = "true",
    .False         = "false",
    .Push_Context  = "push_context",
    .Operator      = "operator",
}

is_keyword :: proc(kind: Token_Kind) -> bool {
    return kind >= .If
}

is_assign_op :: proc(kind: Token_Kind) -> bool {
    return kind == .Eq || (kind >= .Plus_Eq && kind <= .Shr_Eq)
}
