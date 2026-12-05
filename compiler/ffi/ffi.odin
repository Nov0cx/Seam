// Binding of the parts of libffi (vendor/libffi) that the interpreter uses: call a C function.
package ffi

// DEFAULT_ABI is FFI_DEFAULT_ABI of ffitarget.h for the target.
when ODIN_OS == .Windows && ODIN_ARCH == .amd64 {
    foreign import lib "../../vendor/libffi/windows-amd64/ffi.lib"
    DEFAULT_ABI :: Abi(1) // FFI_WIN64
} else when ODIN_OS == .Windows && ODIN_ARCH == .arm64 {
    foreign import lib "../../vendor/libffi/windows-arm64/ffi.lib"
    DEFAULT_ABI :: Abi(2) // FFI_WIN64
} else when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
    foreign import lib "../../vendor/libffi/linux-amd64/libffi.a"
    DEFAULT_ABI :: Abi(2) // FFI_UNIX64
} else when ODIN_OS == .Linux && ODIN_ARCH == .arm64 {
    foreign import lib "../../vendor/libffi/linux-arm64/libffi.a"
    DEFAULT_ABI :: Abi(1) // FFI_SYSV
} else when ODIN_OS == .Darwin && ODIN_ARCH == .amd64 {
    foreign import lib "../../vendor/libffi/darwin-amd64/libffi.a"
    DEFAULT_ABI :: Abi(2) // FFI_UNIX64
} else when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 {
    foreign import lib "../../vendor/libffi/darwin-arm64/libffi.a"
    DEFAULT_ABI :: Abi(1) // FFI_SYSV
}

Abi :: distinct i32

Status :: enum i32 {
    OK,
    BAD_TYPEDEF,
    BAD_ABI,
    BAD_ARGTYPE,
}

// The type codes of ffi_type.
TYPE_VOID    :: 0
TYPE_FLOAT   :: 2
TYPE_DOUBLE  :: 3
TYPE_UINT8   :: 5
TYPE_SINT8   :: 6
TYPE_UINT16  :: 7
TYPE_SINT16  :: 8
TYPE_UINT32  :: 9
TYPE_SINT32  :: 10
TYPE_UINT64  :: 11
TYPE_SINT64  :: 12
TYPE_STRUCT  :: 13
TYPE_POINTER :: 14

Type :: struct {
    size:      uint,
    alignment: u16,
    type:      u16,
    elements:  [^]^Type, // TYPE_STRUCT: the fields, ending with nil
}

Cif :: struct {
    abi:       Abi,
    nargs:     u32,
    arg_types: [^]^Type,
    rtype:     ^Type,
    bytes:     u32,
    flags:     u32,
    extra:     u32, // FFI_EXTRA_CIF_FIELDS of aarch64 on Windows and macOS
}

// The return value buffer of call must have at least this size: small integers are widened to it.
ARG_SIZE :: 8

@(default_calling_convention = "c", link_prefix = "ffi_")
foreign lib {
    prep_cif     :: proc(cif: ^Cif, abi: Abi, nargs: u32, rtype: ^Type, atypes: [^]^Type) -> Status ---
    prep_cif_var :: proc(cif: ^Cif, abi: Abi, nfixed: u32, ntotal: u32, rtype: ^Type, atypes: [^]^Type) -> Status ---
    call         :: proc(cif: ^Cif, fn: rawptr, rvalue: rawptr, avalue: [^]rawptr) ---
}

// The basic types. libffi reads only their fields, so these are equal to the ffi_type_* variables of the library.
type_void    := Type{1, 1, TYPE_VOID, nil}
type_uint8   := Type{1, 1, TYPE_UINT8, nil}
type_sint8   := Type{1, 1, TYPE_SINT8, nil}
type_uint16  := Type{2, 2, TYPE_UINT16, nil}
type_sint16  := Type{2, 2, TYPE_SINT16, nil}
type_uint32  := Type{4, 4, TYPE_UINT32, nil}
type_sint32  := Type{4, 4, TYPE_SINT32, nil}
type_uint64  := Type{8, 8, TYPE_UINT64, nil}
type_sint64  := Type{8, 8, TYPE_SINT64, nil}
type_float   := Type{4, 4, TYPE_FLOAT, nil}
type_double  := Type{8, 8, TYPE_DOUBLE, nil}
type_pointer := Type{8, 8, TYPE_POINTER, nil}
