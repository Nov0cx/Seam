// Jai-style out-of-order task scheduler with wait and resume.
// Declarations, top-level #if, bare #import and procedure bodies run as tasks
// that can pause on an unresolved name, entity or incomplete type and resume
// once the dependency becomes ready.
package check

import "core:os"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// One check from begin to finish. step runs it; add_file and add_string add source to the root module.
Session :: struct {
    checker: ^Checker,
}

// What step stopped for.
Step_Event :: enum u8 {
    Done,               // the check is complete; call finish
    Typechecked,        // intercept only: session_typechecked gives the top-level declarations checked by this step
    Idle,               // intercept only: no task can continue; code added before the next step can declare missing names
    Interface_Instance, // intercept only: session_instance gives an instance that an import made
}

@(private)
Task_Kind :: enum u8 {
    Top_Decl,
    Proc_Body,
    Static_If,
    Bare_Import,
    Context_Type, // lays out Context after all #add_context directives are known
    Run_Stmt,     // a #run statement at file scope
    Insert,       // an #insert at file scope
}

@(private)
Wait_Kind :: enum u8 {
    None,
    Entity,
    Type_Complete,
    Name_In_Scope,
    Module_Member,
    Proc_Body, // the body of proc_info is checked
}

@(private)
Wait_Info :: struct {
    kind:      Wait_Kind,
    entity:    ^Entity,
    type:      ^types.Type,
    scope:     ^Scope,
    module:    ^Module,
    name:      string,
    proc_info: ^Proc_Info,
}

@(private)
Task :: struct {
    id:          int,
    kind:        Task_Kind,
    done:        bool,
    in_queue:    bool,
    waiting:     Wait_Info,
    entity:      ^Entity,
    proc_info:   ^Proc_Info,
    static_if:   Pending_If,
    bare_import: Pending_Import,
    run:         Pending_Run,
    insert:      Pending_Insert,
}

// A #run statement at file scope.
@(private)
Pending_Run :: struct {
    directive:  ^ast.Directive,
    file:       ^source.Source_File,
    scope:      ^Scope,
    module:     ^Module,
    suppressed: Warning_Set,
    origin:     ^Origin,
}

// The output of the checker so far, for Options.run_eval.
session_output :: proc(s: ^Session) -> ^Checked_File {
    return s.checker.out
}

// The loaded source file with this path, or nil.
session_file :: proc(s: ^Session, path: string) -> ^source.Source_File {
    return s.checker.source_files[canonical_path(path, context.temp_allocator)] or_else nil
}

// With intercept, step stops for Typechecked and Idle events. Without it, names that are missing
// when no task can continue are errors.
set_intercept :: proc(s: ^Session, on: bool) {
    s.checker.intercept = on
}

// The interface instance of an Interface_Instance event. Valid until the next step.
session_instance :: proc(s: ^Session) -> Instance_Event {
    return s.checker.new_instances[0]
}

// checkAllImplementations: when the check is done, the other impls of each instance are checked.
set_check_all :: proc(s: ^Session) {
    if s.checker.check_all_state == .Off {
        s.checker.check_all_state = .Requested
    }
}

// The top-level declarations that the last step checked. Valid until the next step.
session_typechecked :: proc(s: ^Session) -> []^Entity {
    return s.checker.typechecked[:]
}

// Adds Seam source text as a file of the root module, with its own file scope.
add_string :: proc(s: ^Session, name, text: string) {
    c := s.checker
    context.allocator = c.allocator
    file := source.make_file(name, text, c.source_allocator)
    c.source_files[canonical_path(name)] = file
    add_source_file(c, file)
}

// Loads a file and adds it to the root module, with its own file scope. A file that the
// root module has already is not added again.
add_file :: proc(s: ^Session, path: string) -> (err: os.Error) {
    c := s.checker
    context.allocator = c.allocator
    file, canon := load_source_cached(c, path) or_return
    if c.root_mod.loaded_files[canon] {
        return nil
    }
    add_source_file(c, file)
    return nil
}

