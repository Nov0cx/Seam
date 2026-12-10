// Call explanation for 'seam explain-call <file> <name>'.
package check

import "core:fmt"
import "core:io"
import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

Explain_Binding :: struct {
    name:  string,
    value: string,
}

Explain_Modify :: struct {
    ran:       bool,
    accepted:  bool,
    message:   string,
    rewritten: []Explain_Binding,
}

Explain_Candidate :: struct {
    entity:        ^Entity,
    signature:     string,
    is_poly:       bool,
    bindings:      []Explain_Binding,
    modify:        Explain_Modify,
    matched:       bool,
    cost:          int,
    reject_reason: string,
    selected:      bool,
    select_reason: string,
}

Call_Explanation :: struct {
    call:       ^ast.Call,
    file:       ^source.Source_File,
    span:       source.Span,
    call_text:  string,
    candidates: []Explain_Candidate,
    outcome:    Overload_Result,
}

// True when v is a call in the target file whose callee name matches opts.explain_call.
@(private)
should_explain_call :: proc(c: ^Checker, v: ^ast.Call) -> bool {
    if c.opts.explain_call == "" || c.speculative > 0 || c.file != c.root_file {
        return false
    }
    return call_callee_name(v.expr) == c.opts.explain_call
}

@(private)
call_callee_name :: proc(n: ^ast.Node) -> string {
    cur := n
    for cur != nil {
        #partial switch v in cur.derived {
        case ^ast.Paren:
            cur = v.expr
            continue
        case ^ast.Ident:
            return v.name
        case ^ast.Selector:
            if id, ok := v.field.derived.(^ast.Ident); ok {
                return id.name
            }
        }
        break
    }
    return ""
}

// Records or updates the explanation for v in c.out.explanations.
@(private)
record_explanation :: proc(c: ^Checker, exp: Call_Explanation) {
    for &existing in c.out.explanations {
        if existing.call == exp.call {
            existing = exp
            return
        }
    }
    append(&c.out.explanations, exp)
}

// Source text of a call expression, flattened to one line.
@(private)
format_call_text :: proc(c: ^Checker, v: ^ast.Call) -> string {
    if c.file == nil || int(v.span.hi) > len(c.file.text) || v.span.lo >= v.span.hi {
        return call_callee_name(v.expr)
    }
    raw        := strings.trim_space(c.file.text[v.span.lo:v.span.hi])
    b          := strings.builder_make(c.allocator)
    prev_space := false
    for i in 0 ..< len(raw) {
        ch := raw[i]
        if ch == '\n' || ch == '\r' || ch == '\t' {
            ch = ' '
        }
        if ch == ' ' {
            if prev_space {
                continue
            }
            prev_space = true
        } else {
            prev_space = false
        }
        strings.write_byte(&b, ch)
    }
    return strings.to_string(b)
}

@(private)
format_fallback_signature :: proc(c: ^Checker, name: string, t: ^types.Type) -> string {
    return fmt.aprintf("%s :: %s", name, t != nil ? type_name(t) : "?", allocator = c.allocator)
}

// Formats a candidate procedure signature for explain-call output.
@(private)
format_candidate_signature :: proc(c: ^Checker, e: ^Entity) -> string {
    name := display_name(e.name)
    pt: ^ast.Proc_Type
    file := e.file
    if e.kind == .Poly_Proc && e.poly_proc != nil {
        pt = e.poly_proc.lit.type
        file = e.poly_proc.file
    } else if e.proc_lit != nil {
        pt = e.proc_lit.type
    }
    if pt != nil && file != nil && int(pt.span.hi) <= len(file.text) && pt.span.lo < pt.span.hi {
        sig := strings.trim_space(file.text[pt.span.lo:pt.span.hi])
        // Strip trailing #modify / #expand / #foreign directives from the signature preview.
        if idx := strings.index(sig, "#modify"); idx > 0 {
            sig = strings.trim_space(sig[:idx])
        }
        b := strings.builder_make(c.allocator)
        fmt.sbprintf(&b, "%s :: ", name)
        prev_space := false
        for i in 0 ..< len(sig) {
            ch := sig[i]
            if ch == '\n' || ch == '\r' || ch == '\t' {
                ch = ' '
            }
            if ch == ' ' {
                if prev_space {
                    continue
                }
                prev_space = true
            } else {
                prev_space = false
            }
            strings.write_byte(&b, ch)
        }
        return strings.to_string(b)
    }
    if e.type != nil {
        return fmt.aprintf("%s :: %s", name, type_name(e.type), allocator = c.allocator)
    }
    return strings.clone(name, c.allocator)
}

