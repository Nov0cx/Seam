// Procedure overload sets, overload resolution, procedure values of overloaded names and operator overloading.
package check

import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// True for the name of an operator declaration, such as "operator+" or "operator[]=".
@(private)
is_operator_name :: proc(name: string) -> bool {
    if len(name) <= 8 || !strings.has_prefix(name, "operator") {
        return false
    }
    ch := name[8]
    return !(('a' <= ch && ch <= 'z') || ('A' <= ch && ch <= 'Z') || ('0' <= ch && ch <= '9') || ch == '_')
}

// True for an overload set and for a constant procedure literal declaration.
// The test uses the syntax, so it works before the declaration is resolved.
@(private)
is_overloadable :: proc(e: ^Entity) -> bool {
    if e.kind == .Overload_Set {
        return true
    }
    d := e.decl
    if d == nil || !d.is_constant || e.index >= len(d.values) {
        return false
    }
    #partial switch v in d.values[e.index].derived {
    case ^ast.Proc_Lit:
        return true
    case ^ast.Proc_Type:
        // A procedure of an interface file has no body.
        return has_proc_directive(v, "foreign") || has_proc_directive(v, "compiler") || e.module != nil && e.module.iface != nil
    }
    return is_operator_name(e.name)
}

// Adds e to the scope map m. A second procedure with the name makes an overload set.
// Returns false when the name exists and one of the two is not a procedure.
@(private)
add_overload :: proc(c: ^Checker, m: ^map[string]^Entity, e: ^Entity) -> bool {
    key              := scope_key(e)
    existing, exists := m[key]
    if !exists {
        m[key] = e
        return true
    }
    if !is_overloadable(existing) || !is_overloadable(e) {
        return false
    }
    set := existing
    if existing.kind != .Overload_Set {
        set = new(Entity)
        set.kind = .Overload_Set
        set.state = .Resolved
        set.name = e.name
        set.key = e.key
        set.span = existing.span
        set.file = existing.file
        set.scope = existing.scope
        set.module = existing.module
        set.owner = existing.owner
        set.is_file_private = existing.is_file_private
        set.type = types.t_void
        append(&set.overloads, existing)
        existing.overload_set = set
        m[key] = set
        // A local procedure is resolved at its declaration, before the set exists.
        if existing.kind == .Proc {
            if info, ok := c.out.lits[existing.proc_lit]; ok {
                name_overload(existing, info)
            }
        } else if existing.kind == .Poly_Proc {
            existing.poly_proc.symbol_base = poly_overload_base(existing)
        }
    }
    append(&set.overloads, e)
    e.overload_set = set
    return true
}

// The entities with one name at one lookup level (file scope, module and imports).
@(private)
Level_Lookup :: struct {
    first:     ^Entity,
    first_own: bool,    // first is declared in the module, not imported
    set:       ^Entity, // the merged overload set when more than one source has procedures
    ambiguous: bool,
}

@(private)
level_add :: proc(lv: ^Level_Lookup, e: ^Entity, own: bool) {
    if lv.first == nil {
        lv.first = e
        lv.first_own = own
        return
    }
    if lv.first == e || lv.ambiguous {
        return
    }
    if is_overloadable(lv.first) && is_overloadable(e) {
        if lv.set == nil {
            lv.set = new(Entity)
            lv.set.kind = .Overload_Set
            lv.set.state = .Resolved
            lv.set.name = e.name
            lv.set.span = lv.first.span
            lv.set.file = lv.first.file
            lv.set.module = lv.first.module
            lv.set.type = types.t_void
            append_members(lv.set, lv.first)
        }
        append_members(lv.set, e)
        return
    }
    // A declaration of the module shadows the imports. Two different imported names are ambiguous.
    if !lv.first_own && !own {
        lv.ambiguous = true
    }
}

@(private)
append_members :: proc(set: ^Entity, e: ^Entity) {
    if e.kind != .Overload_Set {
        for m in set.overloads {
            if m == e {
                return
            }
        }
        append(&set.overloads, e)
        return
    }
    for m in e.overloads {
        append_members(set, m)
    }
}

// Resolves the members of an overload set. Returns false when the task must wait.
// Members with errors are left out.
@(private)
resolve_overloads :: proc(c: ^Checker, members: []^Entity) -> ([]^Entity, bool) {
    list := make([dynamic]^Entity, 0, len(members))
    for m in members {
        if m.owner != nil {
            resolve_local_entity(c, m)
            if c.yielded {
                return nil, false
            }
        } else if m.state != .Resolved {
            if m == c.active_entity || c.final_pass {
                continue
            }
            yield_entity(c, m)
            return nil, false
        }
        if m.kind == .Proc || m.kind == .Poly_Proc {
            append(&list, m)
        }
    }
    return list[:], true
}

// Records the selected member for the callee expression: the name use, the module selector and the type.
@(private)
record_overload_choice :: proc(c: ^Checker, n: ^ast.Node, m: ^Entity) {
    m.used = true
    cur := n
    for {
        if m.kind == .Proc {
            c.out.expr_types[cur] = m.type
        }
        #partial switch v in cur.derived {
        case ^ast.Paren:
            cur = v.expr
            continue
        case ^ast.Ident:
            c.out.uses[v] = m
        case ^ast.Selector:
            if field, ok := v.field.derived.(^ast.Ident); ok {
                c.out.uses[field] = m
            }
            c.out.module_selectors[v] = m
        }
        return
    }
}