@(private)
add_source_file :: proc(c: ^Checker, file: ^source.Source_File) {
    saved := c.ctx
    defer c.ctx = saved
    c.root_mod.loaded_files[canonical_path(file.path)] = true
    queue := make([dynamic]Pending_File, context.temp_allocator)
    append(&queue, Pending_File{file = file})
    drain_loaded_files(c, c.root_mod, &queue)
    wake_name_waiters(c)
}

@(private)
new_task :: proc(c: ^Checker, kind: Task_Kind) -> ^Task {
    t := new(Task)
    t.id = len(c.tasks)
    t.kind = kind
    append(&c.tasks, t)
    return t
}

@(private)
enqueue_task :: proc(c: ^Checker, t: ^Task) {
    if t.done || t.in_queue {
        return
    }
    t.in_queue = true
    t.waiting = {}
    if t.kind == .Proc_Body {
        append(&c.ready_procs, t)
    } else {
        append(&c.ready_decls, t)
    }
}

@(private)
enqueue_top_decl :: proc(c: ^Checker, e: ^Entity) -> ^Task {
    t := new_task(c, .Top_Decl)
    t.entity = e
    c.entity_tasks[e] = t
    enqueue_task(c, t)
    return t
}

@(private)
enqueue_proc_body :: proc(c: ^Checker, info: ^Proc_Info) -> ^Task {
    t := new_task(c, .Proc_Body)
    t.proc_info = info
    enqueue_task(c, t)
    return t
}

@(private)
enqueue_run_stmt :: proc(c: ^Checker, pr: Pending_Run) -> ^Task {
    t := new_task(c, .Run_Stmt)
    t.run = pr
    enqueue_task(c, t)
    return t
}

@(private)
enqueue_static_if :: proc(c: ^Checker, pif: Pending_If) -> ^Task {
    t := new_task(c, .Static_If)
    t.static_if = pif
    c.open_producers += 1
    pif.module.open_producers += 1
    enqueue_task(c, t)
    return t
}

@(private)
enqueue_insert :: proc(c: ^Checker, pi: Pending_Insert) -> ^Task {
    t := new_task(c, .Insert)
    t.insert = pi
    c.open_producers += 1
    pi.module.open_producers += 1
    enqueue_task(c, t)
    return t
}

@(private)
enqueue_bare_import :: proc(c: ^Checker, imp: Pending_Import) -> ^Task {
    t := new_task(c, .Bare_Import)
    t.bare_import = imp
    c.open_producers += 1
    imp.module.open_producers += 1
    enqueue_task(c, t)
    return t
}

@(private)
can_wait_for_name :: proc(c: ^Checker) -> bool {
    if c.final_pass {
        return false
    }
    return c.open_producers > 0 || c.intercept && !c.stall_exhausted
}

@(private)
can_wait_for_module_member :: proc(c: ^Checker, mod: ^Module) -> bool {
    if c.final_pass {
        return false
    }
    return mod.open_producers > 0 || c.intercept && !c.stall_exhausted
}

@(private)
yield_wait :: proc(c: ^Checker, w: Wait_Info) {
    if c.yielded {
        return
    }
    c.yielded = true
    c.wait = w
}

@(private)
yield_entity :: proc(c: ^Checker, e: ^Entity) {
    yield_wait(c, {kind = .Entity, entity = e})
}

@(private)
yield_type_complete :: proc(c: ^Checker, t: ^types.Type) {
    yield_wait(c, {kind = .Type_Complete, type = t})
}

@(private)
yield_proc_body :: proc(c: ^Checker, info: ^Proc_Info) {
    yield_wait(c, {kind = .Proc_Body, proc_info = info})
}

@(private)
yield_name :: proc(c: ^Checker, scope: ^Scope, name: string) {
    yield_wait(c, {kind = .Name_In_Scope, scope = scope, name = name})
}

@(private)
yield_module_member :: proc(c: ^Checker, mod: ^Module, name: string) {
    yield_wait(c, {kind = .Module_Member, module = mod, name = name})
}

@(private)
park_task :: proc(c: ^Checker, t: ^Task, w: Wait_Info) {
    t.waiting = w
    switch w.kind {
    case .None:
    case .Entity:
        list := c.entity_waiters[w.entity]
        append(&list, t)
        c.entity_waiters[w.entity] = list
    case .Type_Complete:
        list := c.type_waiters[w.type]
        append(&list, t)
        c.type_waiters[w.type] = list
    case .Name_In_Scope, .Module_Member:
        append(&c.name_waiters, t)
    case .Proc_Body:
        list := c.proc_waiters[w.proc_info]
        append(&list, t)
        c.proc_waiters[w.proc_info] = list
    }
}

