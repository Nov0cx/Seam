// Seam IR: basic blocks, typed virtual registers, locals in stack slots, no phi nodes.
// The interpreter and the LLVM backend read this form.
package ir

import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// A virtual register. Each register is written by one instruction only.
// The first registers of a procedure are its parameters.
Reg        :: distinct u32
Slot       :: distinct u32 // the address of a stack slot
Global     :: distinct u32 // the address of a global
Proc_Ref   :: distinct u32 // a procedure of the module
String_Ref :: distinct u32 // a string constant of the module
Agg_Ref    :: distinct u32 // a constant aggregate initializer of the module

Const_Int :: struct {
    value: i128,
}

Const_Float :: struct {
    value: f64,
}

// Constant aggregate initializer (struct, union, or array) used for globals.
Const_Agg :: struct {
    type:        ^types.Type,
    elems:       []Value, // Struct: one per field; Array: one per element; Union: 0 or 1 element
    union_field: int,     // Union: field index for elems[0] when len(elems) == 1
}

// The zero value of the instruction type. Also for structs, arrays, strings and slices.
Zero :: struct {}

// A pointer constant is a Const_Int with a pointer type; null is 0. A procedure constant is only null.
Value :: union {
    Reg,
    Const_Int,
    Const_Float,
    Zero,
    Slot,
    Global,
    Proc_Ref,
    String_Ref,
    Agg_Ref,
}

Block_Id :: distinct u32

NO_REG :: Reg(max(u32))

Op :: enum u8 {
    // Arithmetic. Add, Sub, Mul and Neg work on ints and floats.
    Add,
    Sub,
    Mul,
    Div_S,
    Div_U,
    Div_F,
    Rem_S,
    Rem_U,
    Neg,
    And,
    Or,
    Xor,
    Not, // bitwise not; on bool: logical not
    Shl,
    Shr_S,
    Shr_U,
    Cmp, // result bool; the compare kind is in cmp

    // Conversions to the instruction type.
    Trunc,
    Zext,
    Sext,
    F_Trunc,
    F_Ext,
    S_To_F,
    U_To_F,
    F_To_S,
    F_To_U,
    Ptr_To_Int,
    Int_To_Ptr,
    Ptr_Cast,

    // Memory. Aggregates load and store as one value.
    // A string and a slice [] T are {data, count}: field index 0 and 1.
    Load,       // args[0] address
    Store,      // args[0] address, args[1] value; type is the stored type
    Field_Addr, // args[0] address of a struct, field index in index; type is the field type
    Index_Addr, // args[0] address of the first element, args[1] index; type is the element type
    Extract,    // args[0] tuple, string or slice, index in index
    Make_Tuple, // args[0..n] tuple elements; type is Tuple

    // Calls. args[0] is the callee; the result is a tuple for more than one result.
    Call,

    // Runtime checks. Bounds and shift checks are omitted by backends in release builds.
    Bounds_Check,       // args[0] index (s64), args[1] count (s64); type is s64
    Slice_Bounds_Check, // args[0] lo (s64), args[1] hi (s64), optional args[2] count (s64); index 0 = ..<, 1 = ..=
    Shift_Check,        // args[0] count, type is count type, index is target bit width (8/16/32/64)
    Compiler_Report,    // args: message (string), file (string), line (s64), column (s64); only in compile-time code
    Compiler_Call,      // a #compiler procedure, Compiler_Proc in index; args: the address of each argument, then of the result; only in compile-time code
    Code_Quote,         // a #code with #unquote; index: the Code of its template; args: the address of each #unquote value, then of the Code result; only in compile-time code

    // Atomics. The memory order is in order. T is an integer, enum, pointer, bool or float.
    Atomic_Load,    // args[0] address; type is T
    Atomic_Store,   // args[0] address, args[1] value; type is T
    Atomic_RMW,     // args[0] address, args[1] operand; type is T; Atomic_Op in index; result: the old value.
    //                 A pointer T with Add or Sub has an s64 operand (bytes).
    Atomic_Cmpxchg, // args[0] address, args[1] expected, args[2] desired; type is Tuple{T, bool}; the failure
    //                 order in index (bits 0..7), weak when bit 8 is set; result: the old value, true when stored
    Fence,          // index 1: only against a signal handler on the same thread
    Cpu_Relax,      // a hint in a spin-wait loop

    // Floating-point math intrinsics. type is f32 or f64.
    Math_Sqrt,  // args[0]
    Math_Floor, // args[0]
    Math_Ceil,  // args[0]
    Math_Trunc, // args[0]
    Math_Round, // args[0]
    Math_Abs,   // args[0]
    Math_Fma,   // args[0] * args[1] + args[2]

    // A system call: args are the number and 0 to 6 arguments, all s64; type is s64.
    Syscall,

    // Terminators.
    Br,    // to then_block
    Br_If, // args[0] cond, then_block, else_block
    Ret,   // args are the results
    Unreachable,
}

