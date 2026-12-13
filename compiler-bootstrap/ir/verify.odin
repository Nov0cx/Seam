// IR verifier: checks block terminators, register dominance and operand types.
package ir

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"

import "seam:compiler-bootstrap/types"

@(private = "file")
MAX_VERIFY_ERRORS :: 20

@(private = "file")
Verifier :: struct {
    m:         ^Module,
    allocator: mem.Allocator,
    errors:    strings.Builder,
    err_count: int,
}

@(private = "file")
Proc_Verifier :: struct {
    v:         ^Verifier,
    p:         ^Proc,
    def_count: []int,
    def_block: []int,
    def_index: []int,
    def_op:    []Op,
    rpo_index: []int,
    idom:      []int,
}

// Verifies all invariants of a module. Returns ok == true when valid,
// or an error message allocated in allocator when invalid.
verify :: proc(m: ^Module, allocator := context.allocator) -> (err: string, ok: bool) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
    v := Verifier{
        m         = m,
        allocator = allocator,
    }
    for g, i in m.globals {
        verify_global(&v, i, g)
    }
    for p in m.procs {
        if !is_foreign(p) {
            verify_proc(&v, p)
        }
    }
    if v.err_count == 0 {
        return "", true
    }
    return strings.to_string(v.errors), false
}

@(private = "file")
verror :: proc(v: ^Verifier, format: string, args: ..any) {
    if v.err_count >= MAX_VERIFY_ERRORS {
        return
    }
    if v.err_count == 0 {
        v.errors = strings.builder_make(v.allocator)
    }
    v.err_count += 1
    fmt.sbprintf(&v.errors, format, ..args)
    strings.write_byte(&v.errors, '\n')
}

@(private = "file")
verify_global :: proc(v: ^Verifier, idx: int, g: Global_Info) {
    if g.type == nil || g.type.kind == .Void || g.type.kind == .Invalid {
        verror(v, "global g%d (%s): invalid type", idx, g.name)
        return
    }
    if g.data != nil {
        verify_data(v, idx, g)
        return
    }
    if g.value == nil {
        return
    }
    switch val in g.value {
    case Reg, Slot:
        verror(v, "global g%d (%s): initializer cannot reference a register or slot", idx, g.name)
    case Global:
        if int(val) >= len(v.m.globals) {
            verror(v, "global g%d (%s): initializer global g%d out of range", idx, g.name, val)
            return
        }
        pv := Proc_Verifier{v = v}
        if !check_value(&pv, g.value, g.type) {
            verror(v, "global g%d (%s): initializer type does not match %s", idx, g.name, type_str(g.type))
        }
    case Proc_Ref:
        if int(val) >= len(v.m.procs) {
            verror(v, "global g%d (%s): initializer proc ref %d out of range", idx, g.name, val)
            return
        }
        pv := Proc_Verifier{v = v}
        if !check_value(&pv, g.value, g.type) {
            verror(v, "global g%d (%s): initializer type does not match %s", idx, g.name, type_str(g.type))
        }
    case String_Ref:
        if int(val) >= len(v.m.strings) {
            verror(v, "global g%d (%s): initializer string str%d out of range", idx, g.name, val)
            return
        }
        pv := Proc_Verifier{v = v}
        if !check_value(&pv, g.value, g.type) {
            verror(v, "global g%d (%s): initializer type does not match %s", idx, g.name, type_str(g.type))
        }
    case Agg_Ref:
        verify_agg_ref(v, idx, g.name, val, g.type)
    case Const_Int, Const_Float, Zero:
        pv := Proc_Verifier{v = v}
        if !check_value(&pv, g.value, g.type) {
            verror(v, "global g%d (%s): initializer type does not match %s", idx, g.name, type_str(g.type))
        }
    }
}

@(private = "file")
verify_data :: proc(v: ^Verifier, idx: int, g: Global_Info) {
    if g.value != nil {
        verror(v, "global g%d (%s): global has both an initializer value and data", idx, g.name)
    }
    if len(g.data.bytes) != g.type.size {
        verror(v, "global g%d (%s): data has %d bytes, expected %d", idx, g.name, len(g.data.bytes), g.type.size)
        return
    }
    end := 0
    for r, i in g.data.relocs {
        if r.offset < end || r.offset % types.POINTER_SIZE != 0 || r.offset + types.POINTER_SIZE > len(g.data.bytes) {
            verror(v, "global g%d (%s): relocation %d at offset %d is not aligned, in order and in range", idx, g.name, i, r.offset)
            continue
        }
        end = r.offset + types.POINTER_SIZE
        #partial switch t in r.target {
        case Global:
            if int(t) >= len(v.m.globals) {
                verror(v, "global g%d (%s): relocation %d target g%d out of range", idx, g.name, i, t)
            } else if r.addend < 0 || r.addend > v.m.globals[t].type.size {
                verror(v, "global g%d (%s): relocation %d addend %d is outside g%d", idx, g.name, i, r.addend, t)
            }
        case Proc_Ref:
            if int(t) >= len(v.m.procs) {
                verror(v, "global g%d (%s): relocation %d target proc %d out of range", idx, g.name, i, t)
            } else if r.addend != 0 {
                verror(v, "global g%d (%s): relocation %d to a procedure has an addend", idx, g.name, i)
            }
        case:
            verror(v, "global g%d (%s): relocation %d target must be a global or a procedure", idx, g.name, i)
        }
    }
}

@(private = "file")
verify_agg_ref :: proc(v: ^Verifier, idx: int, gname: string, ref: Agg_Ref, expected: ^types.Type) {
    if int(ref) >= len(v.m.aggregates) {
        verror(v, "global g%d (%s): initializer aggregate agg%d out of range", idx, gname, ref)
        return
    }
    agg := v.m.aggregates[ref]
    au  := types.underlying(agg.type)
    eu  := types.underlying(expected)
    if au != eu {
        verror(v, "global g%d (%s): aggregate type %s does not match %s", idx, gname, type_str(agg.type), type_str(expected))
        return
    }
    pv := Proc_Verifier{v = v}
    #partial switch au.kind {
    case .Struct:
        if len(agg.elems) != len(au.fields) {
            verror(v, "global g%d (%s): struct aggregate has %d elements, expected %d", idx, gname, len(agg.elems), len(au.fields))
            return
        }
        for elem, i in agg.elems {
            ft := au.fields[i].type
            if sub, is_agg := elem.(Agg_Ref); is_agg {
                verify_agg_ref(v, idx, gname, sub, ft)
            } else if !check_value(&pv, elem, ft) {
                verror(v, "global g%d (%s): struct field %d initializer does not match %s", idx, gname, i, type_str(ft))
            }
        }
    case .Array:
        if len(agg.elems) != au.len {
            verror(v, "global g%d (%s): array aggregate has %d elements, expected %d", idx, gname, len(agg.elems), au.len)
            return
        }
        for elem, i in agg.elems {
            if sub, is_agg := elem.(Agg_Ref); is_agg {
                verify_agg_ref(v, idx, gname, sub, au.elem)
            } else if !check_value(&pv, elem, au.elem) {
                verror(v, "global g%d (%s): array element %d initializer does not match %s", idx, gname, i, type_str(au.elem))
            }
        }
    case .Union:
        if len(agg.elems) > 1 {
            verror(v, "global g%d (%s): union aggregate has %d elements, expected at most 1", idx, gname, len(agg.elems))
        } else if len(agg.elems) == 1 {
            if agg.union_field < 0 || agg.union_field >= len(au.fields) {
                verror(v, "global g%d (%s): union field index %d out of range", idx, gname, agg.union_field)
            } else {
                ft := au.fields[agg.union_field].type
                if sub, is_agg := agg.elems[0].(Agg_Ref); is_agg {
                    verify_agg_ref(v, idx, gname, sub, ft)
                } else if !check_value(&pv, agg.elems[0], ft) {
                    verror(v, "global g%d (%s): union field initializer does not match %s", idx, gname, type_str(ft))
                }
            }
        }
    case .Slice:
        if len(agg.elems) != 2 {
            verror(v, "global g%d (%s): slice aggregate has %d elements, expected 2", idx, gname, len(agg.elems))
            return
        }
        if !check_value(&pv, agg.elems[0], types.t_void) {
            // Check data pointer matches *elem (or null/zero).
            if _, is_zero := agg.elems[0].(Zero); !is_zero {
                if g, is_g := agg.elems[0].(Global); is_g {
                    if int(g) >= len(v.m.globals) {
                        verror(v, "global g%d (%s): slice data global out of range", idx, gname)
                    } else {
                        gt := types.underlying(v.m.globals[g].type)
                        if gt != types.underlying(au.elem) && !(gt.kind == .Array && types.underlying(gt.elem) == types.underlying(au.elem)) {
                            verror(v, "global g%d (%s): slice data global does not match element type %s", idx, gname, type_str(au.elem))
                        }
                    }
                } else if ci, is_ci := agg.elems[0].(Const_Int); !is_ci || ci.value != 0 {
                    verror(v, "global g%d (%s): invalid slice data initializer", idx, gname)
                }
            }
        }
        if !check_value(&pv, agg.elems[1], types.t_s64) {
            verror(v, "global g%d (%s): slice count initializer must be s64", idx, gname)
        }
    case:
        verror(v, "global g%d (%s): invalid aggregate type %s", idx, gname, type_str(agg.type))
    }
}

