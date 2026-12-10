// Compiler warnings and #no_warnings suppression.
package check

import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

Warning_Kind :: enum u8 {
    Unused_Expr,
    Reversed_Assign,
    Self_Assign,
    Identical_Operands,
    Duplicate_Branch,
    Precedence,
    Unreachable,
    Unsigned_Compare,
    Constant_Condition,
    Unused_Var,
    Unused_Const,
    Unused_Param,
    Unused_Import,
    Unused_Private,
    Shadow,
    Redundant_Cast,
    C_Layout_Union,
    Case_Collision,
}

Warning_Set :: bit_set[Warning_Kind]

ALL_WARNINGS :: ~Warning_Set{}

WARNING_NAMES := [Warning_Kind]string{
    .Unused_Expr        = "unused_expr",
    .Reversed_Assign    = "reversed_assign",
    .Self_Assign        = "self_assign",
    .Identical_Operands = "identical_operands",
    .Duplicate_Branch   = "duplicate_branch",
    .Precedence         = "precedence",
    .Unreachable        = "unreachable",
    .Unsigned_Compare   = "unsigned_compare",
    .Constant_Condition = "constant_condition",
    .Unused_Var         = "unused_var",
    .Unused_Const       = "unused_const",
    .Unused_Param       = "unused_param",
    .Unused_Import      = "unused_import",
    .Unused_Private     = "unused_private",
    .Shadow             = "shadow",
    .Redundant_Cast     = "redundant_cast",
    .C_Layout_Union     = "c_layout_union",
    .Case_Collision     = "case_collision",
}

// Tracks a bare '#import' directive so unused_import can report it after checking.
@(private)
Tracked_Import :: struct {
    file:       ^source.Source_File,
    span:       source.Span,
    directive:  ^ast.Directive, // a bare import
    scope:      ^Scope,         // the scope of a bare import
    module:     ^Module,
    target:     ^Module,
    suppressed: Warning_Set,
    used:       bool,
}

@(private)
warning_kind_by_name :: proc(name: string) -> (Warning_Kind, bool) {
    for tag, kind in WARNING_NAMES {
        if tag == name {
            return kind, true
        }
    }
    return {}, false
}

// Parses the optional warning name list of a '#no_warnings' directive.
// No arguments suppresses all warnings.
@(private)
parse_no_warnings :: proc(c: ^Checker, d: ^ast.Directive) -> Warning_Set {
    if len(d.args) == 0 {
        return ALL_WARNINGS
    }
    set: Warning_Set
    for arg in d.args {
        lit, is_lit := arg.derived.(^ast.Basic_Lit)
        if !is_lit || lit.kind != .String {
            error(c, arg.span, "'#no_warnings' expects a warning name string")
            continue
        }
        name, ok := unquote_string(lit.text, context.temp_allocator)
        if !ok {
            error(c, arg.span, "invalid string literal in '#no_warnings'")
            continue
        }
        if kind, found := warning_kind_by_name(name); found {
            set += {kind}
        } else {
            error(c, arg.span, "unknown warning name '%s' in '#no_warnings'", name)
        }
    }
    return set
}

@(private)
warning_suppressed :: proc(c: ^Checker, kind: Warning_Kind, suppressed: Warning_Set) -> bool {
    return c.opts.no_warnings || kind in suppressed
}

@(private)
emit_warning :: proc(c: ^Checker, kind: Warning_Kind, span: source.Span, format: string, args: ..any) -> bool {
    if c.yielded || c.speculative > 0 {
        return false
    }
    return emit_warning_at(c, kind, c.file, span, c.suppressed_warnings, format, ..args)
}

@(private)
emit_warning_at :: proc(c: ^Checker, kind: Warning_Kind, file: ^source.Source_File, span: source.Span, suppressed: Warning_Set, format: string, args: ..any) -> bool {
    if warning_suppressed(c, kind, suppressed) {
        return false
    }
    sev := c.opts.warnings_as_errors ? diag.Severity.Error : diag.Severity.Warning
    diag.add_tagged(c.diags, sev, file, span, WARNING_NAMES[kind], format, ..args)
    return true
}

@(private)
in_poly_instance :: proc(c: ^Checker) -> bool {
    return c.proc_info != nil && c.proc_info.inst_file != nil
}