@(private)
wake_proc_waiters :: proc(c: ^Checker, info: ^Proc_Info) {
    list, ok := c.proc_waiters[info]
    if !ok || len(list) == 0 {
        return
    }
    delete_key(&c.proc_waiters, info)
    for t in list {
        if !t.done && t.waiting.kind == .Proc_Body && t.waiting.proc_info == info {
            enqueue_task(c, t)
        }
    }
}

@(private)
wake_entity_waiters :: proc(c: ^Checker, e: ^Entity) {
    list, ok := c.entity_waiters[e]
    if !ok || len(list) == 0 {
        return
    }
    delete_key(&c.entity_waiters, e)
    for t in list {
        if !t.done && t.waiting.kind == .Entity && t.waiting.entity == e {
            enqueue_task(c, t)
        }
    }
}

@(private)
wake_type_waiters :: proc(c: ^Checker, ty: ^types.Type) {
    list, ok := c.type_waiters[ty]
    if !ok || len(list) == 0 {
        return
    }
    delete_key(&c.type_waiters, ty)
    for t in list {
        if !t.done && t.waiting.kind == .Type_Complete && t.waiting.type == ty {
            enqueue_task(c, t)
        }
    }
}

@(private)
wake_name_waiters :: proc(c: ^Checker) {
    if len(c.name_waiters) == 0 {
        return
    }
    waiting := c.name_waiters[:]
    c.name_waiters = make([dynamic]^Task)
    for t in waiting {
        if !t.done && (t.waiting.kind == .Name_In_Scope || t.waiting.kind == .Module_Member) {
            enqueue_task(c, t)
        }
    }
}

@(private)
finish_producer :: proc(c: ^Checker, mod: ^Module) {
    c.open_producers -= 1
    mod.open_producers -= 1
    c.producers_blocked = false
    wake_name_waiters(c)
}

// Runs tasks until the check is complete or, with intercept, until an event.
step :: proc(s: ^Session) -> Step_Event {
    c := s.checker
    context.allocator = c.allocator
    if c.sent_instance {
        ordered_remove(&c.new_instances, 0)
        c.sent_instance = false
    } else {
        clear(&c.typechecked)
    }

    // After an Idle event: when no code came, the missing names are errors.
    if c.idle_tasks >= 0 {
        if len(c.tasks) == c.idle_tasks {
            c.stall_exhausted = true
            wake_name_waiters(c)
        }
        c.idle_tasks = -1
    }

    for {
        if c.intercept && len(c.new_instances) > 0 {
            c.sent_instance = true
            return .Interface_Instance
        }
        if c.intercept && len(c.typechecked) > 0 {
            return .Typechecked
        }

        // 1. and 2. Ready declaration, #if and bare #import tasks, then the Context layout.
        if run_ready_decl(c) {
            continue
        }

        // When a producer (#insert, #if, bare #import) needs Context to run, lay out Context
        // before breaking declaration stalls or running procedure bodies.
        if !c.context_queued && has_producer_waiting_for_context(c) {
            queue_context_task(c)
            continue
        }

        // 3. Declaration tasks that wait before procedures start: break the stall, unless
        // the metaprogram can still add the names they wait for or a producer waits for a
        // procedure body that can still run.
        can_add := c.intercept && !c.stall_exhausted
        if !can_add && !((len(c.ready_procs) > 0 || !c.context_queued) && has_producer_waiting_for_body(c)) && has_waiting_decl_task(c) && break_decl_stall(c) {
            continue
        }

        // 4. Run ready procedure body tasks.
        if run_ready_proc(c) {
            continue
        }

        // 5. All ready queues are empty.
        if !c.context_queued {
            queue_context_task(c)
            continue
        }
        if can_add {
            c.idle_tasks = len(c.tasks)
            return .Idle
        }
        if !has_any_waiting_task(c) || !break_any_stall(c) {
            if c.check_all_state == .Requested {
                c.check_all_state = .Added
                add_check_all_instances(c)
                continue
            }
            flush_check_all(c)
            return .Done
        }
    }
}

