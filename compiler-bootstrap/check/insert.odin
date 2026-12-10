// #code, #unquote and #insert: Code values and the code that #insert puts into the program.
package check

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// A Code value: the index + 1 of its Code_Value in Checked_File.codes. 0 is the empty code.
Code_Handle :: distinct i64

Code_List :: distinct []Code_Handle

// A value that an #unquote splices.
Splice :: union {
    Code_Handle,
    Code_List,
    i128,
    f64,
    bool,
    string,
    ^types.Type,
}

// A template is the code of a #code. A quote is a template with the values of its #unquote directives.
// A tree is code that the Code node procedures made: its names keep the hygiene they had.
Code_Value :: struct {
    template:        Code_Handle, // a quote: its template; 0 for a template
    node:            ^ast.Node,   // a template or a tree: an expression, or a ^ast.Block for a block
    is_block:        bool,
    is_tree:         bool,
    file:            ^source.Source_File,
    home:            ^Scope,     // where the names without backtick resolve
    return_exp:      ^Expansion, // the return_expansion where #code was evaluated, when has_return_exp
    has_return_exp:  bool,
    loop_target:     ^ast.For, // the enclosing loop where #code was evaluated, when has_loop_target
    has_loop_target: bool,
    unquotes:        []^ast.Directive, // a template: its #unquote directives in order
    unquote_types:   []^types.Type,    // a template: the type of each #unquote value
    splices:         []Splice,         // a quote: one for each #unquote of its template
}

// A name without backtick in inserted Code.
@(private)
Hygiene :: struct {
    key:  string, // the name with the mark of its insertion
    home: ^Scope,
    code: Code_Handle, // when non-zero, home follows c.out.codes[code - 1].home across re-checks
}

@(private)
hygiene_home :: proc(c: ^Checker, h: Hygiene) -> ^Scope {
    if h.code > 0 && int(h.code) <= len(c.out.codes) {
        return c.out.codes[h.code - 1].home
    }
    return h.home
}

// The #unquote directives of a template and the types of their values.
code_unquotes :: proc(s: ^Session, template: Code_Handle) -> ([]^ast.Directive, []^types.Type) {
    t := &s.checker.out.codes[template - 1]
    return t.unquotes, t.unquote_types
}

// A new Code value: template with the values of its #unquote directives. It copies splices.
add_quote :: proc(s: ^Session, template: Code_Handle, splices: []Splice) -> Code_Handle {
    c    := s.checker
    copy := make([]Splice, len(splices), c.allocator)
    for sp, i in splices {
        #partial switch v in sp {
        case Code_List:
            copy[i] = Code_List(slice.clone(([]Code_Handle)(v), c.allocator))
        case string:
            copy[i] = strings.clone(v, c.allocator)
        case:
            copy[i] = sp
        }
    }
    append(&c.out.codes, Code_Value{template = template, splices = copy})
    return Code_Handle(len(c.out.codes))
}

// A variable of type Code: only a local variable of compile-time code.
@(private)
check_code_var :: proc(c: ^Checker, e: ^Entity) {
    if e.type != nil && types.is_code(e.type) && (e.owner == nil || !in_compile_time_code(c)) {
        error(c, e.span, "'%s' cannot be a variable of type %s here: a Code value exists only at compile time, in #run code and #compile_time procedures", e.name, type_name(e.type))
    }
}

// A clone hook that keeps the hygiene of inserted names, or nil when there is none.
@(private)
hygiene_hook :: proc(c: ^Checker) -> ^ast.Clone_Hook {
    if len(c.hygiene) == 0 {
        return nil
    }
    hook := new(ast.Clone_Hook, context.temp_allocator)
    hook^ = {ident = copy_hygiene, data = c}
    return hook
}

@(private)
copy_hygiene :: proc(data: rawptr, original, clone: ^ast.Ident) {
    c := (^Checker)(data)
    if h, ok := c.hygiene[original]; ok {
        c.hygiene[clone] = h
    }
}