@(private)
unwrap_parens :: proc(n: ^ast.Node) -> ^ast.Node {
    cur := n
    for cur != nil {
        p, ok := cur.derived.(^ast.Paren)
        if !ok {
            break
        }
        cur = p.expr
    }
    return cur
}

// True when n is a pure expression whose evaluation has no side effects.
@(private)
is_pure_expr :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    if n == nil {
        return false
    }
    if _, is_op := c.out.operator_calls[n]; is_op {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Ident, ^ast.Basic_Lit, ^ast.Implicit_Selector:
        return true
    case ^ast.Paren:
        return is_pure_expr(c, v.expr)
    case ^ast.Selector:
        return v.expr == nil || is_pure_expr(c, v.expr)
    case ^ast.Deref:
        return is_pure_expr(c, v.expr)
    case ^ast.Index:
        return is_pure_expr(c, v.expr) && is_pure_expr(c, v.index)
    case ^ast.Unary:
        return is_pure_expr(c, v.expr)
    case ^ast.Binary:
        return is_pure_expr(c, v.left) && is_pure_expr(c, v.right)
    case ^ast.Cast:
        return is_pure_expr(c, v.expr)
    }
    return false
}

// True when a and b represent the same expression structurally and refer to the same entities.
@(private)
same_expr :: proc(c: ^Checker, a_node, b_node: ^ast.Node) -> bool {
    a := unwrap_parens(a_node)
    b := unwrap_parens(b_node)
    if a == nil || b == nil {
        return a == b
    }
    #partial switch x in a.derived {
    case ^ast.Ident:
        y, ok := b.derived.(^ast.Ident)
        if !ok {
            return false
        }
        ex, ey := c.out.uses[x], c.out.uses[y]
        if ex != nil || ey != nil {
            return ex == ey
        }
        return x.name == y.name
    case ^ast.Basic_Lit:
        y, ok := b.derived.(^ast.Basic_Lit)
        return ok && x.kind == y.kind && x.text == y.text
    case ^ast.Implicit_Selector:
        y, ok := b.derived.(^ast.Implicit_Selector)
        return ok && x.name != nil && y.name != nil && x.name.name == y.name.name
    case ^ast.Selector:
        y, ok := b.derived.(^ast.Selector)
        if !ok || x.field == nil || y.field == nil {
            return false
        }
        xf, xok := x.field.derived.(^ast.Ident)
        yf, yok := y.field.derived.(^ast.Ident)
        if !xok || !yok || xf.name != yf.name {
            return false
        }
        return same_expr(c, x.expr, y.expr)
    case ^ast.Deref:
        y, ok := b.derived.(^ast.Deref)
        return ok && same_expr(c, x.expr, y.expr)
    case ^ast.Index:
        y, ok := b.derived.(^ast.Index)
        return ok && same_expr(c, x.expr, y.expr) && same_expr(c, x.index, y.index)
    case ^ast.Unary:
        y, ok := b.derived.(^ast.Unary)
        return ok && x.op == y.op && same_expr(c, x.expr, y.expr)
    case ^ast.Binary:
        y, ok := b.derived.(^ast.Binary)
        return ok && x.op == y.op && same_expr(c, x.left, y.left) && same_expr(c, x.right, y.right)
    case ^ast.Cast:
        y, ok := b.derived.(^ast.Cast)
        if !ok {
            return false
        }
        tx, ty := c.out.expr_types[a], c.out.expr_types[b]
        return tx != nil && tx == ty && same_expr(c, x.expr, y.expr)
    }
    return false
}

