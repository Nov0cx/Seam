// Calling conventions: how the parameters and results of a procedure type cross a call. The C
// convention for #c_call procedure types on Windows x64 and System V x86-64, and the Seam
// convention for the other procedure types (see "Seam ABI" in the design document).
package codegen

import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lir"
import "seam:compiler-bootstrap/types"

Target :: enum u8 {
    Host, // the system the compiler runs on
    Win64,
    Sys_V,
}

// @Incomplete: cross compilation selects the target from the build, not from the host.
host_target :: proc() -> Target {
    return ODIN_OS == .Windows ? .Win64 : .Sys_V
}

Abi_Kind :: enum u8 {
    Direct,   // the machine type of the Seam type
    Coerce,   // in its parts: one register each
    Indirect, // a pointer to a copy: byval on System V, a plain pointer on Windows; sret for a result
    Ignore,   // size 0: not passed
}

// The extension of a small integer on System V: the signext or zeroext attribute.
Ext :: enum u8 {
    None,
    Sign,
    Zero,
}

Abi_Arg :: struct {
    kind:  Abi_Kind,
    parts: [2]lir.Type, // Coerce: the 8-byte parts, at offsets 0 and 8
    count: int,         // Coerce: the number of parts
    ext:   Ext,         // Direct: small integers on System V
    byval: bool,        // Indirect parameter on System V
    align: int,         // Indirect: alignment of the copy
}

C_Abi :: struct {
    ret:    Abi_Arg,
    params: []Abi_Arg,
}

// Classifies the parameters and the result of a #c_call procedure type.
// A result with more than one value has no C equivalent and stays Direct.
c_abi :: proc(target: Target, pt: ^types.Type, allocator := context.allocator) -> C_Abi {
    target := target == .Host ? host_target() : target
    abi: C_Abi
    abi.params = make([]Abi_Arg, len(pt.params), allocator)
    switch target {
    case .Win64, .Host:
        if len(pt.results) == 1 {
            abi.ret = win64_arg(pt.results[0])
        }
        for t, i in pt.params {
            abi.params[i] = win64_arg(t)
        }
    case .Sys_V:
        free_int, free_sse := 6, 8
        if len(pt.results) == 1 {
            abi.ret = sys_v_result(pt.results[0])
            if abi.ret.kind == .Indirect {
                free_int -= 1 // the sret pointer
            }
        }
        for t, i in pt.params {
            abi.params[i] = sys_v_param(t, &free_int, &free_sse)
        }
    }
    return abi
}

// True for types that C passes as a struct.
is_aggregate :: proc(t: ^types.Type) -> bool {
    #partial switch types.underlying(t).kind {
    case .String, .Slice, .Dynamic_Array, .Array, .Struct, .Union:
        return true
    }
    return false
}

// Windows x64: aggregates of 1, 2, 4 or 8 bytes in one register, all others by reference.
@(private = "file")
win64_arg :: proc(t: ^types.Type) -> Abi_Arg {
    if !is_aggregate(t) {
        return {kind = .Direct}
    }
    switch t.size {
    case 0:
        return {kind = .Ignore}
    case 1, 2, 4, 8:
        return {kind = .Coerce, parts = {lir.int_type(t.size * 8), {}}, count = 1}
    }
    return {kind = .Indirect, align = max(t.align, 1)}
}

// The parts in registers, as clang writes them. An integer part covers its data up to the last data byte.
@(private = "file")
sys_v_coerce :: proc(eb: types.Parts) -> Abi_Arg {
    a := Abi_Arg{kind = .Coerce, count = eb.count}
    for i in 0 ..< eb.count {
        bytes := eb.data_end[i]
        switch {
        case eb.class[i] == .Integer:
            a.parts[i] = lir.int_type(bytes * 8)
        case bytes <= 4:
            a.parts[i] = lir.F32
        case eb.has_double[i]:
            a.parts[i] = lir.F64
        case:
            a.parts[i] = lir.F32X2
        }
    }
    return a
}

@(private = "file")
sys_v_ext :: proc(t: ^types.Type) -> Ext {
    u := types.underlying(t)
    if u.kind == .Enum {
        u = u.elem
    }
    #partial switch u.kind {
    case .Bool:
        return .Zero
    case .Int:
        if u.size < 4 {
            return u.signed ? .Sign : .Zero
        }
    }
    return .None
}