// Formats inferred polymorphic bindings for explain-call.
@(private)
format_poly_bindings :: proc(c: ^Checker, names: []string, args: []Poly_Arg) -> []Explain_Binding {
    n := min(len(names), len(args))
    if n == 0 {
        return nil
    }
    out := make([]Explain_Binding, n, c.allocator)
    for i in 0 ..< n {
        out[i] = {
            name  = names[i],
            value = format_poly_arg_value(c, args[i]),
        }
    }
    return out
}

@(private)
format_poly_arg_value :: proc(c: ^Checker, arg: Poly_Arg) -> string {
    if arg.mod != nil {
        if arg.mod.impl_mod != nil && arg.mod.impl_mod.impl_schema != nil {
            return fmt.aprintf("%s.%s", arg.mod.name, arg.mod.impl_mod.impl_schema.name, allocator = c.allocator)
        }
        return strings.clone(arg.mod.name, c.allocator)
    }
    if arg.is_type {
        return strings.clone(type_name(arg.type), c.allocator)
    }
    switch v in arg.value {
    case i128:
        return fmt.aprintf("%d", v, allocator = c.allocator)
    case f64:
        return fmt.aprintf("%g", v, allocator = c.allocator)
    case bool:
        return v ? "true" : "false"
    case string:
        return fmt.aprintf("%q", v, allocator = c.allocator)
    }
    return "?"
}

// Records inferred bindings on the active explanation candidate, if any.
@(private)
explain_record_bindings :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, args: []Poly_Arg) {
    if c.active_explain == nil {
        return
    }
    c.active_explain.bindings = format_poly_bindings(c, tmpl.poly_names, args)
}

// Records the #modify outcome on the active explanation candidate, if any.
@(private)
explain_record_modify :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, run: ^Run_Info) {
    if c.active_explain == nil || run.modify == nil {
        return
    }
    m         := run.modify
    rewritten := make([dynamic]Explain_Binding, c.allocator)
    if m.accepted {
        for i in 0 ..< min(len(tmpl.poly_names), len(m.args)) {
            if !poly_arg_equal(m.args[i], m.out[i]) {
                append(&rewritten, Explain_Binding{
                    name  = tmpl.poly_names[i],
                    value = format_poly_arg_value(c, m.out[i]),
                })
            }
        }
    }
    c.active_explain.modify = {
        ran       = true,
        accepted  = m.accepted,
        message   = m.message != "" ? strings.clone(m.message, c.allocator) : "",
        rewritten = rewritten[:],
    }
}

// Computes the human-readable reason why best was selected among candidates.
@(private)
explain_select_reason :: proc(c: ^Checker, candidates: []Explain_Candidate, best_i: int) -> string {
    matched   := 0
    best      := candidates[best_i]
    next_cost := max(int)
    beat_poly := false
    for cand, i in candidates {
        if !cand.matched {
            continue
        }
        matched += 1
        if i == best_i {
            continue
        }
        if cand.cost > best.cost && cand.cost < next_cost {
            next_cost = cand.cost
        }
        if cand.cost == best.cost && !best.is_poly && cand.is_poly {
            beat_poly = true
        }
    }
    if matched == 1 {
        return "the only candidate that matches"
    }
    if beat_poly {
        return "concrete procedure beats polymorphic"
    }
    if best.cost == 0 && next_cost > 0 && next_cost < max(int) {
        return fmt.aprintf("exact match beats implicit conversion (cost 0 vs %d)", next_cost, allocator = c.allocator)
    }
    if next_cost < max(int) {
        return fmt.aprintf("lowest conversion cost (%d vs %d)", best.cost, next_cost, allocator = c.allocator)
    }
    return "selected"
}

