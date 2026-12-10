// The Code node procedures of the Compiler module: Code values as CodeNode structs in the machine
// of a #run, and back.
package comptime

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/interp"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// CodeNodeKind of the Compiler module, in its order.
@(private = "file")
Node_Kind :: enum u32 {
    Ident,
    Literal,
    Unary,
    Binary,
    Paren,
    Call,
    Field_Value,
    Spread,
    Index,
    Selector,
    Deref,
    Or_Branch,
    Or_Else,
    Implicit_Selector,
    Compound_Literal,
    Cast,
    Ifx,
    Switch,
    Procedure,
    Procedure_Type,
    Struct_Type,
    Enum_Type,
    Array_Type,
    Relative_Pointer_Type,
    Variadic_Type,
    Poly,
    Directive,
    Block,
    Expression_Statement,
    Declaration,
    Assign,
    If,
    Case_Clause,
    For,
    Return,
    Defer,
    Branch,
    Using,
    Push_Context,
    Backtick,
    Field,
    Note,
    Type_Reference,
}

// The struct of each kind.
@(private = "file")
NODE_STRUCTS := [Node_Kind]string{
    .Ident                 = "CodeIdent",
    .Literal               = "CodeLiteral",
    .Unary                 = "CodeUnaryOperator",
    .Binary                = "CodeBinaryOperator",
    .Paren                 = "CodeParen",
    .Call                  = "CodeCall",
    .Field_Value           = "CodeFieldValue",
    .Spread                = "CodeSpread",
    .Index                 = "CodeIndex",
    .Selector              = "CodeSelector",
    .Deref                 = "CodeDeref",
    .Or_Branch             = "CodeOrBranch",
    .Or_Else               = "CodeOrElse",
    .Implicit_Selector     = "CodeImplicitSelector",
    .Compound_Literal      = "CodeCompoundLiteral",
    .Cast                  = "CodeCast",
    .Ifx                   = "CodeIfx",
    .Switch                = "CodeSwitch",
    .Procedure             = "CodeProcedure",
    .Procedure_Type        = "CodeProcedureType",
    .Struct_Type           = "CodeStructType",
    .Enum_Type             = "CodeEnumType",
    .Array_Type            = "CodeArrayType",
    .Relative_Pointer_Type = "CodeRelativePointerType",
    .Variadic_Type         = "CodeVariadicType",
    .Poly                  = "CodePoly",
    .Directive             = "CodeDirective",
    .Block                 = "CodeBlock",
    .Expression_Statement  = "CodeExpressionStatement",
    .Declaration           = "CodeDeclaration",
    .Assign                = "CodeAssign",
    .If                    = "CodeIf",
    .Case_Clause           = "CodeCaseClause",
    .For                   = "CodeFor",
    .Return                = "CodeReturn",
    .Defer                 = "CodeDefer",
    .Branch                = "CodeBranch",
    .Using                 = "CodeUsing",
    .Push_Context          = "CodePushContext",
    .Backtick              = "CodeBacktick",
    .Field                 = "CodeField",
    .Note                  = "CodeNote",
    .Type_Reference        = "CodeTypeReference",
}

// CodeOperator of the Compiler module, in its order.
@(private = "file")
Operator :: enum u32 {
    None,
    Add,
    Subtract,
    Multiply,
    Divide,
    Modulo,
    Bit_And,
    Bit_Or,
    Bit_Xor,
    Shift_Left,
    Shift_Right,
    Equal,
    Not_Equal,
    Less,
    Less_Equal,
    Greater,
    Greater_Equal,
    Logical_And,
    Logical_Or,
    Negate,
    Not,
    Bit_Not,
    Address_Of,
    Autocast,
    Backtick,
    Range,
    Range_Exclusive,
    Range_Inclusive,
    Or_Return,
    Or_Break,
    Assign,
    Add_Assign,
    Subtract_Assign,
    Multiply_Assign,
    Divide_Assign,
    Modulo_Assign,
    Bit_And_Assign,
    Bit_Or_Assign,
    Bit_Xor_Assign,
    Shift_Left_Assign,
    Shift_Right_Assign,
}

@(private = "file")
Operator_Pair :: struct {
    token: lexer.Token_Kind,
    op:    Operator,
}

@(private = "file")
BINARY_OPERATORS := [?]Operator_Pair{
    {.Plus, .Add},
    {.Minus, .Subtract},
    {.Star, .Multiply},
    {.Slash, .Divide},
    {.Percent, .Modulo},
    {.Amp, .Bit_And},
    {.Pipe, .Bit_Or},
    {.Caret, .Bit_Xor},
    {.Shl, .Shift_Left},
    {.Shr, .Shift_Right},
    {.Eq_Eq, .Equal},
    {.Not_Eq, .Not_Equal},
    {.Lt, .Less},
    {.Lt_Eq, .Less_Equal},
    {.Gt, .Greater},
    {.Gt_Eq, .Greater_Equal},
    {.Amp_Amp, .Logical_And},
    {.Pipe_Pipe, .Logical_Or},
    {.Dot_Dot, .Range},
    {.Dot_Dot_Lt, .Range_Exclusive},
    {.Dot_Dot_Eq, .Range_Inclusive},
}

@(private = "file")
UNARY_OPERATORS := [?]Operator_Pair{
    {.Plus, .Add},
    {.Minus, .Negate},
    {.Bang, .Not},
    {.Tilde, .Bit_Not},
    {.Star, .Address_Of},
    {.Xx, .Autocast},
    {.Backtick, .Backtick},
}

@(private = "file")
OR_OPERATORS := [?]Operator_Pair{{.Or_Return, .Or_Return}, {.Or_Break, .Or_Break}}

@(private = "file")
ASSIGN_OPERATORS := [?]Operator_Pair{
    {.Eq, .Assign},
    {.Plus_Eq, .Add_Assign},
    {.Minus_Eq, .Subtract_Assign},
    {.Star_Eq, .Multiply_Assign},
    {.Slash_Eq, .Divide_Assign},
    {.Percent_Eq, .Modulo_Assign},
    {.Amp_Eq, .Bit_And_Assign},
    {.Pipe_Eq, .Bit_Or_Assign},
    {.Caret_Eq, .Bit_Xor_Assign},
    {.Shl_Eq, .Shift_Left_Assign},
    {.Shr_Eq, .Shift_Right_Assign},
}

@(private = "file")
LITERAL_INTEGER :: 0
@(private = "file")
LITERAL_FLOAT :: 1
@(private = "file")
LITERAL_STRING :: 2
@(private = "file")
LITERAL_BOOL :: 3
@(private = "file")
LITERAL_NULL :: 4

// A node that compilerGetNodes wrote: its syntax node and the bytes and lists it had then.
Code_Origin :: struct {
    node:  ^ast.Node,
    file:  ^source.Source_File,
    kind:  u32,
    bytes: []u8,
    lists: [][]uintptr,
}

@(private = "file")
Converter :: struct {
    run:          ^Active_Run,
    w:            Machine_Writer,
    s:            ^check.Session,
    alloc:        mem.Allocator, // the syntax trees
    source_alloc: mem.Allocator, // strings that outlive the syntax tree (types, IR, debug info)
    span:         source.Span,   // the call
    err:          string,        // the first error
    base:         ^types.Type,   // CodeNode
    // compilerGetCode: the nodes that are not changed, and the nodes made from each struct.
    same:         map[uintptr]bool,
    built:        map[uintptr]^ast.Node,
}

