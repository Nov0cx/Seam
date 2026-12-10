package codegen

import "core:fmt"

import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lir"
import "seam:compiler-bootstrap/types"

// The C layout of the results of a call with more than one result: offsets in result order.
@(private)
tuple_layout :: proc(results: []^types.Type, allocator := context.temp_allocator) -> (offsets: []int, size, align: int) {
    offsets = make([]int, len(results), allocator)
    align = 1
    for r, i in results {
        a := max(r.align, 1)
        size = (size + a - 1) / a * a
        offsets[i] = size
        size += r.size
        align = max(align, a)
    }
    size = (size + align - 1) / align * align
    return
}

// The offset of element or field i in a value of the aggregate type t.
@(private)
elem_offset :: proc(t: ^types.Type, i: int) -> int {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Tuple:
        offsets, _, _ := tuple_layout(u.results)
        return offsets[i]
    case .Struct:
        // A bitfield: the offset of its storage unit.
        return u.fields[i].offset
    case .Union:
        return 0
    case .Array:
        return i * u.elem.size
    }
    // String, slice and dynamic array: 8-byte fields.
    return i * 8
}

// The size and the alignment of a value in memory. A tuple has no size in the type table.
@(private)
mem_size_align :: proc(t: ^types.Type) -> (size, align: int) {
    u := types.underlying(t)
    if u.kind == .Tuple {
        _, size, align = tuple_layout(u.results)
        return
    }
    return t.size, max(t.align, 1)
}

// The C struct of the results of a #c_call procedure type with more than one result, which C passes
// as one value; else the result, or nil.
@(private)
c_result_type :: proc(pt: ^types.Type) -> ^types.Type {
    switch len(pt.results) {
    case 0:
        return nil
    case 1:
        return pt.results[0]
    }
    offsets, size, align := tuple_layout(pt.results)
    fields               := make([]types.Field, len(pt.results), context.temp_allocator)
    for r, i in pt.results {
        fields[i] = {name = fmt.tprintf("_%d", i), type = r, offset = offsets[i]}
    }
    s := new(types.Type, context.temp_allocator)
    s^ = {kind = .Struct, size = size, align = align, fields = fields, complete = true}
    return s
}

// The C convention of a #c_call procedure type. More than one result is one C struct.
@(private)
proc_c_abi :: proc(g: ^Gen, t: ^types.Type) -> ^C_Abi {
    pt := types.underlying(t)
    if abi, ok := g.c_abis[pt]; ok {
        return abi
    }
    one := pt
    if len(pt.results) > 1 {
        copy := new(types.Type, context.temp_allocator)
        copy^ = pt^
        copy.results = {c_result_type(pt)}
        one = copy
    }
    abi := new(C_Abi, context.temp_allocator)
    abi^ = c_abi(g.target, one, context.temp_allocator)
    g.c_abis[pt] = abi
    return abi
}

@(private)
proc_seam_abi :: proc(g: ^Gen, t: ^types.Type) -> ^Seam_Abi {
    pt := types.underlying(t)
    if abi, ok := g.seam_abis[pt]; ok {
        return abi
    }
    abi := new(Seam_Abi, context.temp_allocator)
    abi^ = seam_abi(pt, context.temp_allocator)
    g.seam_abis[pt] = abi
    return abi
}

@(private)
proc_sig :: proc(g: ^Gen, t: ^types.Type) -> lir.Sig_Ref {
    return types.underlying(t).c_call ? c_sig(g, t) : seam_sig(g, t)
}

@(private = "file")
ext_attrs :: proc(ext: Ext) -> lir.Param_Attrs {
    switch ext {
    case .None:
    case .Sign:
        return {.Signext}
    case .Zero:
        return {.Zeroext}
    }
    return {}
}

// The parameters and the result of a #c_call procedure type, as clang passes them.
@(private = "file")
c_sig :: proc(g: ^Gen, t: ^types.Type) -> lir.Sig_Ref {
    pt := types.underlying(t)
    if ref, ok := g.c_sigs[pt]; ok {
        return ref
    }
    abi    := proc_c_abi(g, pt)
    params := make([dynamic]lir.Param, context.temp_allocator)
    sig    := lir.Sig{conv = .C, variadic = pt.c_variadic}
    if rt := c_result_type(pt); rt != nil {
        switch abi.ret.kind {
        case .Direct:
            sig.results = {machine_type(rt)}
            sig.result_attrs = ext_attrs(abi.ret.ext)
        case .Coerce:
            sig.results = abi.ret.parts[:abi.ret.count]
        case .Indirect:
            append(&params, lir.Param{type = lir.PTR, attrs = {.Sret}, mem_size = rt.size, mem_align = abi.ret.align})
        case .Ignore:
        }
    }
    for p, i in pt.params {
        a := abi.params[i]
        switch a.kind {
        case .Ignore:
        case .Direct:
            append(&params, lir.Param{type = machine_type(p), attrs = ext_attrs(a.ext)})
        case .Coerce:
            for part in a.parts[:a.count] {
                append(&params, lir.Param{type = part})
            }
        case .Indirect:
            if a.byval {
                append(&params, lir.Param{type = lir.PTR, attrs = {.Byval}, mem_size = p.size, mem_align = a.align})
            } else {
                append(&params, lir.Param{type = lir.PTR})
            }
        }
    }
    sig.params = params[:]
    ref := lir.add_sig(g.out, sig)
    g.c_sigs[pt] = ref
    return ref
}