// The #compiler procedures of the Compiler module.
Compiler_Proc :: enum u8 {
    None,
    Create_Workspace,     // (name: string) -> Workspace
    Current_Workspace,    // () -> Workspace
    Get_Build_Options,    // (w: Workspace) -> BuildOptions
    Set_Build_Options,    // (opts: BuildOptions, w: Workspace)
    Set_Build_Options_Dc, // (opts: BuildOptionsDuringCompile)
    Add_Build_File,       // (path: string, w: Workspace)
    Add_Build_String,     // (text: string, w: Workspace)
    Begin_Intercept,      // (w: Workspace)
    End_Intercept,        // (w: Workspace)
    Wait_For_Message,     // () -> *Message
    Check_All_Impls,      // (w: Workspace)
    Implementations_Of,   // (inst: *MessageInterfaceInstance) -> [] string
    Read_File,            // (path: string) -> string, bool
    List_Files,           // (dir: string) -> [] string, bool
    Get_Env,              // (name: string) -> string, bool
    Get_Nodes,            // (code: Code) -> *CodeNode
    Get_Code,             // (node: *CodeNode) -> Code
    Node_Children,        // (node: *CodeNode) -> [] **CodeNode
    Make_Ident,           // (name: string) -> Code
    Make_Literal,         // (value: Any) -> Code
    Make_Call,            // (procedure: Code, arguments: [] Code) -> Code
    Make_Block,           // (statements: [] Code) -> Code
    Make_Procedure,       // (parameters: [] Code, results: [] Code, body: Code) -> Code
    Make_Procedure_Text,  // (signature: string, body: Code) -> Code
}

// The Seam name of each #compiler procedure.
COMPILER_PROC_NAMES := [Compiler_Proc]string{
    .None                 = "",
    .Create_Workspace     = "compilerCreateWorkspace",
    .Current_Workspace    = "getCurrentWorkspace",
    .Get_Build_Options    = "getBuildOptions",
    .Set_Build_Options    = "setBuildOptions",
    .Set_Build_Options_Dc = "setBuildOptionsDc",
    .Add_Build_File       = "addBuildFile",
    .Add_Build_String     = "addBuildString",
    .Begin_Intercept      = "compilerBeginIntercept",
    .End_Intercept        = "compilerEndIntercept",
    .Wait_For_Message     = "compilerWaitForMessage",
    .Check_All_Impls      = "checkAllImplementations",
    .Implementations_Of   = "implementationsOf",
    .Read_File            = "compilerReadFile",
    .List_Files           = "compilerListFiles",
    .Get_Env              = "compilerGetEnv",
    .Get_Nodes            = "compilerGetNodes",
    .Get_Code             = "compilerGetCode",
    .Node_Children        = "codeNodeChildren",
    .Make_Ident           = "makeIdent",
    .Make_Literal         = "makeLiteral",
    .Make_Call            = "makeCall",
    .Make_Block           = "makeBlock",
    .Make_Procedure       = "makeProcedure",
    .Make_Procedure_Text  = "makeProcedure",
}