@(private = "file")
sys_v_result :: proc(t: ^types.Type) -> Abi_Arg {
    if !is_aggregate(t) {
        return {kind = .Direct, ext = sys_v_ext(t)}
    }
    if t.size == 0 {
        return {kind = .Ignore}
    }
    eb := types.parts_of(t)
    if eb.count == 0 {
        return {kind = .Indirect, align = max(t.align, 8)}
    }
    return sys_v_coerce(eb)
}

// A parameter takes registers while they are free. An aggregate that does not fit in the free
// registers goes to memory as a whole.
@(private = "file")
sys_v_param :: proc(t: ^types.Type, free_int, free_sse: ^int) -> Abi_Arg {
    if !is_aggregate(t) {
        if types.underlying(t).kind == .Float {
            free_sse^ = max(free_sse^ - 1, 0)
        } else {
            free_int^ = max(free_int^ - 1, 0)
        }
        return {kind = .Direct, ext = sys_v_ext(t)}
    }
    if t.size == 0 {
        return {kind = .Ignore}
    }
    eb := types.parts_of(t)
    if eb.count > 0 {
        need_int, need_sse := types.part_counts(eb)
        if need_int <= free_int^ && need_sse <= free_sse^ {
            free_int^ -= need_int
            free_sse^ -= need_sse
            return sys_v_coerce(eb)
        }
    }
    return {kind = .Indirect, byval = true, align = max(t.align, 8)}
}

// The Seam convention of a procedure type that is not #c_call: each value of 1 to 16 bytes that is
// not a scalar crosses the call as its 8-byte parts.
Seam_Abi :: struct {
    // Direct: the machine type of the Seam type, or a read-only pointer for a by-reference parameter.
    // Coerce: one parameter per part. Ignore: a value of size 0, not passed.
    params:  []Abi_Arg,
    // One entry for each value result (ir.value_results), with its first part in ret.
    results: []Seam_Result,
    // The result parts of the procedure.
    ret:     []lir.Type,
}

Seam_Result :: struct {
    using arg: Abi_Arg,
    first:     int,
}

seam_abi :: proc(pt: ^types.Type, allocator := context.allocator) -> Seam_Abi {
    abi: Seam_Abi
    abi.params = make([]Abi_Arg, len(pt.params), allocator)
    for t, i in pt.params {
        if ir.param_by_ref(pt, i) {
            abi.params[i] = {kind = .Direct}
            continue
        }
        abi.params[i] = seam_arg(t)
    }

    values := ir.value_results(pt, context.temp_allocator)
    abi.results = make([]Seam_Result, len(values), allocator)
    elems := make([dynamic]lir.Type, allocator)
    for t, i in values {
        a := seam_arg(t)
        abi.results[i] = {arg = a, first = len(elems)}
        switch a.kind {
        case .Direct:
            append(&elems, machine_type(t))
        case .Coerce:
            append(&elems, ..a.parts[:a.count])
        case .Ignore:
        case .Indirect:
            unreachable()
        }
    }
    abi.ret = elems[:]
    return abi
}

// A value of size 0 is Ignore and a scalar is Direct. Another value of at most 16 bytes passes as its parts.
@(private = "file")
seam_arg :: proc(t: ^types.Type) -> Abi_Arg {
    if t.size == 0 {
        return {kind = .Ignore}
    }
    if !is_aggregate(t) {
        return {kind = .Direct}
    }
    p := types.parts_of(t)
    a := Abi_Arg{kind = .Coerce, count = p.count}
    for i in 0 ..< p.count {
        switch {
        case p.class[i] == .Integer:
            a.parts[i] = lir.int_type(p.data_end[i] * 8)
        case p.data_end[i] <= 4:
            a.parts[i] = lir.F32
        case:
            // Also two f32: Windows x64 passes a <2 x float> vector by reference.
            a.parts[i] = lir.F64
        }
    }
    return a
}

// The machine type of a value that is not an aggregate.
machine_type :: proc(t: ^types.Type) -> lir.Type {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Bool:
        return lir.I8
    case .Int:
        return lir.int_type(u.size * 8)
    case .Enum:
        return lir.int_type(u.elem.size * 8)
    case .Relative_Ptr:
        return lir.int_type(u.offset_type.size * 8)
    case .Float:
        return u.size == 4 ? lir.F32 : lir.F64
    case .Pointer, .Proc:
        return lir.PTR
    }
    unreachable()
}