@(private = "file")
converter :: proc(run: ^Active_Run, span: source.Span) -> Converter {
    cv := Converter{
        run          = run,
        w            = machine_writer(run),
        s            = run.session,
        alloc        = check.session_parse_allocator(run.session),
        source_alloc = check.session_source_allocator(run.session),
        span         = span,
        base         = check.session_compiler_type(run.session, "CodeNode"),
    }
    cv.same = make(map[uintptr]bool, context.temp_allocator)
    cv.built = make(map[uintptr]^ast.Node, context.temp_allocator)
    return cv
}

@(private = "file")
fail :: proc(cv: ^Converter, format: string, args: ..any) {
    if cv.err == "" {
        cv.err = fmt.aprintf(format, ..args, allocator = context.temp_allocator)
    }
}

@(private = "file")
field_index :: proc(st: ^types.Type, name: string) -> int {
    for f, i in st.fields {
        if f.name == name {
            return i
        }
    }
    return -1
}

// The address of field name of the struct of type st at addr. The fields of CodeNode are in Base.
@(private = "file")
field_addr :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string) -> (uintptr, ^types.Type) {
    if i := field_index(st, name); i >= 0 {
        return addr + uintptr(st.fields[i].offset), st.fields[i].type
    }
    if i := field_index(st, "Base"); i >= 0 && st != cv.base {
        return field_addr(cv, addr + uintptr(st.fields[i].offset), cv.base, name)
    }
    panic(fmt.tprintf("Compiler module: %s has no field %s", st.name, name))
}

@(private = "file")
set_ptr :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string, value: uintptr) {
    at, _ := field_addr(cv, addr, st, name)
    (^uintptr)(at)^ = value
}

@(private = "file")
set_u32 :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string, value: u32) {
    at, _ := field_addr(cv, addr, st, name)
    (^u32)(at)^ = value
}

@(private = "file")
set_bool :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string, value: bool) {
    at, _ := field_addr(cv, addr, st, name)
    (^u8)(at)^ = u8(value)
}

@(private = "file")
set_string :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string, value: string) {
    at, _ := field_addr(cv, addr, st, name)
    (^mem.Raw_String)(at)^ = machine_string(&cv.w, value)
}

@(private = "file")
set_list :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string, list: []uintptr) {
    at, _ := field_addr(cv, addr, st, name)
    data: uintptr
    if len(list) > 0 {
        data = machine_alloc(&cv.w, len(list) * size_of(uintptr), align_of(uintptr))
        if data == 0 {
            return
        }
        mem.copy(rawptr(data), raw_data(list), len(list) * size_of(uintptr))
    }
    (^mem.Raw_Slice)(at)^ = {rawptr(data), len(list)}
}

@(private = "file")
get_ptr :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string) -> uintptr {
    at, _ := field_addr(cv, addr, st, name)
    return (^uintptr)(at)^
}

@(private = "file")
get_u32 :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string) -> u32 {
    at, _ := field_addr(cv, addr, st, name)
    return (^u32)(at)^
}

@(private = "file")
get_bool :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string) -> bool {
    at, _ := field_addr(cv, addr, st, name)
    return (^u8)(at)^ != 0
}

@(private = "file")
get_string :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string) -> string {
    at, _ := field_addr(cv, addr, st, name)
    raw   := (^mem.Raw_String)(at)^
    if raw.len == 0 {
        return ""
    }
    if interp.machine_region(cv.run.mach, uintptr(raw.data), raw.len).kind == .None {
        fail(cv, "the string '%s' of a Code node is not memory of the program", name)
        return ""
    }
    return strings.clone(string(raw.data[:raw.len]), cv.source_alloc)
}

@(private = "file")
get_list :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string) -> []uintptr {
    at, _ := field_addr(cv, addr, st, name)
    raw   := (^mem.Raw_Slice)(at)^
    if raw.len == 0 {
        return nil
    }
    if raw.len < 0 || interp.machine_region(cv.run.mach, uintptr(raw.data), raw.len * size_of(uintptr)).kind == .None {
        fail(cv, "the list '%s' of a Code node is not memory of the program", name)
        return nil
    }
    return ([^]uintptr)(raw.data)[:raw.len]
}

@(private = "file")
operator_of :: proc(table: []Operator_Pair, token: lexer.Token_Kind) -> u32 {
    for p in table {
        if p.token == token {
            return u32(p.op)
        }
    }
    return u32(Operator.None)
}

@(private = "file")
token_of :: proc(cv: ^Converter, table: []Operator_Pair, op: u32) -> lexer.Token_Kind {
    for p in table {
        if u32(p.op) == op {
            return p.token
        }
    }
    fail(cv, "the operator %d is not valid in this Code node", op)
    return .Invalid
}

@(private = "file")
hint_of :: proc(h: ast.Branch_Hint) -> u32 {
    return u32(h)
}

// The struct of a node in the machine, from its Kind; nil when the kind is not valid.
@(private = "file")
struct_at :: proc(cv: ^Converter, addr: uintptr) -> (^types.Type, Node_Kind, bool) {
    raw := get_u32(cv, addr, cv.base, "Kind")
    if raw > u32(max(Node_Kind)) {
        fail(cv, "a Code node has the kind %d, which is not a CodeNodeKind", raw)
        return nil, .Ident, false
    }
    kind := Node_Kind(raw)
    st   := check.session_compiler_type(cv.s, NODE_STRUCTS[kind])
    if st == nil {
        fail(cv, "the Compiler module has no struct %s", NODE_STRUCTS[kind])
        return nil, kind, false
    }
    return st, kind, true
}

// The node pointer fields and list fields of a node struct.
@(private = "file")
is_node_pointer :: proc(t: ^types.Type) -> bool {
    u := types.underlying(t)
    return u.kind == .Pointer && u.elem != nil && u.elem.kind == .Struct && len(u.elem.name) > 4 && u.elem.name[:4] == "Code"
}

@(private = "file")
is_node_list :: proc(t: ^types.Type) -> bool {
    u := types.underlying(t)
    return u.kind == .Slice && is_node_pointer(u.elem)
}

// The addresses of the child pointers of a node: its node fields, then the elements of its lists.
@(private = "file")
child_slots :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, allocator := context.temp_allocator) -> []uintptr {
    out := make([dynamic]uintptr, allocator)
    for f in st.fields {
        at := addr + uintptr(f.offset)
        if is_node_pointer(f.type) {
            append(&out, at)
        } else if is_node_list(f.type) {
            raw := (^mem.Raw_Slice)(at)^
            if raw.len <= 0 {
                continue
            }
            if interp.machine_region(cv.run.mach, uintptr(raw.data), raw.len * size_of(uintptr)).kind == .None {
                fail(cv, "the list '%s' of a Code node is not memory of the program", f.name)
                continue
            }
            for i in 0 ..< raw.len {
                append(&out, uintptr(raw.data) + uintptr(i * size_of(uintptr)))
            }
        }
    }
    return out[:]
}

