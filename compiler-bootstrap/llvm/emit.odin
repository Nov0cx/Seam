// LLVM IR emitter: makes the Lowered IR of a Seam IR module and builds an LLVM module from it
// through the LLVM C API (pinned to LLVM 23). Each instruction of the Lowered IR becomes LLVM
// instructions directly; the code generation decisions are in the Lowered IR.
package llvm

import "base:runtime"
import "core:fmt"
import "core:strings"

import "seam:compiler-bootstrap/codegen"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lir"
import "seam:compiler-bootstrap/llvmc"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

PINNED_LLVM_MAJOR :: 23

Debug_Format :: enum u8 {
    Default, // CodeView on Windows, DWARF elsewhere
    CodeView,
    DWARF,
}

Emit_Options :: struct {
    emit_entry_point: bool, // generate C main() calling Seam main()
    shared_library:   bool, // #export procedures are exported from a shared library
    emit_debug:       bool, // emit DICompileUnit, DIFile, DISubprogram, DILocation
    release:          bool, // no bounds and shift checks; sets isOptimized in DICompileUnit
    debug_format:     Debug_Format,
    c_target:         codegen.Target,         // calling convention of #c_call procedures
    sanitize_thread:  bool,                   // procedures get the sanitize_thread attribute
    discard_names:    bool,                   // no names of values and blocks: faster, but harder to read
    machine:          llvmc.TargetMachineRef, // gives the triple and data layout; nil uses a host machine
}

DEFAULT_EMIT_OPTIONS :: Emit_Options{
    emit_entry_point = true,
    emit_debug       = true,
}

// An LLVM module and its context. dispose_module frees both.
Emitted_Module :: struct {
    ctx: llvmc.ContextRef,
    mod: llvmc.ModuleRef,
}

dispose_module :: proc(em: Emitted_Module) {
    if em.mod != nil {
        llvmc.DisposeModule(em.mod)
    }
    if em.ctx != nil {
        llvmc.ContextDispose(em.ctx)
    }
}

@(private)
Loc_Key :: struct {
    scope:      llvmc.MetadataRef,
    inlined_at: llvmc.MetadataRef,
    line:       int,
    col:        int,
}

@(private)
Inline_SP_Key :: struct {
    file: ^source.Source_File,
    span: source.Span,
    name: string,
}

@(private = "file")
Attr_Kind :: enum u8 {
    Swiftself,
    Noalias,
    Readonly,
    Sret,
    Byval,
    Align,
    Signext,
    Zeroext,
    Uwtable,
    Cold,
    Noreturn,
    Sanitize_Thread,
}

@(private = "file")
ATTR_NAMES := [Attr_Kind]string{
    .Swiftself       = "swiftself",
    .Noalias         = "noalias",
    .Readonly        = "readonly",
    .Sret            = "sret",
    .Byval           = "byval",
    .Align           = "align",
    .Signext         = "signext",
    .Zeroext         = "zeroext",
    .Uwtable         = "uwtable",
    .Cold            = "cold",
    .Noreturn        = "noreturn",
    .Sanitize_Thread = "sanitize_thread",
}

@(private = "file")
Sig_Attr :: struct {
    index: u32,
    attr:  llvmc.AttributeRef,
}

@(private)
Emitter :: struct {
    m:                ^lir.Module,
    opts:             Emit_Options,
    names:            bool,
    ctx:              llvmc.ContextRef,
    mod:              llvmc.ModuleRef,
    b:                llvmc.BuilderRef,
    t_void:           llvmc.TypeRef,
    t_i1:             llvmc.TypeRef,
    t_i8:             llvmc.TypeRef,
    t_i32:            llvmc.TypeRef,
    t_i64:            llvmc.TypeRef,
    t_f32:            llvmc.TypeRef,
    t_f64:            llvmc.TypeRef,
    t_ptr:            llvmc.TypeRef,
    attr_kinds:       [Attr_Kind]u32,
    fn_types:         []llvmc.TypeRef, // by lir.Sig_Ref
    sig_attrs:        [][]Sig_Attr,    // by lir.Sig_Ref
    globals:          []llvmc.ValueRef,
    procs:            []llvmc.ValueRef,
    pause:            llvmc.ValueRef,
    pause_type:       llvmc.TypeRef,
    math_fns:         [7][2]llvmc.ValueRef,
    math_fn_types:    [7][2]llvmc.TypeRef,
    // Profile and debug metadata.
    prof_kind:        u32,
    prof_likely:      llvmc.ValueRef,
    prof_unlikely:    llvmc.ValueRef,
    debug_enabled:    bool,
    dib:              llvmc.DIBuilderRef,
    di_file:          llvmc.MetadataRef,
    di_files:         map[^source.Source_File]llvmc.MetadataRef,
    proc_sps:         []llvmc.MetadataRef,
    inline_sps:       map[Inline_SP_Key]llvmc.MetadataRef,
    locs:             map[Loc_Key]llvmc.MetadataRef,
    di_cu:            llvmc.MetadataRef,
    di_types:         map[^types.Type]llvmc.MetadataRef,
    di_names:         map[string]int, // the unique names of the composite types
    // The current procedure.
    p:                ^lir.Proc,
    proc_idx:         int,
    fn:               llvmc.ValueRef,
    regs:             []llvmc.ValueRef,
    slots:            []llvmc.ValueRef,
    blocks:           []llvmc.BasicBlockRef,
    scope_mds:        []llvmc.MetadataRef,   // debug info: by lir.Scope_Id
    scope_inlined_at: []llvmc.MetadataRef,   // debug info: inlinedAt location by lir.Scope_Id
    scope_files:      []^source.Source_File, // debug info: source file by lir.Scope_Id
    entry_term:       llvmc.ValueRef,        // the terminator of the entry block
    skip_ret:         bool,                  // a guaranteed tail call returned; the Ret after it is not needed
}