// Checks the code of a TypedCode argument in a new scope of the call. The types of its nodes stay
// in expr_types. It runs no #run and makes no instances. Its errors are reported.
@(private)
check_typed_code :: proc(c: ^Checker, cv: Code_Value) -> bool {
    saved_scope := c.scope
    c.scope = new_scope(c.scope)
    locals    := c.proc_info != nil ? len(c.proc_info.locals) : 0
    conv_mark := len(c.spec_converts)
    errors    := c.diags.error_count
    c.speculative += 1
    if cv.is_block {
        check_stmt_list(c, cv.node.derived.(^ast.Block).stmts)
    } else {
        op := check_expr(c, cv.node, nil)
        if op.mode == .Const || op.mode == .Value || op.mode == .Var {
            finalize(c, &op, cv.node)
        }
    }
    c.speculative -= 1
    record := ast.Clone_Hook{cloned = record_node_type, data = c}
    ast.clone_node(cv.node, context.temp_allocator, &record)
    for n in c.spec_converts[conv_mark:] {
        delete_key(&c.out.converts, n)
    }
    resize(&c.spec_converts, conv_mark)
    if c.proc_info != nil {
        resize(&c.proc_info.locals, locals)
    }
    c.scope = saved_scope
    return !c.yielded && c.diags.error_count == errors
}

@(private)
record_node_type :: proc(data: rawptr, original, clone: ^ast.Node) {
    c := (^Checker)(data)
    if t := c.out.expr_types[original]; t != nil {
        c.node_types[original] = t
    }
}

// A copy of a node of TypedCode keeps the type of the node, for compilerGetNodes.
@(private)
copy_node_type :: proc(data: rawptr, original, clone: ^ast.Node) {
    m := (^Materializer)(data)
    if t, ok := m.c.node_types[original]; ok {
        m.c.node_types[clone] = t
    }
}

// The type of a node of TypedCode, or nil.
session_node_type :: proc(s: ^Session, n: ^ast.Node) -> ^types.Type {
    t := s.checker.node_types[n]
    if t == nil || t.kind == .Tuple || t.kind == .Void || t.kind == .Invalid {
        return nil
    }
    return types.is_untyped(t) ? types.default_type(t) : t
}

// The scope key of an entity.
@(private)
scope_key :: proc(e: ^Entity) -> string {
    return e.key != "" ? e.key : e.name
}

// The scope key of a declared name: the name, or the hygienic name of inserted Code.
@(private)
ident_key :: proc(c: ^Checker, name: ^ast.Ident) -> string {
    if len(c.hygiene) > 0 {
        if h, ok := c.hygiene[name]; ok {
            return h.key
        }
    }
    return ""
}

// #code expr, #code { }.
@(private)
check_code :: proc(c: ^Checker, d: ^ast.Directive) -> Operand {
    handle, cached := c.out.quotes[d]
    if !cached {
        node: ^ast.Node = d.block
        if node == nil {
            node = d.operand
        }
        if node == nil {
            return invalid()
        }
        unquotes := make([dynamic]^ast.Directive, c.allocator)
        hook     := ast.Clone_Hook{replace = collect_unquote, data = &unquotes}
        ast.clone_node(node, context.temp_allocator, &hook)
        for u in unquotes {
            if u.name == "code" {
                not_supported(c, u, "'#code' inside '#code'")
                return invalid()
            }
        }
        append(&c.out.codes, Code_Value{node = node, is_block = d.block != nil, file = c.file, home = c.scope, unquotes = unquotes[:]})
        handle = Code_Handle(len(c.out.codes))
        c.out.quotes[d] = handle
    }
    // A body that is checked again has new scopes.
    c.out.codes[handle - 1].home = c.scope
    if c.proc_info != nil {
        c.out.codes[handle - 1].return_exp = c.return_expansion
        c.out.codes[handle - 1].has_return_exp = true
        if !c.for_body_quotes[d] {
            c.out.codes[handle - 1].loop_target = c.current_loop
            c.out.codes[handle - 1].has_loop_target = true
        }
    }
    unquotes := c.out.codes[handle - 1].unquotes
    utypes   := make([]^types.Type, len(unquotes), c.allocator)
    ok       := true
    for u, i in unquotes {
        utypes[i] = check_unquote(c, u)
        if c.yielded {
            return invalid()
        }
        ok &&= utypes[i] != nil
    }
    c.out.codes[handle - 1].unquote_types = utypes
    if !ok {
        return invalid()
    }
    if c.typed_quotes[d] {
        if !check_typed_code(c, c.out.codes[handle - 1]) {
            return invalid()
        }
        return {mode = .Const, type = types.t_typed_code, value = i128(handle)}
    }
    if len(unquotes) == 0 {
        return {mode = .Const, type = types.t_code, value = i128(handle)}
    }
    if !in_compile_time_code(c) {
        error(c, d.span, "a '#code' with '#unquote' is only allowed in compile-time code: #run code and #compile_time procedures")
        return invalid()
    }
    return {mode = .Value, type = types.t_code}
}

