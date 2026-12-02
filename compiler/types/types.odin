// Seam types. Type identity is pointer identity: composite types are interned,
// structs and enums are nominal.
package types

import "core:fmt"
import "core:mem"
import "core:strings"

Kind :: enum u8 {
    Invalid, // the type of code with an error; converts to and from all types
    Void,
    Bool,
    Int,
    Float,
    String,
    Pointer,
    Relative_Ptr,
    Array,
    Slice,
    Dynamic_Array,
    Struct,
    Union,
    Enum,
    Distinct,
    Proc,
    Tuple, // the results of a call with more than one result
    Untyped_Int,
    Untyped_Float,
    Untyped_Bool,
    Untyped_String,
    Untyped_Null,
}

Field :: struct {
    name:        string,
    type:        ^Type,
    offset:      int,
    is_using:    bool,
    has_default: bool,
}

Enum_Member :: struct {
    name:  string,
    value: i128,
}

Type :: struct {
    kind:        Kind,
    size:        int,
    align:       int,
    signed:      bool,          // Int
    is_flags:    bool,          // Enum (enum_flags)
    no_copy:     bool,          // Struct, Union (#no_copy)
    name:        string,        // primitives, structs, unions and enums
    elem:        ^Type,         // Pointer, Relative_Ptr, Array, Slice; the backing type of an Enum
    offset_type: ^Type,         // Relative_Ptr: signed integer offset type (default s32)
    len:         int,           // Array
    fields:      []Field,       // Struct, Union
    members:     []Enum_Member, // Enum
    params:      []^Type,       // Proc
    results:     []^Type,       // Proc, Tuple
    complete:    bool,          // false while a struct or union lays out its fields
}

POINTER_SIZE :: 8

Array_Key :: struct {
    elem: ^Type,
    len:  int,
}

Rel_Ptr_Key :: struct {
    elem:        ^Type,
    offset_type: ^Type,
}

// Interned types and the primitives. One table per compilation.
Table :: struct {
    pointers:   map[^Type]^Type,
    rel_ptrs:   map[Rel_Ptr_Key]^Type,
    slices:     map[^Type]^Type,
    dyn_arrays: map[^Type]^Type,
    arrays:     map[Array_Key]^Type,
    procs:      [dynamic]^Type,
    tuples:     [dynamic]^Type,
    allocator:  mem.Allocator,
}

@(private)
_t_invalid := Type{kind = .Invalid, name = "invalid", complete = true}
t_invalid := &_t_invalid
@(private)
_t_void := Type{kind = .Void, name = "void", complete = true}
t_void := &_t_void
@(private)
_t_bool := Type{kind = .Bool, name = "bool", size = 1, align = 1, complete = true}
t_bool := &_t_bool
@(private)
_t_s8 := Type{kind = .Int, name = "s8", size = 1, align = 1, signed = true, complete = true}
t_s8 := &_t_s8
@(private)
_t_s16 := Type{kind = .Int, name = "s16", size = 2, align = 2, signed = true, complete = true}
t_s16 := &_t_s16
@(private)
_t_s32 := Type{kind = .Int, name = "s32", size = 4, align = 4, signed = true, complete = true}
t_s32 := &_t_s32
@(private)
_t_s64 := Type{kind = .Int, name = "s64", size = 8, align = 8, signed = true, complete = true}
t_s64 := &_t_s64
@(private)
_t_u8 := Type{kind = .Int, name = "u8", size = 1, align = 1, complete = true}
t_u8 := &_t_u8
@(private)
_t_u16 := Type{kind = .Int, name = "u16", size = 2, align = 2, complete = true}
t_u16 := &_t_u16
@(private)
_t_u32 := Type{kind = .Int, name = "u32", size = 4, align = 4, complete = true}
t_u32 := &_t_u32
@(private)
_t_u64 := Type{kind = .Int, name = "u64", size = 8, align = 8, complete = true}
t_u64 := &_t_u64
@(private)
_t_f32 := Type{kind = .Float, name = "f32", size = 4, align = 4, complete = true}
t_f32 := &_t_f32
@(private)
_t_f64 := Type{kind = .Float, name = "f64", size = 8, align = 8, complete = true}
t_f64 := &_t_f64
@(private)
_t_string := Type{kind = .String, name = "string", size = 16, align = 8, complete = true}
t_string := &_t_string
@(private)
_t_untyped_int := Type{kind = .Untyped_Int, name = "untyped int", complete = true}
t_untyped_int := &_t_untyped_int
@(private)
_t_untyped_float := Type{kind = .Untyped_Float, name = "untyped float", complete = true}
t_untyped_float := &_t_untyped_float
@(private)
_t_untyped_bool := Type{kind = .Untyped_Bool, name = "untyped bool", complete = true}
t_untyped_bool := &_t_untyped_bool
@(private)
_t_untyped_string := Type{kind = .Untyped_String, name = "untyped string", complete = true}
t_untyped_string := &_t_untyped_string
@(private)
_t_untyped_null := Type{kind = .Untyped_Null, name = "untyped null", complete = true}
t_untyped_null := &_t_untyped_null