// Selects the member of an overloaded name that has the expected procedure type.
@(private)
select_overload :: proc(c: ^Checker, op: Operand, target: ^types.Type, n: ^ast.Node) -> Operand {
    name := op.overloads[0].name
    tu   := types.underlying(target)
    if tu.kind != .Proc {
        error(c, n.span, "'%s' is overloaded: an expected procedure type or '#procedure_of_call' selects one overload", name)
        return invalid()
    }
    for m in op.overloads {
        if m.kind == .Proc && (m.type == target || m.type == tu) {
            record_overload_choice(c, n, m)
            if info := c.out.lits[m.proc_lit]; info != nil {
                info.used_as_value = true
            }
            return {mode = .Value, type = m.type}
        }
    }
    error(c, n.span, "no overload of '%s' has the type %s", name, type_name(target))
    return invalid()
}

// The rank of an implicit argument conversion: 0 is an exact match. Lower is better.
@(private)
conversion_cost :: proc(op: Operand, target: ^types.Type) -> int {
    from := op.type
    if op.mode == .Overloaded || from == target || from.kind == .Invalid || target.kind == .Invalid {
        return 0
    }
    if target.is_any {
        return 3
    }
    if types.is_untyped(from) {
        if types.default_type(from) == target {
            return 0
        }
        tu := types.underlying(target)
        #partial switch from.kind {
        case .Untyped_Int:
            if tu.kind == .Int {
                return 1
            }
        case .Untyped_Float:
            if tu.kind == .Float {
                return 1
            }
        case .Untyped_Bool, .Untyped_String, .Untyped_Null:
            return 1
        }
    }
    return 2
}

// Converts an argument of a call to its parameter type. During an overload trial of the call it adds the cost.
@(private)
convert_arg :: proc(c: ^Checker, call: ^ast.Call, op: ^Operand, target: ^types.Type, n: ^ast.Node) -> bool {
    if call == c.trial_call && op.mode != .Invalid {
        c.trial_cost += conversion_cost(op^, target)
        if d, is_dir := n.derived.(^ast.Directive); is_dir && c.auto_quoted[d] {
            c.trial_cost += 4
        }
    }
    return convert(c, op, target, n)
}

// The node of the value of a call argument: without 'name =' and '..'.
@(private)
arg_value_node :: proc(arg: ^ast.Node) -> ^ast.Node {
    node := arg
    if fv, is_named := node.derived.(^ast.Field_Value); is_named {
        node = fv.value
    }
    if sp, is_spread := node.derived.(^ast.Spread); is_spread {
        node = sp.expr
    }
    return node
}

// Checks the arguments that need no type hint once, with real errors, and caches the operands for the trials.
@(private)
cache_call_args :: proc(c: ^Checker, v: ^ast.Call, cached: ^[dynamic]^ast.Node, members: []^Entity) -> bool {
    ok := true
    for arg, i in v.args {
        if is_possible_code_arg(members, arg, i) {
            continue
        }
        node := arg_value_node(arg)
        if needs_hint(node) || node in c.arg_cache {
            continue
        }
        op := check_expr(c, node, nil)
        if c.yielded {
            return false
        }
        if op.mode == .Invalid || op.type.kind == .Invalid {
            ok = false
            continue
        }
        c.arg_cache[node] = op
        append(cached, node)
    }
    return ok
}

@(private)
uncache :: proc(c: ^Checker, nodes: []^ast.Node) {
    for n in nodes {
        delete_key(&c.arg_cache, n)
    }
}

// Checks the call with one member of an overload set as the callee.
@(private)
call_member :: proc(c: ^Checker, v: ^ast.Call, m: ^Entity) -> Operand {
    orig_args := v.args
    args, ok  := prepare_macro_args(c, v, member_proc_type(m))
    if !ok {
        return invalid()
    }
    v.args = args
    defer v.args = orig_args
    if m.kind == .Poly_Proc {
        return check_poly_proc_call(c, v, m.poly_proc)
    }
    return check_call_with(c, v, {mode = .Value, type = m.type})
}

// Checks the call with m as the callee without errors and without instances. Returns the conversion cost.
@(private)
try_overload :: proc(c: ^Checker, v: ^ast.Call, m: ^Entity) -> (ok: bool, cost: int) {
    trial := begin_trial(c, v)
    record_overload_choice(c, v.expr, m)
    call_member(c, v, m)
    return end_trial(c, trial)
}

// A check whose errors, instances and conversions are not kept.
@(private)
Trial :: struct {
    list_len, err_count, conv_mark: int,
    call:                           ^ast.Call,
    cost:                           int,
}

// call is the call whose argument conversions are counted, or nil.
@(private)
begin_trial :: proc(c: ^Checker, call: ^ast.Call) -> Trial {
    t := Trial{len(c.diags.list), c.diags.error_count, len(c.spec_converts), c.trial_call, c.trial_cost}
    c.speculative += 1
    c.trial_call = call
    c.trial_cost = 0
    return t
}

// Drops what the trial recorded. ok is true when it gave no errors.
@(private)
end_trial :: proc(c: ^Checker, t: Trial) -> (ok: bool, cost: int) {
    ok = c.diags.error_count == t.err_count
    cost = c.trial_cost
    if !ok && c.active_explain != nil {
        if c.active_explain.modify.ran && !c.active_explain.modify.accepted {
            c.active_explain.reject_reason = "rejected by #modify"
        } else {
            for d in c.diags.list[t.list_len:] {
                if d.severity == .Error {
                    c.active_explain.reject_reason = strings.clone(d.message, c.allocator)
                    break
                }
            }
        }
    }
    c.speculative -= 1
    c.trial_call = t.call
    c.trial_cost = t.cost
    diag.truncate(c.diags, t.list_len, t.err_count)
    for n in c.spec_converts[t.conv_mark:] {
        delete_key(&c.out.converts, n)
    }
    resize(&c.spec_converts, t.conv_mark)
    return
}