// Makes the Lowered IR of m and builds the LLVM module from it. Returns ok == false if the entry
// point checks fail. The caller disposes the result with dispose_module.
emit_module :: proc(m: ^ir.Module, diags: ^diag.Diagnostics, opts := DEFAULT_EMIT_OPTIONS) -> (em: Emitted_Module, ok: bool) {
    // Diagnostics can be in the temp allocator.
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = context.allocator == context.temp_allocator)
    cg_opts := codegen.Options{
        target         = opts.c_target,
        checks         = !opts.release,
        debug          = opts.emit_debug && m.file != nil,
        cold_conv      = opts.release,
        entry_point    = opts.emit_entry_point,
        shared_library = opts.shared_library,
    }
    lm      := codegen.lower_module(m, diags, cg_opts, context.temp_allocator) or_return
    when ODIN_DEBUG {
        if err, valid := lir.verify(lm, context.temp_allocator); !valid {
            fmt.panicf("Lowered IR does not verify:\n%s\n%s", err, lir.to_string(lm, context.temp_allocator))
        }
    }
    return emit_lir(lm, opts), true
}

// Builds the LLVM module for m and returns it as LLVM IR text.
emit_module_text :: proc(m: ^ir.Module, diags: ^diag.Diagnostics, opts := DEFAULT_EMIT_OPTIONS, allocator := context.allocator) -> (ir_text: string, ok: bool) {
    em := emit_module(m, diags, opts) or_return
    defer dispose_module(em)
    text := llvmc.PrintModuleToString(em.mod)
    defer llvmc.DisposeMessage(text)
    return strings.clone_from_cstring(text, allocator), true
}

// Builds the LLVM module of a Lowered IR module.
@(private = "file")
emit_lir :: proc(m: ^lir.Module, opts: Emit_Options) -> Emitted_Module {
    e := Emitter{
        m             = m,
        opts          = opts,
        names         = !opts.discard_names,
        di_files      = make(map[^source.Source_File]llvmc.MetadataRef, context.temp_allocator),
        inline_sps    = make(map[Inline_SP_Key]llvmc.MetadataRef, context.temp_allocator),
        locs          = make(map[Loc_Key]llvmc.MetadataRef, context.temp_allocator),
        di_types      = make(map[^types.Type]llvmc.MetadataRef, context.temp_allocator),
        di_names      = make(map[string]int, context.temp_allocator),
        debug_enabled = opts.emit_debug && m.file != nil,
    }
    e.ctx = llvmc.ContextCreate()
    if !e.names {
        llvmc.ContextSetDiscardValueNames(e.ctx, true)
    }
    module_name := m.file != nil ? m.file.path : "seam"
    e.mod = llvmc.ModuleCreateWithNameInContext(strings.clone_to_cstring(module_name, context.temp_allocator), e.ctx)
    if m.file != nil {
        llvmc.SetSourceFileName(e.mod, raw_data(m.file.path), len(m.file.path))
    }
    set_target(&e)
    e.b = llvmc.CreateBuilderInContext(e.ctx)
    defer llvmc.DisposeBuilder(e.b)

    init_types(&e)
    declare_sigs(&e)
    declare_globals(&e)
    declare_procs(&e)
    if e.debug_enabled {
        init_debug(&e)
    }
    init_globals(&e)
    for p, i in m.procs {
        if p.linkage != .Foreign {
            emit_proc(&e, p, i)
        }
    }
    if e.debug_enabled {
        llvmc.DIBuilderFinalize(e.dib)
        llvmc.DisposeDIBuilder(e.dib)
    }

    when ODIN_DEBUG {
        msg: cstring
        if llvmc.VerifyModule(e.mod, .Return_Status, &msg) {
            fmt.panicf("LLVM module does not verify:\n%s\n%s", msg, llvmc.PrintModuleToString(e.mod))
        }
        llvmc.DisposeMessage(msg)
    }
    return {e.ctx, e.mod}
}

// The triple and data layout of the target machine, so the builder knows the ABI alignments.
@(private = "file")
set_target :: proc(e: ^Emitter) {
    tm := e.opts.machine
    if tm == nil {
        made, err := create_target_machine(e.opts.release, false, context.temp_allocator)
        if err != "" {
            panic(err)
        }
        tm = made
    }
    defer if tm != e.opts.machine {
        llvmc.DisposeTargetMachine(tm)
    }
    triple := llvmc.GetTargetMachineTriple(tm)
    llvmc.SetTarget(e.mod, triple)
    llvmc.DisposeMessage(triple)
    dl := llvmc.CreateTargetDataLayout(tm)
    llvmc.SetModuleDataLayout(e.mod, dl)
    llvmc.DisposeTargetData(dl)
}

@(private = "file")
init_types :: proc(e: ^Emitter) {
    c := e.ctx
    e.t_void = llvmc.VoidTypeInContext(c)
    e.t_i1 = llvmc.IntTypeInContext(c, 1)
    e.t_i8 = llvmc.IntTypeInContext(c, 8)
    e.t_i32 = llvmc.IntTypeInContext(c, 32)
    e.t_i64 = llvmc.IntTypeInContext(c, 64)
    e.t_f32 = llvmc.FloatTypeInContext(c)
    e.t_f64 = llvmc.DoubleTypeInContext(c)
    e.t_ptr = llvmc.PointerTypeInContext(c, 0)
    for name, k in ATTR_NAMES {
        e.attr_kinds[k] = llvmc.GetEnumAttributeKindForName(raw_data(name), len(name))
    }
    e.prof_kind = llvmc.GetMDKindIDInContext(c, raw_data(string("prof")), 4)
}