@(private = "file")
verify_proc :: proc(v: ^Verifier, p: ^Proc) {
    if p.type == nil || p.type.kind != .Proc {
        verror(v, "proc %s: invalid procedure type", p.name)
        return
    }
    if len(p.blocks) == 0 {
        verror(v, "proc %s: has no blocks", p.name)
        return
    }
    scopes_ok := true
    for s, i in p.scopes {
        if int(s.parent) > i {
            verror(v, "proc %s: the parent of scope %d is not an earlier scope", p.name, i + 1)
            scopes_ok = false
        }
        if s.inlined != nil {
            if s.inlined.type == nil || s.inlined.type.kind != .Proc {
                verror(v, "proc %s: inline scope %d has invalid callee type", p.name, i + 1)
                scopes_ok = false
            }
            if s.inlined.has_callee && (int(s.inlined.callee) >= len(v.m.procs) || is_foreign(v.m.procs[s.inlined.callee])) {
                verror(v, "proc %s: inline scope %d has invalid callee %d", p.name, i + 1, s.inlined.callee)
            }
        }
    }
    for s, i in p.slots {
        if s.type == nil || s.type.kind == .Void || s.type.kind == .Invalid {
            verror(v, "proc %s: slot s%d has invalid type", p.name, i)
        }
        if int(s.scope) > len(p.scopes) {
            verror(v, "proc %s: slot s%d has an invalid scope or parameter number", p.name, i)
        } else if scopes_ok && s.arg > len(scope_proc_type(p, s.scope).params) {
            verror(v, "proc %s: slot s%d has an invalid scope or parameter number", p.name, i)
        }
    }
    for r in p.ref_params {
        if r.index >= len(p.type.params) || !param_by_ref(p.type, r.index) || int(r.info.scope) > len(p.scopes) {
            verror(v, "proc %s: invalid by-reference parameter %d", p.name, r.index)
        }
    }
    for dv, i in p.debug_vars {
        if dv.info.type == nil || dv.info.type.kind == .Void || dv.info.type.kind == .Invalid {
            verror(v, "proc %s: debug variable %d (%s) has invalid type", p.name, i, dv.info.name)
        }
        if int(dv.info.scope) > len(p.scopes) {
            verror(v, "proc %s: debug variable %d (%s) has invalid scope %d", p.name, i, dv.info.name, int(dv.info.scope))
        }
        #partial switch b in dv.base {
        case Slot:
            if int(b) >= len(p.slots) {
                verror(v, "proc %s: debug variable %d (%s) base slot s%d out of range", p.name, i, dv.info.name, b)
            }
        case Reg:
            if int(b) >= len(p.reg_types) {
                verror(v, "proc %s: debug variable %d (%s) base reg r%d out of range", p.name, i, dv.info.name, b)
            }
        case Global:
            if int(b) >= len(v.m.globals) {
                verror(v, "proc %s: debug variable %d (%s) base global g%d out of range", p.name, i, dv.info.name, b)
            }
        case:
            verror(v, "proc %s: debug variable %d (%s) has invalid base", p.name, i, dv.info.name)
        }
    }
    for block, bi in p.blocks {
        for instr in block.instrs {
            if int(instr.scope) > len(p.scopes) {
                verror(v, "proc %s, b%d: invalid scope %d", p.name, bi, int(instr.scope))
            }
        }
    }

    param_count := param_count(v.m, p)
    if len(p.reg_types) < param_count {
        verror(v, "proc %s: fewer register types (%d) than parameters (%d)", p.name, len(p.reg_types), param_count)
        return
    }
    for t, i in p.type.params {
        if p.reg_types[i] != t {
            verror(v, "proc %s: parameter r%d type does not match signature", p.name, i)
        }
    }
    if has_context_param(v.m, p.type) && p.reg_types[context_param(p)] != v.m.context_ptr {
        verror(v, "proc %s: context parameter r%d must have type %s", p.name, context_param(p), type_str(v.m.context_ptr))
    }
    for t, i in p.type.results {
        if result_by_ref(p.type, i) && p.reg_types[result_param(v.m, p, i)] != t {
            verror(v, "proc %s: result address r%d type does not match signature", p.name, result_param(v.m, p, i))
        }
    }

    pv := Proc_Verifier{
        v         = v,
        p         = p,
        def_count = make([]int, len(p.reg_types), context.temp_allocator),
        def_block = make([]int, len(p.reg_types), context.temp_allocator),
        def_index = make([]int, len(p.reg_types), context.temp_allocator),
        def_op    = make([]Op, len(p.reg_types), context.temp_allocator),
    }

    // Parameters are defined at entry of b0, before instruction 0.
    for i in 0 ..< param_count {
        pv.def_count[i] = 1
        pv.def_block[i] = 0
        pv.def_index[i] = -1
    }

    // Pass 1: block terminators, branch targets and register definitions.
    term_ok := true
    for block, bi in p.blocks {
        if len(block.instrs) == 0 {
            verror(v, "proc %s, b%d: empty block (missing terminator)", p.name, bi)
            term_ok = false
            continue
        }
        last := len(block.instrs) - 1
        for instr, ii in block.instrs {
            if ii < last && is_terminator(instr.op) {
                verror(v, "proc %s, b%d[%d]: instruction after terminator", p.name, bi, ii)
                term_ok = false
            }
            if ii == last && !is_terminator(instr.op) {
                verror(v, "proc %s, b%d: block does not end with a terminator", p.name, bi)
                term_ok = false
            }
            if instr.op == .Br {
                if int(instr.then_block) >= len(p.blocks) {
                    verror(v, "proc %s, b%d[%d]: branch target b%d out of range", p.name, bi, ii, instr.then_block)
                    term_ok = false
                }
            } else if instr.op == .Br_If {
                if int(instr.then_block) >= len(p.blocks) {
                    verror(v, "proc %s, b%d[%d]: branch target b%d out of range", p.name, bi, ii, instr.then_block)
                    term_ok = false
                }
                if int(instr.else_block) >= len(p.blocks) {
                    verror(v, "proc %s, b%d[%d]: branch target b%d out of range", p.name, bi, ii, instr.else_block)
                    term_ok = false
                }
            }

            wants_dst := has_result(instr)
            if wants_dst && instr.dst == NO_REG {
                verror(v, "proc %s, b%d[%d]: %s requires a destination register", p.name, bi, ii, op_names[instr.op])
            } else if !wants_dst && instr.dst != NO_REG {
                verror(v, "proc %s, b%d[%d]: %s must not write a register", p.name, bi, ii, op_names[instr.op])
            }
            if instr.dst != NO_REG {
                r := int(instr.dst)
                if r >= len(p.reg_types) {
                    verror(v, "proc %s, b%d[%d]: destination r%d out of range", p.name, bi, ii, r)
                    continue
                }
                pv.def_count[r] += 1
                if pv.def_count[r] == 1 {
                    pv.def_block[r] = bi
                    pv.def_index[r] = ii
                    pv.def_op[r] = instr.op
                } else {
                    verror(v, "proc %s, b%d[%d]: register r%d is written more than once", p.name, bi, ii, r)
                }
                expected_reg := instr.op == .Cmp ? types.t_bool : instr.type
                if p.reg_types[r] != expected_reg {
                    verror(v, "proc %s, b%d[%d]: register r%d type does not match instruction", p.name, bi, ii, r)
                }
            }
        }
    }

    for count, r in pv.def_count {
        if count == 0 {
            verror(v, "proc %s: register r%d is never written", p.name, r)
        }
    }

    if term_ok {
        compute_dominators(&pv)
    }

    // Pass 2: dominance of register uses and instruction operand types.
    for block, bi in p.blocks {
        for instr, ii in block.instrs {
            verify_instr(&pv, bi, ii, instr, term_ok)
        }
    }
}

