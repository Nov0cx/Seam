// Lowered IR verifier: checks blocks and terminators, register definitions and dominance, operand
// types, calls and returns against their signatures, and the memory of slots and globals.
package lir

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"

@(private = "file")
MAX_VERIFY_ERRORS :: 20

@(private = "file")
Verifier :: struct {
    m:         ^Module,
    allocator: mem.Allocator,
    errors:    strings.Builder,
    err_count: int,
    // The current procedure.
    p:         ^Proc,
    def_block: []int, // -1: not defined; -2: a parameter
    def_index: []int,
    rpo_index: []int, // -1: not reachable
    idom:      []int,
}

// Verifies a module. Returns ok == true when valid, else the errors, allocated in allocator.
verify :: proc(m: ^Module, allocator := context.allocator) -> (err: string, ok: bool) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
    v := Verifier{
        m         = m,
        allocator = allocator,
    }
    for g, i in m.globals {
        verify_global(&v, i, g)
    }
    for sig, i in m.sigs {
        for param, k in sig.params {
            check_type(&v, param.type, "sig %d param %d", i, k)
        }
        for t, k in sig.results {
            check_type(&v, t, "sig %d result %d", i, k)
        }
    }
    for p in m.procs {
        if int(p.sig) >= len(m.sigs) {
            verror(&v, "proc %s: no signature %d", p.name, p.sig)
            continue
        }
        if (p.linkage == .Foreign) != (len(p.blocks) == 0) {
            verror(&v, "proc %s: a foreign procedure has no blocks, a definition has blocks", p.name)
            continue
        }
        if p.linkage != .Foreign {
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
check_type :: proc(v: ^Verifier, t: Type, format: string, args: ..any) {
    ok: bool
    switch t.kind {
    case .Int:
        ok = t.bits >= 8 && t.bits <= 64 && t.bits % 8 == 0
    case .Float:
        ok = t.bits == 32 || t.bits == 64
    case .Ptr, .F32x2:
        ok = t.bits == 64
    }
    if !ok {
        verror(v, "%s: invalid type %v", fmt.tprintf(format, ..args), t)
    }
}

@(private = "file")
is_pow2 :: proc(x: int) -> bool {
    return x > 0 && x & (x - 1) == 0
}

@(private = "file")
verify_global :: proc(v: ^Verifier, i: int, g: Global_Info) {
    if g.size < 0 || !is_pow2(g.align) {
        verror(v, "global g%d: size %d align %d", i, g.size, g.align)
    }
    if g.bytes != nil && len(g.bytes) != g.size {
        verror(v, "global g%d: %d bytes for size %d", i, len(g.bytes), g.size)
    }
    end := 0
    for r in g.relocs {
        if r.offset < end || r.offset + 8 > g.size {
            verror(v, "global g%d: relocation at %d is outside the global or overlaps another", i, r.offset)
        }
        end = r.offset + 8
        #partial switch x in r.target {
        case Global:
            if int(x) >= len(v.m.globals) {
                verror(v, "global g%d: relocation to g%d that does not exist", i, x)
            }
        case Proc_Ref:
            if int(x) >= len(v.m.procs) {
                verror(v, "global g%d: relocation to a procedure that does not exist", i)
            }
        case:
            verror(v, "global g%d: relocation to %v", i, r.target)
        }
    }
}

@(private = "file")
verify_proc :: proc(v: ^Verifier, p: ^Proc) {
    v.p = p
    sig := v.m.sigs[p.sig]
    if len(p.reg_types) < len(sig.params) {
        verror(v, "proc %s: fewer registers than parameters", p.name)
        return
    }
    for param, i in sig.params {
        if p.reg_types[i] != param.type {
            verror(v, "proc %s: parameter register r%d has type %v, the signature %v", p.name, i, p.reg_types[i], param.type)
        }
    }
    scopes_ok := true
    for s, i in p.scopes {
        if int(s.parent) < 0 || int(s.parent) > i {
            verror(v, "proc %s: the parent of scope %d is not an earlier scope", p.name, i + 1)
            scopes_ok = false
        }
        if s.inlined != nil {
            if s.inlined.type == nil || s.inlined.type.kind != .Proc {
                verror(v, "proc %s: inline scope %d has invalid callee type", p.name, i + 1)
                scopes_ok = false
            }
            if s.inlined.has_callee && (int(s.inlined.callee) >= len(v.m.procs) || v.m.procs[s.inlined.callee].linkage == .Foreign) {
                verror(v, "proc %s: inline scope %d has invalid callee %d", p.name, i + 1, s.inlined.callee)
            }
        }
    }
    for s, i in p.slots {
        if s.size < 1 || !is_pow2(s.align) {
            verror(v, "proc %s: slot s%d has size %d align %d", p.name, i, s.size, s.align)
        }
        if s.var.type != nil {
            if int(s.var.scope) < 0 || int(s.var.scope) > len(p.scopes) {
                verror(v, "proc %s: slot s%d has invalid scope %d", p.name, i, int(s.var.scope))
            } else if scopes_ok && s.var.arg > 0 {
                if pt := scope_proc_type(p, s.var.scope); pt != nil && s.var.arg > len(pt.params) {
                    verror(v, "proc %s: slot s%d has invalid parameter number %d", p.name, i, s.var.arg)
                }
            }
        }
    }
    for dv, i in p.debug_vars {
        if dv.var.type == nil || dv.var.type.kind == .Void || dv.var.type.kind == .Invalid {
            verror(v, "proc %s: debug variable %d (%s) has invalid type", p.name, i, dv.var.name)
        }
        if int(dv.var.scope) < 0 || int(dv.var.scope) > len(p.scopes) {
            verror(v, "proc %s: debug variable %d (%s) has invalid scope %d", p.name, i, dv.var.name, int(dv.var.scope))
        }
        if int(dv.slot) >= len(p.slots) {
            verror(v, "proc %s: debug variable %d (%s) base slot s%d out of range", p.name, i, dv.var.name, dv.slot)
        }
    }

    // Blocks end with one terminator; branch targets exist and are not the entry block.
    term_ok := true
    for block, bi in p.blocks {
        if len(block.instrs) == 0 {
            verror(v, "proc %s b%d: empty block", p.name, bi)
            term_ok = false
            continue
        }
        for instr, ii in block.instrs {
            last := ii == len(block.instrs) - 1
            if is_terminator(instr.op) != last {
                verror(v, "proc %s b%d: %s at %d", p.name, bi, last ? "the block ends without a terminator" : "a terminator before the end", ii)
                term_ok = false
            }
            if instr.op == .Br || instr.op == .Br_If {
                for target in ([2]Block_Id{instr.then_block, instr.op == .Br_If ? instr.else_block : instr.then_block}) {
                    if target == 0 || int(target) >= len(p.blocks) {
                        verror(v, "proc %s b%d: branch to b%d", p.name, bi, target)
                        term_ok = false
                    }
                }
            }
        }
    }
    if !term_ok {
        return
    }

    // Each register has one definition.
    n := len(p.reg_types)
    v.def_block = make([]int, n, context.temp_allocator)
    v.def_index = make([]int, n, context.temp_allocator)
    for i in 0 ..< n {
        v.def_block[i] = i < len(sig.params) ? -2 : -1
    }
    for block, bi in p.blocks {
        for instr, ii in block.instrs {
            for k in 0 ..< int(instr.n_dst) {
                r := int(instr.dst) + k
                if r >= n || v.def_block[r] != -1 {
                    verror(v, "proc %s b%d: r%d is defined more than once or has no type", p.name, bi, r)
                    continue
                }
                v.def_block[r] = bi
                v.def_index[r] = ii
            }
        }
    }
    compute_dominators(v)
    for block, bi in p.blocks {
        for instr, ii in block.instrs {
            verify_instr(v, bi, ii, instr)
        }
    }
}

// Cooper-Harvey-Kennedy iterative dominators over the blocks that the entry block reaches.
@(private = "file")
compute_dominators :: proc(v: ^Verifier) {
    p := v.p
    n := len(p.blocks)
    v.rpo_index = make([]int, n, context.temp_allocator)
    for &x in v.rpo_index {
        x = -1
    }
    Frame :: struct {
        block, next: int,
    }
    visited := make([]bool, n, context.temp_allocator)
    post    := make([dynamic]int, 0, n, context.temp_allocator)
    stack   := make([dynamic]Frame, 0, n, context.temp_allocator)
    visited[0] = true
    append(&stack, Frame{0, 0})
    for len(stack) > 0 {
        top      := &stack[len(stack) - 1]
        succs, k := successors(p, top.block)
        if top.next < k {
            s := succs[top.next]
            top.next += 1
            if !visited[s] {
                visited[s] = true
                append(&stack, Frame{s, 0})
            }
            continue
        }
        append(&post, top.block)
        pop(&stack)
    }
    rpo := make([]int, len(post), context.temp_allocator)
    for b, i in post {
        rpo[len(post) - 1 - i] = b
        v.rpo_index[b] = len(post) - 1 - i
    }
    preds := make([][dynamic]int, n, context.temp_allocator)
    for &list in preds {
        list.allocator = context.temp_allocator
    }
    for b in rpo {
        succs, k := successors(p, b)
        for s in succs[:k] {
            append(&preds[s], b)
        }
    }
    v.idom = make([]int, n, context.temp_allocator)
    for &x in v.idom {
        x = -1
    }
    v.idom[0] = 0
    for changed := true; changed; {
        changed = false
        for b in rpo[1:] {
            new_idom := -1
            for pred in preds[b] {
                if v.idom[pred] == -1 {
                    continue
                }
                if new_idom == -1 {
                    new_idom = pred
                    continue
                }
                f1, f2 := pred, new_idom
                for f1 != f2 {
                    for v.rpo_index[f1] > v.rpo_index[f2] {
                        f1 = v.idom[f1]
                    }
                    for v.rpo_index[f2] > v.rpo_index[f1] {
                        f2 = v.idom[f2]
                    }
                }
                new_idom = f1
            }
            if v.idom[b] != new_idom {
                v.idom[b] = new_idom
                changed = true
            }
        }
    }
}

// The blocks that block b branches to: n of them in s.
successors :: proc(p: ^Proc, b: int) -> (s: [2]int, n: int) {
    instrs := p.blocks[b].instrs
    last   := instrs[len(instrs) - 1]
    #partial switch last.op {
    case .Br:
        return {int(last.then_block), 0}, 1
    case .Br_If:
        return {int(last.then_block), int(last.else_block)}, last.then_block == last.else_block ? 1 : 2
    }
    return {}, 0
}