// The source files with debug information: the module file first.
// The LLVM type of a machine type.
@(private)
ty :: proc(e: ^Emitter, t: lir.Type) -> llvmc.TypeRef {
    switch t.kind {
    case .Int:
        switch t.bits {
        case 8:
            return e.t_i8
        case 32:
            return e.t_i32
        case 64:
            return e.t_i64
        }
        return llvmc.IntTypeInContext(e.ctx, u32(t.bits))
    case .Float:
        return t.bits == 32 ? e.t_f32 : e.t_f64
    case .Ptr:
        return e.t_ptr
    case .F32x2:
        return llvmc.VectorType(e.t_f32, 2)
    }
    unreachable()
}

@(private = "file")
bytes_type :: proc(e: ^Emitter, size: int) -> llvmc.TypeRef {
    return llvmc.ArrayType2(e.t_i8, u64(size))
}

// The LLVM type of the results of a signature: void, the one part, or a literal struct of the parts.
@(private = "file")
ret_type :: proc(e: ^Emitter, results: []lir.Type) -> llvmc.TypeRef {
    switch len(results) {
    case 0:
        return e.t_void
    case 1:
        return ty(e, results[0])
    }
    elems := make([]llvmc.TypeRef, len(results), context.temp_allocator)
    for t, i in results {
        elems[i] = ty(e, t)
    }
    return llvmc.StructTypeInContext(e.ctx, raw_data(elems), u32(len(elems)), false)
}

@(private = "file")
enum_attr :: proc(e: ^Emitter, k: Attr_Kind, value: u64 = 0) -> llvmc.AttributeRef {
    return llvmc.CreateEnumAttribute(e.ctx, e.attr_kinds[k], value)
}

@(private = "file")
type_attr :: proc(e: ^Emitter, k: Attr_Kind, t: llvmc.TypeRef) -> llvmc.AttributeRef {
    return llvmc.CreateTypeAttribute(e.ctx, e.attr_kinds[k], t)
}

@(private = "file")
add_fn_attr :: proc(e: ^Emitter, fn: llvmc.ValueRef, k: Attr_Kind, value: u64 = 0) {
    llvmc.AddAttributeAtIndex(fn, llvmc.ATTRIBUTE_FUNCTION_INDEX, enum_attr(e, k, value))
}

@(private = "file")
add_ext_attrs :: proc(e: ^Emitter, attrs: ^[dynamic]Sig_Attr, index: u32, a: lir.Param_Attrs) {
    if .Signext in a {
        append(attrs, Sig_Attr{index, enum_attr(e, .Signext)})
    }
    if .Zeroext in a {
        append(attrs, Sig_Attr{index, enum_attr(e, .Zeroext)})
    }
}

// The function type and the attributes of each signature.
@(private = "file")
declare_sigs :: proc(e: ^Emitter) {
    e.fn_types = make([]llvmc.TypeRef, len(e.m.sigs), context.temp_allocator)
    e.sig_attrs = make([][]Sig_Attr, len(e.m.sigs), context.temp_allocator)
    for sig, s in e.m.sigs {
        params := make([]llvmc.TypeRef, len(sig.params), context.temp_allocator)
        attrs  := make([dynamic]Sig_Attr, context.temp_allocator)
        add_ext_attrs(e, &attrs, 0, sig.result_attrs)
        for param, i in sig.params {
            params[i] = ty(e, param.type)
            idx := u32(i + 1)
            for a in param.attrs {
                switch a {
                case .Noalias:
                    append(&attrs, Sig_Attr{idx, enum_attr(e, .Noalias)})
                case .Readonly:
                    append(&attrs, Sig_Attr{idx, enum_attr(e, .Readonly)})
                case .Sret:
                    append(&attrs, Sig_Attr{idx, type_attr(e, .Sret, bytes_type(e, param.mem_size))}, Sig_Attr{idx, enum_attr(e, .Align, u64(param.mem_align))})
                case .Byval:
                    append(&attrs, Sig_Attr{idx, type_attr(e, .Byval, bytes_type(e, param.mem_size))}, Sig_Attr{idx, enum_attr(e, .Align, u64(param.mem_align))})
                case .Signext, .Zeroext:
                case .Context:
                    // The context is in the dedicated swiftself register (r13 on x86-64).
                    append(&attrs, Sig_Attr{idx, enum_attr(e, .Swiftself)})
                }
            }
            add_ext_attrs(e, &attrs, idx, param.attrs)
        }
        e.fn_types[s] = llvmc.FunctionType(ret_type(e, sig.results), raw_data(params), u32(len(params)), b32(sig.variadic))
        e.sig_attrs[s] = attrs[:]
    }
}

@(private = "file")
declare_globals :: proc(e: ^Emitter) {
    e.globals = make([]llvmc.ValueRef, len(e.m.globals), context.temp_allocator)
    for g, i in e.m.globals {
        v := llvmc.AddGlobal(e.mod, global_type(e, g), strings.clone_to_cstring(g.name, context.temp_allocator))
        if g.private {
            llvmc.SetLinkage(v, .Private)
            llvmc.SetGlobalConstant(v, true)
            llvmc.SetUnnamedAddress(v, .Global)
        } else {
            llvmc.SetLinkage(v, .Internal)
        }
        llvmc.SetAlignment(v, u32(g.align))
        if g.thread_local {
            llvmc.SetThreadLocal(v, true)
        }
        e.globals[i] = v
    }
}

// The initializers after all globals and procedures: an initializer can name any of them.
@(private = "file")
init_globals :: proc(e: ^Emitter) {
    for g, i in e.m.globals {
        llvmc.SetInitializer(e.globals[i], global_init(e, g))
    }
}