// The parameter count of each #compiler procedure: it tells overloads with one name apart.
COMPILER_PROC_PARAMS := [Compiler_Proc]int{
    .None                 = 0,
    .Create_Workspace     = 1,
    .Current_Workspace    = 0,
    .Get_Build_Options    = 1,
    .Set_Build_Options    = 2,
    .Set_Build_Options_Dc = 1,
    .Add_Build_File       = 2,
    .Add_Build_String     = 2,
    .Begin_Intercept      = 1,
    .End_Intercept        = 1,
    .Wait_For_Message     = 0,
    .Check_All_Impls      = 1,
    .Implementations_Of   = 1,
    .Read_File            = 1,
    .List_Files           = 1,
    .Get_Env              = 1,
    .Get_Nodes            = 1,
    .Get_Code             = 1,
    .Node_Children        = 1,
    .Make_Ident           = 1,
    .Make_Literal         = 1,
    .Make_Call            = 2,
    .Make_Block           = 1,
    .Make_Procedure       = 3,
    .Make_Procedure_Text  = 2,
}

Cmp_Kind :: enum u8 {
    Eq,
    Ne,
    Lt_S,
    Le_S,
    Gt_S,
    Ge_S,
    Lt_U,
    Le_U,
    Gt_U,
    Ge_U,
    Lt_F,
    Le_F,
    Gt_F,
    Ge_F,
}

Branch_Weight :: enum u8 {
    None,
    Likely,
    Unlikely,
}

// The operation of Atomic_RMW. Min and Max compare signed or unsigned by the type, or as floats.
Atomic_Op :: enum u8 {
    Xchg,
    Add,
    Sub,
    And,
    Or,
    Xor,
    Nand,
    Min,
    Max,
    Inc_Wrap, // old >= operand ? 0 : old + 1 (unsigned)
    Dec_Wrap, // old == 0 || old > operand ? operand : old - 1 (unsigned)
}

Memory_Order :: types.Memory_Order

CMPXCHG_WEAK :: 0x100

Instr :: struct {
    op:         Op,
    cmp:        Cmp_Kind,
    weight:     Branch_Weight, // Br_If
    order:      Memory_Order,  // atomics and Fence
    dst:        Reg,           // NO_REG when the instruction writes no register
    type:       ^types.Type,   // the result type; for Store and Cmp the operand type
    args:       []Value,
    index:      int,  // Field_Addr, Extract, Atomic_RMW, Atomic_Cmpxchg, Fence
    tail:       bool, // Call: a guaranteed tail call; only Extracts of its result and a Ret of them follow
    then_block: Block_Id,
    else_block: Block_Id,
    span:       source.Span,
    scope:      Scope_Id,
}

Block :: struct {
    instrs: [dynamic]Instr, // the last one is a terminator
}

// Callee information for an inline scope (one #force_inline call site).
Inline_Info :: struct {
    callee:     Proc_Ref, // valid when has_callee is true
    has_callee: bool,
    name:       string, // IR name when !has_callee
    debug_name: string, // display name when !has_callee
    type:       ^types.Type,
    file:       ^source.Source_File,
    span:       source.Span,
}

// A lexical scope of a procedure. 0 is the body; n > 0 is Proc.scopes[n - 1].
Scope_Id :: distinct int

Scope_Info :: struct {
    parent:  Scope_Id,     // less than the id of the scope
    span:    source.Span,  // lexical block start, or call site span when inlined != nil
    inlined: ^Inline_Info, // non-nil: root scope of an inlined procedure call
}

