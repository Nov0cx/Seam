// Syntax tree. Every node starts with Node; derived points back at the full node.
package ast

import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/source"

Node :: struct {
    span:    source.Span,
    derived: Any_Node,
}

Any_Node :: union {
    ^File,
    ^Bad,

    // Expressions
    ^Ident,
    ^Basic_Lit,
    ^Unary,
    ^Binary,
    ^Paren,
    ^Call,
    ^Field_Value,
    ^Spread,
    ^Index,
    ^Selector,
    ^Deref,
    ^Or_Branch,
    ^Or_Else,
    ^Implicit_Selector,
    ^Compound_Lit,
    ^Cast,
    ^Ifx,
    ^Switch,
    ^Proc_Lit,
    ^Proc_Type,
    ^Struct_Type,
    ^Enum_Type,
    ^Array_Type,
    ^Relative_Ptr_Type,
    ^Variadic_Type,
    ^Poly,
    ^Directive,

    // Statements
    ^Block,
    ^Expr_Stmt,
    ^Decl,
    ^Assign,
    ^If,
    ^Case_Clause,
    ^For,
    ^Return,
    ^Defer,
    ^Branch,
    ^Using,
    ^Push_Context,
    ^Backtick_Stmt,

    // Parts
    ^Field,
    ^Note,

    // Inserted code
    ^Type_Ref,
}

File :: struct {
    using node: Node,
    file:       ^source.Source_File,
    stmts:      []^Node,
}

// Stands for code that did not parse.
Bad :: struct {
    using node: Node,
}

Ident :: struct {
    using node: Node,
    name:       string,
    backtick:   bool, // `name: resolves in the caller's scope
}

// Int, Float, String, Raw_String, true, false, null.
Basic_Lit :: struct {
    using node: Node,
    kind:       lexer.Token_Kind,
    text:       string,
}

// -x, !x, ~x, *x (address of or pointer type), xx x, `x (backtick on a directive).
Unary :: struct {
    using node: Node,
    op:         lexer.Token_Kind,
    expr:       ^Node,
}

Binary :: struct {
    using node:  Node,
    op:          lexer.Token_Kind,
    left, right: ^Node,
}

Paren :: struct {
    using node: Node,
    expr:       ^Node,
}

Call :: struct {
    using node: Node,
    expr:       ^Node,
    args:       []^Node,
    trailing:   ^Block, // f(x) { ... }
}

// name = value: a named argument or a named literal element.
Field_Value :: struct {
    using node: Node,
    name:       ^Node,
    value:      ^Node,
}

// ..x in a call.
Spread :: struct {
    using node: Node,
    expr:       ^Node,
}

Index :: struct {
    using node: Node,
    expr:       ^Node,
    index:      ^Node,
}

// a.b; field is an Ident or a #unquote Directive.
Selector :: struct {
    using node: Node,
    expr:       ^Node,
    field:      ^Node,
}

// p.*
Deref :: struct {
    using node: Node,
    expr:       ^Node,
}

// expr or_return, expr or_break
Or_Branch :: struct {
    using node: Node,
    kind:       lexer.Token_Kind,
    expr:       ^Node,
}

// expr or_else fallback
Or_Else :: struct {
    using node:     Node,
    expr, fallback: ^Node,
}

// .NAME
Implicit_Selector :: struct {
    using node: Node,
    name:       ^Ident,
}

// T.{...}, .{...}, T.[...], .[...]
Compound_Lit :: struct {
    using node: Node,
    type:       ^Node, // nil when inferred
    elems:      []^Node,
    is_array:   bool,
}

Cast :: struct {
    using node: Node,
    type:       ^Node,
    expr:       ^Node,
}

// Branch likelihood hint on an if, ifx or switch case.
Branch_Hint :: enum u8 {
    None,
    Likely,
    Unlikely,
}

// ifx cond then a else b. #if cond then a else b is the same with is_static.
Ifx :: struct {
    using node: Node,
    cond:       ^Node,
    then_expr:  ^Node, // nil in "ifx a else b"
    else_expr:  ^Node,
    is_static:  bool,
    hint:       Branch_Hint,
}

// x == { case ...; }: the condition of if and ifx.
Switch :: struct {
    using node:  Node,
    subject:     ^Node,
    cases:       []^Case_Clause,
    is_complete: bool,
}

Proc_Lit :: struct {
    using node: Node,
    type:       ^Proc_Type,
    body:       ^Block,
}

