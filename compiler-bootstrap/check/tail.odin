package check

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/types"

// The rules of 'return #tail f(args);': f takes the stack frame of the caller.
@(private)
check_tail_call :: proc(c: ^Checker, d: ^ast.Directive, call: ^ast.Call, x: Operand) {
    if x.mode == .Invalid {
        return
    }
    info := c.proc_info
    switch {
    case info.is_modify:
        error(c, d.span, "'#tail' is not allowed in a #modify block")
        return
    case info.type.c_call:
        error(c, d.span, "a #c_call procedure cannot make a '#tail' call")
        return
    case info.force_inline:
        error(c, d.span, "a #force_inline procedure cannot make a '#tail' call")
        return
    case c.push_depth > 0:
        error(c, d.span, "'#tail' is not allowed in push_context: the context is in the frame of the caller")
        return
    }
    for s := c.scope; s != nil && s != info.scope; s = s.parent {
        if s.defers > 0 {
            error(c, d.span, "'#tail' is not allowed while a defer of the procedure is pending")
            return
        }
    }

    callee_node := call.expr
    for {
        p, is_paren := callee_node.derived.(^ast.Paren)
        if !is_paren {
            break
        }
        callee_node = p.expr
    }
    callee_entity: ^Entity
    #partial switch cn in callee_node.derived {
    case ^ast.Ident:
        callee_entity = c.out.uses[cn]
    case ^ast.Selector:
        callee_entity = c.out.module_selectors[cn]
    }
    if callee_entity != nil && callee_entity.kind == .Builtin {
        error(c, call.span, "'#tail' needs the call of a procedure, not of a built-in procedure")
        return
    }
    lit := c.out.poly_calls[call]
    if lit == nil {
        lit = resolve_const_proc_lit(c, call.expr)
    }
    callee := lit != nil ? c.out.lits[lit] : nil
    pt     := callee != nil ? callee.type : types.underlying(c.out.expr_types[call.expr])
    if pt == nil || pt.kind != .Proc {
        error(c, call.span, "'#tail' needs the call of a procedure")
        return
    }
    switch {
    case callee != nil && callee.compiler_proc != .None:
        error(c, call.span, "'#tail' cannot call a #compiler procedure")
        return
    case pt.c_call:
        error(c, call.span, "'#tail' cannot call a #c_call procedure")
        return
    case callee != nil && callee.force_inline:
        error(c, call.span, "'#tail' cannot call a #force_inline procedure")
        return
    case info.cold:
        // LLVM restores the argument registers of a coldcc musttail call after it sets them.
        error(c, d.span, "a #cold procedure cannot make a '#tail' call")
        return
    case callee != nil && callee.cold:
        error(c, call.span, "'#tail' cannot call a #cold procedure")
        return
    }

    results := info.type.results
    same    := len(pt.results) == len(results)
    for t, i in pt.results {
        if same && t != results[i] {
            same = false
        }
    }
    if !same {
        error(c, call.span, "the results of a '#tail' call must have the result types of the procedure")
        return
    }
    if !ir.same_abi_signature(pt, info.type) {
        error(c, call.span, "a '#tail' call needs a procedure that takes its parameters in the same registers and stack slots as the caller")
        return
    }

    plan   := c.out.call_plans[call]
    fields := lit != nil ? lit.type.params : nil
    for ev in plan.evals {
        if ev.kind != .Expr {
            continue
        }
        if target := c.out.converts[ev.expr]; target != nil {
            from := types.underlying(c.out.expr_types[ev.expr])
            to   := types.underlying(target)
            if to.is_any || (to.kind == .Slice && from != nil && from.kind == .Array) {
                error(c, ev.expr.span, "the argument converts to %s, which points into the frame of the caller", type_name(target))
                continue
            }
        }
        if ir.param_by_ref(pt, ev.param_index) {
            check_tail_by_ref_arg(c, ev.expr, pt.params[ev.param_index])
        }
    }
    for pi in plan.defaults {
        if ir.param_by_ref(pt, pi) {
            name := pi < len(fields) && fields[pi].name != nil ? fields[pi].name.name : "?"
            error(c, call.span, "the default value of parameter '%s' is in the frame of the caller; give the argument", name)
        }
    }
    if plan.variadic_param >= 0 {
        spread := plan.variadic_spread
        if spread == nil && len(plan.variadic_elems) > 0 {
            error(c, plan.variadic_elems[0].span, "the variadic arguments of a '#tail' call are in the frame of the caller; spread a slice")
        } else if spread != nil && types.underlying(c.out.expr_types[spread]).kind == .Array {
            error(c, spread.span, "a spread array is in the frame of the caller; spread a slice")
        }
    }
}