// True when n is an assignable expression (variable, dereference, writable field or element).
@(private)
expr_is_assignable :: proc(c: ^Checker, node: ^ast.Node) -> bool {
    n := unwrap_parens(node)
    if n == nil {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Ident:
        e := c.out.uses[v]
        return e != nil && (e.kind == .Var || e.kind == .Field_Alias)
    case ^ast.Deref:
        return true
    case ^ast.Selector:
        if _, is_mod := c.out.module_selectors[v]; is_mod {
            e := c.out.module_selectors[v]
            return e != nil && e.kind == .Var
        }
        if bt, ok := c.out.expr_types[v.expr]; ok {
            u := types.underlying(bt)
            if u.kind == .String || u.kind == .Untyped_String {
                return false
            }
            if u.kind == .Pointer {
                return true
            }
        }
        return expr_is_assignable(c, v.expr)
    case ^ast.Index:
        if bt, ok := c.out.expr_types[v.expr]; ok {
            u := types.underlying(bt)
            if u.kind == .String || u.kind == .Untyped_String {
                return false
            }
            if u.kind == .Slice || u.kind == .Dynamic_Array || u.kind == .Pointer {
                return true
            }
        }
        return expr_is_assignable(c, v.expr)
    }
    return false
}

// Warns on an unused expression statement, adding assignment typo hints when appropriate.
@(private)
check_unused_expr_stmt :: proc(c: ^Checker, expr: ^ast.Node, x: ^Operand) {
    if x.mode == .Invalid || x.mode == .No_Value {
        return
    }
    inner := unwrap_parens(expr)
    if call, is_c := inner.derived.(^ast.Call); is_c {
        if id, is_id := unwrap_parens(call.expr).derived.(^ast.Ident); is_id {
            if e := c.out.uses[id]; e != nil && e.kind == .Builtin {
                #partial switch e.builtin {
                case .Size_Of, .Align_Of, .Offset_Of, .Type_Info:
                    emit_warning(c, .Unused_Expr, expr.span, "the value of '%s' is not used", e.name)
                }
            }
        }
        return
    }
    if is_call(expr) {
        return
    }
    // Non-value expressions (types, modules, builtins, overloads) remain errors so lowering never sees them.
    if !use_as_value(c, x, expr) || is_bad(x^) {
        return
    }
    if x.type.kind == .Untyped_Null {
        error(c, expr.span, "'null' needs a type")
        return
    }
    finalize(c, x, expr)

    if b, is_bin := inner.derived.(^ast.Binary); is_bin && expr_is_assignable(c, b.left) {
        #partial switch b.op {
        case .Eq_Eq:
            emit_warning(c, .Unused_Expr, expr.span, "the value of the expression is not used; did you mean '='?")
            return
        case .Plus, .Minus, .Star, .Slash, .Percent, .Amp, .Pipe, .Caret, .Shl, .Shr:
            emit_warning(c, .Unused_Expr, expr.span, "the value of the expression is not used; did you mean '%s='?", lexer.token_kind_string[b.op])
            return
        }
    }
    emit_warning(c, .Unused_Expr, expr.span, "the value of the expression is not used")
}

// Checks assignment statements for self-assignment and reversed '=-'.
@(private)
check_assign_warnings :: proc(c: ^Checker, a: ^ast.Assign) {
    if a.op != .Eq || len(a.lhs) != len(a.rhs) {
        return
    }
    // Reversed compound assignment: 'a =- b;' (no space between '=' and '-', space after '-').
    if len(a.lhs) == 1 && c.file != nil {
        l, r := a.lhs[0], a.rhs[0]
        if u, is_unary := r.derived.(^ast.Unary); is_unary && u.op == .Minus {
            text := c.file.text
            if l.span.hi <= u.span.lo && u.span.lo + 1 < u.expr.span.lo && int(u.expr.span.lo) <= len(text) {
                eq_idx := strings.last_index_byte(text[l.span.hi:u.span.lo], '=')
                if eq_idx >= 0 && l.span.hi + u32(eq_idx) + 1 == u.span.lo {
                    eq_lo := l.span.hi + u32(eq_idx)
                    emit_warning(c, .Reversed_Assign, {eq_lo, u.span.lo + 1}, "suspicious '=-'; did you mean '-='?")
                }
            }
        }
    }
    // Self-assignment: 'a = a;'
    for l, i in a.lhs {
        r := a.rhs[i]
        if is_blank(l) {
            continue
        }
        if is_pure_expr(c, l) && same_expr(c, l, r) {
            emit_warning(c, .Self_Assign, {l.span.lo, r.span.hi}, "assigning a value to itself")
        }
    }
}