// Data with pointers is a packed literal struct of byte arrays and pointers:
// <{ [n x i8] c"...", ptr @g, ... }>. Data without pointers is a byte array.
@(private = "file")
Data_Part :: struct {
    lo, hi: int, // a byte run; hi < 0 marks the pointer of relocs[lo]
}

@(private = "file")
data_parts :: proc(g: lir.Global_Info) -> []Data_Part {
    parts := make([dynamic]Data_Part, context.temp_allocator)
    pos   := 0
    for r, i in g.relocs {
        if r.offset > pos {
            append(&parts, Data_Part{pos, r.offset})
        }
        append(&parts, Data_Part{i, -1})
        pos = r.offset + types.POINTER_SIZE
    }
    if pos < g.size {
        append(&parts, Data_Part{pos, g.size})
    }
    return parts[:]
}

@(private = "file")
global_type :: proc(e: ^Emitter, g: lir.Global_Info) -> llvmc.TypeRef {
    if len(g.relocs) == 0 {
        return bytes_type(e, g.size)
    }
    parts := data_parts(g)
    elems := make([]llvmc.TypeRef, len(parts), context.temp_allocator)
    for part, i in parts {
        elems[i] = part.hi >= 0 ? bytes_type(e, part.hi - part.lo) : e.t_ptr
    }
    return llvmc.StructTypeInContext(e.ctx, raw_data(elems), u32(len(elems)), true)
}

@(private = "file")
byte_run :: proc(e: ^Emitter, g: lir.Global_Info, lo, hi: int) -> llvmc.ValueRef {
    if g.bytes == nil {
        return llvmc.ConstNull(bytes_type(e, hi - lo))
    }
    return llvmc.ConstStringInContext2(e.ctx, raw_data(g.bytes[lo:]), uint(hi - lo), true)
}

@(private = "file")
global_init :: proc(e: ^Emitter, g: lir.Global_Info) -> llvmc.ValueRef {
    if len(g.relocs) == 0 {
        return byte_run(e, g, 0, g.size)
    }
    parts := data_parts(g)
    vals  := make([]llvmc.ValueRef, len(parts), context.temp_allocator)
    for part, i in parts {
        if part.hi >= 0 {
            vals[i] = byte_run(e, g, part.lo, part.hi)
            continue
        }
        r      := g.relocs[part.lo]
        target := value(e, r.target, lir.PTR)
        if r.addend != 0 {
            idx := llvmc.ConstInt(e.t_i64, u64(r.addend), true)
            target = llvmc.ConstGEP2(e.t_i8, target, &idx, 1)
        }
        vals[i] = target
    }
    return llvmc.ConstStructInContext(e.ctx, raw_data(vals), u32(len(vals)), true)
}

@(private = "file")
apply_sig :: proc(e: ^Emitter, fn: llvmc.ValueRef, sig: lir.Sig_Ref) {
    for a in e.sig_attrs[sig] {
        llvmc.AddAttributeAtIndex(fn, a.index, a.attr)
    }
}

// All procedures first, without bodies: a body or an initializer can name any procedure.
@(private = "file")
declare_procs :: proc(e: ^Emitter) {
    e.procs = make([]llvmc.ValueRef, len(e.m.procs), context.temp_allocator)
    for p, i in e.m.procs {
        fn := llvmc.AddFunction(e.mod, strings.clone_to_cstring(p.name, context.temp_allocator), e.fn_types[p.sig])
        e.procs[i] = fn
        apply_sig(e, fn, p.sig)
        if p.cold {
            add_fn_attr(e, fn, .Cold)
        }
        if p.noreturn {
            add_fn_attr(e, fn, .Noreturn)
        }
        if p.cold_conv {
            llvmc.SetFunctionCallConv(fn, .Cold)
        }
        switch p.linkage {
        case .Foreign:
            continue
        case .Internal:
            llvmc.SetLinkage(fn, .Internal)
        case .Export:
        // An exported definition of an ELF shared library can be preempted, so it is not dso_local.
        case .Dll_Export:
            llvmc.SetDLLStorageClass(fn, .Export)
        }
        add_fn_attr(e, fn, .Uwtable, 2)
        if e.opts.sanitize_thread {
            add_fn_attr(e, fn, .Sanitize_Thread)
        }
    }
}

@(private = "file")
set_name :: proc(v: llvmc.ValueRef, name: string) {
    llvmc.SetValueName2(v, raw_data(name), len(name))
}

@(private = "file")
emit_proc :: proc(e: ^Emitter, p: ^lir.Proc, proc_idx: int) {
    e.p = p
    e.proc_idx = proc_idx
    e.fn = e.procs[proc_idx]
    e.entry_term = nil
    e.skip_ret = false
    e.regs = make([]llvmc.ValueRef, len(p.reg_types), context.temp_allocator)
    e.slots = make([]llvmc.ValueRef, len(p.slots), context.temp_allocator)
    e.blocks = make([]llvmc.BasicBlockRef, len(p.blocks), context.temp_allocator)
    has_debug := e.debug_enabled && p.debug_type != nil

    for _, i in e.m.sigs[p.sig].params {
        e.regs[i] = llvmc.GetParam(e.fn, u32(i))
        if e.names {
            set_name(e.regs[i], i < len(p.param_names) ? p.param_names[i] : fmt.tprintf("v%d", i))
        }
    }
    if has_debug {
        llvmc.SetSubprogram(e.fn, e.proc_sps[proc_idx])
        init_proc_scopes(e)
    }
    for _, i in p.blocks {
        e.blocks[i] = llvmc.AppendBasicBlockInContext(e.ctx, e.fn, i == 0 ? "entry" : vname(e, "b%d", i))
    }
    // The entry block starts with one alloca for each slot.
    llvmc.PositionBuilderAtEnd(e.b, e.blocks[0])
    llvmc.SetCurrentDebugLocation2(e.b, nil)
    for s, i in p.slots {
        name: cstring = ""
        if e.names && s.name != "" {
            name = strings.clone_to_cstring(s.name, context.temp_allocator)
        }
        a := llvmc.BuildAlloca(e.b, s.size == 1 ? e.t_i8 : bytes_type(e, s.size), name)
        llvmc.SetAlignment(a, u32(s.align))
        e.slots[i] = a
    }

    // A register is defined before its uses when the blocks are built in reverse post-order.
    for bi in block_order(p) {
        llvmc.PositionBuilderAtEnd(e.b, e.blocks[bi])
        for instr in p.blocks[bi].instrs {
            if has_debug && instr.scope != lir.NO_SCOPE {
                llvmc.SetCurrentDebugLocation2(e.b, get_loc(e, instr.span, instr.scope))
            } else {
                llvmc.SetCurrentDebugLocation2(e.b, nil)
            }
            term := emit_instr(e, instr)
            if bi == 0 && term != nil {
                e.entry_term = term
            }
        }
    }
    llvmc.SetCurrentDebugLocation2(e.b, nil)
    if has_debug {
        declare_variables(e, e.entry_term)
    }
}

