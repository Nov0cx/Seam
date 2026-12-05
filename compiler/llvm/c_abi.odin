// C calling convention for #c_call procedure types: how each parameter and the result
// cross the boundary on Windows x64 and System V x86-64.
package llvm

import "seam:compiler/types"

C_Target :: enum u8 {
    Host, // the system the compiler runs on
    Win64,
    Sys_V,
}

// @Incomplete: cross compilation selects the target from the build, not from the host.
host_c_target :: proc() -> C_Target {
    return ODIN_OS == .Windows ? .Win64 : .Sys_V
}

Abi_Kind :: enum u8 {
    Direct,   // the LLVM type of the Seam type
    Coerce,   // stored to memory and loaded as the coerce type (registers)
    Indirect, // a pointer to a copy: byval on System V, a plain pointer on Windows; sret for a result
    Ignore,   // size 0: not passed
}

// The LLVM type of one register part: an integer of bits, float, double, <2 x float> or ptr.
Part :: struct {
    kind: Part_Kind,
    bits: int, // Int
}

Part_Kind :: enum u8 {
    Int,
    Float,
    Double,
    V2_Float,
    Ptr,
}

// The extension of a small integer on System V: the signext or zeroext attribute.
Ext :: enum u8 {
    None,
    Sign,
    Zero,
}

Abi_Arg :: struct {
    kind:  Abi_Kind,
    parts: [2]Part, // Coerce: a parameter passes each eightbyte as one LLVM parameter, as clang does; one part is the coerce type, two parts a struct of both
    count: int,     // Coerce: the number of parts
    ext:   Ext,     // Direct: small integers on System V
    byval: bool,    // Indirect parameter on System V
    align: int,     // Indirect: alignment of the copy
}

C_Abi :: struct {
    ret:    Abi_Arg,
    params: []Abi_Arg,
}

// Classifies the parameters and the result of a #c_call procedure type.
// A result with more than one value has no C equivalent and stays Direct.
c_abi :: proc(target: C_Target, pt: ^types.Type, allocator := context.allocator) -> C_Abi {
    target := target == .Host ? host_c_target() : target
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
@(private)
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
        return {kind = .Coerce, parts = {{.Int, t.size * 8}, {}}, count = 1}
    }
    return {kind = .Indirect, align = max(t.align, 1)}
}

// The coerce type for the eightbytes in registers, as clang writes it.
// An integer eightbyte covers its data up to the last data byte.
@(private = "file")
sys_v_coerce :: proc(eb: types.Parts) -> Abi_Arg {
    a := Abi_Arg{kind = .Coerce, count = eb.count}
    for i in 0 ..< eb.count {
        bytes := eb.data_end[i]
        switch {
        case eb.class[i] == .Integer:
            a.parts[i] = {.Int, bytes * 8}
        case bytes <= 4:
            a.parts[i] = {kind = .Float}
        case eb.has_double[i]:
            a.parts[i] = {kind = .Double}
        case:
            a.parts[i] = {kind = .V2_Float}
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