Slot_Info :: struct {
    type:   ^types.Type,
    name:   string, // for reading the IR and for debug info
    // Debug info of a slot that holds a variable of the source. A temporary has is_var == false.
    is_var: bool,
    span:   source.Span, // the declaration of the variable
    scope:  Scope_Id,
    arg:    int, // 1 + the parameter index; 0 for a local variable
}

// A by-reference parameter that the procedure only reads: the parameter register is the address of the
// variable, and there is no slot.
Ref_Param :: struct {
    index: int,
    info:  Slot_Info,
}

// One step from a base address to a derived variable: add byte offset, then dereference when deref is true.
Addr_Step :: struct {
    offset: int,
    deref:  bool,
}

// A debug variable whose address comes from a Slot, Reg or Global plus optional dereference and offset steps.
// Used for 'context' and members brought in by 'using' parameters.
Debug_Var :: struct {
    info:  Slot_Info,
    base:  Value, // Slot, Reg or Global
    deref: bool,  // true when base holds a pointer to the struct (e.g. a 'using p: *S' parameter slot)
    steps: []Addr_Step,
}

Proc :: struct {
    name:       string,
    debug_name: string,      // optional human-readable name for debug info (e.g. polymorphic instances)
    type:       ^types.Type, // a Proc type
    slots:      [dynamic]Slot_Info,
    scopes:     [dynamic]Scope_Info,
    ref_params: [dynamic]Ref_Param,
    debug_vars: [dynamic]Debug_Var,
    blocks:     [dynamic]Block,
    reg_types:  [dynamic]^types.Type, // indexed by Reg
    file:       ^source.Source_File,  // nil falls back to Module.file
    span:       source.Span,
    cold:       bool,
    c_name:     string, // the C symbol of a #foreign procedure (no blocks) or an #export procedure
    export:     bool,   // c_name is a definition with external linkage
}

Global_Info :: struct {
    name:         string,
    type:         ^types.Type,
    value:        Value,       // nil: zero
    data:         ^Const_Data, // the initializer as bytes; value is nil when set
    thread_local: bool,        // each thread has its own copy
    // The declaration of a variable of the source; file is nil for a global of the compiler.
    file:         ^source.Source_File,
    span:         source.Span,
}

// The bytes of a global initializer, with pointers to fill in. A #run result becomes this form.
Const_Data :: struct {
    bytes:  []byte, // the size of the global type; pointer fields are zero
    relocs: []Data_Reloc,
}

// A pointer at bytes[offset:][:POINTER_SIZE]: the address of a Global plus addend, or a Proc_Ref.
Data_Reloc :: struct {
    offset: int,
    target: Value, // Global or Proc_Ref
    addend: int,   // Global only
}

// The implicit context: when context_ptr is set, each procedure whose type is not #c_call
// has a hidden last parameter of type context_ptr, and each call of such a procedure
// passes the context pointer as its last argument.
Module :: struct {
    file:            ^source.Source_File,
    context_ptr:     ^types.Type, // *Context; nil: no procedure has a context parameter
    default_context: Global,      // the Context with all default values; valid when context_ptr is set
    procs:           [dynamic]^Proc,
    globals:         [dynamic]Global_Info,
    strings:         [dynamic]string,
    aggregates:      [dynamic]Const_Agg,
    libraries:       [dynamic]Library,
}

// A C library to link: a file path, or a system library name.
Library :: struct {
    name:   string,
    system: bool,
}

// True for a #foreign procedure: a C function without blocks.
is_foreign :: proc(p: ^Proc) -> bool {
    return p.c_name != "" && !p.export
}

// A #foreign procedure: a C function without blocks.
make_foreign_proc :: proc(m: ^Module, name, c_name: string, type: ^types.Type, allocator := context.allocator) -> (^Proc, Proc_Ref) {
    p := new(Proc, allocator)
    p.name = name
    p.c_name = c_name
    p.type = type
    append(&m.procs, p)
    return p, Proc_Ref(len(m.procs) - 1)
}