@(private)
Overload_Result :: enum u8 {
    Ok,
    No_Match,
    Ambiguous,
}

@(private)
is_symmetric :: proc(m: ^Entity) -> bool {
    lit := m.kind == .Poly_Proc ? m.poly_proc.lit : m.proc_lit
    if lit == nil {
        return false
    }
    for d in lit.type.directives {
        if d.name == "symmetric" {
            return true
        }
    }
    return false
}

// Tries every member on the call. The lowest conversion cost wins, then a concrete procedure over a polymorphic one.
@(private)
pick_overload :: proc(c: ^Checker, v: ^ast.Call, members: []^Entity, only_symmetric := false) -> (best: ^Entity, result: Overload_Result, tied: []^Entity) {
    oks     := make([]bool, len(members), context.temp_allocator)
    costs   := make([]int, len(members), context.temp_allocator)
    explain := !only_symmetric && should_explain_call(c, v)
    cands: []Explain_Candidate
    if explain {
        cands = make([]Explain_Candidate, len(members), c.allocator)
    }
    best_i := -1
    for m, i in members {
        if only_symmetric && !is_symmetric(m) {
            continue
        }
        if explain {
            cands[i] = {
                entity    = m,
                signature = format_candidate_signature(c, m),
                is_poly   = m.kind == .Poly_Proc,
            }
            c.active_explain = &cands[i]
        }
        oks[i], costs[i] = try_overload(c, v, m)
        if explain {
            c.active_explain = nil
            cands[i].matched = oks[i]
            cands[i].cost = costs[i]
        }
        if c.yielded {
            return nil, .No_Match, nil
        }
        if !oks[i] {
            continue
        }
        if best_i < 0 || costs[i] < costs[best_i] || (costs[i] == costs[best_i] && m.kind == .Proc && members[best_i].kind == .Poly_Proc) {
            best_i = i
        }
    }
    if best_i < 0 {
        if explain {
            record_explanation(c, {
                call       = v,
                file       = c.file,
                span       = v.span,
                call_text  = format_call_text(c, v),
                candidates = cands,
                outcome    = .No_Match,
            })
        }
        return nil, .No_Match, nil
    }
    best = members[best_i]
    best_cost := costs[best_i]
    list      := make([dynamic]^Entity, context.temp_allocator)
    for m, i in members {
        if oks[i] && costs[i] == best_cost && (m.kind == .Proc) == (best.kind == .Proc) {
            append(&list, m)
        }
    }
    if len(list) > 1 {
        if explain {
            record_explanation(c, {
                call       = v,
                file       = c.file,
                span       = v.span,
                call_text  = format_call_text(c, v),
                candidates = cands,
                outcome    = .Ambiguous,
            })
        }
        return best, .Ambiguous, list[:]
    }
    if explain {
        cands[best_i].selected = true
        cands[best_i].select_reason = explain_select_reason(c, cands, best_i)
        record_explanation(c, {
            call       = v,
            file       = c.file,
            span       = v.span,
            call_text  = format_call_text(c, v),
            candidates = cands,
            outcome    = .Ok,
        })
    }
    return best, .Ok, nil
}

@(private)
index_of :: proc(list: []^Entity, e: ^Entity) -> int {
    for x, i in list {
        if x == e {
            return i
        }
    }
    return -1
}

@(private)
display_name :: proc(name: string) -> string {
    if is_operator_name(name) {
        return strings.concatenate({"operator ", name[8:]}, context.temp_allocator)
    }
    return name
}

@(private)
add_candidate_notes :: proc(c: ^Checker, list: []^Entity) {
    for m in list {
        if m.kind == .Poly_Proc {
            diag.add(c.diags, .Note, m.file, m.span, "candidate '%s' (polymorphic)", display_name(m.name))
        } else {
            diag.add(c.diags, .Note, m.file, m.span, "candidate '%s' with type %s", display_name(m.name), type_name(m.type))
        }
    }
}

@(private)
report_ambiguous :: proc(c: ^Checker, span: source.Span, name: string, tied: []^Entity) {
    if c.yielded {
        return
    }
    error(c, span, "the call of '%s' is ambiguous", display_name(name))
    add_candidate_notes(c, tied)
}

// The argument types of a call for an error message. An argument that needs a type hint is '?'.
@(private)
describe_args :: proc(c: ^Checker, args: []^ast.Node, has_trailing := false) -> string {
    b := strings.builder_make(context.temp_allocator)
    for arg, i in args {
        if i > 0 {
            strings.write_string(&b, ", ")
        }
        if fv, is_named := arg.derived.(^ast.Field_Value); is_named {
            if name, ok := fv.name.derived.(^ast.Ident); ok {
                strings.write_string(&b, name.name)
                strings.write_string(&b, " = ")
            }
        }
        node := arg_value_node(arg)
        if is_spread_arg(arg) {
            strings.write_string(&b, "..")
        }
        op, ok := c.arg_cache[node]
        switch {
        case !ok:
            strings.write_string(&b, "?")
        case op.mode == .Overloaded:
            strings.write_string(&b, "overloaded procedure")
        case op.mode == .Type:
            strings.write_string(&b, "Type")
        case:
            strings.write_string(&b, type_name(op.type))
        }
    }
    if has_trailing {
        if len(args) > 0 {
            strings.write_string(&b, ", ")
        }
        strings.write_string(&b, "{ ... }")
    }
    return strings.to_string(b)
}