// Runs a ready declaration, #if or bare #import task, or, when no producer can add an
// #add_context field, queues the Context layout. false when there is nothing to do.
@(private)
run_ready_decl :: proc(c: ^Checker) -> bool {
    if len(c.ready_decls) > 0 {
        t := c.ready_decls[0]
        ordered_remove(&c.ready_decls, 0)
        t.in_queue = false
        if !t.done {
            run_task(c, t, final_pass = false)
        }
        return true
    }
    if !c.context_queued && c.open_producers == 0 && !has_waiting_import_decl(c) {
        queue_context_task(c)
        return true
    }
    return false
}

// Runs a ready procedure body task. false when there is none.
@(private)
run_ready_proc :: proc(c: ^Checker) -> bool {
    if len(c.ready_procs) == 0 {
        return false
    }
    t := c.ready_procs[0]
    ordered_remove(&c.ready_procs, 0)
    t.in_queue = false
    if !t.done {
        run_task(c, t, final_pass = false)
    }
    return true
}

// Records a checked top-level declaration for the Typechecked event. The declarations of the
// implicit Memory module give no event.
@(private)
record_typechecked :: proc(c: ^Checker, e: ^Entity) {
    if !c.intercept || (e.module != nil && (e.module.implicit || e.module.check_only != nil)) {
        return
    }
    #partial switch e.kind {
    case .Proc, .Poly_Proc, .Type, .Const, .Var:
        append(&c.typechecked, e)
    }
}

@(private)
has_producer_waiting_for_context :: proc(c: ^Checker) -> bool {
    if c.open_producers == 0 {
        return false
    }
    for t in c.tasks {
        if !t.done && !t.in_queue && (t.kind == .Static_If || t.kind == .Bare_Import || t.kind == .Insert) && t.waiting.kind == .Type_Complete && t.waiting.type == c.out.context_type {
            return true
        }
    }
    return false
}

@(private)
has_producer_waiting_for_body :: proc(c: ^Checker) -> bool {
    if c.open_producers == 0 {
        return false
    }
    for t in c.tasks {
        if !t.done && !t.in_queue && (t.kind == .Static_If || t.kind == .Bare_Import || t.kind == .Insert) && waits_for_body(c, t) {
            return true
        }
    }
    return false
}

@(private)
has_waiting_decl_task :: proc(c: ^Checker) -> bool {
    for t in c.tasks {
        // A task that waits for a procedure body continues when the bodies run.
        if !t.done && !t.in_queue && t.kind != .Proc_Body && !waits_for_body(c, t) {
            return true
        }
    }
    return false
}

@(private)
has_any_waiting_task :: proc(c: ^Checker) -> bool {
    for t in c.tasks {
        if !t.done && !t.in_queue {
            return true
        }
    }
    return false
}

// Resolves a stall among top-level tasks (Static_If, Bare_Import, Top_Decl).
@(private)
break_decl_stall :: proc(c: ^Checker) -> bool {
    // Prefer breaking stalled producers (#if, bare #import) only if they aren't waiting on a decl cycle,
    // or pick the earliest waiting non-proc task and trace any entity cycle.
    earliest: ^Task
    earliest_producer: ^Task
    for t in c.tasks {
        if t.done || t.in_queue || t.kind == .Proc_Body || waits_for_body(c, t) {
            continue
        }
        if !c.out.context_type.complete && t.waiting.kind == .Type_Complete && t.waiting.type == c.out.context_type {
            continue
        }
        if earliest == nil {
            earliest = t
        }
        if earliest_producer == nil && (t.kind == .Static_If || t.kind == .Bare_Import || t.kind == .Insert) {
            earliest_producer = t
        }
    }
    if earliest == nil {
        return false
    }
    if unblock_producers(c) {
        return true
    }

    // Check if earliest (or any decl task) is stuck in an Entity wait cycle.
    if earliest.waiting.kind == .Entity {
        if cycle_task := find_entity_cycle(c, earliest); cycle_task != nil {
            report_entity_cycle(c, cycle_task)
            return true
        }
    }

    // If a producer (#if or bare #import) is stalled on a missing name, force it in final_pass
    // so open_producers drains and any dependent tasks can proceed or report their own errors.
    if earliest_producer != nil && (earliest_producer.waiting.kind == .Name_In_Scope || earliest_producer.waiting.kind == .Module_Member) {
        run_task(c, earliest_producer, final_pass = true)
        return true
    }

    // Check if any waiting Top_Decl is in an Entity cycle.
    for t in c.tasks {
        if !t.done && !t.in_queue && t.kind == .Top_Decl && t.waiting.kind == .Entity {
            if cycle_task := find_entity_cycle(c, t); cycle_task != nil {
                report_entity_cycle(c, cycle_task)
                return true
            }
        }
    }

    // Otherwise force the earliest stalled task in final_pass (covers Type_Complete cycles and missing names).
    run_task(c, earliest, final_pass = true)
    return true
}