// Cooper-Harvey-Kennedy iterative dominator algorithm over reachable blocks.
@(private = "file")
compute_dominators :: proc(pv: ^Proc_Verifier) {
    p := pv.p
    n := len(p.blocks)

    pv.rpo_index = make([]int, n, context.temp_allocator)
    for i in 0 ..< n {
        pv.rpo_index[i] = -1
    }

    // Iterative DFS for post-order from entry block 0.
    Frame :: struct {
        block: int,
        state: u8,
    }
    visited := make([]bool, n, context.temp_allocator)
    post    := make([dynamic]int, 0, n, context.temp_allocator)
    stack   := make([dynamic]Frame, 0, n, context.temp_allocator)

    visited[0] = true
    append(&stack, Frame{0, 0})
    for len(stack) > 0 {
        top  := &stack[len(stack) - 1]
        b    := top.block
        last := p.blocks[b].instrs[len(p.blocks[b].instrs) - 1]
        next := -1
        #partial switch last.op {
        case .Br:
            if top.state == 0 {
                top.state = 1
                next = int(last.then_block)
            }
        case .Br_If:
            if top.state == 0 {
                top.state = 1
                next = int(last.then_block)
            } else if top.state == 1 {
                top.state = 2
                next = int(last.else_block)
            }
        }
        if next >= 0 {
            if !visited[next] {
                visited[next] = true
                append(&stack, Frame{next, 0})
            }
        } else {
            append(&post, b)
            pop(&stack)
        }
    }

    rpo := make([]int, len(post), context.temp_allocator)
    for i in 0 ..< len(post) {
        b := post[len(post) - 1 - i]
        rpo[i] = b
        pv.rpo_index[b] = i
    }

    // Predecessors from reachable blocks only.
    preds := make([][dynamic]int, n, context.temp_allocator)
    for &list in preds {
        list.allocator = context.temp_allocator
    }
    for b in rpo {
        last := p.blocks[b].instrs[len(p.blocks[b].instrs) - 1]
        #partial switch last.op {
        case .Br:
            append(&preds[last.then_block], b)
        case .Br_If:
            append(&preds[last.then_block], b)
            if last.else_block != last.then_block {
                append(&preds[last.else_block], b)
            }
        }
    }

    pv.idom = make([]int, n, context.temp_allocator)
    for i in 0 ..< n {
        pv.idom[i] = -1
    }
    pv.idom[0] = 0

    changed := true
    for changed {
        changed = false
        for b in rpo[1:] {
            new_idom := -1
            for pred in preds[b] {
                if pv.idom[pred] == -1 {
                    continue
                }
                if new_idom == -1 {
                    new_idom = pred
                } else {
                    new_idom = dom_intersect(pv.rpo_index, pv.idom, pred, new_idom)
                }
            }
            if pv.idom[b] != new_idom {
                pv.idom[b] = new_idom
                changed = true
            }
        }
    }
}

@(private = "file")
dom_intersect :: proc(rpo_index, idom: []int, b1, b2: int) -> int {
    f1, f2 := b1, b2
    for f1 != f2 {
        for rpo_index[f1] > rpo_index[f2] {
            f1 = idom[f1]
        }
        for rpo_index[f2] > rpo_index[f1] {
            f2 = idom[f2]
        }
    }
    return f1
}

// True when block a dominates block b. Every block dominates an unreachable block.
@(private = "file")
dominates :: proc(pv: ^Proc_Verifier, a, b: int) -> bool {
    if pv.rpo_index[b] == -1 {
        return true
    }
    if pv.rpo_index[a] == -1 {
        return false
    }
    cur := b
    for cur != a {
        if cur == 0 {
            return false
        }
        cur = pv.idom[cur]
    }
    return true
}

