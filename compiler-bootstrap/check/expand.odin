// #expand macros: each call puts a copy of the macro body at the call and checks it there.
package check

import "core:fmt"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

MAX_EXPANSION_DEPTH :: 64

// The lexical scope bound to one #caller_scope parameter of an expansion.
Caller_Scope :: struct {
    scope: ^Scope,     // the lexical scope at the call site that bound this parameter
    owner: ^Expansion, // the expansion that made that call, or nil for a non-macro caller
    name:  string,     // the name of the macro whose call bound this scope
}

// The expansion of one call of an #expand procedure.
Expansion :: struct {
    call:          ^ast.Call,
    info:          ^Proc_Info,  // the macro; for a polymorphic macro, its instance
    body:          []^ast.Node, // the copied statements, checked in the scope of the call
    mark:          int,
    params:        []^Entity, // the parameters in the order of the macro; nil for an unnamed one
    results:       []^types.Type,
    caller:        ^Scope,     // the scope of the call
    parent:        ^Expansion, // the expansion that has the call, or nil
    depth:         int,
    name:          string,                   // the name of the macro at the call
    caller_scopes: map[^Entity]Caller_Scope, // each #caller_scope parameter -> its bound scope
}

// The macro that the call v calls after its check, or nil.
@(private)
macro_of_call :: proc(c: ^Checker, v: ^ast.Call) -> ^Proc_Info {
    if lit := c.out.poly_calls[v]; lit != nil {
        if info := c.out.lits[lit]; info != nil && info.is_macro {
            return info
        }
        return nil
    }
    lit := callee_lit(c, v.expr)
    if lit == nil {
        return nil
    }
    if info := c.out.lits[lit]; info != nil && info.is_macro {
        return info
    }
    return nil
}

// The procedure literal that the callee n names, or nil.
@(private)
callee_lit :: proc(c: ^Checker, n: ^ast.Node) -> ^ast.Proc_Lit {
    #partial switch v in n.derived {
    case ^ast.Paren:
        return callee_lit(c, v.expr)
    case ^ast.Ident:
        if e := c.out.uses[v]; e != nil && e.kind == .Proc {
            return e.proc_lit
        }
    case ^ast.Selector:
        if e := c.out.module_selectors[v]; e != nil && e.kind == .Proc {
            return e.proc_lit
        }
    }
    return nil
}

// True when a parameter type gets the argument as code: Code or TypedCode.
@(private)
is_code_param_syntax :: proc(n: ^ast.Node) -> bool {
    id, is_ident := n.derived.(^ast.Ident)
    return is_ident && (id.name == "Code" || id.name == "TypedCode")
}

// True when a procedure is an #expand macro whose last parameter is 'body: Code' or 'body: TypedCode'.
@(private)
accepts_trailing_block :: proc(pt: ^ast.Proc_Type) -> bool {
    if pt == nil || !has_proc_directive(pt, "expand") || len(pt.params) == 0 {
        return false
    }
    last := pt.params[len(pt.params) - 1]
    return last.name != nil && last.name.name == "body" && last.type != nil && is_code_param_syntax(last.type)
}

// The procedure type syntax of an overload member, or nil.
@(private)
member_proc_type :: proc(m: ^Entity) -> ^ast.Proc_Type {
    if m.kind == .Poly_Proc {
        return m.poly_proc.lit.type
    }
    if m.proc_lit != nil {
        return m.proc_lit.type
    }
    return nil
}

// Wraps an argument expression or block in a synthetic '#code' directive, cached per node so
// re-checking a yielded body reuses the same Code handle and updates its home scope.
@(private)
make_code_quote :: proc(c: ^Checker, value: ^ast.Node, is_typed: bool, auto_quote := true) -> ^ast.Directive {
    key := Macro_Quote_Key{node = value, is_typed = is_typed}
    if existing, ok := c.macro_quotes[key]; ok {
        if auto_quote {
            c.auto_quoted[existing] = true
        }
        return existing
    }
    quote := ast.new_node(ast.Directive, value.span, c.parse_allocator)
    quote.name = "code"
    if b, is_block := value.derived.(^ast.Block); is_block {
        quote.block = b
    } else {
        quote.operand = value
    }
    if is_typed {
        c.typed_quotes[quote] = true
    }
    if auto_quote {
        c.auto_quoted[quote] = true
    }
    c.macro_quotes[key] = quote
    return quote
}