// Collects the #unquote directives of a template. It does not look into their arguments.
@(private)
collect_unquote :: proc(data: rawptr, n: ^ast.Node, in_list: bool) -> ([]^ast.Node, bool) {
    d, is_dir := n.derived.(^ast.Directive)
    if !is_dir || d.name != "unquote" && d.name != "code" {
        return nil, false
    }
    append((^[dynamic]^ast.Directive)(data), d)
    out := make([]^ast.Node, 1, context.temp_allocator)
    out[0] = n
    return out, true
}

// The value of an #unquote. Gives its type, or nil after an error.
@(private)
check_unquote :: proc(c: ^Checker, u: ^ast.Directive) -> ^types.Type {
    if len(u.args) != 1 {
        error(c, u.span, "'#unquote' takes one value")
        return nil
    }
    arg := u.args[0]
    if sp, is_spread := arg.derived.(^ast.Spread); is_spread {
        x := check_expr(c, sp.expr, nil)
        if c.yielded || is_bad(x) || !use_as_value(c, &x, sp.expr) {
            return nil
        }
        xu := types.underlying(x.type)
        if (xu.kind == .Slice || xu.kind == .Dynamic_Array) && types.is_code(xu.elem) {
            return x.type
        }
        error(c, sp.expr.span, "'#unquote(..x)' needs a slice or dynamic array of Code, not %s", type_name(x.type))
        return nil
    }
    x := check_expr(c, arg, nil)
    if c.yielded || is_bad(x) {
        return nil
    }
    finalize(c, &x, arg)
    if !use_as_value(c, &x, arg) {
        return nil
    }
    t := x.type
    if types.is_code(t) || types.is_type_value(t) || types.is_integer(t) || types.is_float(t) || types.is_boolean(t) || types.underlying(t).kind == .String || is_code_node_pointer(c, t) {
        return t
    }
    error(c, arg.span, "'#unquote' cannot splice a value of type %s; it splices Code, a *CodeNode, an integer, a float, a bool, a string or a Type", type_name(t))
    return nil
}

// True for a pointer to CodeNode or to a node struct of the Compiler module, which starts with it.
is_code_node_pointer :: proc(c: ^Checker, t: ^types.Type) -> bool {
    if c.compiler_mod == nil {
        return false
    }
    base, _ := c.compiler_mod.export_scope.entities["CodeNode"]
    u       := types.underlying(t)
    if base == nil || u.kind != .Pointer || u.elem == nil {
        return false
    }
    if u.elem == base.type {
        return true
    }
    return u.elem.kind == .Struct && len(u.elem.fields) > 0 && u.elem.fields[0].is_using && u.elem.fields[0].type == base.type
}

@(private)
Materializer :: struct {
    c:               ^Checker,
    template:        ^Code_Value,
    template_handle: Code_Handle,
    splices:         []Splice,
    mark:            int,
}

// The syntax tree of Code h: the statements of a block, or one expression. Each call makes new
// nodes. The names without backtick get the mark of the insertion; 0 makes a new mark.
@(private)
materialize :: proc(c: ^Checker, h: Code_Handle, mark := 0) -> (nodes: []^ast.Node, is_block: bool) {
    if h <= 0 || int(h) > len(c.out.codes) {
        return nil, true
    }
    q  := c.out.codes[h - 1]
    t  := q
    th := h
    if q.template != 0 {
        th = q.template
        t = c.out.codes[q.template - 1]
    }
    mark := mark
    if mark == 0 {
        c.marks += 1
        mark = c.marks
    }
    m    := Materializer{c = c, template = &t, template_handle = th, splices = q.splices, mark = mark}
    hook := ast.Clone_Hook{replace = splice_node, ident = mark_ident, data = &m}
    if t.is_tree {
        hook = {ident = remark_ident, data = &m}
    }
    hook.cloned = copy_node_type
    saved_file := c.file
    c.file = t.file
    defer c.file = saved_file

    if t.is_block {
        nodes = ast.clone_nodes(t.node.derived.(^ast.Block).stmts, c.parse_allocator, &hook)
    } else {
        nodes = make([]^ast.Node, 1, c.parse_allocator)
        nodes[0] = ast.clone_node(t.node, c.parse_allocator, &hook)
    }
    for n in nodes {
        if n != nil {
            c.out.node_files[n] = t.file
        }
    }
    return nodes, t.is_block
}

