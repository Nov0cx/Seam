// C calling convention for #c_call procedure types: how each parameter and the result
// cross the boundary on Windows x64 and System V x86-64.
package llvm

import "core:fmt"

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

Abi_Arg :: struct {
    kind:   Abi_Kind,
    coerce: string,    // Coerce: the LLVM type in memory
    parts:  [2]string, // Coerce: a parameter passes each eightbyte as one LLVM parameter, as clang does
    count:  int,       // Coerce: the number of parts
    ext:    string,    // Direct: "signext" or "zeroext" for small integers on System V
    byval:  bool,      // Indirect parameter on System V
    align:  int,       // Indirect: alignment of the copy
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
            abi.ret = win64_arg(pt.results[0], is_result = true, allocator = allocator)
        }
        for t, i in pt.params {
            abi.params[i] = win64_arg(t, allocator = allocator)
        }
    case .Sys_V:
        free_int, free_sse := 6, 8
        if len(pt.results) == 1 {
            abi.ret = sys_v_result(pt.results[0], allocator)
            if abi.ret.kind == .Indirect {
                free_int -= 1 // the sret pointer
            }
        }
        for t, i in pt.params {
            abi.params[i] = sys_v_param(t, &free_int, &free_sse, allocator)
        }
    }
    return abi
}

// True for types that C passes as a struct.
@(private = "file")
is_aggregate :: proc(t: ^types.Type) -> bool {
    #partial switch types.underlying(t).kind {
    case .String, .Slice, .Dynamic_Array, .Array, .Struct, .Union:
        return true
    }
    return false
}

// Windows x64: aggregates of 1, 2, 4 or 8 bytes in one register, all others by reference.
@(private = "file")
win64_arg :: proc(t: ^types.Type, is_result := false, allocator := context.allocator) -> Abi_Arg {
    if !is_aggregate(t) {
        return {kind = .Direct}
    }
    switch t.size {
    case 0:
        return {kind = .Ignore}
    case 1, 2, 4, 8:
        coerce := fmt.aprintf("i%d", t.size * 8, allocator = allocator)
        return {kind = .Coerce, coerce = coerce, parts = {coerce, ""}, count = 1}
    }
    return {kind = .Indirect, align = max(t.align, 1)}
}

@(private = "file")
Class :: enum u8 {
    None,
    Integer,
    Sse,
}

// The classes of the two eightbytes of a System V aggregate of at most 16 bytes.
@(private = "file")
Eightbytes :: struct {
    class:      [2]Class,
    has_double: [2]bool,
    data_end:   [2]int, // the end of the last data byte in the eightbyte, relative to it
}

@(private = "file")
merge_class :: proc(a, b: Class) -> Class {
    if a == b || b == .None {
        return a
    }
    if a == .None {
        return b
    }
    return .Integer
}

@(private = "file")
classify :: proc(eb: ^Eightbytes, t: ^types.Type, offset: int) {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Bool, .Int, .Enum, .Relative_Ptr, .Pointer, .Proc:
        i := offset / 8
        eb.class[i] = merge_class(eb.class[i], .Integer)
        eb.data_end[i] = max(eb.data_end[i], offset - i * 8 + u.size)
    case .Float:
        i := offset / 8
        eb.class[i] = merge_class(eb.class[i], .Sse)
        eb.data_end[i] = max(eb.data_end[i], offset - i * 8 + u.size)
        if u.size == 8 {
            eb.has_double[i] = true
        }
    case .String, .Slice, .Dynamic_Array:
        for k in 0 ..< u.size / 8 {
            classify(eb, types.t_u64, offset + k * 8)
        }
    case .Array:
        for k in 0 ..< u.len {
            classify(eb, u.elem, offset + k * u.elem.size)
        }
    case .Struct:
        for f in u.fields {
            classify(eb, f.type, offset + f.offset)
        }
    case .Union:
        for f in u.fields {
            classify(eb, f.type, offset)
        }
    }
}

// The eightbytes of a System V aggregate, or ok == false when it goes to memory.
@(private = "file")
sys_v_eightbytes :: proc(t: ^types.Type) -> (eb: Eightbytes, count: int, ok: bool) {
    if t.size > 16 {
        return {}, 0, false
    }
    classify(&eb, t, 0)
    count = (t.size + 7) / 8
    for i in 0 ..< count {
        if eb.class[i] == .None {
            eb.class[i] = .Integer
            eb.data_end[i] = min(8, t.size - i * 8)
        }
    }
    return eb, count, true
}

// The coerce type for the eightbytes in registers, as clang writes it.
// An integer eightbyte covers its data up to the last data byte.
@(private = "file")
sys_v_coerce :: proc(eb: Eightbytes, count: int, allocator := context.allocator) -> Abi_Arg {
    a := Abi_Arg{kind = .Coerce, count = count}
    for i in 0 ..< count {
        bytes := eb.data_end[i]
        switch {
        case eb.class[i] == .Integer:
            a.parts[i] = fmt.aprintf("i%d", bytes * 8, allocator = allocator)
        case bytes <= 4:
            a.parts[i] = "float"
        case eb.has_double[i]:
            a.parts[i] = "double"
        case:
            a.parts[i] = "<2 x float>"
        }
    }
    if count == 1 {
        a.coerce = a.parts[0]
    } else {
        a.coerce = fmt.aprintf("{{ %s, %s }}", a.parts[0], a.parts[1], allocator = allocator)
    }
    return a
}

@(private = "file")
sys_v_ext :: proc(t: ^types.Type) -> string {
    u := types.underlying(t)
    if u.kind == .Enum {
        u = u.elem
    }
    #partial switch u.kind {
    case .Bool:
        return "zeroext"
    case .Int:
        if u.size < 4 {
            return u.signed ? "signext" : "zeroext"
        }
    }
    return ""
}

@(private = "file")
sys_v_result :: proc(t: ^types.Type, allocator := context.allocator) -> Abi_Arg {
    if !is_aggregate(t) {
        return {kind = .Direct, ext = sys_v_ext(t)}
    }
    if t.size == 0 {
        return {kind = .Ignore}
    }
    eb, count, ok := sys_v_eightbytes(t)
    if !ok {
        return {kind = .Indirect, align = max(t.align, 8)}
    }
    return sys_v_coerce(eb, count, allocator)
}

// A parameter takes registers while they are free. An aggregate that does not fit in the free
// registers goes to memory as a whole.
@(private = "file")
sys_v_param :: proc(t: ^types.Type, free_int, free_sse: ^int, allocator := context.allocator) -> Abi_Arg {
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
    eb, count, ok := sys_v_eightbytes(t)
    if ok {
        need_int, need_sse := 0, 0
        for i in 0 ..< count {
            if eb.class[i] == .Integer {
                need_int += 1
            } else {
                need_sse += 1
            }
        }
        if need_int <= free_int^ && need_sse <= free_sse^ {
            free_int^ -= need_int
            free_sse^ -= need_sse
            return sys_v_coerce(eb, count, allocator)
        }
    }
    return {kind = .Indirect, byval = true, align = max(t.align, 8)}
}