// Prepares the arguments of a call for a candidate procedure type pt:
// attaches a trailing block as 'body = #code { ... }', and quotes arguments of Code parameters
// on #expand procedures. Returns false on an invalid trailing block.
@(private)
prepare_macro_args :: proc(c: ^Checker, v: ^ast.Call, pt: ^ast.Proc_Type) -> ([]^ast.Node, bool) {
    trailing_arg: ^ast.Field_Value
    if v.trailing != nil {
        if !accepts_trailing_block(pt) {
            error(c, v.trailing.span, "a trailing block requires an #expand procedure whose last parameter is 'body: Code'")
            return v.args, false
        }
        last     := pt.params[len(pt.params) - 1]
        is_typed := last.type.derived.(^ast.Ident).name == "TypedCode"
        quote    := make_code_quote(c, v.trailing, is_typed, auto_quote = false)
        name     := ast.new_node(ast.Ident, v.trailing.span, c.parse_allocator)
        name.name = "body"
        trailing_arg = ast.new_node(ast.Field_Value, v.trailing.span, c.parse_allocator)
        trailing_arg.name = name
        trailing_arg.value = quote
    }

    if pt == nil || !has_proc_directive(pt, "expand") {
        return v.args, true
    }
    has_code := trailing_arg != nil
    for f in pt.params {
        has_code ||= f.type != nil && is_code_param_syntax(f.type)
    }
    if !has_code {
        return v.args, true
    }

    extra := trailing_arg != nil ? 1 : 0
    args  := make([]^ast.Node, len(v.args) + extra, c.parse_allocator)
    copy(args, v.args)
    for arg, i in v.args {
        pi           := i
        value        := arg
        fv, is_named := arg.derived.(^ast.Field_Value)
        if is_named {
            pi = -1
            if name, ok := fv.name.derived.(^ast.Ident); ok {
                pi = find_param_index(pt.params, name.name)
            }
            value = fv.value
        }
        if pi < 0 || pi >= len(pt.params) || pt.params[pi].type == nil || !is_code_param_syntax(pt.params[pi].type) {
            continue
        }
        if d, is_dir := value.derived.(^ast.Directive); is_dir && d.name == "code" {
            continue
        }
        is_typed := pt.params[pi].type.derived.(^ast.Ident).name == "TypedCode"
        quote    := make_code_quote(c, value, is_typed, auto_quote = true)
        if is_named {
            named := ast.new_node(ast.Field_Value, fv.span, c.parse_allocator)
            named.name = fv.name
            named.value = quote
            args[i] = named
        } else {
            args[i] = quote
        }
    }
    if trailing_arg != nil {
        args[len(v.args)] = trailing_arg
    }
    return args, true
}

// True when any #expand overload in members has a Code or TypedCode parameter at arg's position or name.
@(private)
is_possible_code_arg :: proc(members: []^Entity, arg: ^ast.Node, index: int) -> bool {
    fv, is_named := arg.derived.(^ast.Field_Value)
    name: string
    if is_named {
        id, ok := fv.name.derived.(^ast.Ident)
        if !ok {
            return false
        }
        name = id.name
    }
    for m in members {
        pt := member_proc_type(m)
        if pt == nil || !has_proc_directive(pt, "expand") {
            continue
        }
        pi := is_named ? find_param_index(pt.params, name) : index
        if pi >= 0 && pi < len(pt.params) && pt.params[pi].type != nil && is_code_param_syntax(pt.params[pi].type) {
            return true
        }
    }
    return false
}

// The results that a 'return' in the current code gives: of the target expansion, else of the procedure.
@(private)
current_results :: proc(c: ^Checker) -> []^types.Type {
    if c.return_expansion != nil {
        return c.return_expansion.results
    }
    return c.proc_info.type.results
}

// True when target is cur or an enclosing expansion of cur (nil is the enclosing procedure).
@(private)
is_ancestor_expansion :: proc(cur, target: ^Expansion) -> bool {
    if target == nil {
        return true
    }
    for p := cur; p != nil; p = p.parent {
        if p == target {
            return true
        }
    }
    return false
}

