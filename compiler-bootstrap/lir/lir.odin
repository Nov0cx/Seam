// Lowered IR: the form that the backends read. It holds the code generation decisions for one target:
// machine types, the parts of the calling conventions, stack slots with a size and an alignment,
// and expanded checks. The codegen package makes it from Seam IR.
package lir

import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// A machine type: an integer of 8 to 64 bits (a multiple of 8), f32 or f64, a pointer, or the
// <2 x float> part of the System V C ABI.
Kind :: enum u8 {
    Int,
    Float,
    Ptr,
    F32x2,
}

Type :: struct {
    kind: Kind,
    bits: u8,
}

I8    :: Type{.Int, 8}
I16   :: Type{.Int, 16}
I32   :: Type{.Int, 32}
I64   :: Type{.Int, 64}
F32   :: Type{.Float, 32}
F64   :: Type{.Float, 64}
PTR   :: Type{.Ptr, 64}
F32X2 :: Type{.F32x2, 64}

int_type :: proc(bits: int) -> Type {
    return {.Int, u8(bits)}
}

// The size of a value of type t in memory.
byte_size :: proc(t: Type) -> int {
    return int(t.bits) / 8
}

// A virtual register. Each register is written by one instruction or is a parameter.
// The first registers of a procedure are its parameters.
Reg      :: distinct u32
Slot     :: distinct u32 // the address of a stack slot
Global   :: distinct u32 // the address of a global
Proc_Ref :: distinct u32 // the address of a procedure
Sig_Ref  :: distinct u32 // a signature of the module
Block_Id :: distinct u32

NO_REG :: Reg(max(u32))

// The bits of an integer or the null pointer (0) in the type of the operand.
Const_Int :: struct {
    value: i64,
}

Const_Float :: struct {
    value: f64,
}

Value :: union {
    Reg,
    Const_Int,
    Const_Float,
    Slot,
    Global,
    Proc_Ref,
}