@(private)
mark_ident :: proc(data: rawptr, original, clone: ^ast.Ident) {
    m := (^Materializer)(data)
    if original.backtick {
        clone.backtick = false
        return
    }
    // Code written in inserted code or in a macro keeps the hygiene of that code.
    if h, ok := m.c.hygiene[original]; ok {
        m.c.hygiene[clone] = h
        return
    }
    m.c.hygiene[clone] = {key = fmt.aprintf("%s`%d", original.name, m.mark, allocator = m.c.allocator), home = m.template.home, code = m.template_handle}
}

// A name of a tree keeps its home with the mark of the new insertion.
@(private)
remark_ident :: proc(data: rawptr, original, clone: ^ast.Ident) {
    m := (^Materializer)(data)
    if h, ok := m.c.hygiene[original]; ok {
        m.c.hygiene[clone] = {key = fmt.aprintf("%s`%d", original.name, m.mark, allocator = m.c.allocator), home = h.home, code = h.code}
    }
}

// The syntax tree of Code h, made new: a ^ast.Block for a block, else one expression. nil for
// the empty code.
code_tree :: proc(s: ^Session, h: Code_Handle) -> (root: ^ast.Node, file: ^source.Source_File) {
    c := s.checker
    if h <= 0 || int(h) > len(c.out.codes) {
        return nil, nil
    }
    q := c.out.codes[h - 1]
    file = q.file
    if q.template != 0 {
        file = c.out.codes[q.template - 1].file
    }
    nodes, is_block := materialize(c, h)
    if !is_block && len(nodes) == 1 {
        return nodes[0], file
    }
    span: source.Span
    if len(nodes) > 0 {
        span = {nodes[0].span.lo, nodes[len(nodes) - 1].span.hi}
    }
    block := ast.new_node(ast.Block, span, c.parse_allocator)
    block.stmts = nodes
    c.out.node_files[block] = file
    return block, file
}

// A new Code value of the tree root. A ^ast.Block is a block of statements.
add_tree_code :: proc(s: ^Session, root: ^ast.Node, file: ^source.Source_File) -> Code_Handle {
    c           := s.checker
    _, is_block := root.derived.(^ast.Block)
    append(&c.out.codes, Code_Value{node = root, is_block = is_block, is_tree = true, file = file})
    return Code_Handle(len(c.out.codes))
}

// The allocator of the syntax trees of a session.
session_parse_allocator :: proc(s: ^Session) -> mem.Allocator {
    return s.checker.parse_allocator
}

// The allocator of source text (and strings referenced by types/IR/debug info) of a session.
session_source_allocator :: proc(s: ^Session) -> mem.Allocator {
    return s.checker.source_allocator
}

// The file of node n of inserted code, or nil.
session_node_file :: proc(s: ^Session, n: ^ast.Node) -> ^source.Source_File {
    return s.checker.out.node_files[n]
}

// A struct type that the Compiler module declares, or nil when the program does not use the module.
session_compiler_type :: proc(s: ^Session, name: string) -> ^types.Type {
    m := s.checker.compiler_mod
    if m == nil {
        return nil
    }
    if e, ok := m.export_scope.entities[name]; ok && e.kind == .Type {
        return e.type
    }
    return nil
}

@(private)
unquote_of :: proc(n: ^ast.Node) -> ^ast.Directive {
    if d, ok := n.derived.(^ast.Directive); ok && d.name == "unquote" {
        return d
    }
    return nil
}

@(private)
splice_of :: proc(m: ^Materializer, d: ^ast.Directive) -> Splice {
    for u, i in m.template.unquotes {
        if u == d && i < len(m.splices) {
            return m.splices[i]
        }
    }
    return nil
}

@(private)
one_node :: proc(m: ^Materializer, n: ^ast.Node) -> []^ast.Node {
    out := make([]^ast.Node, 1, m.c.parse_allocator)
    out[0] = n
    return out
}

@(private)
bad_node :: proc(m: ^Materializer, span: source.Span) -> []^ast.Node {
    return one_node(m, ast.new_node(ast.Bad, span, m.c.parse_allocator))
}