// Writes the node n and its children. 0 for nil.
@(private = "file")
write_node :: proc(cv: ^Converter, n: ^ast.Node, file: ^source.Source_File) -> uintptr {
    if n == nil || cv.err != "" || !cv.w.ok {
        return 0
    }
    file := file
    if f := check.session_node_file(cv.s, n); f != nil {
        file = f
    }
    kind: Node_Kind
    #partial switch v in n.derived {
    case ^ast.Ident:
        kind = .Ident
    case ^ast.Basic_Lit:
        kind = .Literal
    case ^ast.Unary:
        kind = .Unary
    case ^ast.Binary:
        kind = .Binary
    case ^ast.Paren:
        kind = .Paren
    case ^ast.Call:
        kind = .Call
    case ^ast.Field_Value:
        kind = .Field_Value
    case ^ast.Spread:
        kind = .Spread
    case ^ast.Index:
        kind = .Index
    case ^ast.Selector:
        kind = .Selector
    case ^ast.Deref:
        kind = .Deref
    case ^ast.Or_Branch:
        kind = .Or_Branch
    case ^ast.Or_Else:
        kind = .Or_Else
    case ^ast.Implicit_Selector:
        kind = .Implicit_Selector
    case ^ast.Compound_Lit:
        kind = .Compound_Literal
    case ^ast.Cast:
        kind = .Cast
    case ^ast.Ifx:
        kind = .Ifx
    case ^ast.Switch:
        kind = .Switch
    case ^ast.Proc_Lit:
        kind = .Procedure
    case ^ast.Proc_Type:
        kind = .Procedure_Type
    case ^ast.Struct_Type:
        kind = .Struct_Type
    case ^ast.Enum_Type:
        kind = .Enum_Type
    case ^ast.Array_Type:
        kind = .Array_Type
    case ^ast.Relative_Ptr_Type:
        kind = .Relative_Pointer_Type
    case ^ast.Variadic_Type:
        kind = .Variadic_Type
    case ^ast.Poly:
        kind = .Poly
    case ^ast.Directive:
        kind = .Directive
    case ^ast.Block:
        kind = .Block
    case ^ast.Expr_Stmt:
        kind = .Expression_Statement
    case ^ast.Decl:
        kind = .Declaration
    case ^ast.Assign:
        kind = .Assign
    case ^ast.If:
        kind = .If
    case ^ast.Case_Clause:
        kind = .Case_Clause
    case ^ast.For:
        kind = .For
    case ^ast.Return:
        kind = .Return
    case ^ast.Defer:
        kind = .Defer
    case ^ast.Branch:
        kind = .Branch
    case ^ast.Using:
        kind = .Using
    case ^ast.Push_Context:
        kind = .Push_Context
    case ^ast.Backtick_Stmt:
        kind = .Backtick
    case ^ast.Field:
        kind = .Field
    case ^ast.Note:
        kind = .Note
    case ^ast.Type_Ref:
        kind = .Type_Reference
    case:
        fail(cv, "this code has a node that cannot be a CodeNode")
        return 0
    }
    st := check.session_compiler_type(cv.s, NODE_STRUCTS[kind])
    if st == nil || cv.base == nil {
        fail(cv, "the Compiler module has no struct %s", NODE_STRUCTS[kind])
        return 0
    }
    addr := machine_alloc(&cv.w, st.size, st.align)
    if addr == 0 {
        return 0
    }
    set_u32(cv, addr, st, "Kind", u32(kind))
    if file != nil {
        loc, _ := field_addr(cv, addr, st, "Location")
        lc     := source.line_col(file, n.span.lo)
        (^mem.Raw_String)(loc)^ = machine_string(&cv.w, file.path)
        (^i64)(loc + 16)^ = i64(lc.line)
        (^i64)(loc + 24)^ = i64(lc.col)
    }
    if t := check.session_node_type(cv.s, n); t != nil {
        set_ptr(cv, addr, st, "Type", machine_type_info(&cv.w, t))
    }

    list :: proc(cv: ^Converter, nodes: []^$T, file: ^source.Source_File) -> []uintptr {
        out := make([]uintptr, len(nodes), context.temp_allocator)
        for x, i in nodes {
            out[i] = write_node(cv, x, file)
        }
        return out
    }

    switch kind {
    case .Ident:
        v := n.derived.(^ast.Ident)
        set_string(cv, addr, st, "Name", v.name)
        set_bool(cv, addr, st, "Backtick", v.backtick)
    case .Literal:
        v    := n.derived.(^ast.Basic_Lit)
        lk   := u32(LITERAL_INTEGER)
        text := v.text
        #partial switch v.kind {
        case .Float:
            lk = LITERAL_FLOAT
        case .String:
            lk = LITERAL_STRING
            text, _ = check.unquote_string(v.text, context.temp_allocator)
        case .Raw_String:
            lk = LITERAL_STRING
        case .True, .False:
            lk = LITERAL_BOOL
        case .Null:
            lk = LITERAL_NULL
        }
        set_u32(cv, addr, st, "LiteralKind", lk)
        set_string(cv, addr, st, "Text", text)
    case .Unary:
        v := n.derived.(^ast.Unary)
        set_u32(cv, addr, st, "OperatorType", operator_of(UNARY_OPERATORS[:], v.op))
        set_ptr(cv, addr, st, "Expression", write_node(cv, v.expr, file))
    case .Binary:
        v := n.derived.(^ast.Binary)
        set_u32(cv, addr, st, "OperatorType", operator_of(BINARY_OPERATORS[:], v.op))
        set_ptr(cv, addr, st, "Left", write_node(cv, v.left, file))
        set_ptr(cv, addr, st, "Right", write_node(cv, v.right, file))
    case .Paren:
        set_ptr(cv, addr, st, "Expression", write_node(cv, n.derived.(^ast.Paren).expr, file))
    case .Call:
        v := n.derived.(^ast.Call)
        set_ptr(cv, addr, st, "Procedure", write_node(cv, v.expr, file))
        set_list(cv, addr, st, "Arguments", list(cv, v.args, file))
        set_ptr(cv, addr, st, "TrailingBlock", write_node(cv, v.trailing, file))
    case .Field_Value:
        v := n.derived.(^ast.Field_Value)
        set_ptr(cv, addr, st, "Name", write_node(cv, v.name, file))
        set_ptr(cv, addr, st, "Value", write_node(cv, v.value, file))
    case .Spread:
        set_ptr(cv, addr, st, "Expression", write_node(cv, n.derived.(^ast.Spread).expr, file))
    case .Index:
        v := n.derived.(^ast.Index)
        set_ptr(cv, addr, st, "Expression", write_node(cv, v.expr, file))
        set_ptr(cv, addr, st, "Index", write_node(cv, v.index, file))
    case .Selector:
        v := n.derived.(^ast.Selector)
        set_ptr(cv, addr, st, "Expression", write_node(cv, v.expr, file))
        set_ptr(cv, addr, st, "Field", write_node(cv, v.field, file))
    case .Deref:
        set_ptr(cv, addr, st, "Expression", write_node(cv, n.derived.(^ast.Deref).expr, file))
    case .Or_Branch:
        v := n.derived.(^ast.Or_Branch)
        set_u32(cv, addr, st, "OperatorType", operator_of(OR_OPERATORS[:], v.kind))
        set_ptr(cv, addr, st, "Expression", write_node(cv, v.expr, file))
    case .Or_Else:
        v := n.derived.(^ast.Or_Else)
        set_ptr(cv, addr, st, "Expression", write_node(cv, v.expr, file))
        set_ptr(cv, addr, st, "Fallback", write_node(cv, v.fallback, file))
    case .Implicit_Selector:
        set_ptr(cv, addr, st, "Name", write_node(cv, n.derived.(^ast.Implicit_Selector).name, file))
    case .Compound_Literal:
        v := n.derived.(^ast.Compound_Lit)
        set_ptr(cv, addr, st, "TypeExpression", write_node(cv, v.type, file))
        set_list(cv, addr, st, "Elements", list(cv, v.elems, file))
        set_bool(cv, addr, st, "IsArray", v.is_array)
    case .Cast:
        v := n.derived.(^ast.Cast)
        set_ptr(cv, addr, st, "TypeExpression", write_node(cv, v.type, file))
        set_ptr(cv, addr, st, "Expression", write_node(cv, v.expr, file))
    case .Ifx:
        v := n.derived.(^ast.Ifx)
        set_ptr(cv, addr, st, "Condition", write_node(cv, v.cond, file))
        set_ptr(cv, addr, st, "Then", write_node(cv, v.then_expr, file))
        set_ptr(cv, addr, st, "Else", write_node(cv, v.else_expr, file))
        set_bool(cv, addr, st, "IsStatic", v.is_static)
        set_u32(cv, addr, st, "Hint", hint_of(v.hint))
    case .Switch:
        v := n.derived.(^ast.Switch)
        set_ptr(cv, addr, st, "Subject", write_node(cv, v.subject, file))
        set_list(cv, addr, st, "Cases", list(cv, v.cases, file))
        set_bool(cv, addr, st, "IsComplete", v.is_complete)
    case .Procedure:
        v := n.derived.(^ast.Proc_Lit)
        set_ptr(cv, addr, st, "Header", write_node(cv, v.type, file))
        set_ptr(cv, addr, st, "Block", write_node(cv, v.body, file))
    case .Procedure_Type:
        v := n.derived.(^ast.Proc_Type)
        set_list(cv, addr, st, "Parameters", list(cv, v.params, file))
        set_list(cv, addr, st, "Results", list(cv, v.results, file))
        set_list(cv, addr, st, "Directives", list(cv, v.directives, file))
        set_list(cv, addr, st, "Notes", list(cv, v.notes, file))
    case .Struct_Type:
        v := n.derived.(^ast.Struct_Type)
        set_bool(cv, addr, st, "IsUnion", v.is_union)
        set_list(cv, addr, st, "PolymorphicParameters", list(cv, v.poly_params, file))
        set_list(cv, addr, st, "Directives", list(cv, v.directives, file))
        set_list(cv, addr, st, "Members", list(cv, v.members, file))
        set_bool(cv, addr, st, "HasBody", v.has_body)
    case .Enum_Type:
        v := n.derived.(^ast.Enum_Type)
        set_bool(cv, addr, st, "IsFlags", v.is_flags)
        set_ptr(cv, addr, st, "Backing", write_node(cv, v.backing, file))
        set_list(cv, addr, st, "Members", list(cv, v.members, file))
    case .Array_Type:
        v := n.derived.(^ast.Array_Type)
        set_ptr(cv, addr, st, "Count", write_node(cv, v.len, file))
        set_bool(cv, addr, st, "IsDynamic", v.is_dynamic)
        set_ptr(cv, addr, st, "Element", write_node(cv, v.elem, file))
    case .Relative_Pointer_Type:
        v := n.derived.(^ast.Relative_Ptr_Type)
        set_ptr(cv, addr, st, "OffsetType", write_node(cv, v.offset_type, file))
        set_ptr(cv, addr, st, "Element", write_node(cv, v.elem, file))
    case .Variadic_Type:
        set_ptr(cv, addr, st, "Element", write_node(cv, n.derived.(^ast.Variadic_Type).elem, file))
    case .Poly:
        set_ptr(cv, addr, st, "Name", write_node(cv, n.derived.(^ast.Poly).name, file))
    case .Directive:
        v := n.derived.(^ast.Directive)
        set_string(cv, addr, st, "Name", v.name)
        set_ptr(cv, addr, st, "Target", write_node(cv, v.target, file))
        set_list(cv, addr, st, "Arguments", list(cv, v.args, file))
        set_list(cv, addr, st, "Parameters", list(cv, v.params, file))
        set_ptr(cv, addr, st, "Operand", write_node(cv, v.operand, file))
        set_ptr(cv, addr, st, "Block", write_node(cv, v.block, file))
        set_ptr(cv, addr, st, "Result", write_node(cv, v.result, file))
        set_bool(cv, addr, st, "Flag", v.flag)
    case .Block:
        set_list(cv, addr, st, "Statements", list(cv, n.derived.(^ast.Block).stmts, file))
    case .Expression_Statement:
        set_ptr(cv, addr, st, "Expression", write_node(cv, n.derived.(^ast.Expr_Stmt).expr, file))
    case .Declaration:
        v := n.derived.(^ast.Decl)
        set_list(cv, addr, st, "Names", list(cv, v.names, file))
        set_ptr(cv, addr, st, "TypeExpression", write_node(cv, v.type, file))
        set_list(cv, addr, st, "Values", list(cv, v.values, file))
        set_bool(cv, addr, st, "IsConstant", v.is_constant)
        set_list(cv, addr, st, "Directives", list(cv, v.directives, file))
        set_list(cv, addr, st, "Notes", list(cv, v.notes, file))
    case .Assign:
        v := n.derived.(^ast.Assign)
        set_u32(cv, addr, st, "OperatorType", operator_of(ASSIGN_OPERATORS[:], v.op))
        set_list(cv, addr, st, "Left", list(cv, v.lhs, file))
        set_list(cv, addr, st, "Right", list(cv, v.rhs, file))
    case .If:
        v := n.derived.(^ast.If)
        set_ptr(cv, addr, st, "Condition", write_node(cv, v.cond, file))
        set_ptr(cv, addr, st, "Then", write_node(cv, v.body, file))
        set_ptr(cv, addr, st, "Else", write_node(cv, v.else_stmt, file))
        set_bool(cv, addr, st, "IsStatic", v.is_static)
        set_u32(cv, addr, st, "Hint", hint_of(v.hint))
    case .Case_Clause:
        v := n.derived.(^ast.Case_Clause)
        set_list(cv, addr, st, "Values", list(cv, v.values, file))
        set_list(cv, addr, st, "Statements", list(cv, v.body, file))
        set_u32(cv, addr, st, "Hint", hint_of(v.hint))
    case .For:
        v := n.derived.(^ast.For)
        set_list(cv, addr, st, "Names", list(cv, v.names, file))
        set_bool(cv, addr, st, "ByPointer", v.by_pointer)
        set_bool(cv, addr, st, "Reverse", v.reverse)
        set_ptr(cv, addr, st, "ReverseIf", write_node(cv, v.reverse_if, file))
        set_ptr(cv, addr, st, "Iterator", write_node(cv, v.iter, file))
        set_ptr(cv, addr, st, "Body", write_node(cv, v.body, file))
    case .Return:
        set_list(cv, addr, st, "Results", list(cv, n.derived.(^ast.Return).results, file))
    case .Defer:
        v := n.derived.(^ast.Defer)
        set_ptr(cv, addr, st, "Statement", write_node(cv, v.stmt, file))
        set_bool(cv, addr, st, "IsErrdefer", v.is_err)
    case .Branch:
        set_bool(cv, addr, st, "IsContinue", n.derived.(^ast.Branch).kind == .Continue)
    case .Using:
        set_ptr(cv, addr, st, "Statement", write_node(cv, n.derived.(^ast.Using).stmt, file))
    case .Push_Context:
        v := n.derived.(^ast.Push_Context)
        set_ptr(cv, addr, st, "Expression", write_node(cv, v.expr, file))
        set_ptr(cv, addr, st, "Block", write_node(cv, v.body, file))
    case .Backtick:
        set_ptr(cv, addr, st, "Statement", write_node(cv, n.derived.(^ast.Backtick_Stmt).stmt, file))
    case .Field:
        v := n.derived.(^ast.Field)
        set_ptr(cv, addr, st, "Name", write_node(cv, v.name, file))
        set_bool(cv, addr, st, "IsPolymorphic", v.is_poly)
        set_bool(cv, addr, st, "IsUsing", v.is_using)
        set_ptr(cv, addr, st, "TypeExpression", write_node(cv, v.type, file))
        set_ptr(cv, addr, st, "DefaultValue", write_node(cv, v.default_value, file))
    case .Note:
        v := n.derived.(^ast.Note)
        set_string(cv, addr, st, "Name", v.name)
        set_list(cv, addr, st, "Arguments", list(cv, v.args, file))
    case .Type_Reference:
        t := (^types.Type)(n.derived.(^ast.Type_Ref).type)
        set_ptr(cv, addr, st, "Referenced", machine_type_info(&cv.w, t))
    }
    if !cv.w.ok {
        return 0
    }

    origin := Code_Origin{node = n, file = file, kind = u32(kind)}
    origin.bytes = slice.clone(([^]u8)(addr)[:st.size], cv.run.allocator)
    lists := make([dynamic][]uintptr, cv.run.allocator)
    for f in st.fields {
        if is_node_list(f.type) {
            raw := (^mem.Raw_Slice)(addr + uintptr(f.offset))^
            append(&lists, slice.clone(([^]uintptr)(raw.data)[:raw.len], cv.run.allocator))
        }
    }
    origin.lists = lists[:]
    cv.run.code_nodes[addr] = origin
    return addr
}