// Checks binary expressions for identical operands, precedence traps and unsigned zero comparisons.
@(private)
check_binary_warnings :: proc(c: ^Checker, v: ^ast.Binary, x, y: Operand, t: ^types.Type) {
    check_precedence_warning(c, v)

    // Identical operands on both sides of a non-constant binary expression.
    if !(x.mode == .Const && y.mode == .Const) && is_pure_expr(c, v.left) && same_expr(c, v.left, v.right) {
        #partial switch v.op {
        case .Eq_Eq, .Not_Eq:
            if !types.is_float(t) {
                emit_warning(c, .Identical_Operands, v.span, "identical operands on both sides of '%s'", lexer.token_kind_string[v.op])
            }
        case .Lt, .Lt_Eq, .Gt, .Gt_Eq, .Minus, .Slash, .Percent, .Amp, .Pipe, .Caret, .Amp_Amp, .Pipe_Pipe:
            emit_warning(c, .Identical_Operands, v.span, "identical operands on both sides of '%s'", lexer.token_kind_string[v.op])
        }
    }

    // Unsigned integer comparison with zero (skip in generic instantiations).
    if !in_poly_instance(c) && !(x.mode == .Const && y.mode == .Const) {
        if tu := types.underlying(t); tu.kind == .Int && !tu.signed {
            if y.mode == .Const {
                if iv, ok := y.value.(i128); ok && iv == 0 {
                    #partial switch v.op {
                    case .Lt:
                        emit_warning(c, .Unsigned_Compare, v.span, "comparison of unsigned %s with 0 is always false", type_name(t))
                    case .Gt_Eq:
                        emit_warning(c, .Unsigned_Compare, v.span, "comparison of unsigned %s with 0 is always true", type_name(t))
                    case .Lt_Eq:
                        emit_warning(c, .Unsigned_Compare, v.span, "comparison of unsigned %s <= 0 can be written as '== 0'", type_name(t))
                    }
                }
            } else if x.mode == .Const {
                if iv, ok := x.value.(i128); ok && iv == 0 {
                    #partial switch v.op {
                    case .Gt:
                        emit_warning(c, .Unsigned_Compare, v.span, "comparison of unsigned %s with 0 is always false", type_name(t))
                    case .Lt_Eq:
                        emit_warning(c, .Unsigned_Compare, v.span, "comparison of unsigned %s with 0 is always true", type_name(t))
                    case .Gt_Eq:
                        emit_warning(c, .Unsigned_Compare, v.span, "comparison of unsigned 0 >= %s can be written as '== 0'", type_name(t))
                    }
                }
            }
        }
    }
}

@(private)
check_precedence_warning :: proc(c: ^Checker, v: ^ast.Binary) {
    check_child :: proc(c: ^Checker, outer: ^ast.Binary, child: ^ast.Node) {
        sub, ok := child.derived.(^ast.Binary)
        if !ok {
            return
        }
        warn := false
        #partial switch outer.op {
        case .Plus, .Minus:
            #partial switch sub.op {
            case .Shl, .Shr, .Amp, .Pipe, .Caret:
                warn = true
            }
        case .Pipe, .Caret:
            #partial switch sub.op {
            case .Plus, .Minus:
                warn = true
            }
        }
        if warn {
            emit_warning(c, .Precedence, outer.span, "add parentheses around '%s' inside '%s' to clarify precedence", lexer.token_kind_string[sub.op], lexer.token_kind_string[outer.op])
        }
    }
    check_child(c, v, v.left)
    check_child(c, v, v.right)
}

// Warns when an else-if chain repeats a pure condition.
@(private)
check_if_chain_warnings :: proc(c: ^Checker, root: ^ast.If) {
    if root.is_static || root.else_stmt == nil {
        return
    }
    if _, is_sw := root.cond.derived.(^ast.Switch); is_sw {
        return
    }
    seen := make([dynamic]^ast.Node, 0, 4, context.temp_allocator)
    if is_pure_expr(c, root.cond) {
        append(&seen, root.cond)
    }
    cur := root.else_stmt
    for cur != nil {
        next_if, ok := cur.derived.(^ast.If)
        if !ok || next_if.is_static {
            break
        }
        if _, is_sw := next_if.cond.derived.(^ast.Switch); is_sw {
            break
        }
        if is_pure_expr(c, next_if.cond) {
            dup := false
            for prev in seen {
                if same_expr(c, prev, next_if.cond) {
                    emit_warning(c, .Duplicate_Branch, next_if.cond.span, "duplicate condition in 'if' chain")
                    dup = true
                    break
                }
            }
            if !dup {
                append(&seen, next_if.cond)
            }
        }
        cur = next_if.else_stmt
    }
}