@(private)
break_any_stall :: proc(c: ^Checker) -> bool {
    if unblock_producers(c) {
        return true
    }
    // Nothing is ready, so a #run that waits for a procedure body waits for itself.
    // The final pass reports the cycle.
    for t in c.tasks {
        if !t.done && !t.in_queue && t.waiting.kind == .Proc_Body {
            run_task(c, t, final_pass = true)
            return true
        }
    }
    if break_decl_stall(c) {
        return true
    }
    for t in c.tasks {
        if !t.done && !t.in_queue {
            run_task(c, t, final_pass = true)
            return true
        }
    }
    return false
}

// When each open producer (#if, bare #import, #insert) waits for a name or a procedure body, such
// as '#insert #run f()', no producer can add a name before the others go on. Then the overload
// sets that exist are complete, and the tasks that wait for them go on.
@(private)
unblock_producers :: proc(c: ^Checker) -> bool {
    if c.producers_blocked || c.open_producers == 0 {
        return false
    }
    for t in c.tasks {
        if t.done || t.kind != .Static_If && t.kind != .Bare_Import && t.kind != .Insert {
            continue
        }
        is_ctx_wait := t.waiting.kind == .Type_Complete && t.waiting.type == c.out.context_type
        if t.in_queue || t.waiting.kind != .Name_In_Scope && t.waiting.kind != .Module_Member && !waits_for_body(c, t) && !is_ctx_wait {
            return false
        }
    }
    c.producers_blocked = true
    wake_name_waiters(c)
    return true
}

// True when t waits for a procedure body, directly or through the declarations it waits for.
@(private)
waits_for_body :: proc(c: ^Checker, t: ^Task) -> bool {
    cur := t
    for _ in 0 ..< len(c.tasks) {
        if cur == nil || cur.done {
            return false
        }
        if cur.waiting.kind == .Proc_Body {
            return true
        }
        if cur.waiting.kind != .Entity {
            return false
        }
        cur = c.entity_tasks[cur.waiting.entity]
    }
    return false
}

// Follows Entity wait edges starting at start to find the earliest task in a cycle, if any.
@(private)
find_entity_cycle :: proc(c: ^Checker, start: ^Task) -> ^Task {
    chain := make([dynamic]^Task, context.temp_allocator)
    cur   := start
    for cur != nil && !cur.done && cur.waiting.kind == .Entity {
        for prev, idx in chain {
            if prev == cur {
                // Return the task with the smallest id in the cycle for deterministic errors.
                best := cur
                for node in chain[idx:] {
                    if node.id < best.id {
                        best = node
                    }
                }
                return best
            }
        }
        append(&chain, cur)
        cur = c.entity_tasks[cur.waiting.entity]
    }
    return nil
}

@(private)
report_entity_cycle :: proc(c: ^Checker, t: ^Task) {
    e     := t.entity
    diags := c.diags
    if e.module != nil && e.module.check_only != nil {
        diags = &e.module.check_only.diags
    }
    diag.error(diags, e.file != nil ? e.file : c.file, e.span, "the declaration of '%s' depends on itself", e.name)
    e.type = types.t_invalid
    e.state = .Resolved
    t.done = true
    t.waiting = {}
    wake_entity_waiters(c, e)
}