Named :: struct {
    name: string,
    type: ^Type,
}

// The names of the built-in types. int and float are other names for s64 and f32.
primitives := [?]Named{
    {"void", t_void},
    {"bool", t_bool},
    {"s8", t_s8},
    {"s16", t_s16},
    {"s32", t_s32},
    {"s64", t_s64},
    {"u8", t_u8},
    {"u16", t_u16},
    {"u32", t_u32},
    {"u64", t_u64},
    {"int", t_s64},
    {"f32", t_f32},
    {"f64", t_f64},
    {"float", t_f32},
    {"string", t_string},
}

init :: proc(t: ^Table, allocator := context.allocator) {
    t.allocator = allocator
    t.pointers = make(map[^Type]^Type, allocator)
    t.rel_ptrs = make(map[Rel_Ptr_Key]^Type, allocator)
    t.slices = make(map[^Type]^Type, allocator)
    t.dyn_arrays = make(map[^Type]^Type, allocator)
    t.arrays = make(map[Array_Key]^Type, allocator)
    t.procs = make([dynamic]^Type, allocator)
    t.tuples = make([dynamic]^Type, allocator)
}

pointer_to :: proc(t: ^Table, elem: ^Type) -> ^Type {
    if p, ok := t.pointers[elem]; ok {
        return p
    }
    p := new_type(t, {kind = .Pointer, elem = elem, size = POINTER_SIZE, align = POINTER_SIZE, complete = true})
    t.pointers[elem] = p
    return p
}

relative_pointer_to :: proc(t: ^Table, elem, offset_type: ^Type) -> ^Type {
    key := Rel_Ptr_Key{elem, offset_type}
    if p, ok := t.rel_ptrs[key]; ok {
        return p
    }
    p := new_type(t, {
        kind        = .Relative_Ptr,
        elem        = elem,
        offset_type = offset_type,
        size        = offset_type.size,
        align       = offset_type.align,
        signed      = offset_type.signed,
        complete    = true,
    })
    t.rel_ptrs[key] = p
    return p
}

slice_of :: proc(t: ^Table, elem: ^Type) -> ^Type {
    if s, ok := t.slices[elem]; ok {
        return s
    }
    s := new_type(t, {kind = .Slice, elem = elem, size = 16, align = 8, complete = true})
    t.slices[elem] = s
    return s
}

dyn_array_of :: proc(t: ^Table, elem: ^Type) -> ^Type {
    if d, ok := t.dyn_arrays[elem]; ok {
        return d
    }
    d := new_type(t, {kind = .Dynamic_Array, elem = elem, size = 24, align = 8, complete = true})
    t.dyn_arrays[elem] = d
    return d
}

// The size of elem must be known.
array_of :: proc(t: ^Table, elem: ^Type, len: int) -> ^Type {
    key := Array_Key{elem, len}
    if a, ok := t.arrays[key]; ok {
        return a
    }
    a := new_type(t, {kind = .Array, elem = elem, len = len, size = elem.size * len, align = max(elem.align, 1), complete = true})
    t.arrays[key] = a
    return a
}

proc_type :: proc(t: ^Table, params, results: []^Type) -> ^Type {
    for p in t.procs {
        if same_list(p.params, params) && same_list(p.results, results) {
            return p
        }
    }
    p := new_type(t, {kind = .Proc, params = clone(t, params), results = clone(t, results), size = POINTER_SIZE, align = POINTER_SIZE, complete = true})
    append(&t.procs, p)
    return p
}

tuple :: proc(t: ^Table, elems: []^Type) -> ^Type {
    for tu in t.tuples {
        if same_list(tu.results, elems) {
            return tu
        }
    }
    tu := new_type(t, {kind = .Tuple, results = clone(t, elems), complete = true})
    append(&t.tuples, tu)
    return tu
}