// The blocks in reverse post-order from the entry block, then the blocks that it does not reach.
@(private = "file")
block_order :: proc(p: ^lir.Proc) -> []int {
    n       := len(p.blocks)
    visited := make([]bool, n, context.temp_allocator)
    post    := make([dynamic]int, 0, n, context.temp_allocator)
    Frame :: struct {
        block, next: int,
    }
    stack := make([dynamic]Frame, context.temp_allocator)
    visited[0] = true
    append(&stack, Frame{0, 0})
    for len(stack) > 0 {
        top      := &stack[len(stack) - 1]
        succs, k := lir.successors(p, top.block)
        if top.next < k {
            s := succs[top.next]
            top.next += 1
            if !visited[s] {
                visited[s] = true
                append(&stack, Frame{s, 0})
            }
            continue
        }
        append(&post, top.block)
        pop(&stack)
    }
    order := make([dynamic]int, 0, n, context.temp_allocator)
    #reverse for b in post {
        append(&order, b)
    }
    for v, b in visited {
        if !v {
            append(&order, b)
        }
    }
    return order[:]
}

@(private = "file")
llvm_order :: proc(order: lir.Memory_Order) -> llvmc.AtomicOrdering {
    switch order {
    case .Relaxed:
        return .Monotonic
    case .Acquire:
        return .Acquire
    case .Release:
        return .Release
    case .Acq_Rel:
        return .Acquire_Release
    case .Seq_Cst:
        return .Sequentially_Consistent
    }
    return .Sequentially_Consistent
}

@(private = "file")
// The registers of the number and the arguments of a Linux x86-64 system call.
SYSCALL_REGISTERS := [7]string{"{rax}", "{rdi}", "{rsi}", "{rdx}", "{r10}", "{r8}", "{r9}"}

// The syscall instruction as inline assembly with side effects. The kernel clobbers rcx and r11 and
// can read and write all memory. The checker allows syscall only on Linux, and Linux has only x86-64.
@(private)
emit_syscall :: proc(e: ^Emitter, instr: lir.Instr) {
    n      := len(instr.args)
    params := make([]llvmc.TypeRef, n, context.temp_allocator)
    args   := make([]llvmc.ValueRef, n, context.temp_allocator)
    b      := strings.builder_make(context.temp_allocator)
    strings.write_string(&b, "={rax}")
    for a, i in instr.args {
        params[i] = e.t_i64
        args[i] = value(e, a, lir.I64)
        strings.write_byte(&b, ',')
        strings.write_string(&b, SYSCALL_REGISTERS[i])
    }
    strings.write_string(&b, ",~{rcx},~{r11},~{memory}")
    constraints := strings.to_string(b)
    code        := "syscall"
    ft          := llvmc.FunctionType(e.t_i64, raw_data(params), u32(n), false)
    asm_value   := llvmc.GetInlineAsm(ft, raw_data(code), len(code), raw_data(constraints), len(constraints), true, false, 0, false)
    set_reg(e, instr, llvmc.BuildCall2(e.b, ft, asm_value, raw_data(args), u32(n), rname(e, instr.dst)))
}

set_reg :: proc(e: ^Emitter, instr: lir.Instr, v: llvmc.ValueRef) {
    e.regs[instr.dst] = v
}