Proc_Type :: struct {
    using node: Node,
    params:     []^Field,
    results:    []^Field,
    directives: []^Directive, // #expand, #c_call, #foreign, #modify, ...
    notes:      []^Note,
}

Struct_Type :: struct {
    using node:  Node,
    is_union:    bool,
    poly_params: []^Field,
    directives:  []^Directive, // #opaque, #c_layout, ...
    members:     []^Node,
    has_body:    bool, // false for "struct #opaque;"
}

Enum_Type :: struct {
    using node: Node,
    is_flags:   bool,
    backing:    ^Node,
    members:    []^Node,
}

// [N] T, [] T, [..] T
Array_Type :: struct {
    using node: Node,
    len:        ^Node, // nil for slices and dynamic arrays
    is_dynamic: bool,
    elem:       ^Node,
}

// ~s16 T (relative pointer with explicit offset type). ~T without an offset type parses as Unary(.Tilde, T).
Relative_Ptr_Type :: struct {
    using node:  Node,
    offset_type: ^Node,
    elem:        ^Node,
}

// ..T or bare .. for C varargs
Variadic_Type :: struct {
    using node: Node,
    elem:       ^Node,
}

// $T
Poly :: struct {
    using node: Node,
    name:       ^Ident,
}

// A directive with its parts. Which parts are set depends on the directive.
Directive :: struct {
    using node: Node,
    name:       string,
    target:     ^Node,    // #interface Name, #implements Name, #foreign lib
    args:       []^Node,  // #unquote(x), #insert(remove = ...)
    params:     []^Field, // #interface Name(params), #implements X, "y"(params)
    operand:    ^Node,    // #run expr, #import "X", #where cond
    block:      ^Block,   // #run { }, #code { }, #modify { }, #signature { }
    result:     ^Node,    // #run -> T { }
    flag:       bool,     // #import ... #distinct, #type,distinct
}

Block :: struct {
    using node: Node,
    stmts:      []^Node,
}

Expr_Stmt :: struct {
    using node: Node,
    expr:       ^Node,
}

// a :: v, a : T : v, a := v, a : T = v, a : T.
Decl :: struct {
    using node:  Node,
    names:       []^Node,
    type:        ^Node,
    values:      []^Node,
    is_constant: bool,
    directives:  []^Directive, // #bits N
    notes:       []^Note,
}

Assign :: struct {
    using node: Node,
    op:         lexer.Token_Kind,
    lhs, rhs:   []^Node,
}

// if and #if. A switch is an If whose cond is a Switch and has no body.
If :: struct {
    using node: Node,
    cond:       ^Node,
    body:       ^Node,
    else_stmt:  ^Node,
    is_static:  bool,
    hint:       Branch_Hint,
}

// case a, b; stmts. No values: the default case.
Case_Clause :: struct {
    using node: Node,
    values:     []^Node,
    body:       []^Node,
    hint:       Branch_Hint,
}

For :: struct {
    using node: Node,
    names:      []^Ident,
    by_pointer: bool,
    reverse:    bool,
    reverse_if: ^Node, // for <=cond
    iter:       ^Node,
    body:       ^Node,
}

Return :: struct {
    using node: Node,
    results:    []^Node,
}

Defer :: struct {
    using node: Node,
    stmt:       ^Node,
    is_err:     bool,
}

// break, continue
Branch :: struct {
    using node: Node,
    kind:       lexer.Token_Kind,
}

Using :: struct {
    using node: Node,
    stmt:       ^Node,
}

Push_Context :: struct {
    using node: Node,
    expr:       ^Node,
    body:       ^Block,
}

// `defer, `return: act in the caller's scope.
Backtick_Stmt :: struct {
    using node: Node,
    stmt:       ^Node,
}

// Procedure parameter or result.
Field :: struct {
    using node:    Node,
    name:          ^Ident, // nil for unnamed results
    is_poly:       bool,   // $T
    is_using:      bool,
    type:          ^Node,
    default_value: ^Node,
}

// @name or @name(args)
Note :: struct {
    using node: Node,
    name:       string,
    args:       []^Node,
}

// A type that #unquote spliced into inserted code. type is the ^types.Type.
Type_Ref :: struct {
    using node: Node,
    type:       rawptr,
}

new_node :: proc($T: typeid, span: source.Span, allocator := context.allocator) -> ^T {
    n := new(T, allocator)
    n.span = span
    n.derived = n
    return n
}