// A procedure with one register for each parameter, the context and each by-reference result, and one
// empty entry block.
make_proc :: proc(m: ^Module, name: string, type: ^types.Type, allocator := context.allocator) -> (^Proc, Proc_Ref) {
    p := new(Proc, allocator)
    p.name = name
    p.type = type
    p.slots = make([dynamic]Slot_Info, allocator)
    p.scopes = make([dynamic]Scope_Info, allocator)
    p.ref_params = make([dynamic]Ref_Param, allocator)
    p.debug_vars = make([dynamic]Debug_Var, allocator)
    p.blocks = make([dynamic]Block, allocator)
    p.reg_types = make([dynamic]^types.Type, allocator)
    for t in type.params {
        append(&p.reg_types, t)
    }
    if has_context_param(m, type) {
        append(&p.reg_types, m.context_ptr)
    }
    for t, i in type.results {
        if result_by_ref(type, i) {
            append(&p.reg_types, t)
        }
    }
    add_block(p)
    append(&m.procs, p)
    return p, Proc_Ref(len(m.procs) - 1)
}

add_block :: proc(p: ^Proc) -> Block_Id {
    append(&p.blocks, Block{instrs = make([dynamic]Instr, p.blocks.allocator)})
    return Block_Id(len(p.blocks) - 1)
}

add_slot :: proc(p: ^Proc, type: ^types.Type, name: string) -> Slot {
    append(&p.slots, Slot_Info{type = type, name = name})
    return Slot(len(p.slots) - 1)
}

// A new scope inside parent.
add_scope :: proc(p: ^Proc, parent: Scope_Id, span: source.Span) -> Scope_Id {
    append(&p.scopes, Scope_Info{parent = parent, span = span})
    return Scope_Id(len(p.scopes))
}

// A new inline scope inside parent for a #force_inline call at call_span.
add_inline_scope :: proc(p: ^Proc, parent: Scope_Id, call_span: source.Span, info: Inline_Info) -> Scope_Id {
    inl := new(Inline_Info, p.scopes.allocator)
    inl^ = info
    append(&p.scopes, Scope_Info{parent = parent, span = call_span, inlined = inl})
    return Scope_Id(len(p.scopes))
}

// The source file of instructions and variables in scope s of p.
scope_file :: proc(m: ^Module, p: ^Proc, s: Scope_Id) -> ^source.Source_File {
    cur := s
    for cur > 0 {
        info := p.scopes[cur - 1]
        if info.inlined != nil {
            return info.inlined.file != nil ? info.inlined.file : m.file
        }
        cur = info.parent
    }
    return p.file != nil ? p.file : m.file
}

// The procedure type of the procedure (or inlined callee) that owns scope s.
scope_proc_type :: proc(p: ^Proc, s: Scope_Id) -> ^types.Type {
    cur := s
    for cur > 0 {
        info := p.scopes[cur - 1]
        if info.inlined != nil {
            return info.inlined.type
        }
        cur = info.parent
    }
    return p.type
}

param :: proc(i: int) -> Reg {
    return Reg(i)
}

// True when procedures of type t take the hidden context parameter.
has_context_param :: proc(m: ^Module, t: ^types.Type) -> bool {
    return m.context_ptr != nil && !types.underlying(t).c_call
}

// The hidden context parameter of p. Valid only when has_context_param(m, p.type).
context_param :: proc(p: ^Proc) -> Reg {
    return Reg(len(p.type.params))
}

// The largest parameter or result that a procedure which is not #c_call passes as a value.
MAX_BY_VALUE_SIZE :: 16

// True when parameter i of procedures of type t is passed by reference: a larger parameter of a
// procedure that is not #c_call. The caller passes the address of the value and the parameter
// register is an address of the parameter type. The callee does not write through it.
param_by_ref :: proc(t: ^types.Type, i: int) -> bool {
    pt := types.underlying(t)
    return !pt.c_call && pt.params[i].size > MAX_BY_VALUE_SIZE
}