// Checks the expansion of the macro call v after its arguments are checked. x is the result of
// the call.
@(private)
check_expansion :: proc(c: ^Checker, v: ^ast.Call, info: ^Proc_Info, x: Operand) -> Operand {
    if c.proc_info == nil {
        error(c, v.span, "an #expand procedure can only be called in a procedure body")
        return invalid()
    }
    if _, planned := c.out.call_plans[v]; !planned {
        return invalid()
    }
    depth := c.expansion != nil ? c.expansion.depth + 1 : 1
    if depth > MAX_EXPANSION_DEPTH {
        diag.error(c.diags, c.file, v.span, "more than %d nested #expand calls; the expansion does not end", MAX_EXPANSION_DEPTH)
        for e := c.expansion; e != nil && e.depth > depth - 4; e = e.parent {
            diag.add(c.diags, .Note, e.parent != nil ? e.parent.info.file : c.proc_info.file, e.call.span, "in the expansion of '%s'", e.name)
        }
        outer := c.origin
        for outer != nil && outer.parent != nil {
            outer = outer.parent
        }
        if outer != nil {
            emit_origin_note(c, outer)
        }
        c.expansion_overflow = true
        return invalid()
    }

    exp := c.out.expansions[v]
    if exp == nil || exp.info != info {
        exp = new(Expansion)
        exp.call = v
        exp.info = info
        c.marks += 1
        exp.mark = c.marks
        mc   := Macro_Copy{c = c, mark = exp.mark, home = info.scope, outer = c.expansion, for_stmt = c.for_expansion_calls[v]}
        hook := ast.Clone_Hook{ident = mark_macro_ident, data = &mc}
        exp.body = ast.clone_nodes(info.lit.body.stmts, c.parse_allocator, &hook)
        for n in exp.body {
            if n != nil {
                c.out.node_files[n] = info.file
            }
        }
        c.out.expansions[v] = exp
    }
    exp.results = info.type.results
    exp.name = callee_name(v.expr)
    exp.caller = c.scope
    exp.parent = c.expansion
    exp.depth = depth

    // The parameters: hygienic names of the expansion in the scope of the call.
    plan := c.out.call_plans[v]
    exp.params = make([]^Entity, len(info.lit.type.params), c.allocator)
    if exp.caller_scopes != nil {
        clear(&exp.caller_scopes)
    }
    for f, i in info.lit.type.params {
        if f.name == nil {
            continue
        }
        e := new(Entity)
        e.name = f.name.name
        e.key = fmt.aprintf("%s`%d", f.name.name, exp.mark, allocator = c.allocator)
        e.span = f.name.span
        e.file = info.file
        e.module = info.module
        e.owner = c.proc_info.lit
        e.type = i < len(info.type.params) ? info.type.params[i] : types.t_invalid
        e.state = .Resolved
        e.used = true
        e.kind = .Var
        if e.type == types.t_caller_scope {
            e.kind = .Const
            e.value = i128(0)
            if exp.caller_scopes == nil {
                exp.caller_scopes = make(map[^Entity]Caller_Scope, allocator = c.allocator)
            }
            arg := plan_arg(plan, i)
            if id, is_id := arg.derived.(^ast.Ident); is_id {
                if arg_e := c.out.uses[id]; arg_e != nil {
                    if cs, found := find_caller_scope(c.expansion, arg_e); found {
                        exp.caller_scopes[e] = cs
                    }
                }
            }
            if _, bound := exp.caller_scopes[e]; !bound {
                exp.caller_scopes[e] = Caller_Scope{
                    scope = exp.caller,
                    owner = exp.parent,
                    name  = exp.name,
                }
            }
        } else if types.is_code(e.type) {
            e.kind = .Const
            e.value = i128(0)
            if d, is_dir := plan_arg(plan, i).derived.(^ast.Directive); is_dir && d.name == "code" {
                e.value = i128(c.out.quotes[d])
            }
        } else if e.type == c.out.table.t_for_flags {
            if arg := plan_arg(plan, i); arg != nil {
                if val, is_const := c.out.values[arg]; is_const {
                    e.kind = .Const
                    e.value = val
                }
            }
        }
        if !add_overload(c, &c.scope.entities, e) {
            error(c, v.span, "the parameter '%s' of the macro is declared twice in this scope", e.name)
            return invalid()
        }
        append(&c.proc_info.locals, e)
        exp.params[i] = e
    }

    saved_expansion := c.expansion
    saved_ret_exp   := c.return_expansion
    saved_loops     := c.loop_depth
    saved_loop      := c.current_loop
    saved_defers    := c.defer_depth
    saved_origin    := push_origin(c, .Macro, c.file, v.span, exp.name)
    exp_origin      := c.origin
    c.expansion = exp
    c.return_expansion = exp
    c.loop_depth = 0
    c.current_loop = nil
    c.defer_depth = 0
    errors := c.diags.error_count
    check_stmt_list(c, exp.body)
    c.expansion = saved_expansion
    c.return_expansion = saved_ret_exp
    c.loop_depth = saved_loops
    c.current_loop = saved_loop
    c.defer_depth = saved_defers
    c.origin = saved_origin
    if c.yielded {
        return invalid()
    }
    if len(exp.results) > 0 && !terminates_list(c, exp.body, exp) {
        diag.error(c.diags, info.file, {info.lit.body.span.hi - 1, info.lit.body.span.hi}, "the #expand procedure '%s' does not return a value on every path", exp.name)
        emit_origin_notes(c, exp_origin)
    }
    if c.diags.error_count != errors {
        if c.expansion_overflow && depth == 1 {
            c.expansion_overflow = false
        }
        return invalid()
    }
    return x
}