// A new struct type. Call set_fields when the field types are known.
new_struct :: proc(t: ^Table, name: string) -> ^Type {
    return new_type(t, {kind = .Struct, name = name})
}

// Lays out the fields in order with C alignment rules.
set_fields :: proc(s: ^Type, fields: []Field) {
    offset, align := 0, 1
    for &f in fields {
        a := max(f.type.align, 1)
        offset = align_forward(offset, a)
        f.offset = offset
        offset += f.type.size
        align = max(align, a)
    }
    s.fields = fields
    s.align = align
    s.size = align_forward(offset, align)
    s.complete = true
}

// A new union type. Call set_union_fields when the field types are known.
new_union :: proc(t: ^Table, name: string) -> ^Type {
    return new_type(t, {kind = .Union, name = name})
}

// Lays out union fields at offset 0 with C union size and alignment rules.
set_union_fields :: proc(u: ^Type, fields: []Field) {
    size, align := 0, 1
    for &f in fields {
        a := max(f.type.align, 1)
        f.offset = 0
        size = max(size, f.type.size)
        align = max(align, a)
    }
    u.fields = fields
    u.align = align
    u.size = align_forward(size, align)
    u.complete = true
}

new_enum :: proc(t: ^Table, name: string, backing: ^Type, members: []Enum_Member, is_flags := false) -> ^Type {
    return new_type(t, {kind = .Enum, name = name, is_flags = is_flags, elem = backing, members = members, size = backing.size, align = backing.align, complete = true})
}

new_distinct :: proc(t: ^Table, name: string, base: ^Type) -> ^Type {
    u := underlying(base)
    return new_type(t, {kind = .Distinct, name = name, elem = base, size = base.size, align = base.align, signed = u.signed, is_flags = u.is_flags, complete = base.complete})
}

// Strips all #type,distinct wrappers to get the underlying representation type.
underlying :: proc(t: ^Type) -> ^Type {
    cur := t
    for cur != nil && cur.kind == .Distinct {
        cur = cur.elem
    }
    return cur
}

is_record :: proc(t: ^Type) -> bool {
    u := underlying(t)
    return u != nil && (u.kind == .Struct || u.kind == .Union)
}

is_enum_flags :: proc(t: ^Type) -> bool {
    u := underlying(t)
    return u != nil && u.kind == .Enum && u.is_flags
}

// True when t is a relative pointer or an aggregate containing one.
has_relative_ptr :: proc(t: ^Type) -> bool {
    u := underlying(t)
    if u == nil {
        return false
    }
    #partial switch u.kind {
    case .Relative_Ptr:
        return true
    case .Struct, .Union:
        for f in u.fields {
            if has_relative_ptr(f.type) {
                return true
            }
        }
    case .Array:
        return has_relative_ptr(u.elem)
    }
    return false
}

// True when a type cannot be copied implicitly (#no_copy struct, or contains one).
is_no_copy :: proc(t: ^Type) -> bool {
    u := underlying(t)
    if u == nil {
        return false
    }
    if u.no_copy {
        return true
    }
    #partial switch u.kind {
    case .Struct, .Union:
        for f in u.fields {
            if is_no_copy(f.type) {
                return true
            }
        }
    case .Array:
        return is_no_copy(u.elem)
    }
    return false
}

// True when a value of type t needs non-zero default field initialization.
has_default_init :: proc(t: ^Type) -> bool {
    u := underlying(t)
    if u == nil {
        return false
    }
    #partial switch u.kind {
    case .Struct:
        for f in u.fields {
            if f.has_default || has_default_init(f.type) {
                return true
            }
        }
    case .Array:
        return u.len > 0 && has_default_init(u.elem)
    }
    return false
}

align_forward :: proc(x, align: int) -> int {
    return (x + align - 1) / align * align
}

is_untyped :: proc(t: ^Type) -> bool {
    return t.kind >= .Untyped_Int
}

is_integer :: proc(t: ^Type) -> bool {
    u := underlying(t)
    return u.kind == .Int || u.kind == .Untyped_Int
}

is_float :: proc(t: ^Type) -> bool {
    u := underlying(t)
    return u.kind == .Float || u.kind == .Untyped_Float
}

is_numeric :: proc(t: ^Type) -> bool {
    return is_integer(t) || is_float(t)
}

is_boolean :: proc(t: ^Type) -> bool {
    u := underlying(t)
    return u.kind == .Bool || u.kind == .Untyped_Bool
}