// True when result i of procedures of type t is returned by reference: a result of a procedure that is
// not #c_call that is larger than 16 bytes or does not fit in the result registers. The caller passes the address of the destination in a hidden
// parameter, after the context. The callee writes the result through it before Ret. Ret and the
// result of Call hold only the other results.
result_by_ref :: proc(t: ^types.Type, i: int) -> bool {
    pt := types.underlying(t)
    if pt.c_call {
        return false
    }
    // The parts of the results go into two INTEGER and two SSE result registers, from left to right.
    // A result that does not fit in the free registers is returned by reference.
    free_int, free_sse := MAX_RESULT_INT_PARTS, MAX_RESULT_SSE_PARTS
    for r, k in pt.results {
        by_ref := r.size > MAX_BY_VALUE_SIZE
        if !by_ref {
            n_int, n_sse := types.part_counts(types.parts_of(r))
            if n_int <= free_int && n_sse <= free_sse {
                free_int -= n_int
                free_sse -= n_sse
            } else {
                by_ref = true
            }
        }
        if k == i {
            return by_ref
        }
    }
    unreachable()
}

// True when procedures of types a and b, which are not #c_call, take their parameters and give their
// results in the same registers and stack slots: a tail call from one to the other can reuse the frame.
same_abi_signature :: proc(a, b: ^types.Type) -> bool {
    sa := abi_signature(a, context.temp_allocator)
    sb := abi_signature(b, context.temp_allocator)
    if len(sa.params) != len(sb.params) || len(sa.results) != len(sb.results) {
        return false
    }
    for x, i in sa.params {
        if x != sb.params[i] {
            return false
        }
    }
    for x, i in sa.results {
        if x != sb.results[i] {
            return false
        }
    }
    return true
}

// One register or stack value of the Seam ABI: an integer, a float or a pointer of a number of bits.
Abi_Value :: struct {
    kind: enum u8 {
        Int,
        Float,
        Ptr,
    },
    bits: int,
}

// The values that a procedure of type t, not #c_call, takes and gives: the by-reference result
// addresses and the parameters (a scalar, a part, or the address of a by-reference value), and the
// parts of the value results.
abi_signature :: proc(t: ^types.Type, allocator := context.allocator) -> (sig: struct {
    params, results: [dynamic]Abi_Value,
}) {
    pt := types.underlying(t)
    sig.params = make([dynamic]Abi_Value, allocator)
    sig.results = make([dynamic]Abi_Value, allocator)
    for _, i in pt.results {
        if result_by_ref(t, i) {
            append(&sig.params, Abi_Value{.Ptr, 64})
        }
    }
    for p, i in pt.params {
        if param_by_ref(t, i) {
            append(&sig.params, Abi_Value{.Ptr, 64})
        } else {
            append_abi_values(&sig.params, p)
        }
    }
    for r, i in pt.results {
        if !result_by_ref(t, i) {
            append_abi_values(&sig.results, r)
        }
    }
    return
}

@(private = "file")
append_abi_values :: proc(list: ^[dynamic]Abi_Value, t: ^types.Type) {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Bool:
        append(list, Abi_Value{.Int, 8})
    case .Int:
        append(list, Abi_Value{.Int, u.size * 8})
    case .Enum:
        append(list, Abi_Value{.Int, u.elem.size * 8})
    case .Relative_Ptr:
        append(list, Abi_Value{.Int, u.offset_type.size * 8})
    case .Float:
        append(list, Abi_Value{.Float, u.size * 8})
    case .Pointer, .Proc:
        append(list, Abi_Value{.Ptr, 64})
    case:
        p := types.parts_of(t)
        for i in 0 ..< p.count {
            if p.class[i] == .Integer {
                append(list, Abi_Value{.Int, p.data_end[i] * 8})
            } else {
                append(list, Abi_Value{.Float, p.data_end[i] <= 4 ? 32 : 64})
            }
        }
    }
}