@(private)
Macro_Copy :: struct {
    c:        ^Checker,
    mark:     int,
    home:     ^Scope,
    outer:    ^Expansion, // the expansion that has the call, or nil
    for_stmt: ^ast.For,   // non-nil when expanding forExpansion
}

// A name of a macro body without backtick resolves in the scope of the macro. A backticked name
// resolves at the call: in the code of the caller, which has the hygiene of the outer expansion
// when the call is in one.
@(private)
mark_macro_ident :: proc(data: rawptr, original, clone: ^ast.Ident) {
    m := (^Macro_Copy)(data)
    c := m.c
    if !original.backtick {
        c.hygiene[clone] = {key = fmt.aprintf("%s`%d", original.name, m.mark, allocator = c.allocator), home = m.home}
        return
    }
    clone.backtick = false
    if m.for_stmt != nil {
        if clone.name == "it" {
            if len(m.for_stmt.names) >= 1 {
                clone.name = m.for_stmt.names[0].name
            } else {
                c.implicit_idents[clone] = true
            }
        } else if clone.name == "itIndex" {
            if len(m.for_stmt.names) >= 2 {
                clone.name = m.for_stmt.names[1].name
            } else {
                c.implicit_idents[clone] = true
            }
        }
    }
    if m.outer != nil {
        c.hygiene[clone] = {key = fmt.aprintf("%s`%d", clone.name, m.outer.mark, allocator = c.allocator), home = m.outer.info.scope}
    }
}

// The argument node of parameter pi in a call plan, or an empty node.
@(private)
plan_arg :: proc(plan: Call_Plan, pi: int) -> ^ast.Node {
    for ev in plan.evals {
        if ev.kind == .Expr && ev.param_index == pi {
            return ev.expr
        }
    }
    return &NO_ARG
}

@(private)
NO_ARG := ast.Node{}

// The name of the callee of a call, for messages.
@(private)
callee_name :: proc(n: ^ast.Node) -> string {
    #partial switch v in n.derived {
    case ^ast.Ident:
        return v.name
    case ^ast.Selector:
        return callee_name(v.field)
    case ^ast.Paren:
        return callee_name(v.expr)
    }
    return "the macro"
}

// `defer and `return in the body of a macro.
@(private)
check_backtick_stmt :: proc(c: ^Checker, v: ^ast.Backtick_Stmt) {
    exp := c.expansion
    if exp == nil {
        error(c, v.span, "a backtick statement is only allowed in the body of an #expand procedure")
        return
    }
    #partial switch s in v.stmt.derived {
    case ^ast.Defer:
        if !is_top_statement(exp, v) {
            error(c, v.span, "'`defer' must be a statement of the macro body, not inside a block")
            return
        }
        check_stmt(c, s)
    case ^ast.Return:
        // A return of the caller: its results and its expansion.
        saved_ret := c.return_expansion
        c.expansion = exp.parent
        c.return_expansion = exp.parent
        check_return(c, s)
        c.expansion = exp
        c.return_expansion = saved_ret
    case:
        error(c, v.span, "only 'defer' and 'return' can have a backtick")
    }
}