// Builds the LLVM instructions of instr. Returns the LLVM terminator for a terminator.
@(private = "file")
emit_instr :: proc(e: ^Emitter, instr: lir.Instr) -> (term: llvmc.ValueRef) {
    t    := instr.type
    name := instr.n_dst == 1 ? rname(e, instr.dst) : cstring("")
    switch instr.op {
    case .Add, .Sub, .Mul, .Div_S, .Div_U, .Div_F, .Rem_S, .Rem_U, .And, .Or, .Xor, .Shl, .Shr_S, .Shr_U:
        float := t.kind == .Float
        op: llvmc.Opcode
        #partial switch instr.op {
        case .Add:
            op = float ? .FAdd : .Add
        case .Sub:
            op = float ? .FSub : .Sub
        case .Mul:
            op = float ? .FMul : .Mul
        case .Div_S:
            op = .SDiv
        case .Div_U:
            op = .UDiv
        case .Div_F:
            op = .FDiv
        case .Rem_S:
            op = .SRem
        case .Rem_U:
            op = .URem
        case .And:
            op = .And
        case .Or:
            op = .Or
        case .Xor:
            op = .Xor
        case .Shl:
            op = .Shl
        case .Shr_S:
            op = .AShr
        case .Shr_U:
            op = .LShr
        }
        set_reg(e, instr, llvmc.BuildBinOp(e.b, op, value(e, instr.args[0], t), value(e, instr.args[1], t), name))
    case .Neg:
        x := value(e, instr.args[0], t)
        if t.kind == .Float {
            set_reg(e, instr, llvmc.BuildFNeg(e.b, x, name))
        } else {
            set_reg(e, instr, llvmc.BuildBinOp(e.b, .Sub, llvmc.ConstNull(ty(e, t)), x, name))
        }
    case .Cmp:
        set_reg(e, instr, emit_cmp(e, instr))
    case .Select:
        cond := llvmc.BuildCast(e.b, .Trunc, value(e, instr.args[0], lir.I8), e.t_i1, "")
        set_reg(e, instr, llvmc.BuildSelect(e.b, cond, value(e, instr.args[1], t), value(e, instr.args[2], t), name))
    case .Trunc, .Zext, .Sext, .F_Trunc, .F_Ext, .S_To_F, .U_To_F, .F_To_S, .F_To_U, .Ptr_To_Int, .Int_To_Ptr, .Bitcast:
        op: llvmc.Opcode
        #partial switch instr.op {
        case .Trunc:
            op = .Trunc
        case .Zext:
            op = .ZExt
        case .Sext:
            op = .SExt
        case .F_Trunc:
            op = .FPTrunc
        case .F_Ext:
            op = .FPExt
        case .S_To_F:
            op = .SIToFP
        case .U_To_F:
            op = .UIToFP
        case .F_To_S:
            op = .FPToSI
        case .F_To_U:
            op = .FPToUI
        case .Ptr_To_Int:
            op = .PtrToInt
        case .Int_To_Ptr:
            op = .IntToPtr
        case .Bitcast:
            op = .BitCast
        }
        set_reg(e, instr, llvmc.BuildCast(e.b, op, value(e, instr.args[0], instr.from), ty(e, t), name))
    case .Load:
        ld := llvmc.BuildLoad2(e.b, ty(e, t), value(e, instr.args[0], lir.PTR), name)
        llvmc.SetAlignment(ld, instr.align)
        set_reg(e, instr, ld)
    case .Store:
        st := llvmc.BuildStore(e.b, value(e, instr.args[1], t), value(e, instr.args[0], lir.PTR))
        llvmc.SetAlignment(st, instr.align)
    case .Ptr_Add:
        ptr := value(e, instr.args[0], lir.PTR)
        if len(instr.args) == 2 {
            idx  := value(e, instr.args[1], lir.I64)
            elem := instr.scale == 1 ? e.t_i8 : bytes_type(e, int(instr.scale))
            ptr = llvmc.BuildGEP2(e.b, elem, ptr, &idx, 1, instr.offset == 0 ? name : "")
        }
        if instr.offset != 0 || len(instr.args) == 1 {
            idx := llvmc.ConstInt(e.t_i64, u64(instr.offset), true)
            ptr = llvmc.BuildGEP2(e.b, e.t_i8, ptr, &idx, 1, name)
        }
        set_reg(e, instr, ptr)
    case .Copy:
        llvmc.BuildMemCpy(e.b, value(e, instr.args[0], lir.PTR), instr.align, value(e, instr.args[1], lir.PTR), instr.align, llvmc.ConstInt(e.t_i64, u64(instr.size), false))
    case .Fill:
        llvmc.BuildMemSet(e.b, value(e, instr.args[0], lir.PTR), llvmc.ConstNull(e.t_i8), llvmc.ConstInt(e.t_i64, u64(instr.size), false), instr.align)
    case .Atomic_Load:
        ld := llvmc.BuildLoad2(e.b, ty(e, t), value(e, instr.args[0], lir.PTR), name)
        llvmc.SetOrdering(ld, llvm_order(instr.order))
        llvmc.SetAlignment(ld, instr.align)
        set_reg(e, instr, ld)
    case .Atomic_Store:
        st := llvmc.BuildStore(e.b, value(e, instr.args[1], t), value(e, instr.args[0], lir.PTR))
        llvmc.SetOrdering(st, llvm_order(instr.order))
        llvmc.SetAlignment(st, instr.align)
    case .Atomic_RMW:
        rmw := llvmc.BuildAtomicRMW(e.b, rmw_op(instr.rmw), value(e, instr.args[0], lir.PTR), value(e, instr.args[1], t), llvm_order(instr.order), false)
        llvmc.SetAlignment(rmw, instr.align)
        set_reg(e, instr, rmw)
    case .Atomic_Cmpxchg:
        pair := llvmc.BuildAtomicCmpXchg(e.b, value(e, instr.args[0], lir.PTR), value(e, instr.args[1], t), value(e, instr.args[2], t), llvm_order(instr.order), llvm_order(instr.fail_order), false)
        llvmc.SetWeak(pair, .Weak in instr.flags)
        llvmc.SetAlignment(pair, instr.align)
        e.regs[instr.dst] = llvmc.BuildExtractValue(e.b, pair, 0, rname(e, instr.dst))
        ok := llvmc.BuildExtractValue(e.b, pair, 1, "")
        e.regs[instr.dst + 1] = llvmc.BuildCast(e.b, .ZExt, ok, e.t_i8, rname(e, instr.dst + 1))
    case .Fence:
        llvmc.BuildFence(e.b, llvm_order(instr.order), .Single_Thread in instr.flags, "")
    case .Cpu_Relax:
        if e.pause == nil {
            e.pause_type = llvmc.FunctionType(e.t_void, nil, 0, false)
            e.pause = llvmc.AddFunction(e.mod, "llvm.x86.sse2.pause", e.pause_type)
        }
        llvmc.BuildCall2(e.b, e.pause_type, e.pause, nil, 0, "")
    case .Math_Sqrt, .Math_Floor, .Math_Ceil, .Math_Trunc, .Math_Round, .Math_Abs, .Math_Fma:
        emit_math_intrinsic(e, instr)
    case .Syscall:
        emit_syscall(e, instr)
    case .Call:
        return emit_call(e, instr)
    case .Br:
        return llvmc.BuildBr(e.b, e.blocks[instr.then_block])
    case .Br_If:
        cond: llvmc.ValueRef
        if c, is_const := instr.args[0].(lir.Const_Int); is_const {
            cond = llvmc.ConstInt(e.t_i1, c.value != 0 ? 1 : 0, false)
        } else {
            cond = llvmc.BuildCast(e.b, .Trunc, value(e, instr.args[0], lir.I8), e.t_i1, "")
        }
        br := llvmc.BuildCondBr(e.b, cond, e.blocks[instr.then_block], e.blocks[instr.else_block])
        set_prof(e, br, instr.weight)
        return br
    case .Ret:
        if e.skip_ret {
            e.skip_ret = false
            return nil
        }
        results := e.m.sigs[e.p.sig].results
        switch len(results) {
        case 0:
            return llvmc.BuildRetVoid(e.b)
        case 1:
            return llvmc.BuildRet(e.b, value(e, instr.args[0], results[0]))
        }
        agg := llvmc.GetPoison(ret_type(e, results))
        for rt, i in results {
            agg = llvmc.BuildInsertValue(e.b, agg, value(e, instr.args[i], rt), u32(i), "")
        }
        return llvmc.BuildRet(e.b, agg)
    case .Unreachable:
        return llvmc.BuildUnreachable(e.b)
    }
    return nil
}