@(private)
is_spread_arg :: proc(arg: ^ast.Node) -> bool {
    node := arg
    if fv, is_named := node.derived.(^ast.Field_Value); is_named {
        node = fv.value
    }
    _, is_spread := node.derived.(^ast.Spread)
    return is_spread
}

// A call of an overloaded name: tries each member and checks the call with the best one.
@(private)
check_overloaded_call :: proc(c: ^Checker, v: ^ast.Call, members: []^Entity) -> Operand {
    cached := make([dynamic]^ast.Node, context.temp_allocator)
    defer uncache(c, cached[:])
    if !cache_call_args(c, v, &cached, members) {
        return invalid()
    }

    best, result, tied := pick_overload(c, v, members)
    if c.yielded {
        return invalid()
    }
    switch result {
    case .No_Match:
        error(c, v.span, "no overload of '%s' matches the arguments (%s)", display_name(members[0].name), describe_args(c, v.args, v.trailing != nil))
        add_candidate_notes(c, members)
        return invalid()
    case .Ambiguous:
        report_ambiguous(c, v.span, members[0].name, tied)
        return invalid()
    case .Ok:
    }
    record_overload_choice(c, v.expr, best)
    return call_member(c, v, best)
}

// The procedure that a checked call calls: the instance of a polymorphic call or the procedure constant.
@(private)
called_proc_lit :: proc(c: ^Checker, v: ^ast.Call) -> ^ast.Proc_Lit {
    if lit, ok := c.out.poly_calls[v]; ok {
        return lit
    }
    return resolve_const_proc_lit(c, v.expr)
}

// #procedure_of_call f(args): the procedure that the call selects, as a value. The call is not made.
@(private)
check_procedure_of_call :: proc(c: ^Checker, d: ^ast.Directive) -> Operand {
    call, is_call := d.operand.derived.(^ast.Call)
    if !is_call {
        return invalid()
    }
    res := check_call(c, call)
    if c.yielded || res.mode == .Invalid {
        return invalid()
    }
    lit := called_proc_lit(c, call)
    if lit == nil {
        error(c, call.expr.span, "'#procedure_of_call' needs a call of a procedure constant")
        return invalid()
    }
    info, ok := c.out.lits[lit]
    if !ok {
        return invalid()
    }
    info.used_as_value = true
    c.out.proc_of_call[d] = lit
    return {mode = .Value, type = info.type}
}

// The parameter types of an overload. For a polymorphic procedure, each polymorphic name is bound to a
// placeholder in the order of introduction, so '(x: $T)' and '(y: $U)' give the same types.
// ok is false when the signature cannot be compared.
@(private)
overload_params :: proc(c: ^Checker, e: ^Entity) -> (t: ^types.Type, ok: bool) {
    if e.kind == .Proc {
        return e.type, true
    }
    tmpl := e.poly_proc
    if tmpl.canon_done {
        return tmpl.canon_type, tmpl.canon_type != nil
    }
    args := make([]Poly_Arg, len(tmpl.poly_names), context.temp_allocator)
    for name, i in tmpl.poly_names {
        args[i] = {is_type = true, type = poly_placeholder(c, i)}
        for f in tmpl.lit.type.params {
            if !f.is_poly || f.name == nil || f.name.name != name || f.type == nil {
                continue
            }
            if ast_contains_poly(f.type) {
                tmpl.canon_done = true
                return nil, false
            }
            saved := c.ctx
            c.file = tmpl.file
            c.file_scope = tmpl.file_scope
            c.scope = tmpl.scope
            c.module = tmpl.module
            c.proc_info = nil
            pt := check_type(c, f.type)
            c.ctx = saved
            if c.yielded {
                return nil, false
            }
            if pt != types.t_type {
                if !types.is_integer(pt) {
                    tmpl.canon_done = true
                    return nil, false
                }
                // A value that a program does not use as a compile-time argument.
                args[i] = {is_type = false, type = pt, value = i128(1_000_003 + i)}
            }
        }
    }
    list_len, err_count := len(c.diags.list), c.diags.error_count
    c.speculative += 1
    pt     := ast.clone_node(tmpl.lit.type, hook = hygiene_hook(c)).derived.(^ast.Proc_Type)
    sig, _ := check_instance_signature(c, tmpl, args, pt)
    c.speculative -= 1
    failed := c.diags.error_count != err_count
    diag.truncate(c.diags, list_len, err_count)
    if c.yielded {
        return nil, false
    }
    tmpl.canon_done = true
    if !failed && sig.kind == .Proc {
        tmpl.canon_type = sig
    }
    return tmpl.canon_type, tmpl.canon_type != nil
}

// A distinct opaque type for the i-th polymorphic name of a signature.
@(private)
poly_placeholder :: proc(c: ^Checker, i: int) -> ^types.Type {
    for len(c.poly_placeholders) <= i {
        b := strings.builder_make()
        strings.write_byte(&b, '$')
        strings.write_int(&b, len(c.poly_placeholders))
        t := types.new_struct(&c.out.table, strings.to_string(b))
        types.set_fields(t, nil)
        append(&c.poly_placeholders, t)
    }
    return c.poly_placeholders[i]
}

// True when the compile-time parameters of two polymorphic procedures are at the same positions.
@(private)
same_poly_positions :: proc(a, b: ^Entity) -> bool {
    pa, pb := a.poly_proc.lit.type.params, b.poly_proc.lit.type.params
    if len(pa) != len(pb) {
        return false
    }
    for f, i in pa {
        if f.is_poly != pb[i].is_poly {
            return false
        }
    }
    return true
}