// The parameters and the results of a Seam procedure type: the by-reference result addresses, the
// parameters (a Coerce parameter as its parts) and the context.
@(private = "file")
seam_sig :: proc(g: ^Gen, t: ^types.Type) -> lir.Sig_Ref {
    pt := types.underlying(t)
    if ref, ok := g.seam_sigs[pt]; ok {
        return ref
    }
    abi    := proc_seam_abi(g, pt)
    params := make([dynamic]lir.Param, context.temp_allocator)
    for _, i in pt.results {
        if ir.result_by_ref(pt, i) {
            append(&params, lir.Param{type = lir.PTR, attrs = {.Noalias}})
        }
    }
    for p, i in pt.params {
        a := abi.params[i]
        switch {
        case a.kind == .Coerce:
            for part in a.parts[:a.count] {
                append(&params, lir.Param{type = part})
            }
        case a.kind == .Ignore:
        case ir.param_by_ref(pt, i):
            append(&params, lir.Param{type = lir.PTR, attrs = {.Readonly}})
        case:
            append(&params, lir.Param{type = machine_type(p)})
        }
    }
    if ir.has_context_param(g.m, pt) {
        append(&params, lir.Param{type = lir.PTR, attrs = {.Context}})
    }
    ref := lir.add_sig(g.out, {conv = .Seam, params = params[:], results = abi.ret})
    g.seam_sigs[pt] = ref
    return ref
}

// The names of the parameters of a Seam procedure: rN for a register of Seam IR, abi.pN.K for a part.
@(private)
seam_param_names :: proc(g: ^Gen, pt: ^types.Type) -> []string {
    abi     := proc_seam_abi(g, pt)
    has_ctx := ir.has_context_param(g.m, pt)
    names   := make([dynamic]string, g.allocator)
    r       := len(pt.params) + (has_ctx ? 1 : 0)
    for _, i in pt.results {
        if ir.result_by_ref(pt, i) {
            append(&names, name(g, "r%d", r))
            r += 1
        }
    }
    for _, i in pt.params {
        a := abi.params[i]
        switch a.kind {
        case .Coerce:
            for part in 0 ..< a.count {
                append(&names, name(g, "abi.p%d.%d", i, part))
            }
        case .Ignore:
        case .Direct, .Indirect:
            append(&names, name(g, "r%d", i))
        }
    }
    if has_ctx {
        append(&names, name(g, "r%d", len(pt.params)))
    }
    return names[:]
}

// Entry block code of a Seam procedure: the values of the parameter registers of Seam IR.
@(private)
bind_seam_params :: proc(g: ^Gen) {
    pt      := g.p.type
    abi     := proc_seam_abi(g, pt)
    has_ctx := ir.has_context_param(g.m, pt)
    g.lp.param_names = seam_param_names(g, pt)
    k := 0
    r := len(pt.params) + (has_ctx ? 1 : 0)
    for _, i in pt.results {
        if ir.result_by_ref(pt, i) {
            g.vals[r] = lir.param(k)
            r += 1
            k += 1
        }
    }
    for t, i in pt.params {
        a := abi.params[i]
        if a.kind == .Direct {
            g.vals[i] = lir.param(k)
            k += 1
            continue
        }
        // An aggregate parameter register is the address of the value.
        mem := mem_slot(g, t, name(g, "r%d", i))
        g.vals[i] = mem
        for part in 0 ..< a.count {
            dst := ptr_add(g, mem, part * 8)
            emit(g, {op = .Store, type = a.parts[part], args = {dst, lir.param(k)}, align = 8})
            k += 1
        }
    }
    if has_ctx {
        g.vals[len(pt.params)] = lir.param(k)
    }
}