// True when the node at addr and all its children are as compilerGetNodes wrote them.
@(private = "file")
unchanged :: proc(cv: ^Converter, addr: uintptr) -> bool {
    if same, seen := cv.same[addr]; seen {
        return same
    }
    cv.same[addr] = false
    origin, ok := cv.run.code_nodes[addr]
    if !ok {
        return false
    }
    st, _, valid := struct_at(cv, addr)
    if !valid || st.size != len(origin.bytes) || mem.compare_ptrs(rawptr(addr), raw_data(origin.bytes), st.size) != 0 {
        return false
    }
    li := 0
    for f in st.fields {
        if !is_node_list(f.type) {
            continue
        }
        raw := (^mem.Raw_Slice)(addr + uintptr(f.offset))^
        if li >= len(origin.lists) || raw.len != len(origin.lists[li]) {
            return false
        }
        if raw.len > 0 && !slice.equal(([^]uintptr)(raw.data)[:raw.len], origin.lists[li]) {
            return false
        }
        li += 1
    }
    for slot in child_slots(cv, addr, st) {
        child := (^uintptr)(slot)^
        if child != 0 && !unchanged(cv, child) {
            return false
        }
    }
    cv.same[addr] = true
    return true
}

@(private = "file")
is_statement :: proc(n: ^ast.Node) -> bool {
    #partial switch _ in n.derived {
    case ^ast.Block, ^ast.Expr_Stmt, ^ast.Decl, ^ast.Assign, ^ast.If, ^ast.Case_Clause, ^ast.For, ^ast.Return, ^ast.Defer, ^ast.Branch, ^ast.Using, ^ast.Push_Context, ^ast.Backtick_Stmt:
        return true
    }
    return false
}