// Warns when ifx has identical pure 'then' and 'else' branches.
@(private)
check_ifx_warnings :: proc(c: ^Checker, v: ^ast.Ifx) {
    if v.is_static || v.then_expr == nil || v.else_expr == nil {
        return
    }
    if is_pure_expr(c, v.then_expr) && same_expr(c, v.then_expr, v.else_expr) {
        emit_warning(c, .Duplicate_Branch, v.span, "'ifx' has identical 'then' and 'else' branches")
    }
}

// True when casting to T was needed to provide the target type of n.
@(private)
cast_uses_expected :: proc(c: ^Checker, node: ^ast.Node) -> bool {
    n := unwrap_parens(node)
    if n == nil {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Implicit_Selector, ^ast.Ifx:
        return true
    case ^ast.Selector:
        return v.expr == nil
    case ^ast.Compound_Lit:
        return v.type == nil
    case ^ast.Unary:
        return v.op == .Xx
    case ^ast.Binary:
        return v.op == .Shl || v.op == .Shr
    case ^ast.Ident:
        if e := c.out.uses[v]; e != nil && e.overload_set != nil {
            return true
        }
    }
    return false
}

// Warns on cast(T) x when x already has type T.
@(private)
check_cast_warnings :: proc(c: ^Checker, v: ^ast.Cast, x: Operand, t: ^types.Type) {
    if in_poly_instance(c) || x.mode == .Invalid || t == nil || t.kind == .Invalid {
        return
    }
    if x.type == t && !cast_uses_expected(c, v.expr) {
        emit_warning(c, .Redundant_Cast, v.span, "redundant cast to %s", type_name(t))
    }
}

// Warns when a local variable shadows an earlier local variable or parameter in the same procedure.
@(private)
check_shadowing :: proc(c: ^Checker, e: ^Entity) {
    if e.kind != .Var || e.owner == nil || e.implicit || e.name == "_" {
        return
    }
    for s := c.scope.parent; s != nil; s = s.parent {
        if outer, ok := s.entities[scope_key(e)]; ok && outer.owner == e.owner && outer.kind == .Var && !outer.implicit {
            if emit_warning(c, .Shadow, e.span, "local variable '%s' shadows an earlier declaration in this procedure", e.name) {
                diag.add(c.diags, .Note, outer.file, outer.span, "'%s' is declared here", outer.name)
            }
            return
        }
    }
}

@(private = "file")
ascii_lower_buf :: proc(s: string, buf: []u8) -> (lower: string, changed: bool) {
    if len(s) > len(buf) {
        out := make([]u8, len(s), context.temp_allocator)
        for i := 0; i < len(s); i += 1 {
            ch := s[i]
            if 'A' <= ch && ch <= 'Z' {
                out[i] = ch + ('a' - 'A')
                changed = true
            } else {
                out[i] = ch
            }
        }
        return string(out), changed
    }
    for i := 0; i < len(s); i += 1 {
        ch := s[i]
        if 'A' <= ch && ch <= 'Z' {
            buf[i] = ch + ('a' - 'A')
            changed = true
        } else {
            buf[i] = ch
        }
    }
    return string(buf[:len(s)]), changed
}

// Warns when a declaration reuses a name in the same scope with different casing (e.g. 'print' and 'Print').
@(private)
check_case_collision :: proc(c: ^Checker, scope: ^Scope, e: ^Entity, extra: ^Scope = nil, same_file_only := false) {
    if c.opts.no_warnings || e == nil || e.implicit || e.name == "_" || e.key != "" {
        return
    }
    if e.module != nil && e.module.implicit {
        return
    }
    buf: [128]u8
    lower, changed := ascii_lower_buf(e.name, buf[:])
    warned         := false
    if existing, ok := scope.lower_entities[lower]; ok {
        if existing.name != e.name {
            if emit_warning(c, .Case_Collision, e.span, "'%s' differs only in casing from '%s' in the same scope", e.name, existing.name) {
                diag.add(c.diags, .Note, existing.file, existing.span, "'%s' is declared here", existing.name)
            }
            warned = true
        }
    } else {
        key := changed ? strings.clone(lower) : e.name
        scope.lower_entities[key] = e
    }
    if !warned && extra != nil {
        if existing, ok := extra.lower_entities[lower]; ok && existing.name != e.name {
            if !same_file_only || existing.file == e.file {
                if emit_warning(c, .Case_Collision, e.span, "'%s' differs only in casing from '%s' in the same scope", e.name, existing.name) {
                    diag.add(c.diags, .Note, existing.file, existing.span, "'%s' is declared here", existing.name)
                }
            }
        }
    }
}