@(private = "file")
verify_instr :: proc(pv: ^Proc_Verifier, bi, ii: int, instr: Instr, check_dom: bool) {
    v := pv.v
    p := pv.p

    // Validate references and register dominance for every operand.
    refs_ok := true
    for arg in instr.args {
        if arg == nil {
            verror(v, "proc %s, b%d[%d]: nil operand in %s", p.name, bi, ii, op_names[instr.op])
            refs_ok = false
            continue
        }
        switch a in arg {
        case Reg:
            r := int(a)
            if r >= len(p.reg_types) {
                verror(v, "proc %s, b%d[%d]: register r%d out of range", p.name, bi, ii, r)
                refs_ok = false
            } else if pv.def_count[r] == 0 {
                refs_ok = false // already reported in pass 1
            } else if pv.def_block[r] == bi {
                if pv.def_index[r] >= ii {
                    verror(v, "proc %s, b%d[%d]: register r%d used before it is written", p.name, bi, ii, r)
                }
            } else if check_dom && !dominates(pv, pv.def_block[r], bi) {
                verror(v, "proc %s, b%d[%d]: register r%d defined in b%d does not dominate b%d", p.name, bi, ii, r, pv.def_block[r], bi)
            }
        case Slot:
            if int(a) >= len(p.slots) {
                verror(v, "proc %s, b%d[%d]: slot s%d out of range", p.name, bi, ii, a)
                refs_ok = false
            }
        case Global:
            if int(a) >= len(v.m.globals) {
                verror(v, "proc %s, b%d[%d]: global g%d out of range", p.name, bi, ii, a)
                refs_ok = false
            }
        case Proc_Ref:
            if int(a) >= len(v.m.procs) {
                verror(v, "proc %s, b%d[%d]: proc ref %d out of range", p.name, bi, ii, a)
                refs_ok = false
            }
        case String_Ref:
            if int(a) >= len(v.m.strings) {
                verror(v, "proc %s, b%d[%d]: string str%d out of range", p.name, bi, ii, a)
                refs_ok = false
            }
        case Agg_Ref:
            verror(v, "proc %s, b%d[%d]: aggregate constant agg%d cannot be used in an instruction", p.name, bi, ii, a)
            refs_ok = false
        case Const_Int, Const_Float, Zero:
        }
    }
    if !refs_ok {
        return
    }

    switch instr.op {
    case .Add, .Sub, .Mul, .Div_S, .Div_U, .Div_F, .Rem_S, .Rem_U, .And, .Or, .Xor, .Shl, .Shr_S, .Shr_U:
        if !expect_args(pv, bi, ii, instr, 2) || !expect_type(pv, bi, ii, instr) {
            return
        }
        base       := int_base(instr.type)
        valid_type := false
        #partial switch instr.op {
        case .Add, .Sub, .Mul:
            valid_type = base.kind == .Int || base.kind == .Float
        case .Div_F:
            valid_type = base.kind == .Float
        case .Div_S, .Rem_S, .Shr_S:
            valid_type = base.kind == .Int && base.signed
        case .Div_U, .Rem_U, .Shr_U:
            valid_type = base.kind == .Int && !base.signed
        case .And, .Or, .Xor, .Shl:
            valid_type = base.kind == .Int
        }
        if !valid_type {
            verror(v, "proc %s, b%d[%d]: %s does not accept type %s", p.name, bi, ii, op_names[instr.op], type_str(instr.type))
        }
        if !check_value(pv, instr.args[0], instr.type) || !check_value(pv, instr.args[1], instr.type) {
            verror(v, "proc %s, b%d[%d]: %s operand type does not match %s", p.name, bi, ii, op_names[instr.op], type_str(instr.type))
        }

    case .Neg, .Not:
        if !expect_args(pv, bi, ii, instr, 1) || !expect_type(pv, bi, ii, instr) {
            return
        }
        base       := int_base(instr.type)
        valid_type := instr.op == .Neg ? (base.kind == .Int || base.kind == .Float) : (base.kind == .Int || base.kind == .Bool)
        if !valid_type {
            verror(v, "proc %s, b%d[%d]: %s does not accept type %s", p.name, bi, ii, op_names[instr.op], type_str(instr.type))
        }
        if !check_value(pv, instr.args[0], instr.type) {
            verror(v, "proc %s, b%d[%d]: %s operand type does not match %s", p.name, bi, ii, op_names[instr.op], type_str(instr.type))
        }

    case .Cmp:
        if !expect_args(pv, bi, ii, instr, 2) || !expect_type(pv, bi, ii, instr) {
            return
        }
        base       := int_base(instr.type)
        valid_type := false
        switch instr.cmp {
        case .Eq, .Ne:
            valid_type = base.kind == .Int || base.kind == .Float || base.kind == .Bool || base.kind == .Pointer || base.kind == .Proc || base.kind == .String
        case .Lt_S, .Le_S, .Gt_S, .Ge_S:
            valid_type = base.kind == .Int && base.signed
        case .Lt_U, .Le_U, .Gt_U, .Ge_U:
            valid_type = (base.kind == .Int && !base.signed) || base.kind == .String
        case .Lt_F, .Le_F, .Gt_F, .Ge_F:
            valid_type = base.kind == .Float
        }
        if !valid_type {
            verror(v, "proc %s, b%d[%d]: cmp %s does not accept type %s", p.name, bi, ii, cmp_names[instr.cmp], type_str(instr.type))
        }
        if !check_value(pv, instr.args[0], instr.type) || !check_value(pv, instr.args[1], instr.type) {
            verror(v, "proc %s, b%d[%d]: cmp operand type does not match %s", p.name, bi, ii, type_str(instr.type))
        }

    case .Trunc, .Zext, .Sext, .F_Trunc, .F_Ext, .S_To_F, .U_To_F, .F_To_S, .F_To_U, .Ptr_To_Int, .Int_To_Ptr, .Ptr_Cast:
        verify_conv(pv, bi, ii, instr)

    case .Load:
        if !expect_args(pv, bi, ii, instr, 1) || !expect_type(pv, bi, ii, instr) {
            return
        }
        pointee, is_addr := address_pointee(pv, instr.args[0])
        if !is_addr {
            verror(v, "proc %s, b%d[%d]: load operand is not an address", p.name, bi, ii)
        } else if types.underlying(pointee) != types.underlying(instr.type) {
            verror(v, "proc %s, b%d[%d]: load type %s does not match address type %s", p.name, bi, ii, type_str(instr.type), type_str(pointee))
        }

    case .Store:
        if !expect_args(pv, bi, ii, instr, 2) || !expect_type(pv, bi, ii, instr) {
            return
        }
        pointee, is_addr := address_pointee(pv, instr.args[0])
        if !is_addr {
            verror(v, "proc %s, b%d[%d]: store target is not an address", p.name, bi, ii)
        } else if types.underlying(pointee) != types.underlying(instr.type) {
            verror(v, "proc %s, b%d[%d]: store type %s does not match address type %s", p.name, bi, ii, type_str(instr.type), type_str(pointee))
        }
        if !check_value(pv, instr.args[1], instr.type) {
            verror(v, "proc %s, b%d[%d]: store value type does not match %s", p.name, bi, ii, type_str(instr.type))
        }

    case .Atomic_Load, .Atomic_Store, .Atomic_RMW, .Atomic_Cmpxchg:
        verify_atomic(pv, bi, ii, instr)

    case .Fence:
        if !expect_args(pv, bi, ii, instr, 0) {
            return
        }
        if instr.order == .Relaxed {
            verror(v, "proc %s, b%d[%d]: fence cannot be relaxed", p.name, bi, ii)
        }

    case .Cpu_Relax:
        expect_args(pv, bi, ii, instr, 0)

    case .Math_Sqrt, .Math_Floor, .Math_Ceil, .Math_Trunc, .Math_Round, .Math_Abs:
        if !expect_args(pv, bi, ii, instr, 1) || !expect_type(pv, bi, ii, instr) {
            return
        }
        if types.underlying(instr.type).kind != .Float {
            verror(v, "proc %s, b%d[%d]: %s expects a float type, got %s", p.name, bi, ii, op_names[instr.op], type_str(instr.type))
            return
        }
        if !check_value(pv, instr.args[0], instr.type) {
            verror(v, "proc %s, b%d[%d]: %s argument type does not match %s", p.name, bi, ii, op_names[instr.op], type_str(instr.type))
        }

    case .Syscall:
        if len(instr.args) < 1 || len(instr.args) > 7 {
            verror(v, "proc %s, b%d[%d]: syscall expects 1 to 7 operands, got %d", p.name, bi, ii, len(instr.args))
            return
        }
        if !types_compatible(instr.type, types.t_s64) {
            verror(v, "proc %s, b%d[%d]: syscall type must be s64, got %s", p.name, bi, ii, type_str(instr.type))
            return
        }
        for arg in instr.args {
            if !check_value(pv, arg, types.t_s64) {
                verror(v, "proc %s, b%d[%d]: syscall operand is not s64", p.name, bi, ii)
                return
            }
        }

    case .Math_Fma:
        if !expect_args(pv, bi, ii, instr, 3) || !expect_type(pv, bi, ii, instr) {
            return
        }
        if types.underlying(instr.type).kind != .Float {
            verror(v, "proc %s, b%d[%d]: math_fma expects a float type, got %s", p.name, bi, ii, type_str(instr.type))
            return
        }
        for arg in instr.args {
            if !check_value(pv, arg, instr.type) {
                verror(v, "proc %s, b%d[%d]: math_fma argument type does not match %s", p.name, bi, ii, type_str(instr.type))
            }
        }

    case .Field_Addr:
        if !expect_args(pv, bi, ii, instr, 1) || !expect_type(pv, bi, ii, instr) {
            return
        }
        base, is_addr := address_pointee(pv, instr.args[0])
        if !is_addr {
            verror(v, "proc %s, b%d[%d]: field_addr base is not an address", p.name, bi, ii)
            return
        }
        verify_field_type(pv, bi, ii, "field_addr", base, instr.index, instr.type)

    case .Index_Addr:
        if !expect_args(pv, bi, ii, instr, 2) || !expect_type(pv, bi, ii, instr) {
            return
        }
        base, is_addr := address_pointee(pv, instr.args[0])
        bu            := types.underlying(base)
        if !is_addr {
            verror(v, "proc %s, b%d[%d]: index_addr base is not an address", p.name, bi, ii)
        } else if bu != types.underlying(instr.type) && !(bu.kind == .Array && types.underlying(bu.elem) == types.underlying(instr.type)) {
            verror(v, "proc %s, b%d[%d]: index_addr type %s does not match base %s", p.name, bi, ii, type_str(instr.type), type_str(base))
        }
        if !check_value(pv, instr.args[1], types.t_s64) {
            verror(v, "proc %s, b%d[%d]: index_addr index must be 64-bit integer", p.name, bi, ii)
        }

    case .Extract:
        if !expect_args(pv, bi, ii, instr, 1) || !expect_type(pv, bi, ii, instr) {
            return
        }
        base, has_type := direct_value_type(pv, instr.args[0])
        if !has_type {
            verror(v, "proc %s, b%d[%d]: extract operand has no aggregate type", p.name, bi, ii)
            return
        }
        bu := types.underlying(base)
        #partial switch bu.kind {
        case .Tuple:
            if instr.index < 0 || instr.index >= len(bu.results) {
                verror(v, "proc %s, b%d[%d]: extract index %d out of range", p.name, bi, ii, instr.index)
            } else if bu.results[instr.index] != instr.type {
                verror(v, "proc %s, b%d[%d]: extract type %s does not match tuple element %s", p.name, bi, ii, type_str(instr.type), type_str(bu.results[instr.index]))
            }
        case .String, .Slice, .Dynamic_Array:
            verify_field_type(pv, bi, ii, "extract", bu, instr.index, instr.type)
        case:
            verror(v, "proc %s, b%d[%d]: cannot extract from %s", p.name, bi, ii, type_str(base))
        }

    case .Make_Tuple:
        if instr.type == nil || instr.type.kind != .Tuple {
            verror(v, "proc %s, b%d[%d]: make_tuple type must be a tuple", p.name, bi, ii)
            return
        }
        if len(instr.args) != len(instr.type.results) {
            verror(v, "proc %s, b%d[%d]: make_tuple has %d arguments, expected %d", p.name, bi, ii, len(instr.args), len(instr.type.results))
            return
        }
        for arg, ai in instr.args {
            if !check_value(pv, arg, instr.type.results[ai]) {
                verror(v, "proc %s, b%d[%d]: make_tuple element %d does not match %s", p.name, bi, ii, ai, type_str(instr.type.results[ai]))
            }
        }

    case .Call:
        if len(instr.args) < 1 {
            verror(v, "proc %s, b%d[%d]: call missing callee", p.name, bi, ii)
            return
        }
        pt_raw, has_type := direct_value_type(pv, instr.args[0])
        pt               := has_type ? types.underlying(pt_raw) : nil
        if !has_type || pt.kind != .Proc {
            verror(v, "proc %s, b%d[%d]: call callee is not a procedure", p.name, bi, ii)
            return
        }
        call_args := instr.args[1:]
        with_ctx  := has_context_param(v.m, pt)
        n_ref     := by_ref_result_count(pt)
        expected  := len(pt.params) + (with_ctx ? 1 : 0) + n_ref
        if pt.c_variadic && len(call_args) > expected {
            // C varargs: registers or procedures, so that each one has a type.
            for arg, ai in call_args[expected:] {
                if _, typed := direct_value_type(pv, arg); !typed {
                    verror(v, "proc %s, b%d[%d]: C variadic argument %d has no type", p.name, bi, ii, expected + ai)
                }
            }
            call_args = call_args[:expected]
        }
        if len(call_args) != expected {
            verror(v, "proc %s, b%d[%d]: call has %d arguments, expected %d", p.name, bi, ii, len(call_args), expected)
        } else {
            for arg, ai in call_args[:len(pt.params)] {
                if param_by_ref(pt, ai) {
                    pointee, is_addr := address_pointee(pv, arg)
                    if !is_addr || types.underlying(pointee) != types.underlying(pt.params[ai]) {
                        verror(v, "proc %s, b%d[%d]: call argument %d must be the address of %s", p.name, bi, ii, ai, type_str(pt.params[ai]))
                    }
                } else if !check_value(pv, arg, pt.params[ai]) {
                    verror(v, "proc %s, b%d[%d]: call argument %d does not match %s", p.name, bi, ii, ai, type_str(pt.params[ai]))
                }
            }
            if with_ctx && !check_value(pv, call_args[len(pt.params)], v.m.context_ptr) {
                verror(v, "proc %s, b%d[%d]: call context argument must have type %s", p.name, bi, ii, type_str(v.m.context_ptr))
            }
            ai := len(pt.params) + (with_ctx ? 1 : 0)
            for rt, ri in pt.results {
                if !result_by_ref(pt, ri) {
                    continue
                }
                pointee, is_addr := address_pointee(pv, call_args[ai])
                if !is_addr || types.underlying(pointee) != types.underlying(rt) {
                    verror(v, "proc %s, b%d[%d]: call result %d destination must be the address of %s", p.name, bi, ii, ri, type_str(rt))
                }
                ai += 1
            }
        }
        results := value_results(pt)
        switch len(results) {
        case 0:
            if instr.type != nil && instr.type != types.t_void {
                verror(v, "proc %s, b%d[%d]: void call has result type %s", p.name, bi, ii, type_str(instr.type))
            }
        case 1:
            if instr.type != results[0] {
                verror(v, "proc %s, b%d[%d]: call result type does not match %s", p.name, bi, ii, type_str(results[0]))
            }
        case:
            if instr.type == nil || instr.type.kind != .Tuple || len(instr.type.results) != len(results) {
                verror(v, "proc %s, b%d[%d]: multi-result call must have matching tuple type", p.name, bi, ii)
            } else {
                for rt, ri in results {
                    if instr.type.results[ri] != rt {
                        verror(v, "proc %s, b%d[%d]: call result %d does not match %s", p.name, bi, ii, ri, type_str(rt))
                    }
                }
            }
        }
        if instr.tail {
            verify_tail_call(v, p, bi, ii, pt)
        }

    case .Bounds_Check:
        if !expect_args(pv, bi, ii, instr, 2) || !expect_type(pv, bi, ii, instr) {
            return
        }
        if instr.type != types.t_s64 {
            verror(v, "proc %s, b%d[%d]: bounds_check type must be s64", p.name, bi, ii)
        }
        if !check_value(pv, instr.args[0], types.t_s64) || !check_value(pv, instr.args[1], types.t_s64) {
            verror(v, "proc %s, b%d[%d]: bounds_check operands must be 64-bit integers", p.name, bi, ii)
        }

    case .Slice_Bounds_Check:
        if (len(instr.args) != 2 && len(instr.args) != 3) || !expect_type(pv, bi, ii, instr) {
            if len(instr.args) != 2 && len(instr.args) != 3 {
                verror(v, "proc %s, b%d[%d]: slice_bounds_check expects 2 or 3 operands, got %d", p.name, bi, ii, len(instr.args))
            }
            return
        }
        if instr.type != types.t_s64 {
            verror(v, "proc %s, b%d[%d]: slice_bounds_check type must be s64", p.name, bi, ii)
        }
        for arg in instr.args {
            if !check_value(pv, arg, types.t_s64) {
                verror(v, "proc %s, b%d[%d]: slice_bounds_check operands must be 64-bit integers", p.name, bi, ii)
            }
        }

    case .Shift_Check:
        if !expect_args(pv, bi, ii, instr, 1) || !expect_type(pv, bi, ii, instr) {
            return
        }
        if int_base(instr.type).kind != .Int {
            verror(v, "proc %s, b%d[%d]: shift_check count type %s is not an integer", p.name, bi, ii, type_str(instr.type))
        }
        if !check_value(pv, instr.args[0], instr.type) {
            verror(v, "proc %s, b%d[%d]: shift_check operand does not match %s", p.name, bi, ii, type_str(instr.type))
        }
        switch instr.index {
        case 8, 16, 32, 64:
        case:
            verror(v, "proc %s, b%d[%d]: shift_check bit width %d is invalid", p.name, bi, ii, instr.index)
        }

    case .Compiler_Report:
        if len(instr.args) != 4 || !check_value(pv, instr.args[0], types.t_string) || !check_value(pv, instr.args[1], types.t_string) || !check_value(pv, instr.args[2], types.t_s64) || !check_value(pv, instr.args[3], types.t_s64) {
            verror(v, "proc %s, b%d[%d]: compiler_report expects message, file, line and column", p.name, bi, ii)
        }

    case .Code_Quote:
        if instr.index <= 0 || len(instr.args) == 0 {
            verror(v, "proc %s, b%d[%d]: code_quote needs a template and a result address", p.name, bi, ii)
        }
        for arg in instr.args {
            if _, ok := address_pointee(pv, arg); !ok {
                verror(v, "proc %s, b%d[%d]: code_quote operands must be addresses", p.name, bi, ii)
                break
            }
        }

    case .Compiler_Call:
        if instr.index <= int(Compiler_Proc.None) || instr.index > int(max(Compiler_Proc)) {
            verror(v, "proc %s, b%d[%d]: compiler_call has no #compiler procedure", p.name, bi, ii)
        }
        for arg in instr.args {
            if _, ok := address_pointee(pv, arg); !ok {
                verror(v, "proc %s, b%d[%d]: compiler_call operands must be addresses", p.name, bi, ii)
                break
            }
        }

    case .Br:
        expect_args(pv, bi, ii, instr, 0)

    case .Br_If:
        if !expect_args(pv, bi, ii, instr, 1) {
            return
        }
        if !check_value(pv, instr.args[0], types.t_bool) {
            verror(v, "proc %s, b%d[%d]: br_if condition must be bool", p.name, bi, ii)
        }

    case .Ret:
        results := value_results(p.type)
        if len(instr.args) != len(results) {
            verror(v, "proc %s, b%d[%d]: ret has %d values, expected %d", p.name, bi, ii, len(instr.args), len(results))
            return
        }
        for arg, ri in instr.args {
            if !check_value(pv, arg, results[ri]) {
                verror(v, "proc %s, b%d[%d]: ret value %d does not match %s", p.name, bi, ii, ri, type_str(results[ri]))
            }
        }

    case .Unreachable:
        expect_args(pv, bi, ii, instr, 0)
    }
}

