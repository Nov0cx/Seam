// Seam calling convention for procedure types that are not #c_call: each value of 1 to 16 bytes that is
// not a scalar crosses the call as its 8-byte parts, one LLVM parameter or return element per part.
package llvm

import "core:fmt"
import "core:strings"

import "seam:compiler/ir"
import "seam:compiler/types"

Seam_Abi :: struct {
    // Direct: the LLVM type of the Seam type, or a read-only pointer for a by-reference parameter.
    // Coerce: one LLVM parameter per part.
    params:    []Abi_Arg,
    // One entry for each value result (ir.value_results), with its first element in the return type.
    results:   []Seam_Result,
    // The LLVM return type: void, one element, or a literal struct of the elements.
    ret:       string,
    ret_count: int,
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
        abi.params[i] = seam_arg(t, allocator)
        if abi.params[i].kind == .Ignore {
            // An empty LLVM struct uses no register.
            abi.params[i].kind = .Direct
        }
    }

    values := ir.value_results(pt, context.temp_allocator)
    abi.results = make([]Seam_Result, len(values), allocator)
    elems := make([dynamic]string, context.temp_allocator)
    for t, i in values {
        a := seam_arg(t, allocator)
        abi.results[i] = {arg = a, first = len(elems)}
        switch a.kind {
        case .Direct:
            append(&elems, llvm_scalar_type(t, allocator))
        case .Coerce:
            append(&elems, ..a.parts[:a.count])
        case .Ignore:
        case .Indirect:
            unreachable()
        }
    }
    abi.ret_count = len(elems)
    switch len(elems) {
    case 0:
        abi.ret = "void"
    case 1:
        abi.ret = elems[0]
    case:
        abi.ret = fmt.aprintf("{{ %s }}", strings.join(elems[:], ", ", context.temp_allocator), allocator = allocator)
    }
    return abi
}

// A value of size 0 is Ignore and a scalar is Direct. Another value of at most 16 bytes passes as its parts.
@(private = "file")
seam_arg :: proc(t: ^types.Type, allocator := context.allocator) -> Abi_Arg {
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
            a.parts[i] = fmt.aprintf("i%d", p.data_end[i] * 8, allocator = allocator)
        case p.data_end[i] <= 4:
            a.parts[i] = "float"
        case:
            // Also two f32: Windows x64 passes a <2 x float> vector by reference.
            a.parts[i] = "double"
        }
    }
    return a
}

// The LLVM type of a value that is not an aggregate.
@(private = "file")
llvm_scalar_type :: proc(t: ^types.Type, allocator := context.allocator) -> string {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Bool:
        return "i8"
    case .Int:
        return fmt.aprintf("i%d", u.size * 8, allocator = allocator)
    case .Enum:
        return fmt.aprintf("i%d", u.elem.size * 8, allocator = allocator)
    case .Relative_Ptr:
        return fmt.aprintf("i%d", u.offset_type.size * 8, allocator = allocator)
    case .Float:
        return u.size == 4 ? "float" : "double"
    case .Pointer, .Proc:
        return "ptr"
    }
    unreachable()
}