// True when executing n never falls through to the next statement in the same block.
@(private)
stmt_terminates_flow :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    if n == nil {
        return false
    }
    #partial switch v in n.derived {
    case ^ast.Return:
        return true
    case ^ast.Branch:
        return c.loop_depth > 0
    case ^ast.Block:
        for s in v.stmts {
            if stmt_terminates_flow(c, s) {
                return true
            }
        }
        return false
    case ^ast.If:
        if v.is_static {
            taken, ok := c.out.static_ifs[v]
            if !ok {
                return false
            }
            if taken {
                return v.body != nil && stmt_terminates_flow(c, v.body)
            }
            return v.else_stmt != nil && stmt_terminates_flow(c, v.else_stmt)
        }
        if sw, is_sw := v.cond.derived.(^ast.Switch); is_sw {
            has_default := false
            for clause in sw.cases {
                if len(clause.values) == 0 {
                    has_default = true
                }
                clause_ends := false
                for s in clause.body {
                    if stmt_terminates_flow(c, s) {
                        clause_ends = true
                        break
                    }
                }
                if !clause_ends {
                    return false
                }
            }
            return has_default || sw.is_complete
        }
        return v.body != nil && v.else_stmt != nil && stmt_terminates_flow(c, v.body) && stmt_terminates_flow(c, v.else_stmt)
    case ^ast.Directive:
        return (v.name == "no_bounds_check" || v.name == "no_warnings") && v.operand != nil && stmt_terminates_flow(c, v.operand)
    case ^ast.Push_Context:
        return stmt_terminates_flow(c, v.body)
    }
    return false
}

// Warns on unused local variables and local constants of a procedure that checked without errors.
@(private)
check_proc_local_warnings :: proc(c: ^Checker, info: ^Proc_Info, used_locs: ^map[Loc_Key]bool, warned_locs: ^map[Loc_Key]bool) {
    for e in info.locals {
        if e == nil || e.implicit || e.name == "_" || e.used {
            continue
        }
        if e.type == nil || e.type.kind == .Invalid {
            continue
        }
        key := Loc_Key{e.file, e.span.lo}
        if used_locs[key] || warned_locs[key] {
            continue
        }
        warned_locs[key] = true
        #partial switch e.kind {
        case .Var:
            if e.written {
                emit_warning_at(c, .Unused_Var, e.file, e.span, e.suppressed_warnings, "local variable '%s' is assigned but never read", e.name)
            } else {
                emit_warning_at(c, .Unused_Var, e.file, e.span, e.suppressed_warnings, "unused local variable '%s'", e.name)
            }
        case .Const:
            emit_warning_at(c, .Unused_Const, e.file, e.span, e.suppressed_warnings, "unused local constant '%s'", e.name)
        case .Module:
            if e.mod == nil || !e.mod.has_add_context {
                emit_warning_at(c, .Unused_Import, e.file, e.span, e.suppressed_warnings, "unused import '%s'", e.name)
            }
        }
    }
}

@(private)
Loc_Key :: struct {
    file: ^source.Source_File,
    lo:   u32,
}