// A tail call passes the by-reference results of p, and the block returns its value results.
@(private = "file")
verify_tail_call :: proc(v: ^Verifier, p: ^Proc, bi, ii: int, pt: ^types.Type) {
    instr := p.blocks[bi].instrs[ii]
    if p.type.c_call || pt.c_call || !same_abi_signature(pt, p.type) {
        verror(v, "proc %s, b%d[%d]: tail call of a procedure with another signature", p.name, bi, ii)
        return
    }
    ai := len(instr.args) - by_ref_result_count(pt)
    for _, k in pt.results {
        if !result_by_ref(pt, k) {
            continue
        }
        if r, is_reg := instr.args[ai].(Reg); !is_reg || r != result_param(v.m, p, k) {
            verror(v, "proc %s, b%d[%d]: tail call does not pass the result %d of the procedure", p.name, bi, ii, k)
        }
        ai += 1
    }
    rest := p.blocks[bi].instrs[ii + 1:]
    n    := len(value_results(pt, context.temp_allocator))
    if len(rest) == 0 || rest[len(rest) - 1].op != .Ret || len(rest[len(rest) - 1].args) != n {
        verror(v, "proc %s, b%d[%d]: a tail call must be followed by a return of its results", p.name, bi, ii)
        return
    }
    ret := rest[len(rest) - 1]
    if len(rest) - 1 != (n > 1 ? n : 0) {
        verror(v, "proc %s, b%d[%d]: only extracts of the results can follow a tail call", p.name, bi, ii)
        return
    }
    for x, i in rest[:len(rest) - 1] {
        ok := x.op == .Extract && x.index == i && len(x.args) == 1
        if ok {
            src, is_reg := x.args[0].(Reg)
            dst, is_dst := ret.args[i].(Reg)
            ok = is_reg && src == instr.dst && is_dst && dst == x.dst
        }
        if !ok {
            verror(v, "proc %s, b%d[%d]: only extracts of the results can follow a tail call", p.name, bi, ii)
            return
        }
    }
    if n == 1 {
        if r, is_reg := ret.args[0].(Reg); !is_reg || r != instr.dst {
            verror(v, "proc %s, b%d[%d]: a tail call must be followed by a return of its results", p.name, bi, ii)
        }
    }
}