Op :: enum u8 {
    // Arithmetic on type. Add, Sub, Mul and Neg work on integers and floats. Division and remainder
    // have no defined result for a zero divisor and for signed min / -1. A shift count is less than
    // the bits of the type.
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
    Shl,
    Shr_S,
    Shr_U,
    Cmp,    // args[0], args[1] of type; the result is i8 0 or 1
    Select, // args[0] i8 condition (not 0: args[1]), args[1], args[2] of type

    // Conversions from the type in from to type.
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
    Bitcast, // an integer and a float of the same bits

    // Memory. align is the alignment of the address.
    Load,    // args[0] address; reads type
    Store,   // args[0] address, args[1] value of type
    Ptr_Add, // args[0] address + offset, + args[1] (i64) * scale when there are two args
    Copy,    // args[0] destination, args[1] source; size bytes; the ranges do not overlap
    Fill,    // args[0] destination; size bytes of zero

    // Atomics on type at the address args[0]; align is the size of type.
    Atomic_Load,
    Atomic_Store,   // args[1] value
    Atomic_RMW,     // args[1] operand; the result is the old value; the operation is in rmw
    Atomic_Cmpxchg, // args[1] expected, args[2] desired; two results: the old value and i8 1 when stored
    Fence,
    Cpu_Relax, // a hint in a spin-wait loop

    // Floating-point math intrinsics on f32 or f64.
    Math_Sqrt,  // args[0]
    Math_Floor, // args[0]
    Math_Ceil,  // args[0]
    Math_Trunc, // args[0]
    Math_Round, // args[0]
    Math_Abs,   // args[0]
    Math_Fma,   // args[0] * args[1] + args[2]

    // A system call: args[0] is the number, args[1:] are 0 to 6 arguments, all i64. type is i64. It
    // can read and write all memory.
    Syscall,

    // A call of args[0] (a Proc_Ref or a pointer) with the signature sig. args[1:] are the parts of
    // the parameters, then the C variadic arguments. The results are n_dst registers from dst, one
    // for each result part of the signature.
    Call,

    // Terminators.
    Br,    // to then_block
    Br_If, // args[0] i8 condition: not 0 to then_block, else to else_block
    Ret,   // args are the result parts of the signature of the procedure
    Unreachable,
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

Memory_Order :: types.Memory_Order

Rmw_Op :: enum u8 {
    Xchg,
    Add,
    Sub,
    And,
    Or,
    Xor,
    Nand,
    Min_S,
    Max_S,
    Min_U,
    Max_U,
    F_Add,
    F_Sub,
    F_Min,
    F_Max,
    Inc_Wrap, // old >= operand ? 0 : old + 1 (unsigned)
    Dec_Wrap, // old == 0 || old > operand ? operand : old - 1 (unsigned)
}

Instr_Flag :: enum u8 {
    Weak,          // Atomic_Cmpxchg can fail when the values are equal
    Single_Thread, // Fence: only against a signal handler on the same thread
    Cold_Call,     // Call: the callee uses the cold convention
    Tail,          // Call: a tail call is allowed
    Must_Tail,     // Call: a guaranteed tail call; a Ret of its results follows
}

Instr_Flags :: bit_set[Instr_Flag; u8]

// A lexical scope of a procedure. 0 is the body; n > 0 is Proc.scopes[n - 1]. NO_SCOPE: the
// instruction has no source location.
Scope_Id :: distinct int

NO_SCOPE :: Scope_Id(-1)

Instr :: struct {
    op:         Op,
    cmp:        Cmp_Kind,
    weight:     Branch_Weight, // Br_If
    order:      Memory_Order,  // atomics and Fence
    fail_order: Memory_Order,  // Atomic_Cmpxchg
    rmw:        Rmw_Op,
    flags:      Instr_Flags,
    n_dst:      u8,   // the number of result registers, from dst
    type:       Type, // the result type; Store, Cmp and Atomic_Store: the operand type
    from:       Type, // conversions: the operand type
    dst:        Reg,  // NO_REG when the instruction writes no register
    args:       []Value,
    sig:        Sig_Ref, // Call
    offset:     i64,     // Ptr_Add
    scale:      i64,     // Ptr_Add with an index
    size:       i64,     // Copy, Fill
    align:      u32,     // Load, Store, Copy, Fill and atomics
    then_block: Block_Id,
    else_block: Block_Id,
    span:       source.Span,
    scope:      Scope_Id,
}

Block :: struct {
    instrs: [dynamic]Instr, // the last one is a terminator
}

Convention :: enum u8 {
    Seam, // see "Seam ABI" in the design document
    C,
}

Param_Attr :: enum u8 {
    Noalias,
    Readonly,
    Sret,    // the address of the result; mem_size and mem_align give the memory
    Byval,   // a copy of mem_size bytes that the callee owns
    Signext, // a small integer extended to 32 bits by the caller
    Zeroext,
    Context, // the context pointer in its dedicated register
}

Param_Attrs :: bit_set[Param_Attr; u8]

Param :: struct {
    type:      Type,
    attrs:     Param_Attrs,
    mem_size:  int, // Sret, Byval
    mem_align: int, // Sret, Byval
}

// The parameters and the results of a procedure as the machine passes them.
Sig :: struct {
    conv:         Convention,
    params:       []Param,
    results:      []Type,      // 0: no result; 1: one register; more: one LLVM struct of the parts
    result_attrs: Param_Attrs, // Signext or Zeroext
    variadic:     bool,        // C varargs follow the parameters
}

Linkage :: enum u8 {
    Internal,
    Export,     // a definition with external linkage
    Dll_Export, // Export from a Windows DLL
    Foreign,    // a declaration of a C function without blocks
}

// One step from a base slot address to a derived variable: add byte offset, then dereference when deref is true.
Addr_Step :: struct {
    offset: int,
    deref:  bool,
}

// The debug information of a variable that lives in a slot.
Var_Info :: struct {
    type:  ^types.Type, // nil: the slot holds no variable of the source
    name:  string,
    span:  source.Span,
    scope: Scope_Id,
    arg:   int,  // 1 + the parameter index; 0 for a local variable
    deref: bool, // the slot holds the address of the variable
}

// A derived debug variable whose address comes from a slot plus optional dereference and offset steps.
// Used for 'context' aliases and members brought in by 'using' parameters.
Debug_Var :: struct {
    var:   Var_Info,
    slot:  Slot,
    steps: []Addr_Step,
}

Slot_Info :: struct {
    size:  int, // at least 1, so slots have distinct addresses
    align: int,
    name:  string, // for reading
    var:   Var_Info,
}

// Callee information for an inline scope (one #force_inline call site).
Inline_Info :: struct {
    callee:     Proc_Ref, // valid when has_callee is true
    has_callee: bool,
    name:       string, // symbol name when !has_callee
    debug_name: string,
    type:       ^types.Type,
    file:       ^source.Source_File,
    span:       source.Span,
}

Scope_Info :: struct {
    parent:  Scope_Id,     // less than the id of the scope
    span:    source.Span,  // lexical block start, or call site span when inlined != nil
    inlined: ^Inline_Info, // non-nil: root scope of an inlined procedure call
}

Proc :: struct {
    name:        string, // the symbol
    sig:         Sig_Ref,
    linkage:     Linkage,
    cold:        bool, // rarely called
    cold_conv:   bool, // the cold convention: the callee saves more registers
    noreturn:    bool,
    param_names: []string, // optional names of the parameter registers, for reading
    slots:       [dynamic]Slot_Info,
    scopes:      [dynamic]Scope_Info,
    debug_vars:  [dynamic]Debug_Var,
    blocks:      [dynamic]Block, // block 0 is the entry: no branch goes to it
    reg_types:   [dynamic]Type,  // indexed by Reg
    // Debug information. A procedure without a type has none.
    debug_type:  ^types.Type,
    debug_name:  string,
    file:        ^source.Source_File,
    span:        source.Span,
}

// A pointer at bytes[offset:][:8]: the address of a Global or a Proc_Ref, plus addend.
Reloc :: struct {
    offset: int,
    target: Value, // Global or Proc_Ref
    addend: int,
}

Global_Info :: struct {
    name:         string, // the symbol
    size:         int,
    align:        int,
    bytes:        []byte, // nil: size bytes of zero; pointer fields are zero
    relocs:       []Reloc,
    private:      bool, // a constant that only this module reads; its address is not significant
    thread_local: bool,
    // Debug information of a variable of the source. A global without a type has none.
    debug_type:   ^types.Type,
    debug_name:   string,
    file:         ^source.Source_File,
    span:         source.Span,
}

Module :: struct {
    file:    ^source.Source_File, // the main file
    procs:   [dynamic]^Proc,
    globals: [dynamic]Global_Info,
    sigs:    [dynamic]Sig,
}

make_module :: proc(file: ^source.Source_File, allocator := context.allocator) -> ^Module {
    m := new(Module, allocator)
    m.file = file
    m.procs = make([dynamic]^Proc, allocator)
    m.globals = make([dynamic]Global_Info, allocator)
    m.sigs = make([dynamic]Sig, allocator)
    return m
}

// Adds a signature. Its parameters and results are copied.
add_sig :: proc(m: ^Module, sig: Sig) -> Sig_Ref {
    s := sig
    s.params = make([]Param, len(sig.params), m.sigs.allocator)
    copy(s.params, sig.params)
    s.results = make([]Type, len(sig.results), m.sigs.allocator)
    copy(s.results, sig.results)
    append(&m.sigs, s)
    return Sig_Ref(len(m.sigs) - 1)
}

add_global :: proc(m: ^Module, g: Global_Info) -> Global {
    append(&m.globals, g)
    return Global(len(m.globals) - 1)
}

// A procedure without blocks: a foreign declaration. make_body adds the parameter registers and
// the entry block.
add_proc :: proc(m: ^Module, name: string, sig: Sig_Ref, linkage: Linkage, allocator := context.allocator) -> (^Proc, Proc_Ref) {
    p := new(Proc, allocator)
    p.name = name
    p.sig = sig
    p.linkage = linkage
    p.slots = make([dynamic]Slot_Info, allocator)
    p.scopes = make([dynamic]Scope_Info, allocator)
    p.debug_vars = make([dynamic]Debug_Var, allocator)
    p.blocks = make([dynamic]Block, allocator)
    p.reg_types = make([dynamic]Type, allocator)
    append(&m.procs, p)
    return p, Proc_Ref(len(m.procs) - 1)
}

// One register for each parameter and the entry block.
make_body :: proc(m: ^Module, p: ^Proc) {
    for param in m.sigs[p.sig].params {
        append(&p.reg_types, param.type)
    }
    add_block(p)
}

add_block :: proc(p: ^Proc) -> Block_Id {
    append(&p.blocks, Block{instrs = make([dynamic]Instr, p.blocks.allocator)})
    return Block_Id(len(p.blocks) - 1)
}

add_slot :: proc(p: ^Proc, size, align: int, name: string) -> Slot {
    append(&p.slots, Slot_Info{size = max(size, 1), align = max(align, 1), name = name})
    return Slot(len(p.slots) - 1)
}

// A new lexical scope inside parent.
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

// The Seam procedure type of the procedure (or inlined callee) that owns scope s.
scope_proc_type :: proc(p: ^Proc, s: Scope_Id) -> ^types.Type {
    cur := s
    for cur > 0 {
        info := p.scopes[cur - 1]
        if info.inlined != nil {
            return info.inlined.type
        }
        cur = info.parent
    }
    return p.debug_type
}

param :: proc(i: int) -> Reg {
    return Reg(i)
}

// Appends an instruction to a block. An instruction with results gets new registers: one of type
// for most, the result parts of the signature for Call, the old value and i8 for Atomic_Cmpxchg.
emit :: proc(m: ^Module, p: ^Proc, b: Block_Id, instr: Instr) -> Reg {
    i := instr
    i.dst = NO_REG
    i.n_dst = 0
    first := Reg(len(p.reg_types))
    #partial switch i.op {
    case .Call:
        for t in m.sigs[i.sig].results {
            append(&p.reg_types, t)
        }
        i.n_dst = u8(len(m.sigs[i.sig].results))
    case .Atomic_Cmpxchg:
        append(&p.reg_types, i.type, I8)
        i.n_dst = 2
    case .Cmp:
        append(&p.reg_types, I8)
        i.n_dst = 1
    case:
        if has_result(i.op) {
            append(&p.reg_types, i.type)
            i.n_dst = 1
        }
    }
    if i.n_dst > 0 {
        i.dst = first
    }
    args := make([]Value, len(i.args), p.blocks.allocator)
    copy(args, i.args)
    i.args = args
    append(&p.blocks[b].instrs, i)
    return i.dst
}

// True for the operations that write one register of their type.
has_result :: proc(op: Op) -> bool {
    #partial switch op {
    case .Store, .Copy, .Fill, .Atomic_Store, .Fence, .Cpu_Relax, .Call, .Atomic_Cmpxchg, .Br, .Br_If, .Ret, .Unreachable:
        return false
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

is_conversion :: proc(op: Op) -> bool {
    #partial switch op {
    case .Trunc, .Zext, .Sext, .F_Trunc, .F_Ext, .S_To_F, .U_To_F, .F_To_S, .F_To_U, .Ptr_To_Int, .Int_To_Ptr, .Bitcast:
        return true
    }
    return false
}
