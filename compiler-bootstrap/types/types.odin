// Seam types. Type identity is pointer identity: composite types are interned,
// structs and enums are nominal.
package types

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import "seam:compiler-bootstrap/source"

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
    offset:      int, // a bitfield: the byte offset of the storage unit of the field type that holds its bits
    bit_offset:  int, // a bitfield: the offset of the low bit in the storage unit
    bit_size:    int, // #bits N; 0 when the field is not a bitfield
    is_using:    bool,
    has_default: bool,
    notes:       []Note,
    file:        ^source.Source_File, // declaration file; nil for built-in fields
    span:        source.Span,
}

// A checked note: @name or @name(args).
Note :: struct {
    name: string,
    args: []Note_Arg,
}

// A constant argument of a note. name is empty for a positional argument.
Note_Arg :: struct {
    name:  string,
    type:  ^Type,
    value: Const_Value,
}

// The value of a constant expression.
Const_Value :: union {
    i128,
    f64,
    bool,
    string,
}

// The bitfield layout rules of the C compiler of the target.
Bitfield_Rules :: enum u8 {
    Msvc,  // a run of bitfields with the same type size shares a storage unit
    Sys_V, // a bitfield goes at the next bit when it does not cross an alignment boundary of its type
}

// @Incomplete: cross compilation selects the rules from the build target, not from the host.
HOST_BITFIELD_RULES :: Bitfield_Rules.Msvc when ODIN_OS == .Windows else Bitfield_Rules.Sys_V

Enum_Member :: struct {
    name:  string,
    value: i128,
    notes: []Note,
}

Type :: struct {
    kind:            Kind,
    size:            int,
    align:           int,
    signed:          bool,                // Int
    is_flags:        bool,                // Enum (enum_flags)
    is_variadic:     bool,                // Proc (last param is variadic ..T, stored as [] T)
    c_call:          bool,                // Proc: #c_call, no hidden context parameter
    c_variadic:      bool,                // Proc: #c_variadic, C varargs after params
    is_any:          bool,                // built-in Any struct
    no_copy:         bool,                // Struct, Union (#no_copy)
    is_file_private: bool,                // Struct, Union, Enum, Distinct: declared under #scope_file
    opaque_owner:    rawptr,              // Struct, Union: the impl module of an opaque interface type; other code uses only pointers to it
    name:            string,              // primitives, structs, unions and enums
    symbol_name:     string,              // stable mangled name for IR and LLVM (polymorphic instances)
    elem:            ^Type,               // Pointer, Relative_Ptr, Array, Slice; the backing type of an Enum
    offset_type:     ^Type,               // Relative_Ptr: signed integer offset type (default s32)
    len:             int,                 // Array
    fields:          []Field,             // Struct, Union
    members:         []Enum_Member,       // Enum
    notes:           []Note,              // Struct, Union, Enum, Distinct: the notes of the declaration
    params:          []^Type,             // Proc
    results:         []^Type,             // Proc, Tuple
    complete:        bool,                // false while a struct or union lays out its fields
    file:            ^source.Source_File, // declaration file for Struct, Union, Enum, Distinct; nil for built-ins
    span:            source.Span,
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
    pointers:               map[^Type]^Type,
    rel_ptrs:               map[Rel_Ptr_Key]^Type,
    slices:                 map[^Type]^Type,
    dyn_arrays:             map[^Type]^Type,
    arrays:                 map[Array_Key]^Type,
    procs:                  [dynamic]^Type,
    tuples:                 [dynamic]^Type,
    allocator:              mem.Allocator,
    // Built-in runtime reflection / Any types (created per compilation).
    t_type_info_tag:        ^Type,
    t_type_info:            ^Type,
    t_type_info_int:        ^Type,
    t_type_info_ptr:        ^Type,
    t_type_info_rel_ptr:    ^Type,
    t_type_info_proc:       ^Type,
    t_type_info_enum:       ^Type,
    t_type_info_struct:     ^Type,
    t_type_info_member:     ^Type,
    t_note:                 ^Type,
    t_note_arg:             ^Type,
    t_type_info_array:      ^Type,
    t_type_info_distinct:   ^Type,
    t_source_code_location: ^Type,
    t_any:                  ^Type,
    t_operating_system:     ^Type,
    t_for_flags:            ^Type,
    t_memory_order:         ^Type, // MemoryOrder of the Thread module; nil until its #intrinsic procedures are resolved
    // typeInfo of an interface and of an interface instance.
    t_interface_proc_kind:  ^Type,
    t_interface_lifecycle:  ^Type,
    t_ti_iface_param:       ^Type,
    t_ti_iface_proc:        ^Type,
    t_ti_iface_const:       ^Type,
    t_ti_iface_type:        ^Type,
    t_ti_interface:         ^Type,
    t_ti_iface_arg:         ^Type,
    t_ti_iface_value:       ^Type,
    t_ti_iface_instance:    ^Type,
}