@(private = "file")
verify_conv :: proc(pv: ^Proc_Verifier, bi, ii: int, instr: Instr) {
    v := pv.v
    p := pv.p
    if !expect_args(pv, bi, ii, instr, 1) || !expect_type(pv, bi, ii, instr) {
        return
    }
    to  := int_base(instr.type)
    arg := instr.args[0]

    #partial switch instr.op {
    case .Ptr_To_Int:
        if to.kind != .Int {
            verror(v, "proc %s, b%d[%d]: ptr_to_int target %s is not an integer", p.name, bi, ii, type_str(instr.type))
        }
        if !is_pointer_or_null(pv, arg) {
            verror(v, "proc %s, b%d[%d]: ptr_to_int operand is not a pointer", p.name, bi, ii)
        }
        return
    case .Ptr_Cast:
        if to.kind != .Pointer {
            verror(v, "proc %s, b%d[%d]: ptr_cast target %s is not a pointer", p.name, bi, ii, type_str(instr.type))
        }
        if !is_pointer_or_null(pv, arg) {
            verror(v, "proc %s, b%d[%d]: ptr_cast operand is not a pointer", p.name, bi, ii)
        }
        return
    case .Int_To_Ptr:
        if to.kind != .Pointer {
            verror(v, "proc %s, b%d[%d]: int_to_ptr target %s is not a pointer", p.name, bi, ii, type_str(instr.type))
        }
        if from, ok := direct_value_type(pv, arg); ok {
            if int_base(from).kind != .Int {
                verror(v, "proc %s, b%d[%d]: int_to_ptr operand %s is not an integer", p.name, bi, ii, type_str(from))
            }
        } else if _, is_int := arg.(Const_Int); !is_int {
            verror(v, "proc %s, b%d[%d]: int_to_ptr operand is not an integer", p.name, bi, ii)
        }
        return
    }

    from, has_type := direct_value_type(pv, arg)
    #partial switch instr.op {
    case .Trunc:
        if to.kind != .Int {
            verror(v, "proc %s, b%d[%d]: trunc target %s is not an integer", p.name, bi, ii, type_str(instr.type))
        }
        if has_type {
            fb := int_base(from)
            if fb.kind != .Int || to.size >= fb.size {
                verror(v, "proc %s, b%d[%d]: invalid trunc from %s to %s", p.name, bi, ii, type_str(from), type_str(instr.type))
            }
        } else if _, is_int := arg.(Const_Int); !is_int {
            verror(v, "proc %s, b%d[%d]: trunc operand is not an integer", p.name, bi, ii)
        }
    case .Zext, .Sext:
        if to.kind != .Int {
            verror(v, "proc %s, b%d[%d]: %s target %s is not an integer", p.name, bi, ii, op_names[instr.op], type_str(instr.type))
        }
        if has_type {
            fb := int_base(from)
            if fb.kind != .Int || to.size <= fb.size {
                verror(v, "proc %s, b%d[%d]: invalid %s from %s to %s", p.name, bi, ii, op_names[instr.op], type_str(from), type_str(instr.type))
            }
        } else if _, is_int := arg.(Const_Int); !is_int {
            verror(v, "proc %s, b%d[%d]: %s operand is not an integer", p.name, bi, ii, op_names[instr.op])
        }
    case .F_Trunc:
        if to.kind != .Float {
            verror(v, "proc %s, b%d[%d]: f_trunc target %s is not a float", p.name, bi, ii, type_str(instr.type))
        }
        if has_type {
            fb := types.underlying(from)
            if fb.kind != .Float || to.size >= fb.size {
                verror(v, "proc %s, b%d[%d]: invalid f_trunc from %s to %s", p.name, bi, ii, type_str(from), type_str(instr.type))
            }
        } else if _, is_float := arg.(Const_Float); !is_float {
            verror(v, "proc %s, b%d[%d]: f_trunc operand is not a float", p.name, bi, ii)
        }
    case .F_Ext:
        if to.kind != .Float {
            verror(v, "proc %s, b%d[%d]: f_ext target %s is not a float", p.name, bi, ii, type_str(instr.type))
        }
        if has_type {
            fb := types.underlying(from)
            if fb.kind != .Float || to.size <= fb.size {
                verror(v, "proc %s, b%d[%d]: invalid f_ext from %s to %s", p.name, bi, ii, type_str(from), type_str(instr.type))
            }
        } else if _, is_float := arg.(Const_Float); !is_float {
            verror(v, "proc %s, b%d[%d]: f_ext operand is not a float", p.name, bi, ii)
        }
    case .S_To_F, .U_To_F:
        if to.kind != .Float {
            verror(v, "proc %s, b%d[%d]: %s target %s is not a float", p.name, bi, ii, op_names[instr.op], type_str(instr.type))
        }
        if has_type {
            if int_base(from).kind != .Int {
                verror(v, "proc %s, b%d[%d]: %s operand %s is not an integer", p.name, bi, ii, op_names[instr.op], type_str(from))
            }
        } else if _, is_int := arg.(Const_Int); !is_int {
            verror(v, "proc %s, b%d[%d]: %s operand is not an integer", p.name, bi, ii, op_names[instr.op])
        }
    case .F_To_S, .F_To_U:
        if to.kind != .Int {
            verror(v, "proc %s, b%d[%d]: %s target %s is not an integer", p.name, bi, ii, op_names[instr.op], type_str(instr.type))
        }
        if has_type {
            if types.underlying(from).kind != .Float {
                verror(v, "proc %s, b%d[%d]: %s operand %s is not a float", p.name, bi, ii, op_names[instr.op], type_str(from))
            }
        } else if _, is_float := arg.(Const_Float); !is_float {
            verror(v, "proc %s, b%d[%d]: %s operand is not a float", p.name, bi, ii, op_names[instr.op])
        }
    }
}