// Replaces an #unquote in a template with its value.
@(private)
splice_node :: proc(data: rawptr, n: ^ast.Node, in_list: bool) -> ([]^ast.Node, bool) {
    m := (^Materializer)(data)
    c := m.c
    #partial switch v in n.derived {
    case ^ast.Expr_Stmt:
        // A statement '#unquote(code);' splices the statements of a block.
        d := unquote_of(v.expr)
        if d == nil || !in_list {
            return nil, false
        }
        #partial switch s in splice_of(m, d) {
        case Code_Handle:
            return code_nodes(m, s, d, as_stmts = true), true
        case Code_List:
            out := make([dynamic]^ast.Node, c.parse_allocator)
            for h in s {
                append(&out, ..code_nodes(m, h, d, as_stmts = true))
            }
            return out[:], true
        }
        return nil, false
    case ^ast.Unary:
        // `#unquote(code): a name at the insertion site.
        d := unquote_of(v.expr)
        if v.op != .Backtick || d == nil {
            return nil, false
        }
        if h, ok := splice_of(m, d).(Code_Handle); ok {
            nodes, _ := materialize(c, h, m.mark)
            if len(nodes) == 1 {
                if id, is_ident := nodes[0].derived.(^ast.Ident); is_ident {
                    name := ast.new_node(ast.Ident, v.span, c.parse_allocator)
                    name.name = id.name
                    return one_node(m, name), true
                }
            }
        }
        error(c, v.span, "a backticked '#unquote' needs Code of one identifier")
        return bad_node(m, v.span), true
    case ^ast.Directive:
        if v.name != "unquote" {
            return nil, false
        }
        switch s in splice_of(m, v) {
        case Code_Handle:
            nodes := code_nodes(m, s, v, as_stmts = false)
            if !in_list && len(nodes) != 1 {
                error(c, v.span, "'#unquote' needs Code of one expression here")
                return bad_node(m, v.span), true
            }
            return nodes, true
        case Code_List:
            if !in_list {
                error(c, v.span, "'#unquote(..x)' is only allowed in a list of statements, arguments or elements")
                return bad_node(m, v.span), true
            }
            out := make([dynamic]^ast.Node, c.parse_allocator)
            for h in s {
                append(&out, ..code_nodes(m, h, v, as_stmts = false))
            }
            return out[:], true
        case i128, f64, bool, string:
            lit := literal_node(c, s, v.span)
            if lit == nil {
                error(c, v.span, "'#unquote' cannot splice the float %v", s)
                return bad_node(m, v.span), true
            }
            return one_node(m, lit), true
        case ^types.Type:
            ref := ast.new_node(ast.Type_Ref, v.span, c.parse_allocator)
            ref.type = s
            return one_node(m, ref), true
        case:
            return bad_node(m, v.span), true
        }
    }
    return nil, false
}

// The nodes of a spliced Code: statements when as_stmts, else expressions.
@(private)
code_nodes :: proc(m: ^Materializer, h: Code_Handle, d: ^ast.Directive, as_stmts: bool) -> []^ast.Node {
    c               := m.c
    nodes, is_block := materialize(c, h, m.mark)
    if is_block && !as_stmts {
        error(c, d.span, "'#unquote' cannot splice a block of Code into an expression")
        return bad_node(m, d.span)
    }
    if !as_stmts || is_block {
        return nodes
    }
    out := make([]^ast.Node, len(nodes), c.parse_allocator)
    for n, i in nodes {
        st := ast.new_node(ast.Expr_Stmt, n.span, c.parse_allocator)
        st.expr = n
        out[i] = st
        c.out.node_files[st] = c.out.node_files[n]
    }
    return out
}

// The literal of an integer, float, bool or string value; nil for an infinite float or NaN.
@(private)
literal_node :: proc(c: ^Checker, value: Splice, span: source.Span) -> ^ast.Node {
    lit := ast.new_node(ast.Basic_Lit, span, c.parse_allocator)
    negative: bool
    #partial switch v in value {
    case i128:
        lit.kind = .Int
        lit.text = fmt.aprintf("%d", v < 0 ? -v : v, allocator = c.parse_allocator)
        negative = v < 0
    case f64:
        text := fmt.aprintf("%v", v, allocator = c.parse_allocator)
        if strings.contains_any(text, "IiNn") {
            return nil
        }
        lit.kind = .Float
        lit.text = strings.trim_prefix(text, "-")
        negative = text[0] == '-'
    case bool:
        lit.kind = v ? .True : .False
        lit.text = v ? "true" : "false"
    case string:
        lit.kind = .Raw_String
        lit.text = strings.clone(v, c.parse_allocator)
    case:
        return nil
    }
    if !negative {
        return lit
    }
    neg := ast.new_node(ast.Unary, span, c.parse_allocator)
    neg.op = .Minus
    neg.expr = lit
    return neg
}

// The literal of value, or nil for an infinite float or NaN.
session_literal :: proc(s: ^Session, value: Splice, span: source.Span) -> ^ast.Node {
    return literal_node(s.checker, value, span)
}