// Formats all recorded call explanations to w.
write_explanations :: proc(w: io.Writer, explanations: []Call_Explanation, name: string) {
    if len(explanations) == 0 {
        fmt.wprintfln(w, "no calls of '%s' found", name)
        return
    }
    for exp, ei in explanations {
        if ei > 0 {
            fmt.wprintln(w)
        }
        lc := source.line_col(exp.file, exp.span.lo)
        fmt.wprintfln(w, "%s:%d:%d  %s", exp.file.path, lc.line, lc.col, exp.call_text)
        max_sig := 0
        for cand in exp.candidates {
            if len(cand.signature) > max_sig {
                max_sig = len(cand.signature)
            }
        }
        pad_col := max(max_sig + 4, 36)
        for cand in exp.candidates {
            fmt.wprintf(w, "  %s", cand.signature)
            if len(cand.bindings) > 0 {
                write_spaces(w, max(pad_col - len(cand.signature), 2))
                for b, bi in cand.bindings {
                    if bi > 0 {
                        fmt.wprint(w, ", ")
                    }
                    fmt.wprintf(w, "%s = %s", b.name, b.value)
                }
                fmt.wprintln(w)
                if cand.modify.ran {
                    if cand.modify.message != "" {
                        fmt.wprintfln(w, "      #modify: %v, %q", cand.modify.accepted, cand.modify.message)
                    } else {
                        fmt.wprintfln(w, "      #modify: %v", cand.modify.accepted)
                    }
                    if len(cand.modify.rewritten) > 0 {
                        fmt.wprint(w, "      #modify rewrote: ")
                        for rw, ri in cand.modify.rewritten {
                            if ri > 0 {
                                fmt.wprint(w, ", ")
                            }
                            fmt.wprintf(w, "%s = %s", rw.name, rw.value)
                        }
                        fmt.wprintln(w)
                    }
                }
                if cand.selected {
                    fmt.wprintfln(w, "      selected: %s", cand.select_reason)
                } else if cand.matched {
                    if exp.outcome == .Ambiguous {
                        fmt.wprintfln(w, "      matched (ambiguous, cost %d)", cand.cost)
                    } else {
                        fmt.wprintfln(w, "      matched (not selected, cost %d)", cand.cost)
                    }
                } else if cand.reject_reason != "" {
                    fmt.wprintfln(w, "      %s", cand.reject_reason)
                } else {
                    fmt.wprintln(w, "      rejected")
                }
            } else {
                write_spaces(w, max(pad_col - len(cand.signature), 2))
                if cand.selected {
                    fmt.wprintfln(w, "selected: %s", cand.select_reason)
                } else if cand.matched {
                    if exp.outcome == .Ambiguous {
                        fmt.wprintfln(w, "matched (ambiguous, cost %d)", cand.cost)
                    } else {
                        fmt.wprintfln(w, "matched (not selected, cost %d)", cand.cost)
                    }
                } else if cand.reject_reason != "" {
                    fmt.wprintfln(w, "rejected: %s", cand.reject_reason)
                } else {
                    fmt.wprintln(w, "rejected")
                }
            }
        }
        if exp.outcome == .Ambiguous {
            fmt.wprintln(w, "  result: ambiguous")
        } else if exp.outcome == .No_Match {
            fmt.wprintln(w, "  result: no candidate matched")
        }
    }
}

@(private = "file")
write_spaces :: proc(w: io.Writer, n: int) {
    for _ in 0 ..< n {
        io.write_byte(w, ' ')
    }
}