@(private = "file")
verify_field_type :: proc(pv: ^Proc_Verifier, bi, ii: int, op_name: string, base: ^types.Type, index: int, field_type: ^types.Type) {
    v  := pv.v
    p  := pv.p
    bu := types.underlying(base)
    #partial switch bu.kind {
    case .Struct, .Union:
        if index < 0 || index >= len(bu.fields) {
            verror(v, "proc %s, b%d[%d]: %s index %d out of range for %s", p.name, bi, ii, op_name, index, type_str(base))
        } else if bu.fields[index].type != field_type {
            verror(v, "proc %s, b%d[%d]: %s type %s does not match field %s", p.name, bi, ii, op_name, type_str(field_type), type_str(bu.fields[index].type))
        }
    case .String:
        switch index {
        case 0:
            if field_type.kind != .Pointer || field_type.elem != types.t_u8 {
                verror(v, "proc %s, b%d[%d]: %s string.data must have type *u8", p.name, bi, ii, op_name)
            }
        case 1:
            if field_type != types.t_s64 {
                verror(v, "proc %s, b%d[%d]: %s string.count must have type s64", p.name, bi, ii, op_name)
            }
        case:
            verror(v, "proc %s, b%d[%d]: %s string index %d out of range", p.name, bi, ii, op_name, index)
        }
    case .Slice:
        switch index {
        case 0:
            if field_type.kind != .Pointer || field_type.elem != bu.elem {
                verror(v, "proc %s, b%d[%d]: %s slice.data does not match element pointer", p.name, bi, ii, op_name)
            }
        case 1:
            if field_type != types.t_s64 {
                verror(v, "proc %s, b%d[%d]: %s slice.count must have type s64", p.name, bi, ii, op_name)
            }
        case:
            verror(v, "proc %s, b%d[%d]: %s slice index %d out of range", p.name, bi, ii, op_name, index)
        }
    case .Dynamic_Array:
        switch index {
        case 0:
            if field_type.kind != .Pointer || field_type.elem != bu.elem {
                verror(v, "proc %s, b%d[%d]: %s dynamic array.data does not match element pointer", p.name, bi, ii, op_name)
            }
        case 1, 2:
            if field_type != types.t_s64 {
                verror(v, "proc %s, b%d[%d]: %s dynamic array field %d must have type s64", p.name, bi, ii, op_name, index)
            }
        case 3:
            if types.underlying(field_type).kind != .Struct || field_type.size != 16 {
                verror(v, "proc %s, b%d[%d]: %s dynamic array.allocator must be a 16 byte struct", p.name, bi, ii, op_name)
            }
        case:
            verror(v, "proc %s, b%d[%d]: %s dynamic array index %d out of range", p.name, bi, ii, op_name, index)
        }
    case:
        verror(v, "proc %s, b%d[%d]: %s base %s has no fields", p.name, bi, ii, op_name, type_str(base))
    }
}

@(private = "file")
verify_atomic :: proc(pv: ^Proc_Verifier, bi, ii: int, instr: Instr) {
    v    := pv.v
    p    := pv.p
    name := op_names[instr.op]
    n    := 2
    #partial switch instr.op {
    case .Atomic_Load:
        n = 1
    case .Atomic_Cmpxchg:
        n = 3
    }
    if !expect_args(pv, bi, ii, instr, n) || !expect_type(pv, bi, ii, instr) {
        return
    }
    t := instr.type
    if instr.op == .Atomic_Cmpxchg {
        if t.kind != .Tuple || len(t.results) != 2 || types.underlying(t.results[1]).kind != .Bool {
            verror(v, "proc %s, b%d[%d]: %s type must be a tuple {T, bool}", p.name, bi, ii, name)
            return
        }
        t = t.results[0]
    }
    base := int_base(t)
    #partial switch base.kind {
    case .Int, .Bool, .Pointer, .Float:
    case:
        verror(v, "proc %s, b%d[%d]: %s does not accept type %s", p.name, bi, ii, name, type_str(t))
        return
    }
    pointee, is_addr := address_pointee(pv, instr.args[0])
    if !is_addr {
        verror(v, "proc %s, b%d[%d]: %s operand is not an address", p.name, bi, ii, name)
    } else if types.underlying(pointee) != types.underlying(t) {
        verror(v, "proc %s, b%d[%d]: %s type %s does not match address type %s", p.name, bi, ii, name, type_str(t), type_str(pointee))
    }

    #partial switch instr.op {
    case .Atomic_Load:
        if instr.order == .Release || instr.order == .Acq_Rel {
            verror(v, "proc %s, b%d[%d]: %s cannot have order %s", p.name, bi, ii, name, order_names[instr.order])
        }
    case .Atomic_Store:
        if instr.order == .Acquire || instr.order == .Acq_Rel {
            verror(v, "proc %s, b%d[%d]: %s cannot have order %s", p.name, bi, ii, name, order_names[instr.order])
        }
        if !check_value(pv, instr.args[1], t) {
            verror(v, "proc %s, b%d[%d]: %s value type does not match %s", p.name, bi, ii, name, type_str(t))
        }
    case .Atomic_RMW:
        if instr.index < 0 || instr.index > int(max(Atomic_Op)) {
            verror(v, "proc %s, b%d[%d]: %s has no operation %d", p.name, bi, ii, name, instr.index)
            return
        }
        aop   := Atomic_Op(instr.index)
        ok    := true
        arg_t := t
        #partial switch aop {
        case .Xchg:
        case .Add, .Sub:
            ok = base.kind == .Int || base.kind == .Float || base.kind == .Pointer
            if base.kind == .Pointer {
                arg_t = types.t_s64
            }
        case .Min, .Max:
            ok = base.kind == .Int || base.kind == .Float || base.kind == .Pointer
        case .And, .Or, .Xor, .Nand:
            ok = base.kind == .Int
        case .Inc_Wrap, .Dec_Wrap:
            ok = base.kind == .Int && !base.signed
        }
        if !ok {
            verror(v, "proc %s, b%d[%d]: %s %s does not accept type %s", p.name, bi, ii, name, atomic_op_names[aop], type_str(t))
        }
        if !check_value(pv, instr.args[1], arg_t) {
            verror(v, "proc %s, b%d[%d]: %s operand type does not match %s", p.name, bi, ii, name, type_str(arg_t))
        }
    case .Atomic_Cmpxchg:
        fail := instr.index & 0xFF
        if fail > int(max(Memory_Order)) || Memory_Order(fail) == .Release || Memory_Order(fail) == .Acq_Rel {
            verror(v, "proc %s, b%d[%d]: %s has an invalid failure order", p.name, bi, ii, name)
        }
        if !check_value(pv, instr.args[1], t) || !check_value(pv, instr.args[2], t) {
            verror(v, "proc %s, b%d[%d]: %s operand type does not match %s", p.name, bi, ii, name, type_str(t))
        }
    }
}