// The procedure type that text gives, such as '(a: s32) -> s32 #expand', or nil after a parse
// error. The errors are at the text, with a note at span of file.
session_parse_signature :: proc(s: ^Session, text: string, file: ^source.Source_File, span: source.Span) -> ^ast.Proc_Type {
    c      := s.checker
    lc     := source.line_col(file, span.lo)
    name   := fmt.aprintf("%s(%d:%d makeProcedure)", file.path, lc.line, lc.col, allocator = c.source_allocator)
    code   := strings.concatenate({"_ :: ", text, " {}"}, c.source_allocator)
    sf     := source.make_file(name, code, c.source_allocator)
    errors := c.diags.error_count
    c.source_files[canonical_path(name)] = sf
    root := parse_file_timed(c, sf)
    if c.diags.error_count != errors || len(root.stmts) != 1 {
        return nil
    }
    d, is_decl := root.stmts[0].derived.(^ast.Decl)
    if !is_decl || len(d.values) != 1 {
        return nil
    }
    lit, is_lit := d.values[0].derived.(^ast.Proc_Lit)
    if !is_lit || lit.type == nil {
        return nil
    }
    return lit.type
}

// The code of an #insert: statements, or one expression when expr is true. Cached, so a task
// that checks the code again gets the same nodes.
@(private)
insert_code :: proc(c: ^Checker, d: ^ast.Directive, expr: bool) -> ([]^ast.Node, bool) {
    if nodes, ok := c.out.inserts[d]; ok {
        return nodes, true
    }
    replacements: map[string]^ast.Node
    if len(d.args) > 0 {
        if expr {
            error(c, d.span, "'#insert(...)' is only allowed as a statement")
            return nil, false
        }
        if c.proc_info == nil {
            error(c, d.span, "'#insert(...)' is only allowed in a procedure body")
            return nil, false
        }
        replacements = make(map[string]^ast.Node, len(d.args), context.temp_allocator)
        for arg in d.args {
            fv, is_fv := arg.derived.(^ast.Field_Value)
            id: ^ast.Ident
            if is_fv && fv.name != nil {
                id, _ = fv.name.derived.(^ast.Ident)
            }
            if !is_fv || id == nil || fv.value == nil {
                error(c, arg.span, "'#insert' arguments must have the form 'name = code'")
                return nil, false
            }
            if id.name in replacements {
                error(c, id.span, "duplicate '#insert' replacement '%s'", id.name)
                return nil, false
            }
            replacements[id.name] = fv.value
        }
    }
    if d.operand == nil {
        return nil, false
    }
    saved_reason := c.run_reason
    c.run_reason = .Insert
    x := check_expr(c, d.operand, nil)
    c.run_reason = saved_reason
    if c.yielded || is_bad(x) {
        return nil, false
    }
    errors := c.diags.error_count
    nodes: []^ast.Node
    has_loop_target := false
    loop_target: ^ast.For
    if x.mode == .Const && types.is_code(x.type) {
        h := Code_Handle(x.value.(i128))
        is_block: bool
        nodes, is_block = materialize(c, h)
        if h > 0 && int(h) <= len(c.out.codes) {
            q := c.out.codes[h - 1]
            t := q.template != 0 ? c.out.codes[q.template - 1] : q
            if t.has_return_exp {
                c.insert_return_exps[d] = t.return_exp
            }
            if t.has_loop_target {
                has_loop_target = true
                loop_target = t.loop_target
            }
        }
        if expr && (is_block || len(nodes) != 1) {
            error(c, d.operand.span, "'#insert' needs Code of one expression here, not a block")
            return nil, false
        }
        if !expr && !is_block {
            st := ast.new_node(ast.Expr_Stmt, nodes[0].span, c.parse_allocator)
            st.expr = nodes[0]
            c.out.node_files[st] = c.out.node_files[nodes[0]]
            nodes[0] = st
        }
    } else if text, is_string := x.value.(string); x.mode == .Const && is_string {
        nodes = parse_inserted(c, d, text, expr)
    } else if x.mode != .Const {
        error(c, d.operand.span, "'#insert' needs a constant string or Code; this value is not a constant")
        return nil, false
    } else {
        error(c, d.operand.span, "'#insert' needs a constant string or Code, not %s", type_name(x.type))
        return nil, false
    }
    if c.diags.error_count != errors {
        return nil, false
    }
    if !expr && (len(replacements) > 0 || has_loop_target) {
        rewrite_insert_stmts(c, nodes, replacements, has_loop_target, loop_target, 0)
    }
    c.out.inserts[d] = nodes
    return nodes, true
}