// The type of an untyped constant that nothing gives a type to.
default_type :: proc(t: ^Type) -> ^Type {
    #partial switch t.kind {
    case .Untyped_Int:
        return t_s64
    case .Untyped_Float:
        return t_f32
    case .Untyped_Bool:
        return t_bool
    case .Untyped_String:
        return t_string
    }
    return t
}

// Implicit conversions between typed values. Untyped constants are checked by value in the checker.
can_convert_implicit :: proc(from, to: ^Type) -> bool {
    if from == to || from.kind == .Invalid || to.kind == .Invalid {
        return true
    }
    if from.kind == .Distinct || to.kind == .Distinct {
        // Only untyped null converts to a distinct pointer, relative pointer or proc type.
        if from.kind == .Untyped_Null {
            u := underlying(to)
            return u.kind == .Pointer || u.kind == .Relative_Ptr || u.kind == .Proc
        }
        return false
    }
    #partial switch from.kind {
    case .Int:
        return to.kind == .Int && to.signed == from.signed && to.size > from.size
    case .Float:
        return to.kind == .Float && to.size > from.size
    case .Pointer:
        if to.kind == .Pointer && to.elem == t_void {
            return true
        }
        return to.kind == .Relative_Ptr && to.elem == from.elem
    case .Relative_Ptr:
        return to.kind == .Pointer && (to.elem == from.elem || to.elem == t_void)
    case .Dynamic_Array:
        return to.kind == .Slice && to.elem == from.elem
    case .Untyped_Null:
        return to.kind == .Pointer || to.kind == .Relative_Ptr || to.kind == .Proc
    }
    return false
}

// The range of an integer type.
int_range :: proc(t: ^Type) -> (lo, hi: i128) {
    u    := underlying(t)
    bits := uint(u.size * 8)
    if u.signed {
        return -(i128(1) << (bits - 1)), (i128(1) << (bits - 1)) - 1
    }
    return 0, (i128(1) << bits) - 1
}

to_string :: proc(t: ^Type, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    write(&b, t)
    return strings.to_string(b)
}

write :: proc(b: ^strings.Builder, t: ^Type) {
    if t.name != "" {
        strings.write_string(b, t.name)
        return
    }
    #partial switch t.kind {
    case .Pointer:
        strings.write_byte(b, '*')
        write(b, t.elem)
    case .Relative_Ptr:
        strings.write_byte(b, '~')
        if t.offset_type != t_s32 {
            write(b, t.offset_type)
            strings.write_byte(b, ' ')
        }
        write(b, t.elem)
    case .Array:
        fmt.sbprintf(b, "[%d] ", t.len)
        write(b, t.elem)
    case .Slice:
        strings.write_string(b, "[] ")
        write(b, t.elem)
    case .Dynamic_Array:
        strings.write_string(b, "[..] ")
        write(b, t.elem)
    case .Proc:
        strings.write_byte(b, '(')
        write_list(b, t.params)
        strings.write_byte(b, ')')
        if len(t.results) > 0 {
            strings.write_string(b, " -> ")
            write_list(b, t.results)
        }
    case .Tuple:
        strings.write_byte(b, '(')
        write_list(b, t.results)
        strings.write_byte(b, ')')
    case .Struct:
        strings.write_string(b, "struct")
    case .Union:
        strings.write_string(b, "union")
    case .Enum:
        strings.write_string(b, t.is_flags ? "enum_flags" : "enum")
    case .Distinct:
        strings.write_string(b, "#type,distinct ")
        write(b, t.elem)
    case:
        fmt.sbprintf(b, "%v", t.kind)
    }
}

@(private)
write_list :: proc(b: ^strings.Builder, list: []^Type) {
    for t, i in list {
        if i > 0 {
            strings.write_string(b, ", ")
        }
        write(b, t)
    }
}

@(private)
new_type :: proc(t: ^Table, value: Type) -> ^Type {
    n := new(Type, t.allocator)
    n^ = value
    return n
}

@(private)
clone :: proc(t: ^Table, list: []^Type) -> []^Type {
    if len(list) == 0 {
        return nil
    }
    c := make([]^Type, len(list), t.allocator)
    copy(c, list)
    return c
}

@(private)
same_list :: proc(a, b: []^Type) -> bool {
    if len(a) != len(b) {
        return false
    }
    for x, i in a {
        if x != b[i] {
            return false
        }
    }
    return true
}