@(private = "file")
expect_args :: proc(pv: ^Proc_Verifier, bi, ii: int, instr: Instr, n: int) -> bool {
    if len(instr.args) != n {
        verror(pv.v, "proc %s, b%d[%d]: %s expects %d operand(s), got %d", pv.p.name, bi, ii, op_names[instr.op], n, len(instr.args))
        return false
    }
    return true
}

@(private = "file")
expect_type :: proc(pv: ^Proc_Verifier, bi, ii: int, instr: Instr) -> bool {
    if instr.type == nil || instr.type.kind == .Void || instr.type.kind == .Invalid {
        verror(pv.v, "proc %s, b%d[%d]: %s has invalid type", pv.p.name, bi, ii, op_names[instr.op])
        return false
    }
    return true
}

@(private = "file")
int_base :: proc(t: ^types.Type) -> ^types.Type {
    u := types.underlying(t)
    if u.kind == .Enum {
        return u.elem
    }
    if u.kind == .Relative_Ptr {
        return u.offset_type
    }
    return u
}

@(private = "file")
is_addr_reg :: proc(pv: ^Proc_Verifier, r: Reg) -> bool {
    if int(r) < param_count(pv.v.m, pv.p) {
        return is_addr_param(pv.v.m, pv.p, r)
    }
    op := pv.def_op[r]
    return op == .Field_Addr || op == .Index_Addr
}

// Pointed-to type when val is an address (Slot, Global, Field_Addr/Index_Addr reg, or pointer reg).
@(private = "file")
address_pointee :: proc(pv: ^Proc_Verifier, val: Value) -> (^types.Type, bool) {
    #partial switch x in val {
    case Slot:
        return pv.p.slots[x].type, true
    case Global:
        return pv.v.m.globals[x].type, true
    case Reg:
        t := pv.p.reg_types[x]
        if is_addr_reg(pv, x) {
            return t, true
        }
        if t != nil {
            tu := types.underlying(t)
            if tu.kind == .Pointer {
                return tu.elem, true
            }
        }
    }
    return nil, false
}

// Concrete value type for non-address registers, Proc_Ref and String_Ref.
@(private = "file")
direct_value_type :: proc(pv: ^Proc_Verifier, val: Value) -> (^types.Type, bool) {
    #partial switch x in val {
    case Reg:
        if is_addr_reg(pv, x) {
            return nil, false
        }
        t := pv.p.reg_types[x]
        return t, t != nil
    case Proc_Ref:
        t := pv.v.m.procs[x].type
        return t, t != nil
    case String_Ref:
        return types.t_string, true
    }
    return nil, false
}

@(private = "file")
is_pointer_or_null :: proc(pv: ^Proc_Verifier, val: Value) -> bool {
    if _, ok := address_pointee(pv, val); ok {
        return true
    }
    if c, ok := val.(Const_Int); ok && c.value == 0 {
        return true
    }
    return false
}

// True when val is a valid operand of the expected type.
@(private = "file")
check_value :: proc(pv: ^Proc_Verifier, val: Value, expected: ^types.Type) -> bool {
    eu := types.underlying(expected)
    switch x in val {
    case Const_Int:
        #partial switch eu.kind {
        case .Int, .Enum, .Relative_Ptr, .Pointer:
            return true
        case .Bool:
            return x.value == 0 || x.value == 1
        case .Proc:
            return x.value == 0
        }
        return false
    case Const_Float:
        return eu.kind == .Float
    case Zero:
        return eu.kind != .Void && eu.kind != .Invalid && eu.kind != .Tuple
    case Slot:
        return pointer_matches(pv.p.slots[x].type, expected)
    case Global:
        return pointer_matches(pv.v.m.globals[x].type, expected)
    case Proc_Ref:
        return pv.v.m.procs[x].type == eu
    case String_Ref:
        return eu == types.t_string
    case Agg_Ref:
        return int(x) < len(pv.v.m.aggregates) && types.underlying(pv.v.m.aggregates[x].type) == eu
    case Reg:
        t := pv.p.reg_types[x]
        if is_addr_reg(pv, x) {
            return pointer_matches(t, expected)
        }
        return types_compatible(t, expected)
    }
    return false
}

// True when an address of pointee can be used as a value of expected pointer type.
@(private = "file")
pointer_matches :: proc(pointee, expected: ^types.Type) -> bool {
    eu := types.underlying(expected)
    if eu.kind != .Pointer {
        return false
    }
    pu  := types.underlying(pointee)
    eeu := types.underlying(eu.elem)
    if pu == eeu || eeu.kind == .Void {
        return true
    }
    // Array address decays to element pointer (a.data).
    if pu.kind == .Array && types.underlying(pu.elem) == eeu {
        return true
    }
    // Struct with leading `using` field matches pointer to that base struct (e.g., *Type_Info_Integer -> *Type_Info).
    if pu.kind == .Struct && len(pu.fields) > 0 && pu.fields[0].is_using && types.underlying(pu.fields[0].type) == eeu {
        return true
    }
    return false
}

@(private = "file")
types_compatible :: proc(actual, expected: ^types.Type) -> bool {
    if actual == expected {
        return true
    }
    if actual == nil || expected == nil {
        return false
    }
    au := types.underlying(actual)
    eu := types.underlying(expected)
    if au == eu {
        return true
    }
    // Same-width integers and enums share one representation without a conversion op.
    a := int_base(au)
    b := int_base(eu)
    if a.kind == .Int && b.kind == .Int && a.size == b.size {
        return true
    }
    // Pointer to array decays to element pointer (p.*.data).
    if au.kind == .Pointer && eu.kind == .Pointer {
        aeu := types.underlying(au.elem)
        if aeu.kind == .Array && types.underlying(aeu.elem) == types.underlying(eu.elem) {
            return true
        }
    }
    return false
}

@(private = "file")
type_str :: proc(t: ^types.Type) -> string {
    if t == nil {
        return "<nil>"
    }
    return types.to_string(t, context.temp_allocator)
}
