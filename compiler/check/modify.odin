// #modify: a block that runs in the interpreter after the polymorph names of a call are inferred.
// It can reject the call or rewrite the names.
package check

import "seam:compiler/ast"
import "seam:compiler/diag"
import "seam:compiler/source"
import "seam:compiler/types"

// One run of the #modify block of a template, for one set of inferred arguments.
Modify_Call :: struct {
    args:     []Poly_Arg, // the inferred arguments, in the order of the polymorph names
    out:      []Poly_Arg, // the arguments at the end of the block
    accepted: bool,
    message:  string, // the reason of a rejection; can be empty
}

// Runs the #modify of tmpl on args and gives the arguments of the instance. Returns false on a
// yield, an error or a rejection. The block runs also in overload trials, once for each args.
@(private)
apply_modify :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, args: []Poly_Arg, call_span: source.Span) -> ([]Poly_Arg, bool) {
    for arg in args {
        if arg.mod != nil {
            not_supported(c, tmpl.modify, "'#modify' on a procedure with an instance parameter")
            return nil, false
        }
    }
    run: ^Run_Info
    index := -1
    for r, i in tmpl.modify_runs {
        if poly_args_equal(r.modify.args, args) {
            run, index = r, i
            break
        }
    }
    if run == nil || run.state == .Pending {
        // The block is real code also during a trial: its instances and conversions stay.
        saved_speculative := c.speculative
        saved_call, saved_cost := c.trial_call, c.trial_cost
        c.speculative = 0
        c.trial_call = nil
        defer {
            c.speculative = saved_speculative
            c.trial_call, c.trial_cost = saved_call, saved_cost
        }
        if run == nil {
            run = new_modify_run(c, tmpl, args)
            if !check_modify_code(c, tmpl, run) {
                return nil, false
            }
            index = len(tmpl.modify_runs)
            append(&tmpl.modify_runs, run)
        }
        if !execute_run(c, run) {
            if !c.yielded {
                diag.add(c.out_diags, .Note, c.file, call_span, "while checking this call")
            }
            return nil, false
        }
    }
    switch {
    case run.state != .Done:
        return nil, false
    case run.modify.accepted:
        return run.modify.out, true
    }
    if run.modify.message != "" {
        error(c, call_span, "%s", run.modify.message)
    } else {
        _, name := format_instance_names(tmpl.module, tmpl.name, args, context.temp_allocator)
        error(c, call_span, "'#modify' rejected '%s'", name)
    }
    src := tmpl.modify_from != nil ? tmpl.modify_from : tmpl
    diag.add(c.diags, .Note, src.file, tmpl.modify.span, "rejected by this #modify")
    return nil, false
}

// The frame of the block: a procedure that takes a pointer to each polymorph name and returns
// (bool, string).
@(private)
new_modify_run :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, args: []Poly_Arg) -> ^Run_Info {
    d   := tmpl.modify
    src := tmpl.modify_from != nil ? tmpl.modify_from : tmpl
    lit := ast.new_node(ast.Proc_Lit, d.span)
    lit.type = ast.new_node(ast.Proc_Type, d.span)
    lit.body = ast.clone_node(d.block).derived.(^ast.Block)

    info := new(Proc_Info)
    info.lit = lit
    info.file = src.file
    info.file_scope = src.file_scope
    info.module = src.module
    info.scope = new_scope(src.scope)
    info.is_run = true
    info.is_modify = true

    params      := make([]^Entity, len(args))
    param_types := make([]^types.Type, len(args), context.temp_allocator)
    fields      := make([]types.Field, len(args) + 2)
    fields[0] = {name = "Ok", type = types.t_bool}
    fields[1] = {name = "Message", type = types.t_string}
    for arg, i in args {
        t := arg.is_type ? types.t_type : arg.type
        param_types[i] = types.pointer_to(&c.out.table, t)
        fields[i + 2] = {name = src.poly_names[i], type = t}

        p := new(Entity)
        p.kind = .Var
        p.state = .Resolved
        p.name = src.poly_names[i]
        p.span = d.span
        p.file = src.file
        p.module = src.module
        p.type = param_types[i]
        p.owner = lit
        params[i] = p

        // The polymorph name is the variable that the parameter points to.
        v := new(Entity)
        v^ = p^
        v.kind = .Field_Alias
        v.type = t
        v.using_base = p
        v.using_base_deref = true
        info.scope.entities[v.name] = v
    }
    info.params = params
    info.type = types.proc_type(&c.out.table, param_types, []^types.Type{types.t_bool, types.t_string})

    out := types.new_struct(&c.out.table, "ModifyResult")
    types.set_fields(out, fields)

    run := new(Run_Info)
    run.node = d
    run.file = src.file
    run.info = info
    run.result = out
    run.modify = new(Modify_Call)
    run.modify.args = args
    run.modify.out = make([]Poly_Arg, len(args))
    copy(run.modify.out, args)
    return run
}

@(private)
check_modify_code :: proc(c: ^Checker, tmpl: ^Poly_Proc_Template, run: ^Run_Info) -> bool {
    saved          := c.ctx
    saved_poly_sig := c.in_poly_sig
    defer {
        c.ctx = saved
        c.in_poly_sig = saved_poly_sig
    }
    info := run.info
    c.file = info.file
    c.file_scope = info.file_scope
    c.scope = new_scope(info.scope)
    c.module = info.module
    c.proc_info = info
    c.loop_depth = 0
    c.defer_depth = 0
    c.has_context = true
    c.in_poly_sig = false

    err_before := c.diags.error_count
    body       := info.lit.body
    check_stmt_list(c, body.stmts)
    if c.yielded {
        return false
    }
    if !terminates_list(c, body.stmts) {
        error(c, {body.span.hi - 1, body.span.hi}, "the #modify block does not return a value on every path")
    }
    if c.diags.error_count > err_before {
        return false
    }
    info.body_state = .Done
    return true
}