// A by-reference argument of a #tail call: a global variable, a value through a pointer, or a
// by-reference parameter of the caller that the caller does not change.
@(private = "file")
check_tail_by_ref_arg :: proc(c: ^Checker, arg: ^ast.Node, param_type: ^types.Type) {
    if types.underlying(c.out.expr_types[arg]) != types.underlying(param_type) {
        error(c, arg.span, "a by-reference argument of a '#tail' call must have the type of the parameter")
        return
    }
    if _, is_const := c.out.values[arg]; is_const {
        tail_arg_error(c, arg)
        return
    }
    x := arg
    for {
        #partial switch v in x.derived {
        case ^ast.Paren:
            x = v.expr
            continue
        case ^ast.Deref:
            return
        case ^ast.Selector:
            if e, is_mod := c.out.module_selectors[v]; is_mod {
                if e.kind != .Var {
                    tail_arg_error(c, arg)
                }
                return
            }
            #partial switch types.underlying(c.out.expr_types[v.expr]).kind {
            case .Pointer:
                return
            case .Struct, .Union:
                x = v.expr
                continue
            }
        case ^ast.Index:
            if oc, is_op := c.out.operator_calls[v]; is_op {
                if !oc.deref {
                    tail_arg_error(c, arg)
                }
                return
            }
            #partial switch types.underlying(c.out.expr_types[v.expr]).kind {
            case .Slice, .Dynamic_Array, .Pointer:
                return
            case .Array:
                x = v.expr
                continue
            }
        case ^ast.Ident:
            e := c.out.uses[v]
            if e == nil {
                return
            }
            if e.kind == .Field_Alias {
                if e.using_base_deref {
                    return
                }
                e = e.using_base
            }
            #partial switch e.kind {
            case .Context:
                return
            case .Var:
                if e.owner == nil || e.run != nil {
                    return
                }
                info := c.proc_info
                for p, i in info.params {
                    if p == e && ir.param_by_ref(info.type, i) {
                        append(&info.tail_params, Tail_Param{param = e, span = arg.span})
                        return
                    }
                }
            }
        }
        tail_arg_error(c, arg)
        return
    }
}

@(private = "file")
tail_arg_error :: proc(c: ^Checker, arg: ^ast.Node) {
    error(c, arg.span, "a by-reference argument of a '#tail' call must be a global variable, a value through a pointer or a by-reference parameter of the caller; a value in the frame of the caller is not valid after the call")
}

// The by-reference parameters that #tail calls pass on must not change: the call passes the address
// that the caller got.
@(private)
check_tail_params :: proc(c: ^Checker, info: ^Proc_Info) {
    for tp in info.tail_params {
        if tp.param.changed {
            error(c, tp.span, "a '#tail' call cannot pass parameter '%s' by reference: the procedure changes it or takes its address", tp.param.name)
        }
    }
}

// Records that the place n is assigned or that its address is taken: marks the local variable that
// holds it. A place through a pointer is not in a variable.
@(private)
note_change :: proc(c: ^Checker, n: ^ast.Node) {
    if c.proc_info == nil {
        return
    }
    x := n
    for x != nil {
        #partial switch v in x.derived {
        case ^ast.Paren:
            x = v.expr
            continue
        case ^ast.Selector:
            if _, is_mod := c.out.module_selectors[v]; is_mod {
                return
            }
            t := types.underlying(c.out.expr_types[v.expr])
            if t == nil || t.kind == .Pointer {
                return
            }
            x = v.expr
            continue
        case ^ast.Index:
            t := types.underlying(c.out.expr_types[v.expr])
            if t == nil || t.kind != .Array {
                return
            }
            x = v.expr
            continue
        case ^ast.Ident:
            e := c.out.uses[v]
            if e != nil && e.kind == .Field_Alias && !e.using_base_deref {
                e = e.using_base
            }
            if e != nil && e.kind == .Var && e.owner != nil {
                e.changed = true
            }
        }
        return
    }
}