// The result registers of a procedure that is not #c_call: RAX and RDX, XMM0 and XMM1.
MAX_RESULT_INT_PARTS :: 2
MAX_RESULT_SSE_PARTS :: 2

// The number of results of procedures of type t that are returned by reference.
by_ref_result_count :: proc(t: ^types.Type) -> int {
    n := 0
    for _, i in types.underlying(t).results {
        if result_by_ref(t, i) {
            n += 1
        }
    }
    return n
}

// The results of procedures of type t that Ret and Call hold: the results not returned by reference.
value_results :: proc(t: ^types.Type, allocator := context.temp_allocator) -> []^types.Type {
    pt  := types.underlying(t)
    res := make([dynamic]^types.Type, 0, len(pt.results), allocator)
    for rt, i in pt.results {
        if !result_by_ref(t, i) {
            append(&res, rt)
        }
    }
    return res[:]
}

// The hidden parameter of p with the address of result i. Valid only when result_by_ref(p.type, i).
result_param :: proc(m: ^Module, p: ^Proc, i: int) -> Reg {
    r := len(p.type.params) + (has_context_param(m, p.type) ? 1 : 0)
    for k in 0 ..< i {
        if result_by_ref(p.type, k) {
            r += 1
        }
    }
    return Reg(r)
}

// True when parameter register r of p holds an address: a by-reference parameter or result.
is_addr_param :: proc(m: ^Module, p: ^Proc, r: Reg) -> bool {
    if int(r) < len(p.type.params) {
        return param_by_ref(p.type, int(r))
    }
    return int(r) >= len(p.type.params) + (has_context_param(m, p.type) ? 1 : 0) && int(r) < param_count(m, p)
}

// The number of parameter registers of p, with the context and the by-reference results.
param_count :: proc(m: ^Module, p: ^Proc) -> int {
    return len(p.type.params) + (has_context_param(m, p.type) ? 1 : 0) + by_ref_result_count(p.type)
}

add_string :: proc(m: ^Module, s: string) -> String_Ref {
    append(&m.strings, s)
    return String_Ref(len(m.strings) - 1)
}

add_aggregate :: proc(m: ^Module, type: ^types.Type, elems: []Value, union_field := 0) -> Agg_Ref {
    cloned := clone_args(elems, m.aggregates.allocator)
    append(&m.aggregates, Const_Agg{type = type, elems = cloned, union_field = union_field})
    return Agg_Ref(len(m.aggregates) - 1)
}

// Appends an instruction to a block. A result type gives it a new register.
emit :: proc(p: ^Proc, b: Block_Id, instr: Instr) -> Reg {
    i := instr
    i.dst = NO_REG
    if has_result(i) {
        append(&p.reg_types, i.op == .Cmp ? types.t_bool : i.type)
        i.dst = Reg(len(p.reg_types) - 1)
    }
    if len(i.args) > 0 {
        i.args = clone_args(i.args, p.blocks.allocator)
    }
    append(&p.blocks[b].instrs, i)
    return i.dst
}

has_result :: proc(i: Instr) -> bool {
    #partial switch i.op {
    case .Store, .Atomic_Store, .Fence, .Cpu_Relax, .Bounds_Check, .Slice_Bounds_Check, .Shift_Check, .Compiler_Report, .Compiler_Call, .Code_Quote, .Br, .Br_If, .Ret, .Unreachable:
        return false
    case .Call:
        return i.type != nil && i.type != types.t_void
    }
    return true
}

is_terminator :: proc(op: Op) -> bool {
    #partial switch op {
    case .Br, .Br_If, .Ret, .Unreachable:
        return true
    }
    return false
}

@(private)
clone_args :: proc(args: []Value, allocator := context.allocator) -> []Value {
    c := make([]Value, len(args), allocator)
    copy(c, args)
    return c
}
