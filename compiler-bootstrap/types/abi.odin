package types

// The register class of an 8-byte part of a value.
Part_Class :: enum u8 {
    None,
    Integer,
    Sse,
}

// The 8-byte parts of a value of 1 to 16 bytes. A part holds only f32 and f64 data is SSE; every other
// part is INTEGER. Padding does not change the class.
Parts :: struct {
    count:      int,
    class:      [2]Part_Class,
    data_end:   [2]int,  // the end of the last data byte in the part, relative to the part
    has_double: [2]bool, // an SSE part with an f64
}

// The parts of a value of type t; count is 0 for a value of size 0 or larger than 16 bytes.
parts_of :: proc(t: ^Type) -> Parts {
    p: Parts
    if t.size == 0 || t.size > 16 {
        return p
    }
    classify_parts(&p, t, 0)
    p.count = (t.size + 7) / 8
    for i in 0 ..< p.count {
        if p.class[i] == .None {
            p.class[i] = .Integer
            p.data_end[i] = min(8, t.size - i * 8)
        }
    }
    return p
}

// The number of INTEGER and SSE parts.
part_counts :: proc(p: Parts) -> (n_int, n_sse: int) {
    for i in 0 ..< p.count {
        if p.class[i] == .Sse {
            n_sse += 1
        } else {
            n_int += 1
        }
    }
    return
}

@(private = "file")
merge_class :: proc(a, b: Part_Class) -> Part_Class {
    if a == b || b == .None {
        return a
    }
    if a == .None {
        return b
    }
    return .Integer
}

@(private = "file")
classify_parts :: proc(p: ^Parts, t: ^Type, offset: int) {
    u := underlying(t)
    #partial switch u.kind {
    case .Bool, .Int, .Enum, .Relative_Ptr, .Pointer, .Proc:
        i := offset / 8
        p.class[i] = merge_class(p.class[i], .Integer)
        p.data_end[i] = max(p.data_end[i], offset - i * 8 + u.size)
    case .Float:
        i := offset / 8
        p.class[i] = merge_class(p.class[i], .Sse)
        p.data_end[i] = max(p.data_end[i], offset - i * 8 + u.size)
        if u.size == 8 {
            p.has_double[i] = true
        }
    case .String, .Slice, .Dynamic_Array:
        for k in 0 ..< u.size / 8 {
            classify_parts(p, t_u64, offset + k * 8)
        }
    case .Array:
        for k in 0 ..< u.len {
            classify_parts(p, u.elem, offset + k * u.elem.size)
        }
    case .Struct:
        for f in u.fields {
            classify_parts(p, f.type, offset + f.offset)
        }
    case .Union:
        for f in u.fields {
            classify_parts(p, f.type, offset)
        }
    }
}