// Entry block code of a #c_call procedure: the values of the parameter registers of Seam IR.
@(private)
bind_c_params :: proc(g: ^Gen) {
    pt    := g.p.type
    abi   := proc_c_abi(g, pt)
    names := make([dynamic]string, g.allocator)
    k     := 0
    if c_result_type(pt) != nil && abi.ret.kind == .Indirect {
        g.sret = lir.param(0)
        append(&names, "abi.sret")
        k = 1
    }
    for t, i in pt.params {
        a := abi.params[i]
        switch a.kind {
        case .Direct:
            g.vals[i] = lir.param(k)
            append(&names, name(g, "r%d", i))
            k += 1
        case .Coerce:
            tmp := mem_slot(g, t, "abi")
            for part in 0 ..< a.count {
                emit(g, {op = .Store, type = a.parts[part], args = {ptr_add(g, tmp, part * 8), lir.param(k)}, align = 8})
                append(&names, name(g, "abi.p%d.%d", i, part))
                k += 1
            }
            g.vals[i] = tmp
        case .Indirect:
            g.vals[i] = lir.param(k)
            append(&names, name(g, "abi.p%d", i))
            k += 1
        case .Ignore:
            g.vals[i] = mem_slot(g, t, "abi")
        }
    }
    g.lp.param_names = names[:]
}

// Loads the parts of the aggregate value v of type t.
@(private = "file")
load_parts :: proc(g: ^Gen, v: ir.Value, t: ^types.Type, a: Abi_Arg) -> (parts: [2]lir.Value) {
    base  := value_addr(g, v, t)
    align := u32(min(max(t.align, 1), 8))
    for k in 0 ..< a.count {
        parts[k] = emit(g, {op = .Load, type = a.parts[k], args = {ptr_add(g, base, k * 8)}, align = align})
    }
    return
}

// Stores the parts of a call result at the address dst.
@(private = "file")
store_parts :: proc(g: ^Gen, dst: lir.Value, first: lir.Reg, a: Abi_Arg, t: ^types.Type) {
    align := u32(min(max(t.align, 1), 8))
    for k in 0 ..< a.count {
        emit(g, {op = .Store, type = a.parts[k], args = {ptr_add(g, dst, k * 8), first + lir.Reg(k)}, align = align})
    }
}

@(private)
gen_call :: proc(g: ^Gen, instr: ir.Instr) {
    callee_type := types.underlying(value_type(g, instr.args[0]))
    if callee_type.c_call {
        gen_c_call(g, instr, callee_type)
    } else {
        gen_seam_call(g, instr, callee_type)
    }
}

// The callee of a call: a procedure of the module, called directly, or a procedure value.
@(private = "file")
callee_value :: proc(g: ^Gen, v: ir.Value) -> (callee: lir.Value, cold: bool) {
    if ref, is_ref := v.(ir.Proc_Ref); is_ref {
        lref := g.procs[ref]
        return lref, g.out.procs[lref].cold_conv
    }
    return val(g, v, nil), false
}

@(private = "file")
gen_seam_call :: proc(g: ^Gen, instr: ir.Instr, pt: ^types.Type) {
    abi   := proc_seam_abi(g, pt)
    sig   := seam_sig(g, pt)
    args  := instr.args[1:]
    n_ref := ir.by_ref_result_count(pt)

    callee, cold := callee_value(g, instr.args[0])
    out          := make([dynamic]lir.Value, context.temp_allocator)
    append(&out, callee)
    // The destinations of the by-reference results are the last arguments of Seam IR and the first parts.
    for dst in args[len(args) - n_ref:] {
        append(&out, addr(g, dst))
    }
    for t, i in pt.params {
        a := abi.params[i]
        switch {
        case a.kind == .Coerce:
            parts := load_parts(g, args[i], t, a)
            append(&out, ..parts[:a.count])
        case a.kind == .Ignore:
        case ir.param_by_ref(pt, i):
            append(&out, addr(g, args[i]))
        case:
            append(&out, val(g, args[i], t))
        }
    }
    if ir.has_context_param(g.m, pt) {
        append(&out, val(g, args[len(pt.params)], g.m.context_ptr))
    }
    flags: lir.Instr_Flags
    if cold {
        flags += {.Cold_Call}
    }
    if instr.tail {
        flags += {.Must_Tail}
    }
    r := emit(g, {op = .Call, sig = sig, flags = flags, args = out[:]})

    if instr.tail {
        // The call returns the results of the caller.
        results := make([]lir.Value, len(abi.ret), context.temp_allocator)
        for &x, k in results {
            x = r + lir.Reg(k)
        }
        emit(g, {op = .Ret, args = results})
        return
    }
    values := ir.value_results(pt)
    if instr.dst == ir.NO_REG || len(values) == 0 {
        return
    }
    if len(values) == 1 && abi.results[0].kind == .Direct {
        g.vals[instr.dst] = r
        return
    }
    // The results go to the memory of the destination: one aggregate or the tuple.
    dst := g.vals[instr.dst]
    for t, i in values {
        res := abi.results[i]
        ptr := len(values) == 1 ? dst : ptr_add(g, dst, elem_offset(instr.type, i))
        #partial switch res.kind {
        case .Direct:
            emit(g, {op = .Store, type = machine_type(t), args = {ptr, r + lir.Reg(res.first)}, align = u32(max(t.align, 1))})
        case .Coerce:
            store_parts(g, ptr, r + lir.Reg(res.first), res.arg, t)
        }
    }
}