// The syntax node of the node at addr. Nodes that are not changed give the node they came from.
@(private = "file")
build :: proc(cv: ^Converter, addr: uintptr) -> ^ast.Node {
    if addr == 0 || cv.err != "" {
        return nil
    }
    if n, ok := cv.built[addr]; ok {
        return n
    }
    origin, known := cv.run.code_nodes[addr]
    if !known {
        fail(cv, "a Code node that compilerGetNodes did not make in this #run")
        return nil
    }
    if unchanged(cv, addr) {
        cv.built[addr] = origin.node
        return origin.node
    }
    st, kind, valid := struct_at(cv, addr)
    if !valid {
        return nil
    }
    span := origin.node.span
    a    := cv.alloc
    n: ^ast.Node

    expr       :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string) -> ^ast.Node {
        x := build(cv, get_ptr(cv, addr, st, name))
        if x != nil && is_statement(x) {
            fail(cv, "the part '%s' of a Code node must be an expression, not a statement", name)
        }
        return x
    }
    exprs      :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string) -> []^ast.Node {
        list := get_list(cv, addr, st, name)
        out  := make([]^ast.Node, len(list), cv.alloc)
        for x, i in list {
            out[i] = build(cv, x)
            if out[i] == nil {
                fail(cv, "the list '%s' of a Code node has a null node", name)
            } else if is_statement(out[i]) {
                fail(cv, "the list '%s' of a Code node must hold expressions, not statements", name)
            }
        }
        return out
    }
    stmt       :: proc(cv: ^Converter, x: ^ast.Node) -> ^ast.Node {
        if x == nil || is_statement(x) {
            return x
        }
        st := ast.new_node(ast.Expr_Stmt, x.span, cv.alloc)
        st.expr = x
        return st
    }
    stmts      :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string) -> []^ast.Node {
        list := get_list(cv, addr, st, name)
        out  := make([]^ast.Node, len(list), cv.alloc)
        for x, i in list {
            out[i] = stmt(cv, build(cv, x))
            if out[i] == nil {
                fail(cv, "the list '%s' of a Code node has a null node", name)
            }
        }
        return out
    }
    typed      :: proc(cv: ^Converter, x: uintptr, $T: typeid, name: string) -> ^T {
        if x == 0 {
            return nil
        }
        n := build(cv, x)
        if n == nil {
            return nil
        }
        v, ok := n.derived.(^T)
        if !ok {
            fail(cv, "the part '%s' of a Code node has the wrong kind of node", name)
        }
        return v
    }
    typed_list :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type, name: string, $T: typeid) -> []^T {
        list := get_list(cv, addr, st, name)
        out  := make([]^T, len(list), cv.alloc)
        for x, i in list {
            out[i] = typed(cv, x, T, name)
            if x == 0 {
                fail(cv, "the list '%s' of a Code node has a null node", name)
            }
        }
        return out
    }
    hint       :: proc(cv: ^Converter, addr: uintptr, st: ^types.Type) -> ast.Branch_Hint {
        h := get_u32(cv, addr, st, "Hint")
        if h > u32(max(ast.Branch_Hint)) {
            fail(cv, "the hint %d of a Code node is not a BranchHint", h)
            return .None
        }
        return ast.Branch_Hint(h)
    }

    switch kind {
    case .Ident:
        v := ast.new_node(ast.Ident, span, a)
        v.name = get_string(cv, addr, st, "Name")
        v.backtick = get_bool(cv, addr, st, "Backtick")
        if v.name == "" {
            fail(cv, "a CodeIdent has no name")
        }
        n = v
    case .Literal:
        v    := ast.new_node(ast.Basic_Lit, span, a)
        text := get_string(cv, addr, st, "Text")
        v.text = text
        switch get_u32(cv, addr, st, "LiteralKind") {
        case LITERAL_INTEGER:
            v.kind = .Int
        case LITERAL_FLOAT:
            v.kind = .Float
        case LITERAL_STRING:
            v.kind = .Raw_String
        case LITERAL_BOOL:
            v.kind = text == "true" ? .True : .False
        case LITERAL_NULL:
            v.kind = .Null
            v.text = "null"
        case:
            fail(cv, "a CodeLiteral has a LiteralKind that is not valid")
        }
        n = v
    case .Unary:
        v := ast.new_node(ast.Unary, span, a)
        v.op = token_of(cv, UNARY_OPERATORS[:], get_u32(cv, addr, st, "OperatorType"))
        v.expr = expr(cv, addr, st, "Expression")
        n = v
    case .Binary:
        v := ast.new_node(ast.Binary, span, a)
        v.op = token_of(cv, BINARY_OPERATORS[:], get_u32(cv, addr, st, "OperatorType"))
        v.left = expr(cv, addr, st, "Left")
        v.right = expr(cv, addr, st, "Right")
        n = v
    case .Paren:
        v := ast.new_node(ast.Paren, span, a)
        v.expr = expr(cv, addr, st, "Expression")
        n = v
    case .Call:
        v := ast.new_node(ast.Call, span, a)
        v.expr = expr(cv, addr, st, "Procedure")
        v.args = exprs(cv, addr, st, "Arguments")
        v.trailing = typed(cv, get_ptr(cv, addr, st, "TrailingBlock"), ast.Block, "TrailingBlock")
        n = v
    case .Field_Value:
        v := ast.new_node(ast.Field_Value, span, a)
        v.name = expr(cv, addr, st, "Name")
        v.value = expr(cv, addr, st, "Value")
        n = v
    case .Spread:
        v := ast.new_node(ast.Spread, span, a)
        v.expr = expr(cv, addr, st, "Expression")
        n = v
    case .Index:
        v := ast.new_node(ast.Index, span, a)
        v.expr = expr(cv, addr, st, "Expression")
        v.index = expr(cv, addr, st, "Index")
        n = v
    case .Selector:
        v := ast.new_node(ast.Selector, span, a)
        v.expr = expr(cv, addr, st, "Expression")
        v.field = expr(cv, addr, st, "Field")
        n = v
    case .Deref:
        v := ast.new_node(ast.Deref, span, a)
        v.expr = expr(cv, addr, st, "Expression")
        n = v
    case .Or_Branch:
        v := ast.new_node(ast.Or_Branch, span, a)
        v.kind = token_of(cv, OR_OPERATORS[:], get_u32(cv, addr, st, "OperatorType"))
        v.expr = expr(cv, addr, st, "Expression")
        n = v
    case .Or_Else:
        v := ast.new_node(ast.Or_Else, span, a)
        v.expr = expr(cv, addr, st, "Expression")
        v.fallback = expr(cv, addr, st, "Fallback")
        n = v
    case .Implicit_Selector:
        v := ast.new_node(ast.Implicit_Selector, span, a)
        v.name = typed(cv, get_ptr(cv, addr, st, "Name"), ast.Ident, "Name")
        n = v
    case .Compound_Literal:
        v := ast.new_node(ast.Compound_Lit, span, a)
        v.type = expr(cv, addr, st, "TypeExpression")
        v.elems = exprs(cv, addr, st, "Elements")
        v.is_array = get_bool(cv, addr, st, "IsArray")
        n = v
    case .Cast:
        v := ast.new_node(ast.Cast, span, a)
        v.type = expr(cv, addr, st, "TypeExpression")
        v.expr = expr(cv, addr, st, "Expression")
        n = v
    case .Ifx:
        v := ast.new_node(ast.Ifx, span, a)
        v.cond = expr(cv, addr, st, "Condition")
        v.then_expr = expr(cv, addr, st, "Then")
        v.else_expr = expr(cv, addr, st, "Else")
        v.is_static = get_bool(cv, addr, st, "IsStatic")
        v.hint = hint(cv, addr, st)
        n = v
    case .Switch:
        v := ast.new_node(ast.Switch, span, a)
        v.subject = expr(cv, addr, st, "Subject")
        v.cases = typed_list(cv, addr, st, "Cases", ast.Case_Clause)
        v.is_complete = get_bool(cv, addr, st, "IsComplete")
        n = v
    case .Procedure:
        v := ast.new_node(ast.Proc_Lit, span, a)
        v.type = typed(cv, get_ptr(cv, addr, st, "Header"), ast.Proc_Type, "Header")
        v.body = typed(cv, get_ptr(cv, addr, st, "Block"), ast.Block, "Block")
        if v.type == nil {
            fail(cv, "a CodeProcedure has no Header")
        }
        n = v
    case .Procedure_Type:
        v := ast.new_node(ast.Proc_Type, span, a)
        v.params = typed_list(cv, addr, st, "Parameters", ast.Field)
        v.results = typed_list(cv, addr, st, "Results", ast.Field)
        v.directives = typed_list(cv, addr, st, "Directives", ast.Directive)
        v.notes = typed_list(cv, addr, st, "Notes", ast.Note)
        n = v
    case .Struct_Type:
        v := ast.new_node(ast.Struct_Type, span, a)
        v.is_union = get_bool(cv, addr, st, "IsUnion")
        v.poly_params = typed_list(cv, addr, st, "PolymorphicParameters", ast.Field)
        v.directives = typed_list(cv, addr, st, "Directives", ast.Directive)
        v.members = stmts(cv, addr, st, "Members")
        v.has_body = get_bool(cv, addr, st, "HasBody")
        n = v
    case .Enum_Type:
        v := ast.new_node(ast.Enum_Type, span, a)
        v.is_flags = get_bool(cv, addr, st, "IsFlags")
        v.backing = expr(cv, addr, st, "Backing")
        list := get_list(cv, addr, st, "Members")
        v.members = make([]^ast.Node, len(list), a)
        for x, i in list {
            v.members[i] = build(cv, x)
        }
        n = v
    case .Array_Type:
        v := ast.new_node(ast.Array_Type, span, a)
        v.len = expr(cv, addr, st, "Count")
        v.is_dynamic = get_bool(cv, addr, st, "IsDynamic")
        v.elem = expr(cv, addr, st, "Element")
        n = v
    case .Relative_Pointer_Type:
        v := ast.new_node(ast.Relative_Ptr_Type, span, a)
        v.offset_type = expr(cv, addr, st, "OffsetType")
        v.elem = expr(cv, addr, st, "Element")
        n = v
    case .Variadic_Type:
        v := ast.new_node(ast.Variadic_Type, span, a)
        v.elem = expr(cv, addr, st, "Element")
        n = v
    case .Poly:
        v := ast.new_node(ast.Poly, span, a)
        v.name = typed(cv, get_ptr(cv, addr, st, "Name"), ast.Ident, "Name")
        n = v
    case .Directive:
        v := ast.new_node(ast.Directive, span, a)
        v.name = get_string(cv, addr, st, "Name")
        v.target = build(cv, get_ptr(cv, addr, st, "Target"))
        list := get_list(cv, addr, st, "Arguments")
        v.args = make([]^ast.Node, len(list), a)
        for x, i in list {
            v.args[i] = build(cv, x)
        }
        v.params = typed_list(cv, addr, st, "Parameters", ast.Field)
        v.operand = build(cv, get_ptr(cv, addr, st, "Operand"))
        v.block = typed(cv, get_ptr(cv, addr, st, "Block"), ast.Block, "Block")
        v.result = expr(cv, addr, st, "Result")
        v.flag = get_bool(cv, addr, st, "Flag")
        n = v
    case .Block:
        v := ast.new_node(ast.Block, span, a)
        v.stmts = stmts(cv, addr, st, "Statements")
        n = v
    case .Expression_Statement:
        v := ast.new_node(ast.Expr_Stmt, span, a)
        v.expr = expr(cv, addr, st, "Expression")
        n = v
    case .Declaration:
        v := ast.new_node(ast.Decl, span, a)
        v.names = exprs(cv, addr, st, "Names")
        v.type = expr(cv, addr, st, "TypeExpression")
        v.values = exprs(cv, addr, st, "Values")
        v.is_constant = get_bool(cv, addr, st, "IsConstant")
        v.directives = typed_list(cv, addr, st, "Directives", ast.Directive)
        v.notes = typed_list(cv, addr, st, "Notes", ast.Note)
        n = v
    case .Assign:
        v := ast.new_node(ast.Assign, span, a)
        v.op = token_of(cv, ASSIGN_OPERATORS[:], get_u32(cv, addr, st, "OperatorType"))
        v.lhs = exprs(cv, addr, st, "Left")
        v.rhs = exprs(cv, addr, st, "Right")
        n = v
    case .If:
        v := ast.new_node(ast.If, span, a)
        v.cond = expr(cv, addr, st, "Condition")
        v.body = stmt(cv, build(cv, get_ptr(cv, addr, st, "Then")))
        v.else_stmt = stmt(cv, build(cv, get_ptr(cv, addr, st, "Else")))
        v.is_static = get_bool(cv, addr, st, "IsStatic")
        v.hint = hint(cv, addr, st)
        n = v
    case .Case_Clause:
        v := ast.new_node(ast.Case_Clause, span, a)
        v.values = exprs(cv, addr, st, "Values")
        v.body = stmts(cv, addr, st, "Statements")
        v.hint = hint(cv, addr, st)
        n = v
    case .For:
        v := ast.new_node(ast.For, span, a)
        v.names = typed_list(cv, addr, st, "Names", ast.Ident)
        v.by_pointer = get_bool(cv, addr, st, "ByPointer")
        v.reverse = get_bool(cv, addr, st, "Reverse")
        v.reverse_if = expr(cv, addr, st, "ReverseIf")
        v.iter = expr(cv, addr, st, "Iterator")
        v.body = stmt(cv, build(cv, get_ptr(cv, addr, st, "Body")))
        n = v
    case .Return:
        v := ast.new_node(ast.Return, span, a)
        v.results = exprs(cv, addr, st, "Results")
        n = v
    case .Defer:
        v := ast.new_node(ast.Defer, span, a)
        v.stmt = stmt(cv, build(cv, get_ptr(cv, addr, st, "Statement")))
        v.is_err = get_bool(cv, addr, st, "IsErrdefer")
        n = v
    case .Branch:
        v := ast.new_node(ast.Branch, span, a)
        v.kind = get_bool(cv, addr, st, "IsContinue") ? .Continue : .Break
        n = v
    case .Using:
        v := ast.new_node(ast.Using, span, a)
        v.stmt = build(cv, get_ptr(cv, addr, st, "Statement"))
        n = v
    case .Push_Context:
        v := ast.new_node(ast.Push_Context, span, a)
        v.expr = expr(cv, addr, st, "Expression")
        v.body = typed(cv, get_ptr(cv, addr, st, "Block"), ast.Block, "Block")
        n = v
    case .Backtick:
        v := ast.new_node(ast.Backtick_Stmt, span, a)
        v.stmt = stmt(cv, build(cv, get_ptr(cv, addr, st, "Statement")))
        n = v
    case .Field:
        v := ast.new_node(ast.Field, span, a)
        v.name = typed(cv, get_ptr(cv, addr, st, "Name"), ast.Ident, "Name")
        v.is_poly = get_bool(cv, addr, st, "IsPolymorphic")
        v.is_using = get_bool(cv, addr, st, "IsUsing")
        v.type = expr(cv, addr, st, "TypeExpression")
        v.default_value = expr(cv, addr, st, "DefaultValue")
        n = v
    case .Note:
        v := ast.new_node(ast.Note, span, a)
        v.name = get_string(cv, addr, st, "Name")
        v.args = exprs(cv, addr, st, "Arguments")
        n = v
    case .Type_Reference:
        v     := ast.new_node(ast.Type_Ref, span, a)
        at, _ := field_addr(cv, addr, st, "Referenced")
        t     := type_of_value(cv.run, at)
        if t == nil {
            fail(cv, "the Referenced of a CodeTypeReference is not a Type")
        }
        v.type = t
        n = v
    }
    cv.built[addr] = n
    return n
}

