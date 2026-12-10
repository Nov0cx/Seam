// #run: the code is checked in a frame of its own, then runs in the interpreter through Options.run_eval.
package check

import "core:time"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/types"

// Checks and runs '#run expr', '#run -> T { }' and '#run { }'. The result of a run is kept, so a
// task that starts again does not run the code again.
@(private)
check_run :: proc(c: ^Checker, d: ^ast.Directive) -> Operand {
    run := c.out.runs[d]
    if run != nil && run.state != .Pending {
        return run_operand(run)
    }
    if run == nil {
        run = new_run(c, d)
    }
    if !check_run_code(c, run, d) {
        return invalid()
    }
    if run.state != .Pending {
        // #run of a constant expression: nothing to run.
        return run_operand(run)
    }
    if c.speculative > 0 {
        // An overload trial only needs the type.
        return run.result == types.t_void ? Operand{mode = .No_Value} : Operand{mode = .Value, type = run.result}
    }
    if !execute_run(c, run) {
        return invalid()
    }
    return run_operand(run)
}

@(private)
new_run :: proc(c: ^Checker, d: ^ast.Directive) -> ^Run_Info {
    lit := ast.new_node(ast.Proc_Lit, d.span)
    lit.type = ast.new_node(ast.Proc_Type, d.span)
    if d.block != nil {
        lit.body = d.block
    } else {
        lit.body = ast.new_node(ast.Block, d.span)
    }
    info := new(Proc_Info)
    info.lit = lit
    info.file = c.file
    info.file_scope = c.file_scope
    info.scope = c.scope
    info.module = c.module
    info.is_run = true

    run := new(Run_Info)
    run.node = d
    run.file = c.file
    run.info = info
    run.reason = c.run_reason
    c.out.runs[d] = run
    return run
}

// Checks the code of the #run in its frame. Sets run.result, and for a constant expression also
// the value. Returns false on an error or a yield.
@(private)
check_run_code :: proc(c: ^Checker, run: ^Run_Info, d: ^ast.Directive) -> bool {
    saved := c.ctx
    defer c.ctx = saved
    info := run.info
    c.scope = new_scope(info.scope)
    c.proc_info = info
    c.loop_depth = 0
    c.defer_depth = 0
    c.has_context = true
    c.run_reason = .Constant

    err_before := c.diags.error_count
    info.uses_failed = false
    switch {
    case d.operand != nil:
        op := check_expr(c, d.operand, nil)
        if c.yielded || op.mode == .Invalid {
            return false
        }
        #partial switch op.mode {
        case .Type:
            run.result = types.t_type
            run.type_value = op.type
            run.state = .Done
            return true
        case .No_Value:
            run.result = types.t_void
            stmt := ast.new_node(ast.Expr_Stmt, d.operand.span)
            stmt.expr = d.operand
            info.lit.body.stmts = make([]^ast.Node, 1)
            info.lit.body.stmts[0] = stmt
        case .Const, .Value, .Var:
            if op.type.kind == .Tuple {
                error(c, d.operand.span, "#run of a call with more than one result is not supported")
                return false
            }
            t := types.default_type(op.type)
            convert(c, &op, t, d.operand)
            run.result = t
            if op.mode == .Const {
                run.value = op.value
                run.state = .Done
                return true
            }
            ret := ast.new_node(ast.Return, d.operand.span)
            ret.results = make([]^ast.Node, 1)
            ret.results[0] = d.operand
            info.lit.body.stmts = make([]^ast.Node, 1)
            info.lit.body.stmts[0] = ret
        case:
            error(c, d.operand.span, "#run needs a value or a call")
            return false
        }
        info.type = types.proc_type(&c.out.table, nil, run.result == types.t_void ? nil : []^types.Type{run.result})
    case d.result != nil:
        t := check_type(c, d.result)
        if c.yielded || t.kind == .Invalid {
            return false
        }
        run.result = t
        info.type = types.proc_type(&c.out.table, nil, []^types.Type{t})
        check_stmt_list(c, d.block.stmts)
        if c.yielded {
            return false
        }
        if !terminates_list(c, d.block.stmts) {
            error(c, {d.block.span.hi - 1, d.block.span.hi}, "the #run block does not return a value on every path")
        }
    case:
        run.result = types.t_void
        info.type = types.proc_type(&c.out.table, nil, nil)
        check_stmt_list(c, d.block.stmts)
        if c.yielded {
            return false
        }
    }
    if c.diags.error_count > err_before || info.uses_failed {
        return false
    }
    info.body_state = .Done
    return true
}