// True when block a dominates block b. Every block dominates an unreachable block.
@(private = "file")
dominates :: proc(v: ^Verifier, a, b: int) -> bool {
    if v.rpo_index[b] == -1 {
        return true
    }
    if v.rpo_index[a] == -1 {
        return false
    }
    for cur := b; cur != a; cur = v.idom[cur] {
        if cur == 0 {
            return false
        }
    }
    return true
}

@(private = "file")
verify_instr :: proc(v: ^Verifier, bi, ii: int, instr: Instr) {
    p   := v.p
    m   := v.m
    loc := fmt.tprintf("proc %s b%d #%d %s", p.name, bi, ii, op_names[instr.op])

    // Register operands are defined, and their definitions dominate the use.
    for a in instr.args {
        r, is_reg := a.(Reg)
        if !is_reg {
            continue
        }
        if int(r) >= len(p.reg_types) || v.def_block[r] == -1 {
            verror(v, "%s: r%d is not defined", loc, r)
            continue
        }
        db := v.def_block[r]
        if db == -2 {
            continue
        }
        if db == bi ? v.def_index[r] >= ii : !dominates(v, db, bi) {
            verror(v, "%s: the definition of r%d does not dominate the use", loc, r)
        }
    }
    for a in instr.args {
        switch x in a {
        case Slot:
            if int(x) >= len(p.slots) {
                verror(v, "%s: s%d does not exist", loc, x)
            }
        case Global:
            if int(x) >= len(m.globals) {
                verror(v, "%s: g%d does not exist", loc, x)
            }
        case Proc_Ref:
            if int(x) >= len(m.procs) {
                verror(v, "%s: a procedure that does not exist", loc)
            }
        case Reg, Const_Int, Const_Float:
        }
    }
    if instr.n_dst > 0 && instr.op != .Call {
        check_type(v, instr.type, loc)
    }

    // expect checks that operand i can have type t.
    expect      :: proc(v: ^Verifier, loc: string, instr: Instr, i: int, t: Type) {
        if i >= len(instr.args) {
            verror(v, "%s: missing operand %d", loc, i)
            return
        }
        ok: bool
        switch x in instr.args[i] {
        case Reg:
            ok = int(x) >= len(v.p.reg_types) || v.p.reg_types[x] == t
        case Const_Int:
            ok = t.kind == .Int || t.kind == .Ptr
        case Const_Float:
            ok = t.kind == .Float
        case Slot, Global, Proc_Ref:
            ok = t.kind == .Ptr
        }
        if !ok {
            verror(v, "%s: operand %d is not of type %v", loc, i, t)
        }
    }
    nargs       :: proc(v: ^Verifier, loc: string, instr: Instr, n: int) {
        if len(instr.args) != n {
            verror(v, "%s: %d operands, expected %d", loc, len(instr.args), n)
        }
    }
    check_align :: proc(v: ^Verifier, loc: string, instr: Instr) {
        if !is_pow2(int(instr.align)) {
            verror(v, "%s: alignment %d", loc, instr.align)
        }
    }

    t := instr.type
    switch instr.op {
    case .Add, .Sub, .Mul, .Neg:
        if t.kind != .Int && t.kind != .Float {
            verror(v, "%s: type %v", loc, t)
        }
        n := instr.op == .Neg ? 1 : 2
        nargs(v, loc, instr, n)
        for i in 0 ..< n {
            expect(v, loc, instr, i, t)
        }
    case .Div_S, .Div_U, .Rem_S, .Rem_U, .And, .Or, .Xor, .Shl, .Shr_S, .Shr_U:
        if t.kind != .Int {
            verror(v, "%s: type %v", loc, t)
        }
        nargs(v, loc, instr, 2)
        expect(v, loc, instr, 0, t)
        expect(v, loc, instr, 1, t)
    case .Div_F:
        if t.kind != .Float {
            verror(v, "%s: type %v", loc, t)
        }
        nargs(v, loc, instr, 2)
        expect(v, loc, instr, 0, t)
        expect(v, loc, instr, 1, t)
    case .Cmp:
        is_float := instr.cmp >= .Lt_F && instr.cmp <= .Ge_F
        if is_float && t.kind != .Float || !is_float && instr.cmp > .Ne && t.kind == .Float {
            verror(v, "%s: %s on %v", loc, cmp_names[instr.cmp], t)
        }
        nargs(v, loc, instr, 2)
        expect(v, loc, instr, 0, t)
        expect(v, loc, instr, 1, t)
    case .Select:
        nargs(v, loc, instr, 3)
        expect(v, loc, instr, 0, I8)
        expect(v, loc, instr, 1, t)
        expect(v, loc, instr, 2, t)
    case .Trunc, .Zext, .Sext, .F_Trunc, .F_Ext, .S_To_F, .U_To_F, .F_To_S, .F_To_U, .Ptr_To_Int, .Int_To_Ptr, .Bitcast:
        nargs(v, loc, instr, 1)
        expect(v, loc, instr, 0, instr.from)
        f := instr.from
        ok: bool
        #partial switch instr.op {
        case .Trunc:
            ok = f.kind == .Int && t.kind == .Int && t.bits < f.bits
        case .Zext, .Sext:
            ok = f.kind == .Int && t.kind == .Int && t.bits > f.bits
        case .F_Trunc:
            ok = f == F64 && t == F32
        case .F_Ext:
            ok = f == F32 && t == F64
        case .S_To_F, .U_To_F:
            ok = f.kind == .Int && t.kind == .Float
        case .F_To_S, .F_To_U:
            ok = f.kind == .Float && t.kind == .Int
        case .Ptr_To_Int:
            ok = f.kind == .Ptr && t.kind == .Int
        case .Int_To_Ptr:
            ok = f.kind == .Int && t.kind == .Ptr
        case .Bitcast:
            ok = f.kind != .Ptr && t.kind != .Ptr && f.kind != t.kind && f.bits == t.bits
        }
        if !ok {
            verror(v, "%s: from %v to %v", loc, f, t)
        }
    case .Load:
        nargs(v, loc, instr, 1)
        expect(v, loc, instr, 0, PTR)
        check_align(v, loc, instr)
    case .Store:
        check_type(v, t, loc)
        nargs(v, loc, instr, 2)
        expect(v, loc, instr, 0, PTR)
        expect(v, loc, instr, 1, t)
        check_align(v, loc, instr)
    case .Ptr_Add:
        if t != PTR || len(instr.args) < 1 || len(instr.args) > 2 {
            verror(v, "%s: a pointer of one or two operands", loc)
        }
        expect(v, loc, instr, 0, PTR)
        if len(instr.args) == 2 {
            expect(v, loc, instr, 1, I64)
        }
    case .Copy, .Fill:
        nargs(v, loc, instr, instr.op == .Copy ? 2 : 1)
        for i in 0 ..< len(instr.args) {
            expect(v, loc, instr, i, PTR)
        }
        if instr.size < 0 {
            verror(v, "%s: size %d", loc, instr.size)
        }
        check_align(v, loc, instr)
    case .Atomic_Load, .Atomic_Store, .Atomic_RMW, .Atomic_Cmpxchg:
        check_type(v, t, loc)
        if t.kind == .F32x2 || int(instr.align) != byte_size(t) {
            verror(v, "%s: type %v align %d", loc, t, instr.align)
        }
        expect(v, loc, instr, 0, PTR)
        #partial switch instr.op {
        case .Atomic_Load:
            nargs(v, loc, instr, 1)
        case .Atomic_Store:
            nargs(v, loc, instr, 2)
            expect(v, loc, instr, 1, t)
        case .Atomic_RMW:
            nargs(v, loc, instr, 2)
            expect(v, loc, instr, 1, t)
            float_op := instr.rmw >= .F_Add && instr.rmw <= .F_Max
            if float_op != (t.kind == .Float) && instr.rmw != .Xchg {
                verror(v, "%s: %s on %v", loc, rmw_names[instr.rmw], t)
            }
        case .Atomic_Cmpxchg:
            nargs(v, loc, instr, 3)
            expect(v, loc, instr, 1, t)
            expect(v, loc, instr, 2, t)
            if t.kind == .Float {
                verror(v, "%s: on %v", loc, t)
            }
        }
    case .Fence, .Cpu_Relax, .Unreachable, .Br:
        nargs(v, loc, instr, 0)
    case .Math_Sqrt, .Math_Floor, .Math_Ceil, .Math_Trunc, .Math_Round, .Math_Abs:
        nargs(v, loc, instr, 1)
        if instr.type.kind != .Float {
            verror(v, "%s: %s on %v", loc, op_names[instr.op], instr.type)
        }
        expect(v, loc, instr, 0, instr.type)
    case .Syscall:
        if len(instr.args) < 1 || len(instr.args) > 7 {
            verror(v, "%s: syscall with %d operands", loc, len(instr.args))
        }
        if instr.type != I64 {
            verror(v, "%s: syscall of %v", loc, instr.type)
        }
        for i in 0 ..< len(instr.args) {
            expect(v, loc, instr, i, I64)
        }
    case .Math_Fma:
        nargs(v, loc, instr, 3)
        if instr.type.kind != .Float {
            verror(v, "%s: math_fma on %v", loc, instr.type)
        }
        expect(v, loc, instr, 0, instr.type)
        expect(v, loc, instr, 1, instr.type)
        expect(v, loc, instr, 2, instr.type)
    case .Br_If:
        nargs(v, loc, instr, 1)
        expect(v, loc, instr, 0, I8)
    case .Call:
        if int(instr.sig) >= len(m.sigs) {
            verror(v, "%s: no signature %d", loc, instr.sig)
            return
        }
        sig := m.sigs[instr.sig]
        if len(instr.args) == 0 {
            verror(v, "%s: no callee", loc)
            return
        }
        expect(v, loc, instr, 0, PTR)
        if ref, is_ref := instr.args[0].(Proc_Ref); is_ref && int(ref) < len(m.procs) {
            callee := m.procs[ref]
            if !same_sig(m.sigs[callee.sig], sig) {
                verror(v, "%s: the signature is not the signature of %s", loc, callee.name)
            }
            if (.Cold_Call in instr.flags) != callee.cold_conv {
                verror(v, "%s: the convention is not the convention of %s", loc, callee.name)
            }
        }
        n := len(instr.args) - 1
        if n < len(sig.params) || n > len(sig.params) && !sig.variadic {
            verror(v, "%s: %d arguments for %d parameters", loc, n, len(sig.params))
            return
        }
        for param, i in sig.params {
            expect(v, loc, instr, i + 1, param.type)
        }
        if .Must_Tail in instr.flags {
            verify_tail_call(v, loc, bi, ii, instr, sig)
        }
    case .Ret:
        results := m.sigs[p.sig].results
        if len(instr.args) != len(results) {
            verror(v, "%s: %d values for %d results", loc, len(instr.args), len(results))
            return
        }
        for rt, i in results {
            expect(v, loc, instr, i, rt)
        }
    }
}