// The members of the built-in enum OperatingSystem, in order.
Operating_System :: enum u8 {
    Windows,
    Linux,
    MacOS,
}

// The members of MemoryOrder in the Thread module, in order.
Memory_Order :: enum u8 {
    Relaxed,
    Acquire,
    Release,
    Acq_Rel,
    Seq_Cst,
}

// The operating system of the target. The target is the host.
TARGET_OS :: Operating_System.Windows when ODIN_OS == .Windows else Operating_System.MacOS when ODIN_OS == .Darwin else Operating_System.Linux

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
_t_type_ptr := Type{kind = .Pointer, elem = &_t_void, size = POINTER_SIZE, align = POINTER_SIZE, complete = true}
// Type: a value is the *TypeInfo of the type. The representation is a pointer.
@(private)
_t_type := Type{kind = .Distinct, name = "Type", elem = &_t_type_ptr, size = POINTER_SIZE, align = POINTER_SIZE, complete = true}
t_type := &_t_type
@(private)
_t_code_handle := Type{kind = .Int, name = "s64", size = 8, align = 8, signed = true, complete = true}
// Code: a value is a handle of a syntax tree of the compiler. It has no operators.
@(private)
_t_code := Type{kind = .Distinct, name = "Code", elem = &_t_code_handle, size = 8, align = 8, complete = true}
t_code := &_t_code
// TypedCode: Code that is type checked at the call of a macro. It converts implicitly to Code.
@(private)
_t_typed_code := Type{kind = .Distinct, name = "TypedCode", elem = &_t_code_handle, size = 8, align = 8, complete = true}
t_typed_code := &_t_typed_code
// #caller_scope: the type of a macro parameter that names a caller's scope. It has no values.
@(private)
_t_caller_scope := Type{kind = .Distinct, name = "#caller_scope", elem = &_t_void, complete = true}
t_caller_scope := &_t_caller_scope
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
    {"Type", t_type},
    {"Code", t_code},
    {"TypedCode", t_typed_code},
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
    init_runtime_types(t)
}