// Reports a second member of one overload set with the same parameter types.
@(private)
check_duplicate_overload :: proc(c: ^Checker, e: ^Entity) {
    set := e.overload_set
    if set == nil || (e.kind != .Proc && e.kind != .Poly_Proc) {
        return
    }
    e_type, e_ok := overload_params(c, e)
    if !e_ok {
        return
    }
    e_index := index_of(set.overloads[:], e)
    for other, i in set.overloads {
        if other == e || other.state != .Resolved || other.kind != e.kind {
            continue
        }
        if e.kind == .Poly_Proc && !same_poly_positions(e, other) {
            continue
        }
        // #modify tells procedures with the same parameter types apart at the call.
        if e.kind == .Poly_Proc && (e.poly_proc.modify != nil || other.poly_proc.modify != nil) {
            continue
        }
        o_type, o_ok := overload_params(c, other)
        if c.yielded {
            return
        }
        if !o_ok || o_type.is_variadic != e_type.is_variadic || !same_types(o_type.params, e_type.params) {
            continue
        }
        later, first := e, other
        if i > e_index {
            later, first = other, e
        }
        diag.error(c.diags, later.file, later.span, "'%s' is already declared with the same parameter types", display_name(e.name))
        diag.add(c.diags, .Note, first.file, first.span, "the first declaration is here")
        return
    }
}

@(private)
same_types :: proc(a, b: []^types.Type) -> bool {
    if len(a) != len(b) {
        return false
    }
    for t, i in a {
        if t != b[i] {
            return false
        }
    }
    return true
}

// The base of the IR symbol of an operator: "operatorAdd", "operatorIndexSet", ...
@(private)
operator_symbol :: proc(name: string) -> string {
    op := name[8:]
    switch op {
    case "[]":
        return "operatorIndex"
    case "[]=":
        return "operatorIndexSet"
    case "*[]":
        return "operatorIndexAddr"
    case "==":
        return "operatorEq"
    case "<":
        return "operatorLt"
    case "<=":
        return "operatorLe"
    case ">":
        return "operatorGt"
    case ">=":
        return "operatorGe"
    }
    base   := op
    assign := false
    if len(op) > 1 && op[len(op) - 1] == '=' {
        base = op[:len(op) - 1]
        assign = true
    }
    word: string
    switch base {
    case "+":
        word = "Add"
    case "-":
        word = "Sub"
    case "*":
        word = "Mul"
    case "/":
        word = "Div"
    case "%":
        word = "Mod"
    case "&":
        word = "And"
    case "|":
        word = "Or"
    case "^":
        word = "Xor"
    case "<<":
        word = "Shl"
    case ">>":
        word = "Shr"
    case "~":
        word = "Not"
    case:
        word = "Op"
    }
    return strings.concatenate({"operator", word, assign ? "Assign" : ""})
}

// The base name of the IR symbol of a member of an overload set or an operator.
@(private)
overload_base_name :: proc(e: ^Entity) -> string {
    if is_operator_name(e.name) {
        return operator_symbol(e.name)
    }
    return e.name
}

// Stable IR and display names of a concrete overload: "[module.]base$T1$T2" and "name(T1, T2)".
@(private)
name_overload :: proc(e: ^Entity, info: ^Proc_Info) {
    if info.instance_name != "" {
        return
    }
    sb  := strings.builder_make()
    db  := strings.builder_make()
    mod := e.module
    if mod != nil && !mod.is_root && mod.name != "" {
        sanitize_ident_chars(&sb, mod.name)
        strings.write_byte(&sb, '.')
        strings.write_string(&db, mod.name)
        strings.write_byte(&db, '.')
    }
    sanitize_ident_chars(&sb, overload_base_name(e))
    strings.write_string(&db, display_name(e.name))
    strings.write_byte(&db, '(')
    for p, i in info.type.params {
        strings.write_byte(&sb, '$')
        mangle_type(&sb, p)
        if i > 0 {
            strings.write_string(&db, ", ")
        }
        types.write(&db, p)
    }
    strings.write_byte(&db, ')')
    info.instance_name = strings.to_string(sb)
    info.display_name = strings.to_string(db)
}

// The base name of the instances of a polymorphic overload. The index in the set keeps the names unique.
@(private)
poly_overload_base :: proc(e: ^Entity) -> string {
    base := overload_base_name(e)
    if e.overload_set == nil {
        return base
    }
    b := strings.builder_make()
    strings.write_string(&b, base)
    strings.write_byte(&b, '.')
    strings.write_int(&b, index_of(e.overload_set.overloads[:], e))
    return strings.to_string(b)
}

// ---------------------------------------------------------------------------
// Operators
// ---------------------------------------------------------------------------

// The name of the operator declaration for a token: "operator+", "operator+=", ...
@(private)
operator_name :: proc(op: lexer.Token_Kind) -> string {
    #partial switch op {
    case .Plus:
        return "operator+"
    case .Minus:
        return "operator-"
    case .Star:
        return "operator*"
    case .Slash:
        return "operator/"
    case .Percent:
        return "operator%"
    case .Amp:
        return "operator&"
    case .Pipe:
        return "operator|"
    case .Caret:
        return "operator^"
    case .Shl:
        return "operator<<"
    case .Shr:
        return "operator>>"
    case .Tilde:
        return "operator~"
    case .Eq_Eq, .Not_Eq:
        return "operator=="
    case .Lt:
        return "operator<"
    case .Lt_Eq:
        return "operator<="
    case .Gt:
        return "operator>"
    case .Gt_Eq:
        return "operator>="
    case .Plus_Eq:
        return "operator+="
    case .Minus_Eq:
        return "operator-="
    case .Star_Eq:
        return "operator*="
    case .Slash_Eq:
        return "operator/="
    case .Percent_Eq:
        return "operator%="
    case .Amp_Eq:
        return "operator&="
    case .Pipe_Eq:
        return "operator|="
    case .Caret_Eq:
        return "operator^="
    case .Shl_Eq:
        return "operator<<="
    case .Shr_Eq:
        return "operator>>="
    }
    return ""
}