// A guaranteed tail call has the results of the caller, and a Ret of its results follows it.
@(private = "file")
verify_tail_call :: proc(v: ^Verifier, loc: string, bi, ii: int, instr: Instr, sig: Sig) {
    caller := v.m.sigs[v.p.sig]
    if len(caller.results) != len(sig.results) || caller.conv != sig.conv {
        verror(v, "%s: a tail call to a procedure with other results or another convention", loc)
        return
    }
    for t, i in sig.results {
        if t != caller.results[i] {
            verror(v, "%s: a tail call to a procedure with other results", loc)
            return
        }
    }
    instrs := v.p.blocks[bi].instrs
    if ii + 2 != len(instrs) || instrs[ii + 1].op != .Ret {
        verror(v, "%s: a Ret does not follow the tail call", loc)
        return
    }
    for a, k in instrs[ii + 1].args {
        if r, is_reg := a.(Reg); !is_reg || int(r) != int(instr.dst) + k {
            verror(v, "%s: the Ret after the tail call does not return its results", loc)
            return
        }
    }
}

// True when two signatures pass the same values in the same way.
same_sig :: proc(a, b: Sig) -> bool {
    if a.conv != b.conv || a.variadic != b.variadic || a.result_attrs != b.result_attrs || len(a.params) != len(b.params) || len(a.results) != len(b.results) {
        return false
    }
    for x, i in a.params {
        if x != b.params[i] {
            return false
        }
    }
    for x, i in a.results {
        if x != b.results[i] {
            return false
        }
    }
    return true
}