// The type of the Type value at addr, also of a TypeInfo that the compiler wrote into the machine.
@(private = "file")
type_of_value :: proc(run: ^Active_Run, addr: uintptr) -> ^types.Type {
    if t := type_at(run.mach, run.rm, addr); t != nil {
        return t
    }
    target := (^uintptr)(addr)^
    for t, at in run.type_infos {
        if at == target {
            return t
        }
    }
    return nil
}

// The Code of the node at addr; 0 after an error in cv.err.
@(private = "file")
node_code :: proc(cv: ^Converter, addr: uintptr) -> check.Code_Handle {
    if addr == 0 {
        fail(cv, "the Code node is null")
        return 0
    }
    origin, known := cv.run.code_nodes[addr]
    if !known {
        fail(cv, "the Code node was not made by compilerGetNodes in this #run")
        return 0
    }
    root := build(cv, addr)
    if cv.err != "" || root == nil {
        return 0
    }
    return check.add_tree_code(cv.s, root, origin.file)
}

// The Code of the *CodeNode at addr for #unquote; 0 after an error, which is reported at span.
code_of_node :: proc(run: ^Active_Run, addr: uintptr, span: source.Span) -> check.Code_Handle {
    cv := converter(run, span)
    h  := node_code(&cv, addr)
    if cv.err != "" {
        interp.call_error(run.mach, span, "%s", cv.err)
        return 0
    }
    return h
}

