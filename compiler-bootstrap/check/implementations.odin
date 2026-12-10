// implementationsOf: the impls of an interface that can be bound with the arguments of an instance.
package check

import "core:slice"

import "seam:compiler-bootstrap/diag"

@(private = "file")
Where_State :: enum u8 {
    Pending,
    True,
    False,
    Failed, // a #where gave an error
}

@(private = "file")
where_state :: proc(impl: ^Module) -> Where_State {
    if impl.where_false {
        return .False
    }
    for t in impl.where_tasks {
        if !t.done {
            return .Pending
        }
    }
    return impl.where_true == len(impl.where_tasks) ? .True : .Failed
}

@(private = "file")
Candidate :: struct {
    name: string,
    impl: ^Module,
}

// The sorted names of the impls of the interface of inst whose #where is true with the interface
// arguments of inst and the defaults of the impl parameters, as for checkAllImplementations. The
// bound impl of inst is one of them. The other impls are check-only instances: their errors are
// dropped, except errors in a #where and in the #implements line. Runs tasks of the check; their
// events wait for the next steps.
session_implementations :: proc(s: ^Session, inst: ^Module, allocator := context.allocator) -> []string {
    c := s.checker
    context.allocator = c.allocator
    rec: Instance_Record
    found := false
    for r in c.instances {
        if r.inst == inst {
            rec, found = r, true
            break
        }
    }
    if !found {
        return nil
    }

    candidates := make([dynamic]Candidate, context.temp_allocator)
    for name in list_impls(inst.iface.dir) {
        if name == inst.impl_mod.impl_schema.name {
            append(&candidates, Candidate{name, inst.impl_mod})
        } else if other := default_args_instance(c, rec, name); other != nil {
            append(&candidates, Candidate{name, other.impl_mod})
        }
    }

    // Run ready tasks until each #where is decided. A #where that still waits, for a name that
    // no code adds, is decided in a final pass.
    for {
        for any_pending(candidates[:]) && (run_ready_decl(c) || run_ready_proc(c)) {}
        if !any_pending(candidates[:]) {
            break
        }
        progress := false
        for cand in candidates {
            for t in cand.impl.where_tasks {
                if !t.done {
                    run_task(c, t, final_pass = true)
                    if t.done {
                        progress = true
                    }
                }
            }
        }
        if !progress && len(c.ready_decls) == 0 && len(c.ready_procs) == 0 {
            break
        }
    }

    names := make([dynamic]string, allocator)
    for cand in candidates {
        state := where_state(cand.impl)
        if state == .Pending {
            for t in cand.impl.where_tasks {
                if !t.done {
                    diag.error(c.out_diags, t.run.file, t.run.directive.span, "the '#where' condition of the impl '%s' depends on declarations that are not checked yet", cand.name)
                }
            }
        }
        if co := cand.impl.check_only; co != nil && (state == .Failed || state == .Pending) {
            report_where_errors(c, co, cand.impl)
        }
        if state == .True {
            append(&names, cand.name)
        }
    }
    slice.sort(names[:])
    return names[:]
}

@(private = "file")
any_pending :: proc(candidates: []Candidate) -> bool {
    for cand in candidates {
        if where_state(cand.impl) == .Pending {
            return true
        }
    }
    return false
}

// Adds the errors that a check-only impl has in its #where directives to the diagnostics of the
// check, each once.
@(private = "file")
report_where_errors :: proc(c: ^Checker, co: ^Check_Only, impl: ^Module) {
    out  := c.out_diags
    keep := false
    for d in co.diags.list {
        if d.severity != .Note {
            keep = false
            if d.severity != .Error {
                continue
            }
            for t in impl.where_tasks {
                span := t.run.directive.span
                if d.file == t.run.file && d.span.lo >= span.lo && d.span.lo < span.hi {
                    keep = true
                }
            }
            if keep {
                for prev in out.list {
                    if prev.file == d.file && prev.span.lo == d.span.lo && prev.message == d.message {
                        keep = false
                        break
                    }
                }
            }
            if keep {
                out.error_count += 1
            }
        }
        if keep {
            append(&out.list, d)
        }
    }
}