@(private = "file")
gen_c_call :: proc(g: ^Gen, instr: ir.Instr, pt: ^types.Type) {
    abi  := proc_c_abi(g, pt)
    sig  := c_sig(g, pt)
    args := instr.args[1:]
    rt   := c_result_type(pt)

    callee, _ := callee_value(g, instr.args[0])
    out       := make([dynamic]lir.Value, context.temp_allocator)
    append(&out, callee)
    sret: lir.Value
    if rt != nil && abi.ret.kind == .Indirect {
        sret = lir.add_slot(g.lp, rt.size, max(rt.align, 8), "abi")
        append(&out, sret)
    }
    for arg, i in args {
        if i >= len(pt.params) {
            // A C variadic argument: a scalar.
            append(&out, vararg_value(g, arg))
            continue
        }
        t := pt.params[i]
        a := abi.params[i]
        switch a.kind {
        case .Ignore:
        case .Direct:
            append(&out, val(g, arg, t))
        case .Coerce:
            parts := load_parts(g, arg, t, a)
            append(&out, ..parts[:a.count])
        case .Indirect:
            tmp := lir.add_slot(g.lp, t.size, max(t.align, 8), "abi")
            copy_value(g, tmp, arg, t)
            append(&out, tmp)
        }
    }
    r := emit(g, {op = .Call, sig = sig, args = out[:]})
    if instr.dst == ir.NO_REG || rt == nil {
        return
    }
    #partial switch abi.ret.kind {
    case .Direct:
        g.vals[instr.dst] = r
    case .Coerce:
        store_parts(g, g.vals[instr.dst], r, abi.ret, rt)
    case .Indirect:
        copy_mem(g, g.vals[instr.dst], sret, rt)
    }
}

// A C variadic argument. The checker promotes it to a scalar of at least 32 bits.
@(private = "file")
vararg_value :: proc(g: ^Gen, arg: ir.Value) -> lir.Value {
    #partial switch x in arg {
    case ir.Const_Int:
        return lir.Const_Int{i64(x.value)}
    case ir.Const_Float:
        return lir.Const_Float{x.value}
    }
    return val(g, arg, value_type(g, arg))
}

@(private)
gen_ret :: proc(g: ^Gen, instr: ir.Instr) {
    pt := types.underlying(g.p.type)
    if !pt.c_call {
        gen_seam_ret(g, instr)
        return
    }
    rt := c_result_type(pt)
    if rt == nil {
        emit(g, {op = .Ret})
        return
    }
    abi := proc_c_abi(g, pt)
    // The value of the C result: the one result, or the results in a C struct.
    src: ir.Value
    mem: lir.Value
    if len(pt.results) == 1 {
        src = instr.args[0]
    } else {
        mem = abi.ret.kind == .Indirect ? g.sret : lir.Value(mem_slot(g, rt, "abi"))
        offsets, _, _ := tuple_layout(pt.results)
        for r, i in pt.results {
            store_value(g, ptr_add(g, mem, offsets[i]), instr.args[i], r)
        }
    }
    switch abi.ret.kind {
    case .Direct:
        emit(g, {op = .Ret, args = {val(g, src, rt)}})
    case .Coerce:
        base  := mem != nil ? mem : value_addr(g, src, rt)
        align := u32(min(max(rt.align, 1), 8))
        parts: [2]lir.Value
        for k in 0 ..< abi.ret.count {
            parts[k] = emit(g, {op = .Load, type = abi.ret.parts[k], args = {ptr_add(g, base, k * 8)}, align = align})
        }
        emit(g, {op = .Ret, args = parts[:abi.ret.count]})
    case .Indirect:
        if mem == nil {
            copy_value(g, g.sret, src, rt)
        }
        emit(g, {op = .Ret})
    case .Ignore:
        emit(g, {op = .Ret})
    }
}

@(private = "file")
gen_seam_ret :: proc(g: ^Gen, instr: ir.Instr) {
    abi    := proc_seam_abi(g, g.p.type)
    values := ir.value_results(g.p.type)
    out    := make([dynamic]lir.Value, context.temp_allocator)
    for t, i in values {
        r := abi.results[i]
        #partial switch r.kind {
        case .Direct:
            append(&out, val(g, instr.args[i], t))
        case .Coerce:
            parts := load_parts(g, instr.args[i], t, r.arg)
            append(&out, ..parts[:r.count])
        }
    }
    emit(g, {op = .Ret, args = out[:]})
}