// The tree of Code h. A block gives its statements.
@(private = "file")
code_parts :: proc(cv: ^Converter, h: check.Code_Handle) -> (^ast.Node, ^source.Source_File) {
    root, file := check.code_tree(cv.s, h)
    if file == nil {
        file = cv.run.file
    }
    return root, file
}

@(private = "file")
code_expr :: proc(cv: ^Converter, h: check.Code_Handle, what: string) -> ^ast.Node {
    root, _ := code_parts(cv, h)
    if root == nil {
        fail(cv, "%s is empty Code; it must be one expression", what)
        return nil
    }
    if is_statement(root) {
        fail(cv, "%s must be Code of one expression", what)
        return nil
    }
    return root
}

@(private = "file")
code_stmts :: proc(cv: ^Converter, h: check.Code_Handle) -> []^ast.Node {
    root, _ := code_parts(cv, h)
    if root == nil {
        return nil
    }
    if b, is_block := root.derived.(^ast.Block); is_block {
        return b.stmts
    }
    out := make([]^ast.Node, 1, cv.alloc)
    if is_statement(root) {
        out[0] = root
    } else {
        st := ast.new_node(ast.Expr_Stmt, root.span, cv.alloc)
        st.expr = root
        out[0] = st
    }
    return out
}

@(private = "file")
code_list :: proc(cv: ^Converter, addr: uintptr) -> []check.Code_Handle {
    raw := (^mem.Raw_Slice)(addr)^
    if raw.len == 0 {
        return nil
    }
    if interp.machine_region(cv.run.mach, uintptr(raw.data), raw.len * size_of(i64)).kind == .None {
        fail(cv, "the list of Code is not memory of the program")
        return nil
    }
    return ([^]check.Code_Handle)(raw.data)[:raw.len]
}

@(private = "file")
add_code :: proc(cv: ^Converter, root: ^ast.Node) -> check.Code_Handle {
    return check.add_tree_code(cv.s, root, cv.run.file)
}