@(private = "file")
rmw_op :: proc(op: lir.Rmw_Op) -> llvmc.AtomicRMWBinOp {
    switch op {
    case .Xchg:
        return .Xchg
    case .Add:
        return .Add
    case .Sub:
        return .Sub
    case .And:
        return .And
    case .Or:
        return .Or
    case .Xor:
        return .Xor
    case .Nand:
        return .Nand
    case .Min_S:
        return .Min
    case .Max_S:
        return .Max
    case .Min_U:
        return .UMin
    case .Max_U:
        return .UMax
    case .F_Add:
        return .FAdd
    case .F_Sub:
        return .FSub
    case .F_Min:
        return .FMin
    case .F_Max:
        return .FMax
    case .Inc_Wrap:
        return .UInc_Wrap
    case .Dec_Wrap:
        return .UDec_Wrap
    }
    unreachable()
}

@(private = "file")
emit_cmp :: proc(e: ^Emitter, instr: lir.Instr) -> llvmc.ValueRef {
    t   := instr.type
    lhs := value(e, instr.args[0], t)
    rhs := value(e, instr.args[1], t)
    res: llvmc.ValueRef
    if t.kind == .Float {
        pred: llvmc.RealPredicate
        #partial switch instr.cmp {
        case .Eq:
            pred = .OEQ
        case .Ne:
            pred = .UNE
        case .Lt_F:
            pred = .OLT
        case .Le_F:
            pred = .OLE
        case .Gt_F:
            pred = .OGT
        case .Ge_F:
            pred = .OGE
        }
        res = llvmc.BuildFCmp(e.b, pred, lhs, rhs, "")
    } else {
        pred: llvmc.IntPredicate
        #partial switch instr.cmp {
        case .Eq:
            pred = .EQ
        case .Ne:
            pred = .NE
        case .Lt_S:
            pred = .SLT
        case .Le_S:
            pred = .SLE
        case .Gt_S:
            pred = .SGT
        case .Ge_S:
            pred = .SGE
        case .Lt_U:
            pred = .ULT
        case .Le_U:
            pred = .ULE
        case .Gt_U:
            pred = .UGT
        case .Ge_U:
            pred = .UGE
        }
        res = llvmc.BuildICmp(e.b, pred, lhs, rhs, "")
    }
    return llvmc.BuildCast(e.b, .ZExt, res, e.t_i8, rname(e, instr.dst))
}

// A call. A guaranteed tail call also returns, so the Ret after it is skipped.
@(private = "file")
emit_call :: proc(e: ^Emitter, instr: lir.Instr) -> llvmc.ValueRef {
    sig  := e.m.sigs[instr.sig]
    args := make([]llvmc.ValueRef, len(instr.args) - 1, context.temp_allocator)
    for a, i in instr.args[1:] {
        if i < len(sig.params) {
            args[i] = value(e, a, sig.params[i].type)
            continue
        }
        // A C variadic argument: a constant is an int or a double, as the C default promotions make it.
        t: lir.Type
        switch x in a {
        case lir.Reg:
            t = e.p.reg_types[x]
        case lir.Const_Int:
            t = x.value == i64(i32(x.value)) ? lir.I32 : lir.I64
        case lir.Const_Float:
            t = lir.F64
        case lir.Slot, lir.Global, lir.Proc_Ref:
            t = lir.PTR
        }
        args[i] = value(e, a, t)
    }
    name: cstring = ""
    if instr.n_dst == 1 && .Must_Tail not_in instr.flags {
        name = rname(e, instr.dst)
    }
    call := llvmc.BuildCall2(e.b, e.fn_types[instr.sig], value(e, instr.args[0], lir.PTR), raw_data(args), u32(len(args)), name)
    for a in e.sig_attrs[instr.sig] {
        llvmc.AddCallSiteAttribute(call, a.index, a.attr)
    }
    if .Cold_Call in instr.flags {
        llvmc.SetInstructionCallConv(call, .Cold)
    }
    switch {
    case .Must_Tail in instr.flags:
        // The call returns the return value of the callee, which has the return type of the caller.
        llvmc.SetTailCallKind(call, .Must_Tail)
        e.skip_ret = true
        if len(sig.results) == 0 {
            return llvmc.BuildRetVoid(e.b)
        }
        return llvmc.BuildRet(e.b, call)
    case .Tail in instr.flags:
        llvmc.SetTailCallKind(call, .Tail)
    }
    switch instr.n_dst {
    case 0:
    case 1:
        e.regs[instr.dst] = call
    case:
        for k in 0 ..< int(instr.n_dst) {
            e.regs[int(instr.dst) + k] = llvmc.BuildExtractValue(e.b, call, u32(k), rname(e, instr.dst + lir.Reg(k)))
        }
    }
    return nil
}