@(private)
run_task :: proc(c: ^Checker, t: ^Task, final_pass: bool) {
    saved_out := c.out_diags
    if m := task_module(t); m != nil && m.check_only != nil {
        // An impl that does not build on this host is not checked further.
        if m.check_only.where_false {
            t.done = true
            t.waiting = {}
            return
        }
        c.out_diags = &m.check_only.diags
    }
    defer c.out_diags = saved_out
    out_diags  := c.out_diags
    task_diags := diag.Diagnostics{
        list      = make([dynamic]diag.Diagnostic, out_diags.allocator),
        allocator = out_diags.allocator,
    }
    defer delete(task_diags.list)
    c.diags = &task_diags
    defer c.diags = out_diags

    c.yielded = false
    c.wait = {}
    c.final_pass = final_pass
    c.active_task = t
    defer {
        c.final_pass = false
        c.active_task = nil
    }

    if m := task_module(t); m != nil && m.instance != nil && m.instance.open_producers > 0 && !final_pass {
        // Interface generation (#insert / #if / bare #import) finishes before any impl task runs.
        yield_module_member(c, m.instance, "")
    } else {
        switch t.kind {
        case .Top_Decl:
            resolve_top_entity(c, t.entity)
        case .Proc_Body:
            check_proc_body(c, t.proc_info)
        case .Static_If:
            run_static_if_task(c, t.static_if)
        case .Bare_Import:
            run_bare_import_task(c, t.bare_import)
        case .Context_Type:
            run_context_task(c)
        case .Run_Stmt:
            run_run_stmt_task(c, t.run)
        case .Insert:
            run_insert_task(c, t.insert)
        }
    }

    if c.yielded {
        // Drop diagnostics from the aborted attempt; module-loading diagnostics already went to out_diags.
        for d in task_diags.list {
            delete(d.message, task_diags.allocator)
        }
        c.yielded = false
        w := c.wait
        c.wait = {}
        park_task(c, t, w)
        return
    }

    // Deduplicate tagged diagnostics (warnings, or warnings promoted by -Werror) from multiple
    // polymorphic instantiations of the same code.
    skip_notes := false
    for d in task_diags.list {
        if d.severity == .Note {
            if skip_notes {
                delete(d.message, out_diags.allocator)
                continue
            }
            append(&out_diags.list, d)
            continue
        }
        skip_notes = false
        if d.tag != "" {
            dup := false
            for prev in out_diags.list {
                if prev.tag == d.tag && prev.file == d.file && prev.span.lo == d.span.lo && prev.message == d.message {
                    dup = true
                    break
                }
            }
            if dup {
                delete(d.message, out_diags.allocator)
                skip_notes = true
                continue
            }
        }
        append(&out_diags.list, d)
        if d.severity == .Error {
            out_diags.error_count += 1
        } else if d.severity == .Warning {
            out_diags.warning_count += 1
        }
    }
    t.done = true
    t.waiting = {}
}

@(private)
run_static_if_task :: proc(c: ^Checker, pif: Pending_If) {
    saved := c.ctx
    defer c.ctx = saved

    c.file = pif.file
    c.file_scope = pif.scope
    c.scope = pif.scope
    c.module = pif.module
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0
    c.suppressed_warnings = pif.suppressed
    c.origin = pif.origin

    taken, ok := check_static_cond(c, pif.node.cond)
    if c.yielded {
        return
    }
    if ok {
        c.out.static_ifs[pif.node] = taken
        branch := taken ? pif.node.body : pif.node.else_stmt
        if branch != nil {
            queue           := make([dynamic]Pending_File, context.temp_allocator)
            in_file_scope   := pif.is_file_private
            file_suppressed := pif.suppressed
            if b, is_block := branch.derived.(^ast.Block); is_block {
                process_file_stmts(c, b.stmts, pif.module, pif.scope, is_entry = false, in_static_if = true, in_file_scope = &in_file_scope, file_suppressed = &file_suppressed, queue = &queue)
            } else {
                process_file_stmts(c, {branch}, pif.module, pif.scope, is_entry = false, in_static_if = true, in_file_scope = &in_file_scope, file_suppressed = &file_suppressed, queue = &queue)
            }
            drain_loaded_files(c, pif.module, &queue)
        }
    }
    finish_producer(c, pif.module)
}