@(private)
is_top_statement :: proc(exp: ^Expansion, n: ^ast.Node) -> bool {
    for s in exp.body {
        if s == n {
            return true
        }
    }
    return false
}

// The scope where a backticked name resolves and declares: the scope of the call.
@(private)
backtick_scope :: proc(c: ^Checker) -> ^Scope {
    if c.expansion != nil {
        return c.expansion.caller
    }
    return nil
}

@(private)
expansion_span :: proc(exp: ^Expansion) -> source.Span {
    return exp.call.span
}

// The directives that an #expand procedure cannot have.
@(private)
check_macro_directives :: proc(c: ^Checker, pt: ^ast.Proc_Type) {
    for d in pt.directives {
        switch d.name {
        case "c_call", "foreign", "export", "compile_time":
            error(c, d.span, "an #expand procedure cannot be #%s", d.name)
        }
    }
}

@(private)
check_call_arg_expr :: proc(c: ^Checker, arg: ^ast.Node, target: ^types.Type) -> Operand {
    if target == types.t_caller_scope {
        saved := c.caller_scope_arg
        c.caller_scope_arg = arg
        x := check_expr(c, arg, target)
        c.caller_scope_arg = saved
        return x
    }
    return check_expr(c, arg, target)
}

@(private)
is_caller_scope_syntax :: proc(n: ^ast.Node) -> bool {
    d, is_dir := n.derived.(^ast.Directive)
    return is_dir && d.name == "caller_scope"
}

// True when n is an identifier that names a #caller_scope parameter in the current scope.
@(private)
is_caller_scope_ident :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    id, ok := n.derived.(^ast.Ident)
    if !ok || id.backtick {
        return false
    }
    res: Lookup_Result
    if h, marked := c.hygiene[id]; len(c.hygiene) > 0 && marked {
        res = lookup(c.scope, h.key)
    } else {
        res = lookup(c.scope, id.name)
    }
    return res.entity != nil && res.entity.type == types.t_caller_scope
}

// Finds the Caller_Scope bound to parameter entity e in exp or an enclosing expansion.
@(private)
find_caller_scope :: proc(exp: ^Expansion, e: ^Entity) -> (cs: Caller_Scope, ok: bool) {
    if e == nil {
        return {}, false
    }
    for p := exp; p != nil; p = p.parent {
        if found, has := p.caller_scopes[e]; has {
            return found, true
        }
    }
    return {}, false
}

// c.name of a #caller_scope parameter c: the declaration of name in the scope bound to c.
@(private)
check_caller_scope_member :: proc(c: ^Checker, v: ^ast.Selector, field: ^ast.Ident) -> Operand {
    base      := c.out.uses[v.expr.derived.(^ast.Ident)] if is_ident(v.expr) else nil
    cs, found := find_caller_scope(c.expansion, base)
    if !found {
        error(c, v.span, "the #caller_scope parameter is not bound here")
        return invalid()
    }
    e, scope := lookup_caller_scope(cs, field.name)
    if e == nil {
        if scope != nil && can_wait_for_name(c) {
            yield_name(c, scope, field.name)
            return invalid()
        }
        error(c, field.span, "'%s' is not declared at the call of '%s'", field.name, cs.name)
        return invalid()
    }
    c.out.uses[field] = e
    c.out.module_selectors[v] = e
    return entity_operand(c, e, field)
}

@(private)
is_ident :: proc(n: ^ast.Node) -> bool {
    _, ok := n.derived.(^ast.Ident)
    return ok
}

// Direct lookup of name in one Caller_Scope binding (no implicit chaining).
// For a macro caller, searches its expansion scopes and its declaration scope.
// For a non-macro caller, searches its full lexical scope.
@(private)
lookup_caller_scope :: proc(cs: Caller_Scope, name: string) -> (e: ^Entity, scope: ^Scope) {
    if cs.owner == nil {
        return lookup(cs.scope, name).entity, cs.scope
    }
    key := fmt.tprintf("%s`%d", name, cs.owner.mark)
    if r := lookup(cs.scope, key); r.entity != nil {
        return r.entity, nil
    }
    return lookup(cs.owner.info.scope, name).entity, cs.owner.info.scope
}