// The LLVM value of an operand of type t.
@(private = "file")
value :: proc(e: ^Emitter, v: lir.Value, t: lir.Type) -> llvmc.ValueRef {
    switch x in v {
    case lir.Reg:
        if r := e.regs[x]; r != nil {
            return r
        }
        // A use in a block that the entry block does not reach, before its definition.
        return llvmc.GetPoison(ty(e, e.p.reg_types[x]))
    case lir.Const_Int:
        if t.kind == .Ptr {
            if x.value == 0 {
                return llvmc.ConstNull(e.t_ptr)
            }
            return llvmc.ConstIntToPtr(llvmc.ConstInt(e.t_i64, u64(x.value), false), e.t_ptr)
        }
        // LLVMConstInt does not truncate the value to the width of the type.
        bits := u64(x.value)
        if t.bits < 64 {
            bits &= (u64(1) << t.bits) - 1
        }
        return llvmc.ConstInt(ty(e, t), bits, false)
    case lir.Const_Float:
        return llvmc.ConstReal(ty(e, t), x.value)
    case lir.Slot:
        return e.slots[x]
    case lir.Global:
        return e.globals[x]
    case lir.Proc_Ref:
        return e.procs[x]
    }
    unreachable()
}

@(private = "file")
set_prof :: proc(e: ^Emitter, br: llvmc.ValueRef, w: lir.Branch_Weight) {
    node: llvmc.ValueRef
    switch w {
    case .None:
        return
    case .Likely:
        if e.prof_likely == nil {
            e.prof_likely = branch_weights(e, 2000, 1)
        }
        node = e.prof_likely
    case .Unlikely:
        if e.prof_unlikely == nil {
            e.prof_unlikely = branch_weights(e, 1, 2000)
        }
        node = e.prof_unlikely
    }
    llvmc.SetMetadata(br, e.prof_kind, node)
}

@(private = "file")
branch_weights :: proc(e: ^Emitter, then_weight, else_weight: u64) -> llvmc.ValueRef {
    name := "branch_weights"
    mds  := [3]llvmc.MetadataRef{
        llvmc.MDStringInContext2(e.ctx, raw_data(name), len(name)),
        llvmc.ValueAsMetadata(llvmc.ConstInt(e.t_i32, then_weight, false)),
        llvmc.ValueAsMetadata(llvmc.ConstInt(e.t_i32, else_weight, false)),
    }
    return llvmc.MetadataAsValue(e.ctx, llvmc.MDNodeInContext2(e.ctx, &mds[0], 3))
}

// The name of a register of the Lowered IR: %vN, or no name. Other values have no name; LLVM
// numbers them.
@(private = "file")
rname :: proc(e: ^Emitter, r: lir.Reg) -> cstring {
    return e.names ? fmt.ctprintf("v%d", r) : ""
}

@(private)
vname :: proc(e: ^Emitter, format: string, args: ..any) -> cstring {
    return e.names ? fmt.ctprintf(format, ..args) : ""
}

@(private = "file")
MATH_INTRINSIC_NAMES := [7][2]cstring{
    {"llvm.sqrt.f32", "llvm.sqrt.f64"},
    {"llvm.floor.f32", "llvm.floor.f64"},
    {"llvm.ceil.f32", "llvm.ceil.f64"},
    {"llvm.trunc.f32", "llvm.trunc.f64"},
    {"llvm.round.f32", "llvm.round.f64"},
    {"llvm.fabs.f32", "llvm.fabs.f64"},
    {"llvm.fma.f32", "llvm.fma.f64"},
}

@(private = "file")
emit_math_intrinsic :: proc(e: ^Emitter, instr: lir.Instr) {
    slot   := int(instr.op) - int(lir.Op.Math_Sqrt)
    is_f64 := instr.type.bits == 64
    ti     := is_f64 ? 1 : 0
    ft     := is_f64 ? e.t_f64 : e.t_f32
    is_fma := instr.op == .Math_Fma
    if e.math_fns[slot][ti] == nil {
        if is_fma {
            params := [3]llvmc.TypeRef{ft, ft, ft}
            e.math_fn_types[slot][ti] = llvmc.FunctionType(ft, &params[0], 3, false)
        } else {
            params := [1]llvmc.TypeRef{ft}
            e.math_fn_types[slot][ti] = llvmc.FunctionType(ft, &params[0], 1, false)
        }
        e.math_fns[slot][ti] = llvmc.AddFunction(e.mod, MATH_INTRINSIC_NAMES[slot][ti], e.math_fn_types[slot][ti])
    }
    name := rname(e, instr.dst)
    if is_fma {
        args := [3]llvmc.ValueRef{
            value(e, instr.args[0], instr.type),
            value(e, instr.args[1], instr.type),
            value(e, instr.args[2], instr.type),
        }
        res  := llvmc.BuildCall2(e.b, e.math_fn_types[slot][ti], e.math_fns[slot][ti], &args[0], 3, name)
        set_reg(e, instr, res)
        return
    }
    args := [1]llvmc.ValueRef{value(e, instr.args[0], instr.type)}
    res  := llvmc.BuildCall2(e.b, e.math_fn_types[slot][ti], e.math_fns[slot][ti], &args[0], 1, name)
    set_reg(e, instr, res)
}