@(private)
clone_insert_replacement :: proc(c: ^Checker, rep: ^ast.Node, file: ^source.Source_File) -> ^ast.Node {
    hook := hygiene_hook(c)
    #partial switch v in rep.derived {
    case ^ast.Block, ^ast.Branch:
        cl := ast.clone_node(rep, c.parse_allocator, hook)
        c.out.node_files[cl] = file
        return cl
    case ^ast.Directive:
        if v.name == "code" && v.block != nil {
            cl := ast.clone_node(v.block, c.parse_allocator, hook)
            c.out.node_files[cl] = file
            return cl
        }
        if v.name == "code" && v.operand != nil {
            st := ast.new_node(ast.Expr_Stmt, v.operand.span, c.parse_allocator)
            st.expr = ast.clone_node(v.operand, c.parse_allocator, hook)
            c.out.node_files[st] = file
            return st
        }
    }
    st := ast.new_node(ast.Expr_Stmt, rep.span, c.parse_allocator)
    st.expr = ast.clone_node(rep, c.parse_allocator, hook)
    c.out.node_files[st] = file
    return st
}

@(private)
rewrite_insert_stmts :: proc(c: ^Checker, stmts: []^ast.Node, replacements: map[string]^ast.Node, has_loop_target: bool, loop_target: ^ast.For, inner_loop: int) {
    for stmt, i in stmts {
        stmts[i] = rewrite_insert_stmt(c, stmt, replacements, has_loop_target, loop_target, inner_loop)
    }
}

@(private)
rewrite_insert_stmt :: proc(c: ^Checker, n: ^ast.Node, replacements: map[string]^ast.Node, has_loop_target: bool, loop_target: ^ast.For, inner_loop: int) -> ^ast.Node {
    if n == nil {
        return nil
    }
    #partial switch v in n.derived {
    case ^ast.Branch:
        if inner_loop == 0 {
            name := v.kind == .Break ? "break" : "continue"
            if rep, ok := replacements[name]; ok {
                return clone_insert_replacement(c, rep, c.file)
            }
            if has_loop_target {
                c.insert_branch_targets[v] = loop_target
            }
        }
    case ^ast.Expr_Stmt:
        if id, is_ident := v.expr.derived.(^ast.Ident); is_ident {
            if rep, ok := replacements[id.name]; ok {
                return clone_insert_replacement(c, rep, c.file)
            }
        }
    case ^ast.Block:
        rewrite_insert_stmts(c, v.stmts, replacements, has_loop_target, loop_target, inner_loop)
    case ^ast.If:
        if sw, is_sw := v.cond.derived.(^ast.Switch); is_sw {
            for cc in sw.cases {
                rewrite_insert_stmts(c, cc.body, replacements, has_loop_target, loop_target, inner_loop)
            }
        } else {
            v.body = rewrite_insert_stmt(c, v.body, replacements, has_loop_target, loop_target, inner_loop)
            v.else_stmt = rewrite_insert_stmt(c, v.else_stmt, replacements, has_loop_target, loop_target, inner_loop)
        }
    case ^ast.For:
        v.body = rewrite_insert_stmt(c, v.body, replacements, has_loop_target, loop_target, inner_loop + 1)
    case ^ast.Defer:
        v.stmt = rewrite_insert_stmt(c, v.stmt, replacements, has_loop_target, loop_target, inner_loop + 1)
    case ^ast.Push_Context:
        if v.body != nil {
            rewrite_insert_stmts(c, v.body.stmts, replacements, has_loop_target, loop_target, inner_loop)
        }
    case ^ast.Directive:
        if v.operand != nil && (v.name == "no_bounds_check" || v.name == "no_warnings") {
            v.operand = rewrite_insert_stmt(c, v.operand, replacements, has_loop_target, loop_target, inner_loop)
        }
    case ^ast.Backtick_Stmt:
        v.stmt = rewrite_insert_stmt(c, v.stmt, replacements, has_loop_target, loop_target, inner_loop)
    case ^ast.Using:
        v.stmt = rewrite_insert_stmt(c, v.stmt, replacements, has_loop_target, loop_target, inner_loop)
    }
    return n
}