@(private)
run_run_stmt_task :: proc(c: ^Checker, pr: Pending_Run) {
    saved := c.ctx
    defer c.ctx = saved

    c.file = pr.file
    c.file_scope = pr.scope
    c.scope = pr.scope
    c.module = pr.module
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0
    c.has_context = false
    c.suppressed_warnings = pr.suppressed
    c.origin = pr.origin
    if pr.directive.name == "assert" {
        check_static_assert(c, pr.directive)
        return
    }
    if pr.directive.name == "where" {
        check_where(c, pr)
        return
    }
    c.run_reason = .Build_Metaprogram
    check_expr(c, pr.directive, nil)
}

@(private)
run_bare_import_task :: proc(c: ^Checker, imp: Pending_Import) {
    saved := c.ctx
    defer c.ctx = saved

    c.file = imp.file
    c.file_scope = imp.scope
    c.scope = imp.scope
    c.module = imp.module
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0
    c.suppressed_warnings = imp.suppressed
    c.origin = imp.origin

    target := resolve_import(c, imp.directive)
    if c.yielded {
        return
    }
    if target != nil {
        tr := new(Tracked_Import)
        tr^ = {
            file       = imp.file,
            span       = imp.directive.span,
            directive  = imp.directive,
            scope      = imp.scope,
            module     = imp.module,
            target     = target,
            suppressed = imp.suppressed,
        }
        append(&c.tracked_imports, tr)
        if imp.is_file_private {
            append(&imp.scope.imports, target)
            imp.scope.import_trackers[target] = tr
        } else {
            append(&imp.module.export_scope.imports, target)
            imp.module.export_scope.import_trackers[target] = tr
        }
    }
    finish_producer(c, imp.module)
}

// True while a named import declaration waits: its module can still add #add_context fields.
@(private)
has_waiting_import_decl :: proc(c: ^Checker) -> bool {
    for t in c.tasks {
        if t.done || t.kind != .Top_Decl || t.entity == nil || t.entity.decl == nil {
            continue
        }
        d := t.entity.decl
        if t.entity.index < len(d.values) {
            if dir, is_dir := d.values[t.entity.index].derived.(^ast.Directive); is_dir && dir.name == "import" {
                return true
            }
        }
    }
    return false
}

@(private)
queue_context_task :: proc(c: ^Checker) {
    c.context_queued = true
    enqueue_task(c, new_task(c, .Context_Type))
}

// Lays out Context: the built-in fields, then the #add_context fields in the order they were found.
@(private)
run_context_task :: proc(c: ^Checker) {
    saved := c.ctx
    defer c.ctx = saved

    t := c.out.context_type
    append(&c.active_types, t)
    defer pop(&c.active_types)

    fields     := make([dynamic]types.Field)
    defaults   := make([dynamic]Pending_Field_Default, context.temp_allocator)
    used_names := make(map[string]bool, context.temp_allocator)
    append(&fields, types.Field{name = "ThreadIndex", type = types.t_u32})
    used_names["ThreadIndex"] = true

    for ac in c.add_contexts {
        c.file = ac.file
        c.file_scope = ac.scope
        c.scope = ac.scope
        c.module = ac.module
        c.proc_info = nil
        c.has_context = false
        check_struct_members(c, {ac.decl}, &fields, &defaults, &used_names, is_union = false)
        if c.yielded {
            return
        }
    }
    types.set_fields(t, fields[:])
    for def in defaults {
        c.out.field_defaults[{t, def.index}] = def.expr
    }
    wake_type_waiters(c, t)
}

// The module whose code t checks, or nil.
@(private)
task_module :: proc(t: ^Task) -> ^Module {
    switch t.kind {
    case .Top_Decl:
        return t.entity != nil ? t.entity.module : nil
    case .Proc_Body:
        return t.proc_info != nil ? t.proc_info.module : nil
    case .Static_If:
        return t.static_if.module
    case .Bare_Import:
        return t.bare_import.module
    case .Run_Stmt:
        return t.run.module
    case .Insert:
        return t.insert.module
    case .Context_Type:
    }
    return nil
}