// The binary operator of a compound assignment: .Plus for .Plus_Eq.
@(private)
binary_of_assign :: proc(op: lexer.Token_Kind) -> lexer.Token_Kind {
    #partial switch op {
    case .Plus_Eq:
        return .Plus
    case .Minus_Eq:
        return .Minus
    case .Star_Eq:
        return .Star
    case .Slash_Eq:
        return .Slash
    case .Percent_Eq:
        return .Percent
    case .Amp_Eq:
        return .Amp
    case .Pipe_Eq:
        return .Pipe
    case .Caret_Eq:
        return .Caret
    case .Shl_Eq:
        return .Shl
    case .Shr_Eq:
        return .Shr
    }
    return .Invalid
}

// A struct, union, enum or distinct type. Only these types can have user operators.
@(private)
is_user_type :: proc(t: ^types.Type) -> bool {
    if t == nil || t.is_any {
        return false
    }
    #partial switch t.kind {
    case .Struct, .Union, .Enum, .Distinct:
        return true
    }
    return false
}

// A value operand that can be an operator argument.
@(private)
is_operator_operand :: proc(op: Operand) -> bool {
    return (op.mode == .Value || op.mode == .Var || op.mode == .Const) && op.type.kind != .Invalid && op.type.kind != .Tuple
}

@(private)
synthetic_addr :: proc(n: ^ast.Node) -> ^ast.Node {
    u := ast.new_node(ast.Unary, n.span)
    u.op = .Star
    u.expr = n
    return u
}

@(private)
synthetic_call :: proc(name: string, span: source.Span, args: []^ast.Node) -> ^ast.Call {
    callee := ast.new_node(ast.Ident, span)
    callee.name = name
    call := ast.new_node(ast.Call, span)
    call.expr = callee
    call.args = make([]^ast.Node, len(args))
    copy(call.args, args)
    return call
}

// Resolves 'name' (an operator declaration) for the argument nodes. ops are the checked operands of args;
// an operand with mode Invalid is checked by the trials. When no overload matches, ok is false and there is no error.
// With try_swapped, the '#symmetric' members are also tried with the two arguments in the other order.
@(private)
try_operator :: proc(c: ^Checker, name: string, span: source.Span, args: []^ast.Node, ops: []Operand, try_swapped := false) -> (call: ^ast.Call, result: Operand, swapped: bool, ok: bool) {
    res := lookup(c.scope, name)
    if c.open_producers > 0 && !c.final_pass && !c.producers_blocked && (res.entity == nil || res.entity.owner == nil) {
        // An open #if or bare #import can add an overload.
        yield_name(c, c.scope, name)
        return
    }
    if res.entity == nil || res.ambiguous {
        return
    }
    found := []^Entity{res.entity}
    if res.entity.kind == .Overload_Set {
        found = res.entity.overloads[:]
    }
    members, rok := resolve_overloads(c, found)
    if !rok || len(members) == 0 {
        return
    }

    cached := make([dynamic]^ast.Node, context.temp_allocator)
    defer uncache(c, cached[:])
    for a, i in args {
        if ops[i].mode != .Invalid && !(a in c.arg_cache) {
            c.arg_cache[a] = ops[i]
            append(&cached, a)
        }
    }

    call = synthetic_call(name, span, args)
    best, status, tied := pick_overload(c, call, members)
    if c.yielded {
        return
    }
    if status == .No_Match && try_swapped && len(args) == 2 {
        swapped_args := [2]^ast.Node{args[1], args[0]}
        swapped_call := synthetic_call(name, span, swapped_args[:])
        best, status, tied = pick_overload(c, swapped_call, members, only_symmetric = true)
        if c.yielded {
            return
        }
        if status != .No_Match {
            call = swapped_call
            swapped = true
        }
    }
    switch status {
    case .No_Match:
        return
    case .Ambiguous:
        report_ambiguous(c, span, name, tied)
        return call, invalid(), swapped, true
    case .Ok:
    }
    record_overload_choice(c, call.expr, best)
    result = call_member(c, call, best)
    if c.yielded {
        return
    }
    if result.mode == .Value {
        c.out.expr_types[call] = result.type
    }
    return call, result, swapped, true
}

// A binary operator with a user-defined operand. ok is false when no user operator applies.
@(private)
check_binary_operator :: proc(c: ^Checker, v: ^ast.Binary, x, y: Operand) -> (Operand, bool) {
    name := operator_name(v.op)
    if name == "" || !is_operator_operand(x) || !is_operator_operand(y) || !(is_user_type(x.type) || is_user_type(y.type)) {
        return {}, false
    }
    args                   := [2]^ast.Node{v.left, v.right}
    ops                    := [2]Operand{x, y}
    call, res, swapped, ok := try_operator(c, name, v.span, args[:], ops[:], try_swapped = true)
    if c.yielded {
        return invalid(), true
    }
    if !ok {
        return {}, false
    }
    if res.mode == .Invalid {
        return invalid(), true
    }
    negate := v.op == .Not_Eq
    c.out.operator_calls[v] = {call = call, swapped = swapped, negate = negate}
    if negate {
        return {mode = .Value, type = types.t_bool}, true
    }
    return res, true
}

