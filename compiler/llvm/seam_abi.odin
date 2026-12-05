// Seam calling convention for procedure types that are not #c_call: each value of 1 to 16 bytes that is
// not a scalar crosses the call as its 8-byte parts, one LLVM parameter or return element per part.
package llvm

import "seam:compiler/ir"
import "seam:compiler/types"

Seam_Abi :: struct {
    // Direct: the LLVM type of the Seam type, or a read-only pointer for a by-reference parameter.
    // Coerce: one LLVM parameter per part. Ignore: a value of size 0, not passed.
    params:  []Abi_Arg,
    // One entry for each value result (ir.value_results), with its first element in the return type.
    results: []Seam_Result,
    // The elements of the LLVM return type: void for none, the element for one, else a literal struct of them.
    ret:     []Part,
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
    elems := make([dynamic]Part, allocator)
    for t, i in values {
        a := seam_arg(t)
        abi.results[i] = {arg = a, first = len(elems)}
        switch a.kind {
        case .Direct:
            append(&elems, scalar_part(t))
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
            a.parts[i] = {.Int, p.data_end[i] * 8}
        case p.data_end[i] <= 4:
            a.parts[i] = {kind = .Float}
        case:
            // Also two f32: Windows x64 passes a <2 x float> vector by reference.
            a.parts[i] = {kind = .Double}
        }
    }
    return a
}

// The LLVM type of a value that is not an aggregate.
@(private = "file")
scalar_part :: proc(t: ^types.Type) -> Part {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Bool:
        return {.Int, 8}
    case .Int:
        return {.Int, u.size * 8}
    case .Enum:
        return {.Int, u.elem.size * 8}
    case .Relative_Ptr:
        return {.Int, u.offset_type.size * 8}
    case .Float:
        return {kind = u.size == 4 ? .Float : .Double}
    case .Pointer, .Proc:
        return {kind = .Ptr}
    }
    unreachable()
}