// Post-check pass run in finish(): unused locals, parameters, imports and #scope_file declarations.
// Skipped when the compilation has errors to avoid cascade noise.
@(private)
check_post_warnings :: proc(c: ^Checker) {
    if c.out_diags.error_count > 0 || c.opts.no_warnings {
        return
    }
    saved_diags := c.diags
    c.diags = c.out_diags
    defer c.diags = saved_diags

    // Aggregate usage by source location so a parameter or local used in one polymorphic
    // instantiation does not warn in another, and unused ones warn at most once.
    used_locs   := make(map[Loc_Key]bool, context.temp_allocator)
    warned_locs := make(map[Loc_Key]bool, context.temp_allocator)
    for info in c.out.procs {
        if info.body_state != .Done {
            continue
        }
        for e in info.locals {
            if e != nil && e.used {
                used_locs[{e.file, e.span.lo}] = true
            }
        }
        for p in info.params {
            if p != nil && p.used {
                used_locs[{p.file, p.span.lo}] = true
            }
        }
    }

    // 1. Unused local variables, local constants and procedure parameters.
    for info in c.out.procs {
        if info.body_state != .Done {
            continue
        }
        if info.module != nil && info.module.implicit {
            continue
        }
        check_proc_local_warnings(c, info, &used_locs, &warned_locs)
        if info.is_run || info.is_modify || info.used_as_value {
            continue
        }
        if info.type.c_call || info.export_name != "" || info.foreign_name != "" || info.compiler_proc != .None {
            continue
        }
        if info.module != nil && (info.module.iface != nil || info.module.impl_schema != nil) {
            continue
        }
        for p in info.params {
            if p == nil || p.implicit || p.name == "_" || p.name == "" || p.used {
                continue
            }
            if p.type == nil || p.type.kind == .Invalid {
                continue
            }
            key := Loc_Key{p.file, p.span.lo}
            if used_locs[key] || warned_locs[key] {
                continue
            }
            warned_locs[key] = true
            emit_warning_at(c, .Unused_Param, p.file, p.span, info.suppressed_warnings + p.suppressed_warnings, "unused parameter '%s'", p.name)
        }
    }

    // 2. Unused bare #import directives. The instances of an interface parse its files once each: an
    // import is used when one of them uses it.
    Position :: struct {
        file: ^source.Source_File,
        lo:   u32,
    }
    used_at := make(map[Position]bool, context.temp_allocator)
    for tr in c.tracked_imports {
        if tr.used {
            used_at[{tr.file, tr.span.lo}] = true
        }
    }
    for e in c.all_top_decls {
        if e != nil && e.used && e.kind == .Module {
            used_at[{e.file, e.span.lo}] = true
        }
    }
    for tr in c.tracked_imports {
        if tr.used || tr.target == nil || used_at[{tr.file, tr.span.lo}] {
            continue
        }
        if tr.module != nil && tr.module.implicit {
            continue
        }
        if tr.target.has_add_context {
            continue
        }
        emit_warning_at(c, .Unused_Import, tr.file, tr.span, tr.suppressed, "unused '#import'")
    }

    // 3. Unused named #import and unused #scope_file declarations.
    for e in c.all_top_decls {
        if e == nil || e.used || e.name == "_" || e.name == "main" {
            continue
        }
        if e.module != nil && e.module.implicit {
            continue
        }
        if e.kind == .Module {
            if e.mod != nil && e.mod.has_add_context || used_at[{e.file, e.span.lo}] {
                continue
            }
            emit_warning_at(c, .Unused_Import, e.file, e.span, e.suppressed_warnings, "unused import '%s'", e.name)
            continue
        }
        if !e.is_file_private {
            continue
        }
        if e.kind == .Proc {
            if info := c.out.lits[e.proc_lit]; info != nil && info.export_name != "" {
                continue
            }
        }
        if e.type != nil && e.type.kind == .Invalid {
            continue
        }
        #partial switch e.kind {
        case .Proc, .Poly_Proc:
            emit_warning_at(c, .Unused_Private, e.file, e.span, e.suppressed_warnings, "unused file-private procedure '%s'", e.name)
        case .Var:
            emit_warning_at(c, .Unused_Private, e.file, e.span, e.suppressed_warnings, "unused file-private variable '%s'", e.name)
        case .Const:
            emit_warning_at(c, .Unused_Private, e.file, e.span, e.suppressed_warnings, "unused file-private constant '%s'", e.name)
        case .Type, .Poly_Struct:
            emit_warning_at(c, .Unused_Private, e.file, e.span, e.suppressed_warnings, "unused file-private type '%s'", e.name)
        }
    }
}