// Unary '-' or '~' with a user-defined operand.
@(private)
check_unary_operator :: proc(c: ^Checker, v: ^ast.Unary, x: Operand) -> (Operand, bool) {
    if !is_operator_operand(x) || !is_user_type(x.type) {
        return {}, false
    }
    args             := [1]^ast.Node{v.expr}
    ops              := [1]Operand{x}
    call, res, _, ok := try_operator(c, operator_name(v.op), v.span, args[:], ops[:])
    if c.yielded {
        return invalid(), true
    }
    if !ok {
        return {}, false
    }
    if res.mode == .Invalid {
        return invalid(), true
    }
    c.out.operator_calls[v] = {call = call}
    return res, true
}

// a[i] on a user-defined type: 'operator []' gives a value, 'operator *[]' gives an addressable element.
// When the node must give an address, 'operator *[]' is tried first.
@(private)
check_index_operator :: proc(c: ^Checker, v: ^ast.Index, x, i: Operand, want_addr: bool) -> (Operand, bool) {
    if !is_operator_operand(x) || !is_user_type(x.type) || !is_operator_operand(i) {
        return {}, false
    }
    for step in 0 ..< 2 {
        use_addr := (step == 0) == want_addr
        if !use_addr {
            args             := [2]^ast.Node{v.expr, v.index}
            ops              := [2]Operand{x, i}
            call, res, _, ok := try_operator(c, "operator[]", v.span, args[:], ops[:])
            if c.yielded {
                return invalid(), true
            }
            if ok {
                if res.mode == .Invalid {
                    return invalid(), true
                }
                c.out.operator_calls[v] = {call = call}
                return {mode = .Value, type = res.type}, true
            }
            continue
        }
        if x.mode != .Var {
            continue
        }
        added := !(v.expr in c.arg_cache)
        if added {
            c.arg_cache[v.expr] = x
        }
        args             := [2]^ast.Node{synthetic_addr(v.expr), v.index}
        ops              := [2]Operand{invalid(), i}
        call, res, _, ok := try_operator(c, "operator*[]", v.span, args[:], ops[:])
        if added {
            delete_key(&c.arg_cache, v.expr)
        }
        if c.yielded {
            return invalid(), true
        }
        if ok {
            if res.mode == .Invalid {
                return invalid(), true
            }
            rt := types.underlying(res.type)
            if rt.kind != .Pointer {
                return invalid(), true
            }
            c.out.operator_calls[v] = {call = call, deref = true}
            return {mode = .Var, type = rt.elem}, true
        }
    }
    return {}, false
}

// a[i] = r with 'operator []='. Returns true when the assignment is handled (also after an error).
// The checked base and index stay in arg_cache for the normal assignment; the caller removes them.
@(private)
check_index_write :: proc(c: ^Checker, idx: ^ast.Index, r: ^ast.Node) -> bool {
    if b, is_bin := idx.index.derived.(^ast.Binary); is_bin && (b.op == .Dot_Dot_Lt || b.op == .Dot_Dot_Eq) {
        return false
    }
    if lookup(c.scope, "operator[]=").entity == nil {
        return false
    }
    x := check_expr(c, idx.expr, nil)
    if c.yielded || x.mode == .Invalid {
        return true
    }
    c.arg_cache[idx.expr] = x
    if x.mode != .Var || !is_user_type(x.type) {
        return false
    }
    i := check_expr(c, idx.index, nil)
    if c.yielded || i.mode == .Invalid {
        return true
    }
    c.arg_cache[idx.index] = i
    y := invalid()
    if !needs_hint(r) {
        y = check_expr(c, r, nil)
        if c.yielded || y.mode == .Invalid {
            return true
        }
    }
    args             := [3]^ast.Node{synthetic_addr(idx.expr), idx.index, r}
    ops              := [3]Operand{invalid(), i, y}
    call, res, _, ok := try_operator(c, "operator[]=", idx.span, args[:], ops[:])
    if c.yielded {
        return true
    }
    if !ok {
        return false
    }
    if res.mode != .Invalid {
        c.out.index_writes[idx] = call
    }
    return true
}

// a op= r on a user-defined type: 'operator op=' with '*a', else 'a = a op r'. For a[i] that is read with
// 'operator []', the new value is written with 'operator []='. Returns true when the assignment is handled.
@(private)
check_op_assign_operator :: proc(c: ^Checker, a: ^ast.Assign, l, r: ^ast.Node, x: Operand) -> bool {
    if !is_operator_operand(x) {
        return false
    }
    if oc, is_op := c.out.operator_calls[l]; is_op && !oc.deref && x.mode == .Value {
        return check_index_update(c, a, l.derived.(^ast.Index), r, x)
    }
    if !is_user_type(x.type) {
        return false
    }
    y := invalid()
    if !needs_hint(r) {
        y = check_expr(c, r, x.type)
        if c.yielded || y.mode == .Invalid {
            return true
        }
    }
    bin := binary_of_assign(a.op)
    if x.mode != .Var {
        return false
    }
    added := !(l in c.arg_cache)
    if added {
        c.arg_cache[l] = x
    }
    defer if added {
        delete_key(&c.arg_cache, l)
    }
    args := [2]^ast.Node{synthetic_addr(l), r}
    ops  := [2]Operand{invalid(), y}
    if call, res, _, ok := try_operator(c, operator_name(a.op), a.span, args[:], ops[:]); ok || c.yielded {
        if res.mode != .Invalid && !c.yielded {
            c.out.assign_ops[a] = {kind = .Compound, call = call}
        }
        return true
    }
    bargs            := [2]^ast.Node{l, r}
    bops             := [2]Operand{x, y}
    call, res, _, ok := try_operator(c, operator_name(bin), a.span, bargs[:], bops[:], try_swapped = true)
    if c.yielded {
        return true
    }
    if !ok {
        return false
    }
    if res.mode == .Invalid {
        return true
    }
    if res.mode != .Value || res.type != x.type {
        error(c, a.span, "'%s' gives %s, but the left side has the type %s", display_name(operator_name(bin)), res.mode == .Value ? type_name(res.type) : "no value", type_name(x.type))
        return true
    }
    c.out.assign_ops[a] = {kind = .Binary_Fallback, call = call}
    return true
}