// Runs the code when every procedure it reaches is checked. Waits (yields) for the others.
@(private)
execute_run :: proc(c: ^Checker, run: ^Run_Info) -> bool {
    // The interpreter needs the final layout of Context.
    if !c.out.context_type.complete {
        if !c.final_pass {
            yield_type_complete(c, c.out.context_type)
            return false
        }
    }
    if c.opts.run_eval == nil {
        diag.error(c.out_diags, run.file, run.node.span, "#run needs the compile-time interpreter, which this compiler command does not have")
        run.state = .Failed
        return false
    }
    t0: time.Tick
    if c.timings != nil {
        t0 = time.tick_now()
    }
    outcome := c.opts.run_eval(c.session, run, c.out_diags, c.opts.run_user_data)
    if c.timings != nil {
        c.timings.run += time.tick_since(t0)
    }
    if outcome.missing != nil {
        if outcome.missing.body_state == .Failed {
            // The error is in the body of the procedure.
            run.state = .Failed
            return false
        }
        if !c.final_pass {
            yield_proc_body(c, outcome.missing)
            return false
        }
        diag.error(c.out_diags, run.file, run.node.span, "#run cannot run: it calls '%s', which needs the result of this #run", proc_display_name(c, outcome.missing))
        run.state = .Failed
        return false
    }
    if !outcome.ok {
        run.state = .Failed
        return false
    }
    run.state = .Done
    return true
}

// '#assert cond;' or '#assert cond, "message";'. The condition runs as an implicit #run.
@(private)
check_static_assert :: proc(c: ^Checker, d: ^ast.Directive) {
    message := ""
    if len(d.args) > 1 {
        error(c, d.args[1].span, "#assert takes a condition and at most one message")
        return
    }
    if len(d.args) == 1 {
        op := check_expr(c, d.args[0], nil)
        if c.yielded || op.mode == .Invalid {
            return
        }
        s, is_string := op.value.(string)
        if op.mode != .Const || !is_string {
            error(c, d.args[0].span, "the message of #assert must be a constant string")
            return
        }
        message = s
    }
    rd := c.implicit_runs[d]
    if rd == nil {
        rd = ast.new_node(ast.Directive, d.span)
        rd.name = "run"
        rd.operand = d.operand
        c.implicit_runs[d] = rd
    }
    saved_reason := c.run_reason
    c.run_reason = .Assert
    op := check_run(c, rd)
    c.run_reason = saved_reason
    if c.yielded || op.mode == .Invalid {
        return
    }
    if op.mode != .Const || op.type != types.t_bool {
        error(c, d.operand.span, "the condition of #assert must be a bool, found %s", type_name(op.type if op.mode != .No_Value else types.t_void))
        return
    }
    if !op.value.(bool) {
        if message != "" {
            error(c, d.span, "#assert failed: %s", message)
        } else {
            error(c, d.span, "#assert failed")
        }
    }
}

@(private)
run_operand :: proc(run: ^Run_Info) -> Operand {
    switch {
    case run.state != .Done:
        return invalid()
    case run.result == types.t_void:
        return {mode = .No_Value}
    case run.type_value != nil:
        return {mode = .Type, type = run.type_value}
    case run.data != nil:
        return {mode = .Value, type = run.result}
    }
    return {mode = .Const, type = run.result, value = run.value}
}

// The name of the declaration of a procedure, for messages.
@(private)
proc_display_name :: proc(c: ^Checker, info: ^Proc_Info) -> string {
    if info.display_name != "" {
        return info.display_name
    }
    for ident, e in c.out.defs {
        if e.kind == .Proc && e.proc_lit == info.lit {
            return ident.name
        }
    }
    return "a procedure literal"
}

// The #run with a data result that n names: the directive, or a constant declared with it.
run_data_of :: proc(out: ^Checked_File, n: ^ast.Node) -> ^Run_Info {
    run: ^Run_Info
    #partial switch v in n.derived {
    case ^ast.Paren:
        return run_data_of(out, v.expr)
    case ^ast.Directive:
        run = out.runs[v]
    case ^ast.Ident:
        if e := out.uses[v]; e != nil && e.kind == .Const {
            run = e.run
        }
    case ^ast.Selector:
        if e, ok := out.module_selectors[v]; ok && e.kind == .Const {
            run = e.run
        }
    }
    if run != nil && run.data != nil {
        return run
    }
    return nil
}

// A global variable whose initializer is not a constant: the initializer runs as an implicit #run.
// A scalar result becomes the constant value of the initializer; other results become the data of
// the global. Returns false on an error or a yield.
@(private)
run_global_init :: proc(c: ^Checker, e: ^Entity, value: ^ast.Node, op: ^Operand) -> bool {
    if run := run_data_of(c.out, value); run != nil {
        e.run = run
        return true
    }
    if op.mode == .No_Value || op.mode == .Type || op.mode == .Overloaded {
        // The checks after this give the error.
        return true
    }
    d := c.implicit_runs[value]
    if d == nil {
        d = ast.new_node(ast.Directive, value.span)
        d.name = "run"
        d.operand = value
        c.implicit_runs[value] = d
    }
    saved_reason := c.run_reason
    c.run_reason = .Global_Init
    res := check_run(c, d)
    c.run_reason = saved_reason
    if c.yielded || res.mode == .Invalid {
        return false
    }
    run := c.out.runs[d]
    if res.mode == .Type {
        c.out.type_values[value] = res.type
        op.mode = .Value
        op.type = types.t_type
        return true
    }
    if res.mode == .Const {
        c.out.values[value] = res.value
        op.mode = .Const
        op.value = res.value
        return true
    }
    if run.result != op.type {
        error(c, value.span, "the initializer has the type %s, but its #run result has the type %s", type_name(op.type), type_name(run.result))
        return false
    }
    e.run = run
    return true
}