@(private)
init_runtime_types :: proc(t: ^Table) {
    tag_names   := [?]string{"Void", "Integer", "Float", "Bool", "String", "Pointer", "RelativePointer", "Procedure", "Struct", "Union", "Array", "Enum", "Distinct", "Any", "Type"}
    tag_members := make([]Enum_Member, len(tag_names), t.allocator)
    for name, i in tag_names {
        tag_members[i] = {name = name, value = i128(i)}
    }
    t.t_type_info_tag = new_enum(t, "TypeInfoTag", t_u32, tag_members)
    os_members := []Enum_Member{{name = "Windows", value = 0}, {name = "Linux", value = 1}, {name = "MacOS", value = 2}}
    t.t_operating_system = new_enum(t, "OperatingSystem", t_u8, slice.clone(os_members, t.allocator))

    for_flags_members := []Enum_Member{{name = "Pointer", value = 1}, {name = "Reverse", value = 2}}
    t.t_for_flags = new_enum(t, "ForFlags", t_u32, slice.clone(for_flags_members, t.allocator), is_flags = true)

    ti := runtime_struct(t, "TypeInfo", {{name = "Type", type = t.t_type_info_tag}, {name = "RuntimeSize", type = t_s64}})
    t.t_type_info = ti
    ti_ptr       := pointer_to(t, ti)
    ti_ptr_slice := slice_of(t, ti_ptr)
    info         := Field{name = "Info", type = ti, is_using = true}

    t.t_any = runtime_struct(t, "Any", {{name = "Type", type = ti_ptr}, {name = "ValuePointer", type = pointer_to(t, t_void)}})
    t.t_any.is_any = true

    t.t_note_arg = runtime_struct(t, "NoteArg", {{name = "Name", type = t_string}, {name = "Value", type = t.t_any}})
    t.t_note = runtime_struct(t, "Note", {{name = "Name", type = t_string}, {name = "Args", type = slice_of(t, t.t_note_arg)}})
    notes := slice_of(t, t.t_note)

    t.t_source_code_location = runtime_struct(t, "SourceCodeLocation", {{name = "FullyPathedFilename", type = t_string}, {name = "LineNumber", type = t_s64}, {name = "CharacterNumber", type = t_s64}})

    t.t_type_info_int = runtime_struct(t, "TypeInfoInteger", {info, {name = "Signed", type = t_bool}})
    t.t_type_info_ptr = runtime_struct(t, "TypeInfoPointer", {info, {name = "PointerTo", type = ti_ptr}})
    t.t_type_info_rel_ptr = runtime_struct(t, "TypeInfoRelativePointer", {info, {name = "PointerTo", type = ti_ptr}, {name = "OffsetType", type = pointer_to(t, t.t_type_info_int)}})
    t.t_type_info_proc = runtime_struct(t, "TypeInfoProcedure", {
        info,
        {name = "ArgumentTypes", type = ti_ptr_slice},
        {name = "ReturnTypes", type = ti_ptr_slice},
        {name = "IsVariadic", type = t_bool},
        {name = "IsCCall", type = t_bool},
        {name = "IsCVariadic", type = t_bool},
    })
    t.t_type_info_member = runtime_struct(t, "TypeInfoStructMember", {
        {name = "Name", type = t_string},
        {name = "Type", type = ti_ptr},
        {name = "Offset", type = t_s64},
        {name = "BitOffset", type = t_s64},
        {name = "BitSize", type = t_s64},
        {name = "IsUsing", type = t_bool},
        {name = "Notes", type = notes},
    })
    t.t_type_info_struct = runtime_struct(t, "TypeInfoStruct", {info, {name = "Name", type = t_string}, {name = "Members", type = slice_of(t, t.t_type_info_member)}, {name = "Notes", type = notes}})
    t.t_type_info_enum = runtime_struct(t, "TypeInfoEnum", {
        info,
        {name = "Name", type = t_string},
        {name = "InternalType", type = pointer_to(t, t.t_type_info_int)},
        {name = "Names", type = slice_of(t, t_string)},
        {name = "Values", type = slice_of(t, t_s64)},
        {name = "IsFlags", type = t_bool},
        {name = "Notes", type = notes},
        {name = "MemberNotes", type = slice_of(t, notes)},
    })
    t.t_type_info_array = runtime_struct(t, "TypeInfoArray", {info, {name = "ElementType", type = ti_ptr}, {name = "ArrayCount", type = t_s64}, {name = "IsDynamic", type = t_bool}})
    t.t_type_info_distinct = runtime_struct(t, "TypeInfoDistinct", {info, {name = "Name", type = t_string}, {name = "BaseType", type = ti_ptr}, {name = "Notes", type = notes}})

    kinds := []Enum_Member{{name = "Required", value = 0}, {name = "Default", value = 1}, {name = "Optional", value = 2}, {name = "CompileTime", value = 3}}
    t.t_interface_proc_kind = new_enum(t, "InterfaceProcedureKind", t_u32, slice.clone(kinds, t.allocator))
    lifecycle := []Enum_Member{{name = "None", value = 0}, {name = "Creates", value = 1}, {name = "Borrows", value = 2}, {name = "Destroys", value = 3}}
    t.t_interface_lifecycle = new_enum(t, "InterfaceLifecycle", t_u32, slice.clone(lifecycle, t.allocator))
    strings_slice := slice_of(t, t_string)
    t.t_ti_iface_param = runtime_struct(t, "TypeInfoInterfaceParameter", {{name = "Name", type = t_string}, {name = "Type", type = ti_ptr}, {name = "InterfaceName", type = t_string}})
    t.t_ti_iface_proc = runtime_struct(t, "TypeInfoInterfaceProcedure", {
        {name = "Name", type = t_string},
        {name = "Kind", type = t.t_interface_proc_kind},
        {name = "SignatureText", type = t_string},
        {name = "ParameterNames", type = strings_slice},
        {name = "Lifecycle", type = t.t_interface_lifecycle},
        {name = "LifecycleArgument", type = t_string},
        {name = "Notes", type = notes},
        {name = "IsConditional", type = t_bool},
    })
    t.t_ti_iface_const = runtime_struct(t, "TypeInfoInterfaceConstant", {{name = "Name", type = t_string}, {name = "IsRequired", type = t_bool}, {name = "Text", type = t_string}, {name = "IsConditional", type = t_bool}})
    t.t_ti_iface_type = runtime_struct(t, "TypeInfoInterfaceType", {{name = "Name", type = t_string}, {name = "IsOpaque", type = t_bool}, {name = "IsConditional", type = t_bool}})
    t.t_ti_interface = runtime_struct(t, "TypeInfoInterface", {
        {name = "Name", type = t_string},
        {name = "Parameters", type = slice_of(t, t.t_ti_iface_param)},
        {name = "Procedures", type = slice_of(t, t.t_ti_iface_proc)},
        {name = "Constants", type = slice_of(t, t.t_ti_iface_const)},
        {name = "Types", type = slice_of(t, t.t_ti_iface_type)},
        {name = "Implementations", type = strings_slice},
    })
    t.t_ti_iface_arg = runtime_struct(t, "TypeInfoInterfaceArgument", {{name = "Name", type = t_string}, {name = "Value", type = t_string}})
    t.t_ti_iface_value = runtime_struct(t, "TypeInfoInterfaceValue", {{name = "Name", type = t_string}, {name = "Value", type = t.t_any}})
    t.t_ti_iface_instance = runtime_struct(t, "TypeInfoInterfaceInstance", {
        {name = "Interface", type = pointer_to(t, t.t_ti_interface)},
        {name = "ImplName", type = t_string},
        {name = "Arguments", type = slice_of(t, t.t_ti_iface_arg)},
        {name = "Constants", type = slice_of(t, t.t_ti_iface_value)},
    })
}