// Parses the string of an #insert as a file of its own.
@(private)
parse_inserted :: proc(c: ^Checker, d: ^ast.Directive, text: string, expr: bool) -> []^ast.Node {
    lc   := source.line_col(c.file, d.span.lo)
    name := fmt.aprintf("%s(%d:%d #insert)", c.file.path, lc.line, lc.col, allocator = c.source_allocator)
    code := strings.concatenate({text, expr ? ";" : ""}, c.source_allocator)
    file := source.make_file(name, code, c.source_allocator)
    c.source_files[canonical_path(name)] = file
    err_start := len(c.diags.list)
    root      := parse_file_timed(c, file)
    if len(c.diags.list) > err_start {
        attach_origin_notes(c, err_start, make_origin(c, .Insert, c.file, d.span, "", c.origin))
    }
    nodes := root.stmts
    if expr {
        st: ^ast.Expr_Stmt
        if len(nodes) == 1 {
            st, _ = nodes[0].derived.(^ast.Expr_Stmt)
        }
        if st == nil {
            error(c, d.operand.span, "'#insert' needs a string of one expression here")
            return nil
        }
        nodes = nodes[:1]
        nodes[0] = st.expr
    }
    for n in nodes {
        c.out.node_files[n] = file
    }
    return nodes
}

// A file-scope #insert: its declarations join the file scope.
@(private)
Pending_Insert :: struct {
    directive:       ^ast.Directive,
    file:            ^source.Source_File,
    scope:           ^Scope,
    module:          ^Module,
    is_file_private: bool,
    in_static_if:    bool,
    suppressed:      Warning_Set,
    origin:          ^Origin,
}

@(private)
run_insert_task :: proc(c: ^Checker, pi: Pending_Insert) {
    saved := c.ctx
    defer c.ctx = saved

    c.file = pi.file
    c.file_scope = pi.scope
    c.scope = pi.scope
    c.module = pi.module
    c.proc_info = nil
    c.loop_depth = 0
    c.current_loop = nil
    c.defer_depth = 0
    c.suppressed_warnings = pi.suppressed
    c.origin = pi.origin

    nodes, ok := insert_code(c, pi.directive, expr = false)
    if c.yielded {
        return
    }
    if ok {
        saved_origin := push_origin(c, .Insert, pi.file, pi.directive.span)
        defer c.origin = saved_origin
        if (pi.module.iface != nil || (c.opts.expand_smi && pi.module.is_root)) && !check_smi_insert_stmts(c, nodes) {
            finish_producer(c, pi.module)
            return
        }
        queue           := make([dynamic]Pending_File, context.temp_allocator)
        in_file_scope   := pi.is_file_private
        file_suppressed := pi.suppressed
        c.current_insert_dir = pi.directive
        process_file_stmts(c, nodes, pi.module, pi.scope, is_entry = false, in_static_if = pi.in_static_if, in_file_scope = &in_file_scope, file_suppressed = &file_suppressed, queue = &queue)
        c.current_insert_dir = nil
        drain_loaded_files(c, pi.module, &queue)
        if pi.module.iface != nil && pi.module == pi.module.iface.first_instance {
            add_inserted_interface_info(c, pi.module, nodes, pi.in_static_if)
        }
    }
    finish_producer(c, pi.module)
}

// Checks that every statement produced by #insert in an interface file (.smi) is a declaration.
@(private)
check_smi_insert_stmts :: proc(c: ^Checker, stmts: []^ast.Node) -> bool {
    ok := true
    for stmt in stmts {
        if stmt == nil {
            continue
        }
        saved_file := c.file
        if len(c.out.node_files) > 0 {
            if f := c.out.node_files[stmt]; f != nil {
                c.file = f
            }
        }
        defer c.file = saved_file
        #partial switch s in stmt.derived {
        case ^ast.Decl:
            if !s.is_constant {
                error(c, stmt.span, "'#insert' in an interface file (.smi) can only produce declarations")
                ok = false
            }
        case ^ast.If:
            if !s.is_static {
                error(c, stmt.span, "'#insert' in an interface file (.smi) can only produce declarations")
                ok = false
            } else {
                ok &&= check_smi_insert_branch(c, s.body)
                ok &&= check_smi_insert_branch(c, s.else_stmt)
            }
        case ^ast.Directive:
            if s.name == "no_warnings" && s.operand != nil {
                ok &&= check_smi_insert_stmts(c, {s.operand})
            } else {
                error(c, stmt.span, "'#insert' in an interface file (.smi) can only produce declarations")
                ok = false
            }
        case ^ast.Bad:
        case:
            error(c, stmt.span, "'#insert' in an interface file (.smi) can only produce declarations")
            ok = false
        }
    }
    return ok
}

@(private)
check_smi_insert_branch :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    if n == nil {
        return true
    }
    if b, is_block := n.derived.(^ast.Block); is_block {
        return check_smi_insert_stmts(c, b.stmts)
    }
    return check_smi_insert_stmts(c, {n})
}