// a[i] op= r where a[i] is read with 'operator []': computes the value and writes it with 'operator []='.
@(private)
check_index_update :: proc(c: ^Checker, a: ^ast.Assign, idx: ^ast.Index, r: ^ast.Node, x: Operand) -> bool {
    l: ^ast.Node = idx
    bin  := binary_of_assign(a.op)
    base := check_expr(c, idx.expr, nil)
    if c.yielded || base.mode == .Invalid {
        return true
    }
    if base.mode != .Var {
        error(c, idx.expr.span, "cannot assign to an element of a value that is not a variable")
        return true
    }
    value := ast.new_node(ast.Binary, a.span)
    value.op = bin
    value.left = l
    value.right = r
    added := !(l in c.arg_cache)
    if added {
        c.arg_cache[l] = x
    }
    nv := check_expr(c, value, nil)
    if added {
        delete_key(&c.arg_cache, l)
    }
    if c.yielded || nv.mode == .Invalid {
        return true
    }
    c.arg_cache[idx.expr] = base
    defer delete_key(&c.arg_cache, idx.expr)
    args             := [3]^ast.Node{synthetic_addr(idx.expr), idx.index, value}
    ops              := [3]Operand{invalid(), invalid(), nv}
    call, res, _, ok := try_operator(c, "operator[]=", idx.span, args[:], ops[:])
    if c.yielded {
        return true
    }
    if !ok {
        error(c, a.span, "cannot assign to the element: %s has no matching 'operator []='", type_name(base.type))
        return true
    }
    if res.mode != .Invalid {
        c.out.assign_ops[a] = {kind = .Index_Update, call = call, value = value}
    }
    return true
}

// Checks the parameters and results of an operator declaration.
@(private)
validate_operator :: proc(c: ^Checker, e: ^Entity, lit: ^ast.Proc_Lit, pt: ^types.Type) {
    op          := e.name[8:]
    params      := lit.type.params
    n           := len(params)
    compound    := len(op) > 1 && op[len(op) - 1] == '=' && op != "==" && op != "<=" && op != ">=" && op != "[]="
    first_ptr   := compound || op == "[]=" || op == "*[]"
    want_result := !(compound || op == "[]=")
    count_ok: bool
    expected: string
    switch {
    case op == "~":
        count_ok, expected = n == 1, "1 parameter"
    case op == "-":
        count_ok, expected = n == 1 || n == 2, "1 or 2 parameters"
    case op == "[]=":
        count_ok, expected = n == 3, "3 parameters"
    case:
        count_ok, expected = n == 2, "2 parameters"
    }
    if !count_ok {
        error(c, e.span, "'%s' needs %s, found %d", display_name(e.name), expected, n)
        return
    }
    for f in params {
        if f.type == nil {
            continue
        }
        if _, is_var := f.type.derived.(^ast.Variadic_Type); is_var {
            error(c, f.span, "an operator cannot have a variadic parameter")
            return
        }
    }
    for d in lit.type.directives {
        if d.name == "symmetric" && (n != 2 || compound || op == "[]" || op == "*[]") {
            error(c, d.span, "'#symmetric' needs a binary operator")
        }
    }
    has_result := len(lit.type.results) > 0
    if pt != nil {
        has_result = len(pt.results) > 0
    }
    if want_result && !has_result {
        error(c, e.span, "'%s' must return a value", display_name(e.name))
        return
    }
    if !want_result && has_result {
        error(c, e.span, "'%s' cannot return a value", display_name(e.name))
        return
    }
    if pt == nil {
        // A polymorphic operator: only the syntax of the first parameter is checked here.
        if first_ptr && params[0].type != nil {
            if u, is_unary := params[0].type.derived.(^ast.Unary); !is_unary || u.op != .Star {
                error(c, params[0].span, "the first parameter of '%s' must be a pointer '*T'", display_name(e.name))
            }
        }
        return
    }
    if first_ptr && types.underlying(pt.params[0]).kind != .Pointer {
        error(c, params[0].span, "the first parameter of '%s' must be a pointer '*T'", display_name(e.name))
        return
    }
    if op == "*[]" && (len(pt.results) != 1 || types.underlying(pt.results[0]).kind != .Pointer) {
        error(c, e.span, "'operator *[]' must return a pointer")
        return
    }
    if op == "==" && (len(pt.results) != 1 || pt.results[0] != types.t_bool) {
        error(c, e.span, "'operator ==' must return bool")
        return
    }
    user := false
    for t, i in pt.params {
        pt_i := t
        if i == 0 && first_ptr && types.underlying(t).kind == .Pointer {
            pt_i = types.underlying(t).elem
        }
        if is_user_type(pt_i) {
            user = true
        }
    }
    if !user {
        error(c, e.span, "'%s' needs a parameter of a user-defined type (struct, union, enum or distinct type)", display_name(e.name))
    }
}

// '#symmetric' on a procedure that is not an operator.
@(private)
check_symmetric_use :: proc(c: ^Checker, e: ^Entity, lit: ^ast.Proc_Lit) {
    if is_operator_name(e.name) {
        return
    }
    for d in lit.type.directives {
        if d.name == "symmetric" {
            error(c, d.span, "'#symmetric' is only allowed on an operator")
        }
    }
}