// A built-in struct with the fields in order.
@(private)
runtime_struct :: proc(t: ^Table, name: string, fields: []Field) -> ^Type {
    s := new_struct(t, name)
    set_fields(s, slice.clone(fields, t.allocator))
    return s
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
    d := new_type(t, {kind = .Dynamic_Array, elem = elem, size = 40, align = 8, complete = true})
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

proc_type :: proc(t: ^Table, params, results: []^Type, is_variadic := false, c_call := false, c_variadic := false) -> ^Type {
    for p in t.procs {
        if p.is_variadic == is_variadic && p.c_call == c_call && p.c_variadic == c_variadic && same_list(p.params, params) && same_list(p.results, results) {
            return p
        }
    }
    p := new_type(t, {
        kind        = .Proc,
        params      = clone(t, params),
        results     = clone(t, results),
        is_variadic = is_variadic,
        c_call      = c_call,
        c_variadic  = c_variadic,
        size        = POINTER_SIZE,
        align       = POINTER_SIZE,
        complete    = true,
    })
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

// Lays out the fields in order with C alignment rules. Bitfields follow the given rules.
set_fields :: proc(s: ^Type, fields: []Field, rules := HOST_BITFIELD_RULES) {
    bit_pos, align := 0, 1       // bit_pos: the end of the data so far, in bits
    unit_size, unit_used := 0, 0 // Msvc: the open storage unit and its used bits
    for &f in fields {
        a := max(f.type.align, 1)
        align = max(align, a)
        if f.bit_size == 0 {
            f.offset = align_forward((bit_pos + 7) / 8, a)
            bit_pos = (f.offset + f.type.size) * 8
            unit_size = 0
            continue
        }
        size := f.type.size
        switch rules {
        case .Msvc:
            if unit_size == size && unit_used + f.bit_size <= size * 8 {
                f.offset = bit_pos / 8 - size
                f.bit_offset = unit_used
            } else {
                f.offset = align_forward((bit_pos + 7) / 8, a)
                f.bit_offset = 0
                bit_pos = (f.offset + size) * 8
                unit_size = size
                unit_used = 0
            }
            unit_used += f.bit_size
        case .Sys_V:
            unit_bits := a * 8
            if bit_pos / unit_bits != (bit_pos + f.bit_size - 1) / unit_bits {
                bit_pos = align_forward(bit_pos, unit_bits)
            }
            f.offset = bit_pos / unit_bits * a
            f.bit_offset = bit_pos - f.offset * 8
            bit_pos += f.bit_size
        }
    }
    s.fields = fields
    s.align = align
    s.size = align_forward((bit_pos + 7) / 8, align)
    s.complete = true
}

// True when the struct has a #bits field.
has_bitfields :: proc(s: ^Type) -> bool {
    for f in s.fields {
        if f.bit_size > 0 {
            return true
        }
    }
    return false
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

// True for Type and distinct types of it. The underlying pointer allows no pointer operations.
is_type_value :: proc(t: ^Type) -> bool {
    return underlying(t) == &_t_type_ptr
}

is_code :: proc(t: ^Type) -> bool {
    return underlying(t) == &_t_code_handle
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
    return u.kind == .Int && u != &_t_code_handle || u.kind == .Untyped_Int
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
    if to.is_any && from.kind != .Void && from.kind != .Tuple && !is_untyped(from) {
        return true
    }
    if from == t_typed_code && to == t_code {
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
        for pt, i in t.params {
            if i > 0 {
                strings.write_string(b, ", ")
            }
            if t.is_variadic && i == len(t.params) - 1 && pt.kind == .Slice {
                strings.write_string(b, "..")
                write(b, pt.elem)
            } else {
                write(b, pt)
            }
        }
        if t.c_variadic {
            strings.write_string(b, len(t.params) > 0 ? ", .." : "..")
        }
        strings.write_byte(b, ')')
        if len(t.results) > 0 {
            strings.write_string(b, " -> ")
            write_list(b, t.results)
        }
        if t.c_call {
            strings.write_string(b, " #c_call")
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