// Runs a Code node procedure of the Compiler module. args are the addresses of the arguments,
// then of the result.
call_code :: proc(state: ^State, mach: ^interp.Machine, id: ir.Compiler_Proc, args: []uintptr, span: source.Span) -> bool {
    run := active_run(state, mach)
    if run == nil {
        return interp.call_error(mach, span, "'%s' can only run in #run code", ir.COMPILER_PROC_NAMES[id])
    }
    cv := converter(run, span)
    if cv.base == nil {
        return interp.call_error(mach, span, "the Compiler module has no struct CodeNode")
    }
    result := args[len(args) - 1]
    #partial switch id {
    case .Get_Nodes:
        root, file := code_parts(&cv, check.Code_Handle((^i64)(args[0])^))
        (^uintptr)(result)^ = write_node(&cv, root, file)
    case .Get_Code:
        (^i64)(result)^ = i64(node_code(&cv, (^uintptr)(args[0])^))
    case .Node_Children:
        addr := (^uintptr)(args[0])^
        if addr == 0 {
            fail(&cv, "the Code node is null")
            break
        }
        if _, known := run.code_nodes[addr]; !known {
            fail(&cv, "the Code node was not made by compilerGetNodes in this #run")
            break
        }
        st, _, valid := struct_at(&cv, addr)
        if !valid {
            break
        }
        slots := child_slots(&cv, addr, st)
        data: uintptr
        if len(slots) > 0 {
            data = machine_alloc(&cv.w, len(slots) * size_of(uintptr), align_of(uintptr))
            if data != 0 {
                mem.copy(rawptr(data), raw_data(slots), len(slots) * size_of(uintptr))
            }
        }
        (^mem.Raw_Slice)(result)^ = {rawptr(data), len(slots)}
    case .Make_Ident:
        name := string_at(&cv, args[0])
        if name == "" {
            fail(&cv, "the name is empty")
            break
        }
        id := ast.new_node(ast.Ident, span, cv.alloc)
        id.name = name
        (^i64)(result)^ = i64(add_code(&cv, id))
    case .Make_Literal:
        lit := literal_of(&cv, args[0])
        if lit != nil {
            (^i64)(result)^ = i64(add_code(&cv, lit))
        }
    case .Make_Call:
        call := ast.new_node(ast.Call, span, cv.alloc)
        call.expr = code_expr(&cv, check.Code_Handle((^i64)(args[0])^), "the procedure")
        list := code_list(&cv, args[1])
        call.args = make([]^ast.Node, len(list), cv.alloc)
        for h, i in list {
            call.args[i] = code_expr(&cv, h, "each argument")
        }
        (^i64)(result)^ = i64(add_code(&cv, call))
    case .Make_Block:
        block := ast.new_node(ast.Block, span, cv.alloc)
        stmts := make([dynamic]^ast.Node, cv.alloc)
        for h in code_list(&cv, args[0]) {
            append(&stmts, ..code_stmts(&cv, h))
        }
        block.stmts = stmts[:]
        (^i64)(result)^ = i64(add_code(&cv, block))
    case .Make_Procedure:
        pt     := ast.new_node(ast.Proc_Type, span, cv.alloc)
        params := code_list(&cv, args[0])
        pt.params = make([]^ast.Field, len(params), cv.alloc)
        for h, i in params {
            pt.params[i] = parameter_of(&cv, h)
        }
        results := code_list(&cv, args[1])
        pt.results = make([]^ast.Field, len(results), cv.alloc)
        for h, i in results {
            f := ast.new_node(ast.Field, span, cv.alloc)
            f.type = code_expr(&cv, h, "each result")
            pt.results[i] = f
        }
        (^i64)(result)^ = i64(add_code(&cv, procedure_of(&cv, pt, check.Code_Handle((^i64)(args[2])^))))
    case .Make_Procedure_Text:
        text := string_at(&cv, args[0])
        if cv.err != "" {
            break
        }
        pt := check.session_parse_signature(cv.s, text, run.file, span)
        if pt == nil {
            fail(&cv, "the signature does not parse: '%s'", text)
            break
        }
        (^i64)(result)^ = i64(add_code(&cv, procedure_of(&cv, pt, check.Code_Handle((^i64)(args[1])^))))
    }
    if cv.err != "" {
        return interp.call_error(mach, span, "%s: %s", ir.COMPILER_PROC_NAMES[id], cv.err)
    }
    return cv.w.ok
}

// The #compiler calls of a compiler command without workspaces: input and Code node procedures.
call_without_workspaces :: proc(data: rawptr, mach: ^interp.Machine, id: ir.Compiler_Proc, args: []uintptr, span: source.Span) -> bool {
    if id == .Read_File || id == .List_Files || id == .Get_Env {
        return call_input((^State)(data), mach, id, args, span)
    }
    if id >= .Get_Nodes {
        return call_code((^State)(data), mach, id, args, span)
    }
    return interp.call_error(mach, span, "'%s' needs a build of a program; this compiler command has no workspaces", ir.COMPILER_PROC_NAMES[id])
}

@(private = "file")
string_at :: proc(cv: ^Converter, addr: uintptr) -> string {
    raw := (^mem.Raw_String)(addr)^
    if raw.len == 0 {
        return ""
    }
    if interp.machine_region(cv.run.mach, uintptr(raw.data), raw.len).kind == .None {
        fail(cv, "the string is not memory of the program")
        return ""
    }
    return strings.clone(string(raw.data[:raw.len]), cv.source_alloc)
}

// The literal of the Any at addr.
@(private = "file")
literal_of :: proc(cv: ^Converter, addr: uintptr) -> ^ast.Node {
    t   := type_of_value(cv.run, addr)
    val := (^uintptr)(addr + size_of(uintptr))^
    if t == nil || val == 0 {
        fail(cv, "the value must be an integer, float, bool or string")
        return nil
    }
    u := types.underlying(t)
    value: check.Splice
    #partial switch u.kind {
    case .Int:
        value = read_int(val, u.size, u.signed)
    case .Float:
        value = u.size == 4 ? f64((^f32)(val)^) : (^f64)(val)^
    case .Bool:
        value = (^u8)(val)^ != 0
    case .String:
        value = string_at(cv, val)
    case:
        fail(cv, "the value must be an integer, float, bool or string, not %s", types.to_string(t, context.temp_allocator))
        return nil
    }
    lit := check.session_literal(cv.s, value, cv.span)
    if lit == nil {
        fail(cv, "there is no literal for the float %v", value)
    }
    return lit
}

// A parameter from Code of one declaration 'name: T' or 'name := value'.
@(private = "file")
parameter_of :: proc(cv: ^Converter, h: check.Code_Handle) -> ^ast.Field {
    stmts := code_stmts(cv, h)
    d: ^ast.Decl
    if len(stmts) == 1 {
        d, _ = stmts[0].derived.(^ast.Decl)
    }
    if d == nil || len(d.names) != 1 || d.is_constant || len(d.values) > 1 {
        fail(cv, "each parameter must be Code of one declaration 'name: T' or 'name := value'")
        return nil
    }
    name, is_ident := d.names[0].derived.(^ast.Ident)
    if !is_ident {
        fail(cv, "each parameter needs a name")
        return nil
    }
    f := ast.new_node(ast.Field, d.span, cv.alloc)
    f.name = name
    f.type = d.type
    if len(d.values) == 1 {
        f.default_value = d.values[0]
    }
    return f
}

@(private = "file")
procedure_of :: proc(cv: ^Converter, pt: ^ast.Proc_Type, body: check.Code_Handle) -> ^ast.Node {
    lit := ast.new_node(ast.Proc_Lit, cv.span, cv.alloc)
    lit.type = pt
    lit.body = ast.new_node(ast.Block, cv.span, cv.alloc)
    lit.body.stmts = code_stmts(cv, body)
    return lit
}
