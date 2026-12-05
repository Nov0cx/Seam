// LLVM IR emitter for Seam IR: builds an LLVM module through the LLVM C API (pinned to LLVM 23).
package llvm

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"

import "seam:compiler/diag"
import "seam:compiler/ir"
import "seam:compiler/llvmc"
import "seam:compiler/source"
import "seam:compiler/types"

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
    release:          bool, // sets isOptimized in DICompileUnit
    debug_format:     Debug_Format,
    c_target:         C_Target,               // calling convention of #c_call procedures
    sanitize_thread:  bool,                   // procedures get the sanitize_thread attribute
    discard_names:    bool,                   // no names of values and blocks (%rN, %sN, %tN, bN): faster, but harder to read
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

@(private = "file")
Struct_Entry :: struct {
    type:          ^types.Type,
    name:          string,
    field_indices: []int, // Seam field index -> LLVM packed struct element index
    llvm:          llvmc.TypeRef,
}

@(private = "file")
Enum_Entry :: struct {
    type:  ^types.Type,
    id:    int,
    table: llvmc.ValueRef,
}

@(private = "file")
Loc_Key :: struct {
    sp:   int,
    line: int,
    col:  int,
}

// A function type with the attributes of its parameters and result.
@(private = "file")
Sig :: struct {
    type:     llvmc.TypeRef,
    ret_void: bool,
    n_params: int,
    attrs:    []Sig_Attr,
}

@(private = "file")
Sig_Attr :: struct {
    index: u32,
    attr:  llvmc.AttributeRef,
}

@(private = "file")
Runtime_Fn :: enum u8 {
    Print_Str,
    Print_Bool,
    Print_S64,
    Print_U64,
    Print_F32,
    Print_F64,
    Print_Ptr,
    Print_Enum_S64,
    Print_Enum_U64,
    Print_Enum_Flags_U64,
    Trap_Div_Zero,
    Trap_Bounds,
    Trap_Shift_S64,
    Trap_Shift_U64,
    Trap_Slice_Bounds,
    Trap_Assert,
    Str_Eq,
    Str_Cmp,
    Pause,
}

@(private = "file")
Fn :: struct {
    value: llvmc.ValueRef,
    type:  llvmc.TypeRef,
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
Emitter :: struct {
    m:              ^ir.Module,
    opts:           Emit_Options,
    names:          bool,
    ctx:            llvmc.ContextRef,
    mod:            llvmc.ModuleRef,
    b:              llvmc.BuilderRef, // instructions of the body
    ab:             llvmc.BuilderRef, // entry block: allocas and parameter copies, before its branch
    // Types.
    t_void:         llvmc.TypeRef,
    t_i1:           llvmc.TypeRef,
    t_i8:           llvmc.TypeRef,
    t_i16:          llvmc.TypeRef,
    t_i32:          llvmc.TypeRef,
    t_i64:          llvmc.TypeRef,
    t_f32:          llvmc.TypeRef,
    t_f64:          llvmc.TypeRef,
    t_ptr:          llvmc.TypeRef,
    t_str:          llvmc.TypeRef, // { ptr, i64 }
    t_dyn:          llvmc.TypeRef, // { ptr, i64, i64, { ptr, ptr } }
    t_enum_entry:   llvmc.TypeRef, // { i64, ptr, i64 }
    structs:        [dynamic]Struct_Entry,
    struct_map:     map[^types.Type]int,
    struct_names:   map[string]int,
    print_enums:    [dynamic]Enum_Entry,
    print_enum_id:  map[^types.Type]int,
    source_files:   [dynamic]^source.Source_File,
    file_index:     map[^source.Source_File]int,
    file_strings:   []llvmc.ValueRef,
    strings:        []llvmc.ValueRef, // nil for an empty string
    globals:        []llvmc.ValueRef,
    procs:          []llvmc.ValueRef,
    rt:             [Runtime_Fn]Fn,
    attr_kinds:     [Attr_Kind]u32,
    c_sigs:         map[^types.Type]^Sig,
    seam_sigs:      map[^types.Type]^Sig,
    abi_cache:      map[^types.Type]^C_Abi,
    seam_abi_cache: map[^types.Type]^Seam_Abi,
    // The coldcc procedures used as values: each gets a wrapper with the default convention.
    cold_values:    [dynamic]ir.Proc_Ref,
    cold_wrappers:  map[ir.Proc_Ref]llvmc.ValueRef,
    // Profile and debug metadata.
    prof_kind:      u32,
    prof_likely:    llvmc.ValueRef,
    prof_unlikely:  llvmc.ValueRef,
    debug_enabled:  bool,
    dib:            llvmc.DIBuilderRef,
    file_mds:       []llvmc.MetadataRef,
    proc_sps:       []llvmc.MetadataRef,
    locs:           map[Loc_Key]llvmc.MetadataRef,
    // Per-procedure state.
    p:              ^ir.Proc,
    proc_idx:       int,
    fn:             llvmc.ValueRef,
    regs:           []llvmc.ValueRef,
    slots:          []llvmc.ValueRef,
    blocks:         []llvmc.BasicBlockRef,
    sret:           llvmc.ValueRef, // the sret parameter of a #c_call procedure
    next_temp:      int,
    mem_regs:       []bool, // the registers of the current procedure that are addresses of aggregate values
}

// Builds the LLVM module for m. Returns ok == false if entry point checks fail.
// The caller disposes the result with dispose_module.
emit_module :: proc(m: ^ir.Module, diags: ^diag.Diagnostics, opts := DEFAULT_EMIT_OPTIONS) -> (em: Emitted_Module, ok: bool) {
    // Diagnostics can be in the temp allocator.
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = context.allocator == context.temp_allocator)

    main_ref := ir.Proc_Ref(0)
    if opts.emit_entry_point {
        found := false
        for p, i in m.procs {
            if p.name != "main" {
                continue
            }
            if len(p.type.params) != 0 || len(p.type.results) != 0 {
                diag.error(diags, p.file != nil ? p.file : m.file, p.span, "'main' must have no parameters and no return values")
                return {}, false
            }
            if p.type.c_call {
                diag.error(diags, p.file != nil ? p.file : m.file, p.span, "'main' cannot be #c_call")
                return {}, false
            }
            main_ref = ir.Proc_Ref(i)
            found = true
            break
        }
        if !found {
            diag.error(diags, m.file, {0, 0}, "no 'main' procedure found")
            return {}, false
        }
    }

    e := Emitter{
        m              = m,
        opts           = opts,
        names          = !opts.discard_names,
        structs        = make([dynamic]Struct_Entry, context.temp_allocator),
        struct_map     = make(map[^types.Type]int, context.temp_allocator),
        struct_names   = make(map[string]int, context.temp_allocator),
        print_enums    = make([dynamic]Enum_Entry, context.temp_allocator),
        print_enum_id  = make(map[^types.Type]int, context.temp_allocator),
        source_files   = make([dynamic]^source.Source_File, context.temp_allocator),
        file_index     = make(map[^source.Source_File]int, context.temp_allocator),
        c_sigs         = make(map[^types.Type]^Sig, context.temp_allocator),
        seam_sigs      = make(map[^types.Type]^Sig, context.temp_allocator),
        abi_cache      = make(map[^types.Type]^C_Abi, context.temp_allocator),
        seam_abi_cache = make(map[^types.Type]^Seam_Abi, context.temp_allocator),
        cold_values    = make([dynamic]ir.Proc_Ref, context.temp_allocator),
        cold_wrappers  = make(map[ir.Proc_Ref]llvmc.ValueRef, context.temp_allocator),
        locs           = make(map[Loc_Key]llvmc.MetadataRef, context.temp_allocator),
        debug_enabled  = opts.emit_debug && m.file != nil,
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
    e.ab = llvmc.CreateBuilderInContext(e.ctx)
    defer llvmc.DisposeBuilder(e.b)
    defer llvmc.DisposeBuilder(e.ab)

    init_types(&e)
    collect_source_files(&e)
    collect_module_info(&e)
    emit_struct_types(&e)
    emit_runtime_decls(&e)
    emit_strings(&e)
    emit_enum_tables(&e)
    declare_globals(&e)
    declare_procs(&e)
    if e.debug_enabled {
        init_debug(&e)
    }
    init_globals(&e)
    for p, i in m.procs {
        if !ir.is_foreign(p) {
            emit_proc(&e, p, i)
        }
    }
    llvmc.SetCurrentDebugLocation2(e.b, nil)
    emit_cold_wrappers(&e)
    if opts.emit_entry_point {
        emit_entry_point(&e, main_ref)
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
    return {e.ctx, e.mod}, true
}

// Builds the LLVM module for m and returns it as LLVM IR text.
emit_module_text :: proc(m: ^ir.Module, diags: ^diag.Diagnostics, opts := DEFAULT_EMIT_OPTIONS, allocator := context.allocator) -> (ir_text: string, ok: bool) {
    em := emit_module(m, diags, opts) or_return
    defer dispose_module(em)
    text := llvmc.PrintModuleToString(em.mod)
    defer llvmc.DisposeMessage(text)
    return strings.clone_from_cstring(text, allocator), true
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
    e.t_i16 = llvmc.IntTypeInContext(c, 16)
    e.t_i32 = llvmc.IntTypeInContext(c, 32)
    e.t_i64 = llvmc.IntTypeInContext(c, 64)
    e.t_f32 = llvmc.FloatTypeInContext(c)
    e.t_f64 = llvmc.DoubleTypeInContext(c)
    e.t_ptr = llvmc.PointerTypeInContext(c, 0)
    e.t_str = struct_type(e, {e.t_ptr, e.t_i64})
    e.t_dyn = struct_type(e, {e.t_ptr, e.t_i64, e.t_i64, struct_type(e, {e.t_ptr, e.t_ptr})})
    e.t_enum_entry = struct_type(e, {e.t_i64, e.t_ptr, e.t_i64})
    for name, k in ATTR_NAMES {
        e.attr_kinds[k] = llvmc.GetEnumAttributeKindForName(raw_data(name), len(name))
    }
    e.prof_kind = llvmc.GetMDKindIDInContext(c, raw_data(string("prof")), 4)
}

@(private = "file")
collect_module_info :: proc(e: ^Emitter) {
    m := e.m
    for g in m.globals {
        collect_type(e, g.type)
    }
    for p in m.procs {
        collect_type(e, p.type)
        for s in p.slots {
            collect_type(e, s.type)
        }
        for rt in p.reg_types {
            collect_type(e, rt)
        }
        for block in p.blocks {
            for instr in block.instrs {
                if instr.type != nil {
                    collect_type(e, instr.type)
                    iu := types.underlying(instr.type)
                    if instr.op == .Print && iu.kind == .Enum && len(iu.members) > 0 {
                        if _, exists := e.print_enum_id[iu]; !exists {
                            id := len(e.print_enums)
                            e.print_enum_id[iu] = id
                            append(&e.print_enums, Enum_Entry{type = iu, id = id})
                        }
                    }
                }
            }
        }
    }
}

@(private = "file")
collect_type :: proc(e: ^Emitter, t_in: ^types.Type) {
    if t_in == nil {
        return
    }
    t := types.underlying(t_in)
    #partial switch t.kind {
    case .Pointer, .Relative_Ptr, .Array, .Slice, .Dynamic_Array:
        collect_type(e, t.elem)
    case .Proc:
        for pt in t.params {
            collect_type(e, pt)
        }
        for rt in t.results {
            collect_type(e, rt)
        }
    case .Tuple:
        for rt in t.results {
            collect_type(e, rt)
        }
    case .Struct, .Union:
        if _, exists := e.struct_map[t]; exists {
            return
        }
        prefix := t.kind == .Union ? "union" : "struct"
        base   := t.symbol_name != "" ? t.symbol_name : (t.name != "" ? t.name : "anon")
        key    := fmt.tprintf("%s.%s", prefix, base)
        name: string
        if n, used := e.struct_names[key]; used {
            e.struct_names[key] = n + 1
            name = fmt.tprintf("%s.%d", key, n + 1)
        } else {
            e.struct_names[key] = 0
            name = key
        }

        // Compute LLVM packed struct field indices with explicit padding (structs only).
        // The storage units of #bits fields are part of the padding bytes.
        field_indices: []int
        if t.kind == .Struct {
            field_indices = make([]int, len(t.fields), context.temp_allocator)
            cur_off := 0
            ll_idx  := 0
            for f, i in t.fields {
                if f.bit_size > 0 {
                    field_indices[i] = -1
                    continue
                }
                if f.offset > cur_off {
                    ll_idx += 1
                    cur_off = f.offset
                }
                field_indices[i] = ll_idx
                ll_idx += 1
                cur_off += f.type.size
            }
        }

        idx := len(e.structs)
        e.struct_map[t] = idx
        append(&e.structs, Struct_Entry{type = t, name = name, field_indices = field_indices})

        for f in t.fields {
            collect_type(e, f.type)
        }
    }
}

// Named packed structs with explicit padding. All are created first, because a body can name another struct.
@(private = "file")
emit_struct_types :: proc(e: ^Emitter) {
    for &entry in e.structs {
        entry.llvm = llvmc.StructCreateNamed(e.ctx, strings.clone_to_cstring(entry.name, context.temp_allocator))
    }
    for entry in e.structs {
        s     := entry.type
        elems := make([dynamic]llvmc.TypeRef, context.temp_allocator)
        if s.kind == .Union {
            if s.size > 0 {
                append(&elems, llvmc.ArrayType2(e.t_i8, u64(s.size)))
            }
        } else {
            cur_off := 0
            for f in s.fields {
                if f.bit_size > 0 {
                    continue
                }
                if f.offset > cur_off {
                    append(&elems, llvmc.ArrayType2(e.t_i8, u64(f.offset - cur_off)))
                    cur_off = f.offset
                }
                append(&elems, ty(e, f.type))
                cur_off += f.type.size
            }
            if s.size > cur_off {
                append(&elems, llvmc.ArrayType2(e.t_i8, u64(s.size - cur_off)))
            }
        }
        llvmc.StructSetBody(entry.llvm, raw_data(elems), u32(len(elems)), true)
    }
}

@(private = "file")
emit_runtime_decls :: proc(e: ^Emitter) {
    decl :: proc(e: ^Emitter, f: Runtime_Fn, name: cstring, ret: llvmc.TypeRef, params: ..llvmc.TypeRef, trap := false) {
        ft := llvmc.FunctionType(ret, raw_data(params), u32(len(params)), false)
        fn := llvmc.AddFunction(e.mod, name, ft)
        if trap {
            add_fn_attr(e, fn, .Cold)
            add_fn_attr(e, fn, .Noreturn)
        }
        e.rt[f] = {fn, ft}
    }
    v, p, i8, i32, i64 := e.t_void, e.t_ptr, e.t_i8, e.t_i32, e.t_i64
    decl(e, .Print_Str, "__seam_print_str", v, p, i64)
    decl(e, .Print_Bool, "__seam_print_bool", v, i8)
    decl(e, .Print_S64, "__seam_print_s64", v, i64)
    decl(e, .Print_U64, "__seam_print_u64", v, i64)
    decl(e, .Print_F32, "__seam_print_f32", v, e.t_f32)
    decl(e, .Print_F64, "__seam_print_f64", v, e.t_f64)
    decl(e, .Print_Ptr, "__seam_print_ptr", v, p)
    decl(e, .Print_Enum_S64, "__seam_print_enum_s64", v, i64, p, i64)
    decl(e, .Print_Enum_U64, "__seam_print_enum_u64", v, i64, p, i64)
    decl(e, .Print_Enum_Flags_U64, "__seam_print_enum_flags_u64", v, i64, p, i64)
    decl(e, .Trap_Div_Zero, "__seam_trap_div_zero", v, p, i64, i64, trap = true)
    decl(e, .Trap_Bounds, "__seam_trap_bounds", v, p, i64, i64, i64, i64, trap = true)
    decl(e, .Trap_Shift_S64, "__seam_trap_shift_s64", v, p, i64, i64, i64, i64, trap = true)
    decl(e, .Trap_Shift_U64, "__seam_trap_shift_u64", v, p, i64, i64, i64, i64, trap = true)
    decl(e, .Trap_Slice_Bounds, "__seam_trap_slice_bounds", v, p, i64, i64, i64, i64, i64, i64, trap = true)
    decl(e, .Trap_Assert, "__seam_trap_assert", v, p, i64, i64, p, i64, trap = true)
    decl(e, .Str_Eq, "__seam_str_eq", i8, p, i64, p, i64)
    decl(e, .Str_Cmp, "__seam_str_cmp", i32, p, i64, p, i64)
    decl(e, .Pause, "llvm.x86.sse2.pause", v)
}

@(private = "file")
call_rt :: proc(e: ^Emitter, f: Runtime_Fn, args: ..llvmc.ValueRef, name: cstring = "") -> llvmc.ValueRef {
    return llvmc.BuildCall2(e.b, e.rt[f].type, e.rt[f].value, raw_data(args), u32(len(args)), name)
}

// The parameters and the result of a #c_call procedure type, as clang passes them.
@(private = "file")
c_sig :: proc(e: ^Emitter, proc_type: ^types.Type) -> ^Sig {
    pt := types.underlying(proc_type)
    if sig, ok := e.c_sigs[pt]; ok {
        return sig
    }
    abi    := proc_c_abi(e, pt)
    attrs  := make([dynamic]Sig_Attr, context.temp_allocator)
    params := make([dynamic]llvmc.TypeRef, context.temp_allocator)
    ret: llvmc.TypeRef
    if len(pt.results) != 1 {
        ret = proc_return_type(e, pt)
    } else {
        switch abi.ret.kind {
        case .Direct:
            ret = ty(e, pt.results[0])
            append_ext(e, &attrs, 0, abi.ret.ext)
        case .Coerce:
            ret = coerce_type(e, abi.ret)
        case .Indirect, .Ignore:
            ret = e.t_void
        }
        if abi.ret.kind == .Indirect {
            append(&params, e.t_ptr)
            append(&attrs, Sig_Attr{1, type_attr(e, .Sret, ty(e, pt.results[0]))}, Sig_Attr{1, int_attr(e, .Align, u64(abi.ret.align))})
        }
    }
    for t, i in pt.params {
        a := abi.params[i]
        switch a.kind {
        case .Ignore:
        case .Direct:
            append(&params, ty(e, t))
            append_ext(e, &attrs, u32(len(params)), a.ext)
        case .Coerce:
            for part in a.parts[:a.count] {
                append(&params, part_type(e, part))
            }
        case .Indirect:
            append(&params, e.t_ptr)
            if a.byval {
                idx := u32(len(params))
                append(&attrs, Sig_Attr{idx, type_attr(e, .Byval, ty(e, t))}, Sig_Attr{idx, int_attr(e, .Align, u64(a.align))})
            }
        }
    }
    sig := new(Sig, context.temp_allocator)
    sig^ = {
        type     = llvmc.FunctionType(ret, raw_data(params), u32(len(params)), b32(pt.c_variadic)),
        ret_void = ret == e.t_void,
        n_params = len(params),
        attrs    = attrs[:],
    }
    e.c_sigs[pt] = sig
    return sig
}

// The parameters and the result of a Seam procedure type: the by-reference result addresses, the
// parameters (a Coerce parameter as its parts) and the context.
@(private = "file")
seam_sig :: proc(e: ^Emitter, proc_type: ^types.Type) -> ^Sig {
    pt := types.underlying(proc_type)
    if sig, ok := e.seam_sigs[pt]; ok {
        return sig
    }
    abi    := proc_seam_abi(e, pt)
    attrs  := make([dynamic]Sig_Attr, context.temp_allocator)
    params := make([dynamic]llvmc.TypeRef, context.temp_allocator)
    for _, i in pt.results {
        if ir.result_by_ref(pt, i) {
            append(&params, e.t_ptr)
            append(&attrs, Sig_Attr{u32(len(params)), enum_attr(e, .Noalias)})
        }
    }
    for t, i in pt.params {
        a := abi.params[i]
        switch {
        case a.kind == .Coerce:
            for part in a.parts[:a.count] {
                append(&params, part_type(e, part))
            }
        case a.kind == .Ignore:
        case ir.param_by_ref(pt, i):
            append(&params, e.t_ptr)
            append(&attrs, Sig_Attr{u32(len(params)), enum_attr(e, .Readonly)})
        case:
            append(&params, ty(e, t))
        }
    }
    if ir.has_context_param(e.m, pt) {
        // The context is in the dedicated swiftself register (r13 on x86-64).
        append(&params, e.t_ptr)
        append(&attrs, Sig_Attr{u32(len(params)), enum_attr(e, .Swiftself)})
    }
    ret := ret_type(e, abi.ret)
    sig := new(Sig, context.temp_allocator)
    sig^ = {
        type     = llvmc.FunctionType(ret, raw_data(params), u32(len(params)), false),
        ret_void = ret == e.t_void,
        n_params = len(params),
        attrs    = attrs[:],
    }
    e.seam_sigs[pt] = sig
    return sig
}

@(private = "file")
proc_sig :: proc(e: ^Emitter, t: ^types.Type) -> ^Sig {
    return types.underlying(t).c_call ? c_sig(e, t) : seam_sig(e, t)
}

@(private = "file")
append_ext :: proc(e: ^Emitter, attrs: ^[dynamic]Sig_Attr, index: u32, ext: Ext) {
    switch ext {
    case .None:
    case .Sign:
        append(attrs, Sig_Attr{index, enum_attr(e, .Signext)})
    case .Zero:
        append(attrs, Sig_Attr{index, enum_attr(e, .Zeroext)})
    }
}

@(private = "file")
enum_attr :: proc(e: ^Emitter, k: Attr_Kind) -> llvmc.AttributeRef {
    return llvmc.CreateEnumAttribute(e.ctx, e.attr_kinds[k], 0)
}

@(private = "file")
int_attr :: proc(e: ^Emitter, k: Attr_Kind, value: u64) -> llvmc.AttributeRef {
    return llvmc.CreateEnumAttribute(e.ctx, e.attr_kinds[k], value)
}

@(private = "file")
type_attr :: proc(e: ^Emitter, k: Attr_Kind, t: llvmc.TypeRef) -> llvmc.AttributeRef {
    return llvmc.CreateTypeAttribute(e.ctx, e.attr_kinds[k], t)
}

@(private = "file")
add_fn_attr :: proc(e: ^Emitter, fn: llvmc.ValueRef, k: Attr_Kind, value: u64 = 0) {
    llvmc.AddAttributeAtIndex(fn, llvmc.ATTRIBUTE_FUNCTION_INDEX, int_attr(e, k, value))
}

@(private = "file")
apply_sig :: proc(fn: llvmc.ValueRef, sig: ^Sig) {
    for a in sig.attrs {
        llvmc.AddAttributeAtIndex(fn, a.index, a.attr)
    }
}

@(private = "file")
apply_call_sig :: proc(call: llvmc.ValueRef, sig: ^Sig) {
    for a in sig.attrs {
        llvmc.AddCallSiteAttribute(call, a.index, a.attr)
    }
}

// The C calling convention of a #c_call procedure type. nil for Seam procedure types.
@(private = "file")
proc_c_abi :: proc(e: ^Emitter, t: ^types.Type) -> ^C_Abi {
    pt := types.underlying(t)
    if !pt.c_call {
        return nil
    }
    if abi, ok := e.abi_cache[pt]; ok {
        return abi
    }
    abi := new(C_Abi, context.temp_allocator)
    abi^ = c_abi(e.opts.c_target, pt, context.temp_allocator)
    e.abi_cache[pt] = abi
    return abi
}

// The Seam calling convention of a procedure type that is not #c_call.
@(private = "file")
proc_seam_abi :: proc(e: ^Emitter, t: ^types.Type) -> ^Seam_Abi {
    pt := types.underlying(t)
    if abi, ok := e.seam_abi_cache[pt]; ok {
        return abi
    }
    abi := new(Seam_Abi, context.temp_allocator)
    abi^ = seam_abi(pt, context.temp_allocator)
    e.seam_abi_cache[pt] = abi
    return abi
}

// A stack copy for a C argument or result in the entry block. Large enough for the coerce type.
@(private = "file")
abi_temp :: proc(e: ^Emitter, t: ^types.Type) -> llvmc.ValueRef {
    a := llvmc.BuildAlloca(e.ab, llvmc.ArrayType2(e.t_i8, u64(max(t.size, 16))), e.names ? "abi" : "")
    llvmc.SetAlignment(a, u32(max(t.align, 8)))
    return a
}

@(private = "file")
emit_strings :: proc(e: ^Emitter) {
    e.file_strings = make([]llvmc.ValueRef, len(e.source_files), context.temp_allocator)
    for f, i in e.source_files {
        name := i == 0 ? cstring(".seam.file") : fmt.ctprintf(".seam.file.%d", i)
        init := llvmc.ConstStringInContext2(e.ctx, raw_data(f.path), len(f.path), false)
        e.file_strings[i] = private_constant(e, name, init, 1)
    }
    e.strings = make([]llvmc.ValueRef, len(e.m.strings), context.temp_allocator)
    for s, i in e.m.strings {
        if len(s) == 0 {
            continue
        }
        init := llvmc.ConstStringInContext2(e.ctx, raw_data(s), len(s), true)
        e.strings[i] = private_constant(e, fmt.ctprintf(".str.%d", i), init, 1)
    }
}

@(private = "file")
private_constant :: proc(e: ^Emitter, name: cstring, init: llvmc.ValueRef, align: u32) -> llvmc.ValueRef {
    g := llvmc.AddGlobal(e.mod, llvmc.TypeOf(init), name)
    llvmc.SetInitializer(g, init)
    llvmc.SetLinkage(g, .Private)
    llvmc.SetGlobalConstant(g, true)
    llvmc.SetUnnamedAddress(g, .Global)
    llvmc.SetAlignment(g, align)
    return g
}

@(private = "file")
emit_enum_tables :: proc(e: ^Emitter) {
    for &entry in e.print_enums {
        t       := entry.type
        backing := t.elem
        rows    := make([]llvmc.ValueRef, len(t.members), context.temp_allocator)
        for member, j in t.members {
            val_bits := i64_const(e, enum_member_bits(member.value, backing))
            if len(member.name) == 0 {
                rows[j] = const_struct(e, val_bits, llvmc.ConstNull(e.t_ptr), i64_const(e, 0))
                continue
            }
            init := llvmc.ConstStringInContext2(e.ctx, raw_data(member.name), len(member.name), true)
            name := private_constant(e, fmt.ctprintf(".enum.%d.name.%d", entry.id, j), init, 1)
            rows[j] = const_struct(e, val_bits, name, i64_const(e, i64(len(member.name))))
        }
        table := llvmc.ConstArray2(e.t_enum_entry, raw_data(rows), u64(len(rows)))
        entry.table = private_constant(e, fmt.ctprintf(".enum.%d.table", entry.id), table, 8)
    }
}

// The globals first, without initializers: an initializer can name a global or a procedure.
@(private = "file")
declare_globals :: proc(e: ^Emitter) {
    e.globals = make([]llvmc.ValueRef, len(e.m.globals), context.temp_allocator)
    for g, i in e.m.globals {
        t: llvmc.TypeRef
        switch {
        case g.type.size == 0:
            // 1 byte, so zero-size globals have distinct addresses.
            t = e.t_i8
        case g.data != nil:
            t = data_type(e, g.data)
        case:
            t = ty(e, g.type)
        }
        v := llvmc.AddGlobal(e.mod, t, fmt.ctprintf("seam.g.%d.%s", i, g.name))
        llvmc.SetLinkage(v, .Internal)
        llvmc.SetAlignment(v, u32(g.type.size == 0 ? 1 : max(g.type.align, 1)))
        if g.thread_local {
            llvmc.SetThreadLocal(v, true)
        }
        e.globals[i] = v
    }
}

@(private = "file")
init_globals :: proc(e: ^Emitter) {
    for g, i in e.m.globals {
        init: llvmc.ValueRef
        switch {
        case g.type.size == 0:
            init = llvmc.ConstNull(e.t_i8)
        case g.data != nil:
            init = data_init(e, g.data)
        case g.value == nil:
            init = llvmc.ConstNull(ty(e, g.type))
        case:
            init = value(e, g.value, g.type)
        }
        llvmc.SetInitializer(e.globals[i], init)
    }
}

// Data as a packed literal struct of byte arrays and pointers: <{ [n x i8] c"...", ptr @g, ... }>.
// Accesses use the Seam type of the global; the pointer is opaque.
@(private = "file")
Data_Part :: struct {
    lo, hi: int, // a byte run; hi < 0 marks the pointer of relocs[lo]
}

@(private = "file")
data_parts :: proc(data: ^ir.Const_Data) -> []Data_Part {
    parts := make([dynamic]Data_Part, context.temp_allocator)
    pos   := 0
    for r, i in data.relocs {
        if r.offset > pos {
            append(&parts, Data_Part{pos, r.offset})
        }
        append(&parts, Data_Part{i, -1})
        pos = r.offset + types.POINTER_SIZE
    }
    if pos < len(data.bytes) {
        append(&parts, Data_Part{pos, len(data.bytes)})
    }
    return parts[:]
}

@(private = "file")
data_type :: proc(e: ^Emitter, data: ^ir.Const_Data) -> llvmc.TypeRef {
    parts := data_parts(data)
    elems := make([]llvmc.TypeRef, len(parts), context.temp_allocator)
    for part, i in parts {
        elems[i] = part.hi >= 0 ? llvmc.ArrayType2(e.t_i8, u64(part.hi - part.lo)) : e.t_ptr
    }
    return llvmc.StructTypeInContext(e.ctx, raw_data(elems), u32(len(elems)), true)
}

@(private = "file")
data_init :: proc(e: ^Emitter, data: ^ir.Const_Data) -> llvmc.ValueRef {
    parts := data_parts(data)
    vals  := make([]llvmc.ValueRef, len(parts), context.temp_allocator)
    for part, i in parts {
        if part.hi >= 0 {
            vals[i] = llvmc.ConstStringInContext2(e.ctx, raw_data(data.bytes[part.lo:]), uint(part.hi - part.lo), true)
            continue
        }
        r      := data.relocs[part.lo]
        target := value(e, r.target, nil)
        if r.addend != 0 {
            idx := i64_const(e, i64(r.addend))
            target = llvmc.ConstGEP2(e.t_i8, target, &idx, 1)
        }
        vals[i] = target
    }
    return llvmc.ConstStructInContext(e.ctx, raw_data(vals), u32(len(vals)), true)
}

@(private = "file")
proc_name :: proc(p: ^ir.Proc) -> cstring {
    if p.c_name != "" {
        return strings.clone_to_cstring(p.c_name, context.temp_allocator)
    }
    return fmt.ctprintf("seam.%s", p.name)
}

// All procedures first, without bodies: a body or an initializer can name any procedure.
// One declaration for each C symbol. The checker makes sure that all procedures with one symbol have one type.
@(private = "file")
declare_procs :: proc(e: ^Emitter) {
    e.procs = make([]llvmc.ValueRef, len(e.m.procs), context.temp_allocator)
    foreign_fns := make(map[string]llvmc.ValueRef, context.temp_allocator)
    win64_dll   := e.opts.shared_library && (e.opts.c_target == .Host ? host_c_target() : e.opts.c_target) == .Win64
    for p, i in e.m.procs {
        sig := proc_sig(e, p.type)
        if ir.is_foreign(p) {
            if fn, seen := foreign_fns[p.c_name]; seen {
                e.procs[i] = fn
                continue
            }
            fn := llvmc.AddFunction(e.mod, proc_name(p), sig.type)
            apply_sig(fn, sig)
            foreign_fns[p.c_name] = fn
            e.procs[i] = fn
            continue
        }
        fn := llvmc.AddFunction(e.mod, proc_name(p), sig.type)
        switch {
        case is_coldcc(p):
            llvmc.SetLinkage(fn, .Internal)
            llvmc.SetFunctionCallConv(fn, .Cold)
        case !p.export:
            llvmc.SetLinkage(fn, .Internal)
        case win64_dll:
            llvmc.SetDLLStorageClass(fn, .Export)
        }
        // An exported definition of an ELF shared library can be preempted, so it is not dso_local.
        add_fn_attr(e, fn, .Uwtable, 2)
        if e.opts.sanitize_thread {
            add_fn_attr(e, fn, .Sanitize_Thread)
        }
        if p.cold {
            add_fn_attr(e, fn, .Cold)
        }
        apply_sig(fn, sig)
        e.procs[i] = fn
    }
}

// The names of the LLVM parameters of a Seam procedure: %rN for a register, %abi.pN.K for a part.
@(private = "file")
name_seam_params :: proc(e: ^Emitter, fn: llvmc.ValueRef, pt: ^types.Type) {
    abi     := proc_seam_abi(e, pt)
    has_ctx := ir.has_context_param(e.m, pt)
    k       := u32(0)
    r       := len(pt.params) + (has_ctx ? 1 : 0)
    for _, i in pt.results {
        if ir.result_by_ref(pt, i) {
            set_name(llvmc.GetParam(fn, k), fmt.tprintf("r%d", r))
            r += 1
            k += 1
        }
    }
    for _, i in pt.params {
        a := abi.params[i]
        switch a.kind {
        case .Coerce:
            for part in 0 ..< a.count {
                set_name(llvmc.GetParam(fn, k), fmt.tprintf("abi.p%d.%d", i, part))
                k += 1
            }
        case .Ignore:
        case .Direct, .Indirect:
            set_name(llvmc.GetParam(fn, k), fmt.tprintf("r%d", i))
            k += 1
        }
    }
    if has_ctx {
        set_name(llvmc.GetParam(fn, k), fmt.tprintf("r%d", len(pt.params)))
    }
}

@(private = "file")
set_name :: proc(v: llvmc.ValueRef, name: string) {
    llvmc.SetValueName2(v, raw_data(name), len(name))
}

// Entry block code of a Seam procedure: makes the parameter registers from the LLVM parameters.
@(private = "file")
bind_seam_params :: proc(e: ^Emitter, p: ^ir.Proc) {
    pt      := p.type
    abi     := proc_seam_abi(e, pt)
    has_ctx := ir.has_context_param(e.m, pt)
    k       := u32(0)
    r       := len(pt.params) + (has_ctx ? 1 : 0)
    for _, i in pt.results {
        if ir.result_by_ref(pt, i) {
            e.regs[r] = llvmc.GetParam(e.fn, k)
            r += 1
            k += 1
        }
    }
    for t, i in pt.params {
        a := abi.params[i]
        if a.kind == .Direct {
            e.regs[i] = llvmc.GetParam(e.fn, k)
            k += 1
            continue
        }
        // An aggregate parameter register is the address of the value.
        mem := mem_alloca(e, t, rname(e, ir.Reg(i)))
        e.regs[i] = mem
        for part in 0 ..< a.count {
            dst := mem
            if part > 0 {
                dst = gep_i8(e, e.ab, mem, 8, vname(e, "abi.p%d.g", i))
            }
            llvmc.BuildStore(e.ab, llvmc.GetParam(e.fn, k), dst)
            k += 1
        }
    }
    if has_ctx {
        e.regs[len(pt.params)] = llvmc.GetParam(e.fn, k)
    }
}

// The names of the LLVM parameters of a #c_call procedure: %rN for a direct parameter, %abi.pN or
// %abi.pN.K for the others, %abi.sret for the result address.
@(private = "file")
name_c_params :: proc(e: ^Emitter, fn: llvmc.ValueRef, pt: ^types.Type) {
    abi := proc_c_abi(e, pt)
    k   := u32(0)
    if len(pt.results) == 1 && abi.ret.kind == .Indirect {
        set_name(llvmc.GetParam(fn, 0), "abi.sret")
        k = 1
    }
    for _, i in pt.params {
        a := abi.params[i]
        switch a.kind {
        case .Direct:
            set_name(llvmc.GetParam(fn, k), fmt.tprintf("r%d", i))
            k += 1
        case .Coerce:
            for part in 0 ..< a.count {
                set_name(llvmc.GetParam(fn, k), fmt.tprintf("abi.p%d.%d", i, part))
                k += 1
            }
        case .Indirect:
            set_name(llvmc.GetParam(fn, k), fmt.tprintf("abi.p%d", i))
            k += 1
        case .Ignore:
        }
    }
}

// Entry block code of a #c_call procedure: makes the Seam parameter registers from the C parameters.
@(private = "file")
bind_c_params :: proc(e: ^Emitter, p: ^ir.Proc) {
    pt  := p.type
    abi := proc_c_abi(e, pt)
    k   := u32(0)
    if len(pt.results) == 1 && abi.ret.kind == .Indirect {
        e.sret = llvmc.GetParam(e.fn, 0)
        k = 1
    }
    for t, i in pt.params {
        a := abi.params[i]
        switch a.kind {
        case .Direct:
            // An aggregate parameter register is the address of the value.
            e.regs[i] = llvmc.GetParam(e.fn, k)
            k += 1
        case .Coerce:
            tmp := abi_temp(e, t)
            llvmc.BuildStore(e.ab, llvmc.GetParam(e.fn, k), tmp)
            if a.count == 2 {
                llvmc.BuildStore(e.ab, llvmc.GetParam(e.fn, k + 1), gep_i8(e, e.ab, tmp, 8, vname(e, "abi.p%d.g", i)))
            }
            k += u32(a.count)
            e.regs[i] = tmp
        case .Indirect:
            e.regs[i] = llvmc.GetParam(e.fn, k)
            k += 1
        case .Ignore:
            e.regs[i] = abi_temp(e, t)
        }
    }
}

@(private = "file")
emit_proc :: proc(e: ^Emitter, p: ^ir.Proc, proc_idx: int) {
    e.p = p
    e.proc_idx = proc_idx
    e.fn = e.procs[proc_idx]
    e.next_temp = 0
    e.sret = nil
    mark_mem_regs(e, p)
    e.regs = make([]llvmc.ValueRef, len(p.reg_types), context.temp_allocator)
    e.slots = make([]llvmc.ValueRef, len(p.slots), context.temp_allocator)
    e.blocks = make([]llvmc.BasicBlockRef, len(p.blocks), context.temp_allocator)

    c_call := types.underlying(p.type).c_call
    if e.names {
        if c_call {
            name_c_params(e, e.fn, p.type)
        } else {
            name_seam_params(e, e.fn, p.type)
        }
    }
    if e.debug_enabled {
        llvmc.SetSubprogram(e.fn, e.proc_sps[proc_idx])
    }

    // A dedicated entry block holds one alloca per stack slot.
    entry := llvmc.AppendBasicBlockInContext(e.ctx, e.fn, "entry")
    for _, i in p.blocks {
        e.blocks[i] = llvmc.AppendBasicBlockInContext(e.ctx, e.fn, vname(e, "b%d", i))
    }
    llvmc.PositionBuilderAtEnd(e.ab, entry)
    for s, i in p.slots {
        a: llvmc.ValueRef
        if s.type.size == 0 {
            // 1 byte, so zero-size slots get distinct stack addresses.
            a = llvmc.BuildAlloca(e.ab, e.t_i8, vname(e, "s%d", i))
            llvmc.SetAlignment(a, 1)
        } else {
            a = llvmc.BuildAlloca(e.ab, ty(e, s.type), vname(e, "s%d", i))
            llvmc.SetAlignment(a, u32(max(s.type.align, 1)))
        }
        e.slots[i] = a
    }
    // An aggregate register is the address of its value: an alloca, written by its instruction.
    for is_mem, r in e.mem_regs {
        if is_mem && r >= ir.param_count(e.m, p) {
            e.regs[r] = mem_alloca(e, p.reg_types[r], rname(e, ir.Reg(r)))
        }
    }
    br := llvmc.BuildBr(e.ab, e.blocks[0])
    // C calls and returns add copies to the entry block, before its branch.
    llvmc.PositionBuilderBefore(e.ab, br)
    if c_call {
        bind_c_params(e, p)
    } else {
        bind_seam_params(e, p)
    }

    // A register is defined before its uses when the blocks are built in reverse post-order.
    for bi in block_order(p) {
        llvmc.PositionBuilderAtEnd(e.b, e.blocks[bi])
        for instr in p.blocks[bi].instrs {
            if e.debug_enabled {
                llvmc.SetCurrentDebugLocation2(e.b, get_loc(e, instr.span))
            }
            emit_instr(e, instr)
            if instr.tail {
                // The call also returns: the Extracts and the Ret after it are not needed.
                break
            }
        }
    }
}

// The blocks in reverse post-order from the first block, then the blocks that it does not reach.
@(private = "file")
block_order :: proc(p: ^ir.Proc) -> []int {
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
        top   := &stack[len(stack) - 1]
        succs := successors(p, top.block)
        if top.next < len(succs) {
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
successors :: proc(p: ^ir.Proc, b: int) -> []int {
    @(static)
    buf: [2]int
    instrs := p.blocks[b].instrs
    if len(instrs) == 0 {
        return nil
    }
    last := instrs[len(instrs) - 1]
    #partial switch last.op {
    case .Br:
        buf[0] = int(last.then_block)
        return buf[:1]
    case .Br_If:
        buf[0] = int(last.then_block)
        buf[1] = int(last.else_block)
        return buf[:2]
    }
    return nil
}

@(private = "file")
emit_entry_point :: proc(e: ^Emitter, main_ref: ir.Proc_Ref) {
    p  := e.m.procs[main_ref]
    ft := llvmc.FunctionType(e.t_i32, nil, 0, false)
    fn := llvmc.AddFunction(e.mod, "main", ft)
    add_fn_attr(e, fn, .Uwtable, 2)
    llvmc.PositionBuilderAtEnd(e.b, llvmc.AppendBasicBlockInContext(e.ctx, fn, "entry"))
    args := make([dynamic]llvmc.ValueRef, context.temp_allocator)
    if ir.has_context_param(e.m, p.type) {
        // main gets a copy of the default context.
        ctx_t := e.m.globals[e.m.default_context].type
        align := u32(max(ctx_t.align, 1))
        ctx   := llvmc.BuildAlloca(e.b, ty(e, ctx_t), vname(e, "ctx"))
        llvmc.SetAlignment(ctx, align)
        if ctx_t.size > 0 {
            llvmc.BuildMemCpy(e.b, ctx, align, e.globals[e.m.default_context], align, i64_const(e, i64(ctx_t.size)))
        }
        append(&args, ctx)
    }
    sig  := seam_sig(e, p.type)
    call := llvmc.BuildCall2(e.b, sig.type, e.procs[main_ref], raw_data(args), u32(len(args)), "")
    if is_coldcc(p) {
        llvmc.SetInstructionCallConv(call, .Cold)
    }
    apply_call_sig(call, sig)
    llvmc.BuildRet(e.b, llvmc.ConstInt(e.t_i32, 0, false))
}

@(private = "file")
emit_instr :: proc(e: ^Emitter, instr: ir.Instr) {
    switch instr.op {
    case .Add, .Sub, .Mul, .Div_S, .Div_U, .Div_F, .Rem_S, .Rem_U, .And, .Or, .Xor, .Shl, .Shr_S, .Shr_U:
        emit_binary(e, instr)
    case .Neg:
        x := value(e, instr.args[0], instr.type)
        if int_base(instr.type).kind == .Float {
            e.regs[instr.dst] = llvmc.BuildFNeg(e.b, x, rname(e, instr.dst))
        } else {
            e.regs[instr.dst] = llvmc.BuildBinOp(e.b, .Sub, llvmc.ConstNull(ty(e, instr.type)), x, rname(e, instr.dst))
        }
    case .Not:
        t    := ty(e, instr.type)
        ones := types.underlying(instr.type).kind == .Bool ? llvmc.ConstInt(t, 1, false) : llvmc.ConstInt(t, max(u64), true)
        e.regs[instr.dst] = llvmc.BuildBinOp(e.b, .Xor, value(e, instr.args[0], instr.type), ones, rname(e, instr.dst))
    case .Cmp:
        emit_cmp(e, instr)
    case .Trunc, .Zext, .Sext, .F_Trunc, .F_Ext, .S_To_F, .U_To_F, .F_To_S, .F_To_U, .Ptr_To_Int, .Int_To_Ptr, .Ptr_Cast:
        emit_conv(e, instr)
    case .Load:
        if is_mem_type(instr.type) {
            emit_memcpy(e, e.regs[instr.dst], addr(e, instr.args[0]), instr.type)
            break
        }
        ld := llvmc.BuildLoad2(e.b, ty(e, instr.type), addr(e, instr.args[0]), rname(e, instr.dst))
        llvmc.SetAlignment(ld, u32(max(instr.type.align, 1)))
        e.regs[instr.dst] = ld
    case .Store:
        if is_mem_type(instr.type) {
            emit_copy_value(e, addr(e, instr.args[0]), instr.args[1], instr.type)
            break
        }
        st := llvmc.BuildStore(e.b, value(e, instr.args[1], instr.type), addr(e, instr.args[0]))
        llvmc.SetAlignment(st, u32(max(instr.type.align, 1)))
    case .Atomic_Load, .Atomic_Store, .Atomic_RMW, .Atomic_Cmpxchg:
        emit_atomic(e, instr)
    case .Fence:
        llvmc.BuildFence(e.b, llvm_order(instr.order), instr.index == 1, "")
    case .Cpu_Relax:
        call_rt(e, .Pause)
    case .Field_Addr:
        base := address_pointee(e, instr.args[0])
        ptr  := addr(e, instr.args[0])
        name := rname(e, instr.dst)
        switch {
        case base.kind == .Struct && base.fields[instr.index].bit_size > 0:
            // The storage unit of a #bits field is in the padding bytes.
            e.regs[instr.dst] = gep_i8(e, e.b, ptr, base.fields[instr.index].offset, name)
        case base.kind == .Union:
            e.regs[instr.dst] = gep_i8(e, e.b, ptr, 0, name)
        case:
            field := instr.index
            if base.kind == .Struct {
                field = e.structs[e.struct_map[base]].field_indices[instr.index]
            }
            idx := [2]llvmc.ValueRef{llvmc.ConstInt(e.t_i32, 0, false), llvmc.ConstInt(e.t_i32, u64(field), false)}
            e.regs[instr.dst] = llvmc.BuildGEP2(e.b, ty(e, base), ptr, &idx[0], 2, name)
        }
    case .Index_Addr:
        idx := value(e, instr.args[1], types.t_s64)
        e.regs[instr.dst] = llvmc.BuildGEP2(e.b, ty(e, instr.type), addr(e, instr.args[0]), &idx, 1, rname(e, instr.dst))
    case .Extract:
        base  := value_type(e, instr.args[0])
        field := emit_elem_ptr(e, value_ptr(e, instr.args[0], base), base, instr.index)
        emit_load_to_reg(e, instr.dst, field, instr.type)
    case .Make_Tuple:
        emit_make_tuple(e, instr)
    case .Call:
        emit_call(e, instr)
    case .Bounds_Check:
        emit_bounds_check(e, instr)
    case .Slice_Bounds_Check:
        emit_slice_bounds_check(e, instr)
    case .Shift_Check:
        emit_shift_check(e, instr)
    case .Compiler_Report, .Compiler_Call:
        // Only #compile_time code has them, and the backend never gets that.
        panic("compile-time instruction in a program")
    case .Assert_Check:
        emit_assert_check(e, instr)
    case .Print:
        emit_print(e, instr)
    case .Br:
        llvmc.BuildBr(e.b, e.blocks[instr.then_block])
    case .Br_If:
        emit_br_if(e, instr)
    case .Ret:
        emit_ret(e, instr)
    case .Unreachable:
        llvmc.BuildUnreachable(e.b)
    }
}

@(private = "file")
llvm_order :: proc(order: ir.Memory_Order) -> llvmc.AtomicOrdering {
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
emit_atomic :: proc(e: ^Emitter, instr: ir.Instr) {
    t     := instr.op == .Atomic_Cmpxchg ? instr.type.results[0] : instr.type
    base  := int_base(t)
    align := u32(max(t.size, 1))
    order := llvm_order(instr.order)
    #partial switch instr.op {
    case .Atomic_Load:
        ld := llvmc.BuildLoad2(e.b, ty(e, t), addr(e, instr.args[0]), rname(e, instr.dst))
        llvmc.SetOrdering(ld, order)
        llvmc.SetAlignment(ld, align)
        e.regs[instr.dst] = ld
    case .Atomic_Store:
        st := llvmc.BuildStore(e.b, value(e, instr.args[1], t), addr(e, instr.args[0]))
        llvmc.SetOrdering(st, order)
        llvmc.SetAlignment(st, align)
    case .Atomic_RMW:
        emit_atomic_rmw(e, instr, t, base, order, align)
    case .Atomic_Cmpxchg:
        // cmpxchg works on integers and pointers: a float compares and stores its bits.
        is_float := base.kind == .Float
        int_t    := base.size == 4 ? e.t_i32 : e.t_i64
        expected := value(e, instr.args[1], t)
        desired  := value(e, instr.args[2], t)
        if is_float {
            expected = llvmc.BuildCast(e.b, .BitCast, expected, int_t, tname(e))
            desired = llvmc.BuildCast(e.b, .BitCast, desired, int_t, tname(e))
        }
        fail := llvm_order(ir.Memory_Order(instr.index & 0xFF))
        pair := llvmc.BuildAtomicCmpXchg(e.b, addr(e, instr.args[0]), expected, desired, order, fail, false)
        llvmc.SetWeak(pair, instr.index & ir.CMPXCHG_WEAK != 0)
        llvmc.SetAlignment(pair, align)
        old := llvmc.BuildExtractValue(e.b, pair, 0, tname(e))
        if is_float {
            old = llvmc.BuildCast(e.b, .BitCast, old, ty(e, t), tname(e))
        }
        ok  := llvmc.BuildExtractValue(e.b, pair, 1, tname(e))
        ok8 := llvmc.BuildCast(e.b, .ZExt, ok, e.t_i8, tname(e))
        dst := e.regs[instr.dst]
        llvmc.BuildStore(e.b, old, emit_elem_ptr(e, dst, instr.type, 0))
        llvmc.BuildStore(e.b, ok8, emit_elem_ptr(e, dst, instr.type, 1))
    case:
        unreachable()
    }
}

@(private = "file")
emit_atomic_rmw :: proc(e: ^Emitter, instr: ir.Instr, t, base: ^types.Type, order: llvmc.AtomicOrdering, align: u32) {
    aop := ir.Atomic_Op(instr.index)
    ptr := addr(e, instr.args[0])
    if base.kind == .Pointer && aop != .Xchg {
        // Pointer arithmetic and compares run on the address as i64.
        operand: llvmc.ValueRef
        if aop == .Add || aop == .Sub {
            operand = value(e, instr.args[1], types.t_s64)
        } else {
            operand = llvmc.BuildCast(e.b, .PtrToInt, value(e, instr.args[1], t), e.t_i64, tname(e))
        }
        op: llvmc.AtomicRMWBinOp
        #partial switch aop {
        case .Add:
            op = .Add
        case .Sub:
            op = .Sub
        case .Min:
            op = .UMin
        case .Max:
            op = .UMax
        }
        old := llvmc.BuildAtomicRMW(e.b, op, ptr, operand, order, false)
        llvmc.SetAlignment(old, align)
        e.regs[instr.dst] = llvmc.BuildCast(e.b, .IntToPtr, old, e.t_ptr, rname(e, instr.dst))
        return
    }
    float := base.kind == .Float
    op: llvmc.AtomicRMWBinOp
    switch aop {
    case .Xchg:
        op = .Xchg
    case .Add:
        op = float ? .FAdd : .Add
    case .Sub:
        op = float ? .FSub : .Sub
    case .And:
        op = .And
    case .Or:
        op = .Or
    case .Xor:
        op = .Xor
    case .Nand:
        op = .Nand
    case .Min:
        op = float ? .FMin : base.signed ? .Min : .UMin
    case .Max:
        op = float ? .FMax : base.signed ? .Max : .UMax
    case .Inc_Wrap:
        op = .UInc_Wrap
    case .Dec_Wrap:
        op = .UDec_Wrap
    }
    rmw := llvmc.BuildAtomicRMW(e.b, op, ptr, value(e, instr.args[1], t), order, false)
    llvmc.SetAlignment(rmw, align)
    e.regs[instr.dst] = rmw
}

@(private = "file")
emit_binary :: proc(e: ^Emitter, instr: ir.Instr) {
    #partial switch instr.op {
    case .Div_S, .Div_U, .Rem_S, .Rem_U:
        emit_div_rem(e, instr)
        return
    case .Shl, .Shr_S, .Shr_U:
        emit_shift(e, instr)
        return
    }
    float := int_base(instr.type).kind == .Float
    op: llvmc.Opcode
    #partial switch instr.op {
    case .Add:
        op = float ? .FAdd : .Add
    case .Sub:
        op = float ? .FSub : .Sub
    case .Mul:
        op = float ? .FMul : .Mul
    case .Div_F:
        op = .FDiv
    case .And:
        op = .And
    case .Or:
        op = .Or
    case .Xor:
        op = .Xor
    }
    lhs := value(e, instr.args[0], instr.type)
    rhs := value(e, instr.args[1], instr.type)
    e.regs[instr.dst] = llvmc.BuildBinOp(e.b, op, lhs, rhs, rname(e, instr.dst))
}

// The source file string, line and column of a trap at span.
@(private = "file")
trap_location :: proc(e: ^Emitter, span: source.Span) -> (file_ptr, line, col: llvmc.ValueRef) {
    f := e.p != nil && e.p.file != nil ? e.p.file : e.m.file
    if f == nil {
        return llvmc.ConstNull(e.t_ptr), i64_const(e, 0), i64_const(e, 0)
    }
    lc := source.line_col(f, span.lo)
    return e.file_strings[e.file_index[f]], i64_const(e, i64(lc.line)), i64_const(e, i64(lc.col))
}

// Branches to a new trap block when cond is true, else to a new block after it. The builder is left
// in the trap block; the caller calls the trap procedure and continues in the returned block.
@(private = "file")
begin_trap :: proc(e: ^Emitter, cond: llvmc.ValueRef) -> (ok: llvmc.BasicBlockRef) {
    id   := next_tmp(e)
    cur  := llvmc.GetInsertBlock(e.b)
    trap := llvmc.AppendBasicBlockInContext(e.ctx, e.fn, vname(e, "trap.%d", id))
    ok = llvmc.AppendBasicBlockInContext(e.ctx, e.fn, vname(e, "ok.%d", id))
    llvmc.MoveBasicBlockAfter(trap, cur)
    llvmc.MoveBasicBlockAfter(ok, trap)
    br := llvmc.BuildCondBr(e.b, cond, trap, ok)
    set_prof(e, br, .Unlikely)
    llvmc.PositionBuilderAtEnd(e.b, trap)
    return ok
}

@(private = "file")
end_trap :: proc(e: ^Emitter, ok: llvmc.BasicBlockRef) {
    llvmc.BuildUnreachable(e.b)
    llvmc.PositionBuilderAtEnd(e.b, ok)
}

// Emits integer division or remainder. Traps on division by zero in all builds,
// and wraps signed min / -1 to min (and min % -1 to 0) without LLVM UB.
@(private = "file")
emit_div_rem :: proc(e: ^Emitter, instr: ir.Instr) {
    base      := int_base(instr.type)
    is_signed := instr.op == .Div_S || instr.op == .Rem_S
    op: llvmc.Opcode
    #partial switch instr.op {
    case .Div_S:
        op = .SDiv
    case .Div_U:
        op = .UDiv
    case .Rem_S:
        op = .SRem
    case .Rem_U:
        op = .URem
    }

    // Determine whether the divisor is a known constant so safe checks can be skipped.
    need_zero_check := true
    need_ovf_check  := is_signed
    if ci, is_const := instr.args[1].(ir.Const_Int); is_const {
        bits := uint(base.size * 8)
        mask := bits == 64 ? ~u64(0) : (u64(1) << bits) - 1
        raw  := u64(ci.value) & mask
        if raw != 0 {
            need_zero_check = false
        }
        if is_signed && raw != mask {
            need_ovf_check = false
        }
    }

    t   := ty(e, instr.type)
    lhs := value(e, instr.args[0], instr.type)
    rhs := value(e, instr.args[1], instr.type)
    if need_zero_check {
        zero                := llvmc.BuildICmp(e.b, .EQ, rhs, llvmc.ConstNull(t), tname(e))
        ok                  := begin_trap(e, zero)
        file_ptr, line, col := trap_location(e, instr.span)
        call_rt(e, .Trap_Div_Zero, file_ptr, line, col)
        end_trap(e, ok)
    }

    if need_ovf_check {
        min_val: i64
        switch base.size {
        case 1:
            min_val = i64(min(i8))
        case 2:
            min_val = i64(min(i16))
        case 4:
            min_val = i64(min(i32))
        case:
            min_val = min(i64)
        }
        is_min   := llvmc.BuildICmp(e.b, .EQ, lhs, int_const(e, t, base.size, i128(min_val)), tname(e))
        is_m1    := llvmc.BuildICmp(e.b, .EQ, rhs, llvmc.ConstInt(t, max(u64), true), tname(e))
        overflow := llvmc.BuildBinOp(e.b, .And, is_min, is_m1, tname(e))
        // Replace -1 with 1 on min / -1 so sdiv yields min and srem yields 0 without UB.
        rhs = llvmc.BuildSelect(e.b, overflow, llvmc.ConstInt(t, 1, false), rhs, tname(e))
    }
    e.regs[instr.dst] = llvmc.BuildBinOp(e.b, op, lhs, rhs, rname(e, instr.dst))
}

// Emits an array/slice/string bounds check trap in debug builds. Omitted in release builds.
@(private = "file")
emit_bounds_check :: proc(e: ^Emitter, instr: ir.Instr) {
    if e.opts.release {
        return
    }
    idx                 := value(e, instr.args[0], types.t_s64)
    count               := value(e, instr.args[1], types.t_s64)
    lt                  := llvmc.BuildICmp(e.b, .SLT, idx, i64_const(e, 0), tname(e))
    ge                  := llvmc.BuildICmp(e.b, .SGE, idx, count, tname(e))
    bad                 := llvmc.BuildBinOp(e.b, .Or, lt, ge, tname(e))
    ok                  := begin_trap(e, bad)
    file_ptr, line, col := trap_location(e, instr.span)
    call_rt(e, .Trap_Bounds, file_ptr, line, col, idx, count)
    end_trap(e, ok)
}

// Emits a slice bounds check trap in debug builds. Omitted in release builds.
@(private = "file")
emit_slice_bounds_check :: proc(e: ^Emitter, instr: ir.Instr) {
    if e.opts.release {
        return
    }
    inclusive := instr.index != 0
    has_count := len(instr.args) == 3
    lo        := value(e, instr.args[0], types.t_s64)
    hi        := value(e, instr.args[1], types.t_s64)
    lt0       := llvmc.BuildICmp(e.b, .SLT, lo, i64_const(e, 0), tname(e))
    gt        := llvmc.BuildICmp(e.b, .SGT, lo, hi, tname(e))
    bad       := llvmc.BuildBinOp(e.b, .Or, lt0, gt, tname(e))
    count     := i64_const(e, -1)
    if has_count {
        count = value(e, instr.args[2], types.t_s64)
        above := llvmc.BuildICmp(e.b, inclusive ? .SGE : .SGT, hi, count, tname(e))
        bad = llvmc.BuildBinOp(e.b, .Or, bad, above, tname(e))
    }
    ok                  := begin_trap(e, bad)
    file_ptr, line, col := trap_location(e, instr.span)
    call_rt(e, .Trap_Slice_Bounds, file_ptr, line, col, lo, hi, count, i64_const(e, inclusive ? 1 : 0))
    end_trap(e, ok)
}

// Emits a shift count trap in debug builds. Omitted in release builds.
@(private = "file")
emit_shift_check :: proc(e: ^Emitter, instr: ir.Instr) {
    if e.opts.release {
        return
    }
    base                := int_base(instr.type)
    // Unsigned compare catches both negative signed counts and counts >= bits,
    // because bits <= 64 < 128 fits as a positive value in every integer width.
    t                   := ty(e, instr.type)
    bad                 := llvmc.BuildICmp(e.b, .UGE, value(e, instr.args[0], instr.type), llvmc.ConstInt(t, u64(instr.index), false), tname(e))
    ok                  := begin_trap(e, bad)
    file_ptr, line, col := trap_location(e, instr.span)
    w64                 := emit_widen_to_i64(e, instr.args[0], base, base.signed)
    call_rt(e, base.signed ? .Trap_Shift_S64 : .Trap_Shift_U64, file_ptr, line, col, w64, i64_const(e, i64(instr.index)))
    end_trap(e, ok)
}

@(private = "file")
emit_assert_check :: proc(e: ^Emitter, instr: ir.Instr) {
    fail                := llvmc.BuildICmp(e.b, .EQ, value(e, instr.args[0], types.t_bool), llvmc.ConstNull(e.t_i8), tname(e))
    ok                  := begin_trap(e, fail)
    file_ptr, line, col := trap_location(e, instr.span)
    mp, ml := llvmc.ConstNull(e.t_ptr), i64_const(e, 0)
    if len(instr.args) == 2 {
        mp, ml = emit_string_parts(e, instr.args[1])
    }
    call_rt(e, .Trap_Assert, file_ptr, line, col, mp, ml)
    end_trap(e, ok)
}

// Emits shl/ashr/lshr with the shift count masked to 0..<bits so LLVM never produces poison.
@(private = "file")
emit_shift :: proc(e: ^Emitter, instr: ir.Instr) {
    base := int_base(instr.type)
    mask := u64(base.size * 8 - 1)
    op: llvmc.Opcode
    #partial switch instr.op {
    case .Shl:
        op = .Shl
    case .Shr_S:
        op = .AShr
    case .Shr_U:
        op = .LShr
    }
    t   := ty(e, instr.type)
    lhs := value(e, instr.args[0], instr.type)
    count: llvmc.ValueRef
    if ci, is_const := instr.args[1].(ir.Const_Int); is_const {
        count = llvmc.ConstInt(t, u64(ci.value) & mask, false)
    } else {
        count = llvmc.BuildBinOp(e.b, .And, value(e, instr.args[1], instr.type), llvmc.ConstInt(t, mask, false), tname(e))
    }
    e.regs[instr.dst] = llvmc.BuildBinOp(e.b, op, lhs, count, rname(e, instr.dst))
}

@(private = "file")
emit_string_parts :: proc(e: ^Emitter, arg: ir.Value) -> (ptr, count: llvmc.ValueRef) {
    #partial switch x in arg {
    case ir.String_Ref:
        if e.strings[x] == nil {
            return llvmc.ConstNull(e.t_ptr), i64_const(e, 0)
        }
        return e.strings[x], i64_const(e, i64(len(e.m.strings[x])))
    case ir.Zero:
        return llvmc.ConstNull(e.t_ptr), i64_const(e, 0)
    case ir.Reg:
        ptr = llvmc.BuildLoad2(e.b, e.t_ptr, e.regs[x], tname(e))
        count = llvmc.BuildLoad2(e.b, e.t_i64, gep_i8(e, e.b, e.regs[x], 8, tname(e)), tname(e))
        return
    }
    unreachable()
}

@(private = "file")
emit_cmp :: proc(e: ^Emitter, instr: ir.Instr) {
    base := int_base(instr.type)
    if base.kind == .String {
        ap, al := emit_string_parts(e, instr.args[0])
        bp, bl := emit_string_parts(e, instr.args[1])
        #partial switch instr.cmp {
        case .Eq:
            e.regs[instr.dst] = call_rt(e, .Str_Eq, ap, al, bp, bl, name = rname(e, instr.dst))
            return
        case .Ne:
            eq := call_rt(e, .Str_Eq, ap, al, bp, bl, name = tname(e))
            e.regs[instr.dst] = llvmc.BuildBinOp(e.b, .Xor, eq, llvmc.ConstInt(e.t_i8, 1, false), rname(e, instr.dst))
            return
        }
        cmp := call_rt(e, .Str_Cmp, ap, al, bp, bl, name = tname(e))
        pred: llvmc.IntPredicate
        #partial switch instr.cmp {
        case .Lt_U:
            pred = .SLT
        case .Le_U:
            pred = .SLE
        case .Gt_U:
            pred = .SGT
        case .Ge_U:
            pred = .SGE
        }
        res := llvmc.BuildICmp(e.b, pred, cmp, llvmc.ConstInt(e.t_i32, 0, false), tname(e))
        e.regs[instr.dst] = llvmc.BuildCast(e.b, .ZExt, res, e.t_i8, rname(e, instr.dst))
        return
    }
    lhs := value(e, instr.args[0], instr.type)
    rhs := value(e, instr.args[1], instr.type)
    res: llvmc.ValueRef
    if base.kind == .Float {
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
        res = llvmc.BuildFCmp(e.b, pred, lhs, rhs, tname(e))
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
        res = llvmc.BuildICmp(e.b, pred, lhs, rhs, tname(e))
    }
    e.regs[instr.dst] = llvmc.BuildCast(e.b, .ZExt, res, e.t_i8, rname(e, instr.dst))
}

@(private = "file")
emit_conv :: proc(e: ^Emitter, instr: ir.Instr) {
    arg := instr.args[0]
    #partial switch instr.op {
    case .Ptr_Cast:
        e.regs[instr.dst] = addr(e, arg)
        return
    case .Ptr_To_Int:
        e.regs[instr.dst] = llvmc.BuildCast(e.b, .PtrToInt, addr(e, arg), ty(e, instr.type), rname(e, instr.dst))
        return
    case .Trunc, .Zext, .Sext:
        // A constant integer operand has no source width: it is a constant of the result type.
        if _, is_ci := arg.(ir.Const_Int); is_ci {
            e.regs[instr.dst] = value(e, arg, instr.type)
            return
        }
    }
    from := conv_source_type(e, instr)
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
    case .Int_To_Ptr:
        op = .IntToPtr
    }
    e.regs[instr.dst] = llvmc.BuildCast(e.b, op, value(e, arg, from), ty(e, instr.type), rname(e, instr.dst))
}

@(private = "file")
conv_source_type :: proc(e: ^Emitter, instr: ir.Instr) -> ^types.Type {
    if r, is_reg := instr.args[0].(ir.Reg); is_reg {
        return e.p.reg_types[r]
    }
    #partial switch instr.op {
    case .F_Trunc, .F_To_S, .F_To_U:
        return types.t_f64
    case .F_Ext:
        return types.t_f32
    case .S_To_F, .Int_To_Ptr:
        return types.t_s64
    case .U_To_F:
        return types.t_u64
    }
    return types.t_s64
}

@(private = "file")
emit_call :: proc(e: ^Emitter, instr: ir.Instr) {
    callee_type := types.underlying(value_type(e, instr.args[0]))
    abi         := proc_c_abi(e, callee_type)
    if abi == nil {
        emit_seam_call(e, instr, callee_type)
        return
    }
    sig      := c_sig(e, callee_type)
    args     := instr.args[1:]
    ret_kind := Abi_Kind.Direct
    if len(callee_type.results) == 1 {
        ret_kind = abi.ret.kind
    }

    llargs := make([dynamic]llvmc.ValueRef, 0, len(args) + 1, context.temp_allocator)
    sret: llvmc.ValueRef
    if ret_kind == .Indirect {
        sret = abi_temp(e, callee_type.results[0])
        append(&llargs, sret)
    }
    for arg, i in args {
        // The arguments after the parameters are C varargs.
        pt := i < len(callee_type.params) ? callee_type.params[i] : value_type(e, arg)
        a  := Abi_Arg{kind = .Direct}
        if i < len(callee_type.params) {
            a = abi.params[i]
        }
        switch a.kind {
        case .Ignore:
        case .Direct:
            append(&llargs, value(e, arg, pt))
        case .Coerce:
            parts := emit_load_parts(e, arg, pt, a)
            append(&llargs, ..parts[:a.count])
        case .Indirect:
            tmp := abi_temp(e, pt)
            emit_store_value(e, tmp, arg, pt)
            append(&llargs, tmp)
        }
    }

    name: cstring = ""
    if instr.dst != ir.NO_REG && !sig.ret_void {
        name = ret_kind == .Direct && !is_mem_type(instr.type) ? rname(e, instr.dst) : tname(e)
    }
    call := llvmc.BuildCall2(e.b, sig.type, value(e, instr.args[0], callee_type), raw_data(llargs), u32(len(llargs)), name)
    apply_call_sig(call, sig)

    if instr.dst == ir.NO_REG {
        return
    }
    #partial switch ret_kind {
    case .Direct:
        if is_mem_type(instr.type) {
            // More than one result: an LLVM struct of the Seam types.
            llvmc.BuildStore(e.b, call, e.regs[instr.dst])
        } else {
            e.regs[instr.dst] = call
        }
    case .Coerce:
        tmp := abi_temp(e, instr.type)
        llvmc.BuildStore(e.b, call, tmp)
        emit_memcpy(e, e.regs[instr.dst], tmp, instr.type)
    case .Indirect:
        emit_memcpy(e, e.regs[instr.dst], sret, instr.type)
    }
}

// Loads the parts of the aggregate value v of type t.
@(private = "file")
emit_load_parts :: proc(e: ^Emitter, v: ir.Value, t: ^types.Type, a: Abi_Arg) -> (parts: [2]llvmc.ValueRef) {
    base  := value_ptr(e, v, t)
    align := u32(min(max(t.align, 1), 8))
    for k in 0 ..< a.count {
        ptr := base
        if k > 0 {
            ptr = gep_i8(e, e.b, base, 8, tname(e))
        }
        parts[k] = llvmc.BuildLoad2(e.b, part_type(e, a.parts[k]), ptr, tname(e))
        llvmc.SetAlignment(parts[k], align)
    }
    return
}

@(private = "file")
emit_seam_call :: proc(e: ^Emitter, instr: ir.Instr, pt: ^types.Type) {
    abi   := proc_seam_abi(e, pt)
    sig   := seam_sig(e, pt)
    args  := instr.args[1:]
    n_ref := ir.by_ref_result_count(pt)

    llargs := make([dynamic]llvmc.ValueRef, 0, sig.n_params, context.temp_allocator)
    // The destinations of the by-reference results are the last IR arguments and the first LLVM arguments.
    for dst in args[len(args) - n_ref:] {
        append(&llargs, addr(e, dst))
    }
    for t, i in pt.params {
        a := abi.params[i]
        switch {
        case a.kind == .Coerce:
            parts := emit_load_parts(e, args[i], t, a)
            append(&llargs, ..parts[:a.count])
        case a.kind == .Ignore:
        case ir.param_by_ref(pt, i):
            append(&llargs, addr(e, args[i]))
        case:
            append(&llargs, value(e, args[i], t))
        }
    }
    if ir.has_context_param(e.m, pt) {
        append(&llargs, value(e, args[len(pt.params)], e.m.context_ptr))
    }

    values := ir.value_results(pt)
    // One Direct result is the call itself.
    direct := len(values) == 1 && abi.results[0].kind == .Direct
    name: cstring = ""
    if !sig.ret_void && (instr.tail || instr.dst != ir.NO_REG) {
        name = !instr.tail && direct ? rname(e, instr.dst) : tname(e)
    }
    callee: llvmc.ValueRef
    cold := false
    if ref, is_ref := instr.args[0].(ir.Proc_Ref); is_ref {
        // A direct call: a #cold procedure uses coldcc.
        callee = e.procs[ref]
        cold = is_coldcc(e.m.procs[ref])
    } else {
        callee = value(e, instr.args[0], pt)
    }
    call := llvmc.BuildCall2(e.b, sig.type, callee, raw_data(llargs), u32(len(llargs)), name)
    if cold {
        llvmc.SetInstructionCallConv(call, .Cold)
    }
    apply_call_sig(call, sig)

    if instr.tail {
        // A tail call returns the return value of the callee, which has the return type of the caller.
        llvmc.SetTailCallKind(call, .Must_Tail)
        if sig.ret_void {
            llvmc.BuildRetVoid(e.b)
        } else {
            llvmc.BuildRet(e.b, call)
        }
        return
    }
    if instr.dst == ir.NO_REG || len(values) == 0 {
        return
    }
    if direct {
        e.regs[instr.dst] = call
        return
    }
    // The results go to the memory of the destination: a single aggregate or the tuple.
    dst    := e.regs[instr.dst]
    single := len(values) == 1
    multi  := len(abi.ret) > 1
    for t, i in values {
        r     := abi.results[i]
        ptr   := single ? dst : emit_elem_ptr(e, dst, instr.type, i)
        align := u32(min(max(t.align, 1), 8))
        #partial switch r.kind {
        case .Direct:
            val := multi ? llvmc.BuildExtractValue(e.b, call, u32(r.first), tname(e)) : call
            llvmc.BuildStore(e.b, val, ptr)
        case .Coerce:
            for k in 0 ..< r.count {
                val      := multi ? llvmc.BuildExtractValue(e.b, call, u32(r.first + k), tname(e)) : call
                part_ptr := ptr
                if k > 0 {
                    part_ptr = gep_i8(e, e.b, ptr, 8, tname(e))
                }
                st := llvmc.BuildStore(e.b, val, part_ptr)
                llvmc.SetAlignment(st, align)
            }
        }
    }
}

@(private = "file")
emit_seam_ret :: proc(e: ^Emitter, instr: ir.Instr) {
    abi    := proc_seam_abi(e, e.p.type)
    values := ir.value_results(e.p.type)
    if len(abi.ret) == 0 {
        llvmc.BuildRetVoid(e.b)
        return
    }
    if len(abi.ret) == 1 {
        for t, i in values {
            r := abi.results[i]
            #partial switch r.kind {
            case .Direct:
                llvmc.BuildRet(e.b, value(e, instr.args[i], t))
                return
            case .Coerce:
                parts := emit_load_parts(e, instr.args[i], t, r)
                llvmc.BuildRet(e.b, parts[0])
                return
            }
        }
        unreachable()
    }
    agg := llvmc.GetPoison(ret_type(e, abi.ret))
    for t, i in values {
        r := abi.results[i]
        #partial switch r.kind {
        case .Direct:
            agg = llvmc.BuildInsertValue(e.b, agg, value(e, instr.args[i], t), u32(r.first), tname(e))
        case .Coerce:
            parts := emit_load_parts(e, instr.args[i], t, r)
            for k in 0 ..< r.count {
                agg = llvmc.BuildInsertValue(e.b, agg, parts[k], u32(r.first + k), tname(e))
            }
        }
    }
    llvmc.BuildRet(e.b, agg)
}

@(private = "file")
emit_print :: proc(e: ^Emitter, instr: ir.Instr) {
    t   := types.underlying(instr.type)
    arg := instr.args[0]
    #partial switch t.kind {
    case .String:
        data, count := emit_string_parts(e, arg)
        call_rt(e, .Print_Str, data, count)
    case .Bool:
        call_rt(e, .Print_Bool, value(e, arg, t))
    case .Int:
        call_rt(e, t.signed ? .Print_S64 : .Print_U64, emit_widen_to_i64(e, arg, t, t.signed))
    case .Float:
        call_rt(e, t.size == 4 ? .Print_F32 : .Print_F64, value(e, arg, t))
    case .Pointer:
        call_rt(e, .Print_Ptr, addr(e, arg))
    case .Enum:
        backing := t.elem
        v64     := emit_widen_to_i64(e, arg, backing, backing.signed)
        switch {
        case t.is_flags && len(t.members) == 0:
            call_rt(e, .Print_Enum_Flags_U64, v64, llvmc.ConstNull(e.t_ptr), i64_const(e, 0))
        case t.is_flags:
            call_rt(e, .Print_Enum_Flags_U64, v64, e.print_enums[e.print_enum_id[t]].table, i64_const(e, i64(len(t.members))))
        case len(t.members) == 0:
            call_rt(e, backing.signed ? .Print_S64 : .Print_U64, v64)
        case:
            table := e.print_enums[e.print_enum_id[t]].table
            call_rt(e, backing.signed ? .Print_Enum_S64 : .Print_Enum_U64, v64, table, i64_const(e, i64(len(t.members))))
        }
    }
}

@(private = "file")
emit_widen_to_i64 :: proc(e: ^Emitter, val: ir.Value, t: ^types.Type, signed: bool) -> llvmc.ValueRef {
    #partial switch x in val {
    case ir.Zero:
        return i64_const(e, 0)
    case ir.Const_Int:
        return i64_const(e, enum_member_bits(x.value, t))
    case ir.Reg:
        if t.size == 8 {
            return e.regs[x]
        }
        return llvmc.BuildCast(e.b, signed ? .SExt : .ZExt, e.regs[x], e.t_i64, tname(e))
    }
    unreachable()
}

@(private = "file")
emit_br_if :: proc(e: ^Emitter, instr: ir.Instr) {
    cond: llvmc.ValueRef
    #partial switch x in instr.args[0] {
    case ir.Reg:
        cond = llvmc.BuildCast(e.b, .Trunc, e.regs[x], e.t_i1, tname(e))
    case ir.Const_Int:
        cond = llvmc.ConstInt(e.t_i1, x.value != 0 ? 1 : 0, false)
    case ir.Zero:
        cond = llvmc.ConstInt(e.t_i1, 0, false)
    }
    br := llvmc.BuildCondBr(e.b, cond, e.blocks[instr.then_block], e.blocks[instr.else_block])
    set_prof(e, br, instr.weight)
}

@(private = "file")
emit_ret :: proc(e: ^Emitter, instr: ir.Instr) {
    if !types.underlying(e.p.type).c_call {
        emit_seam_ret(e, instr)
        return
    }
    results := ir.value_results(e.p.type)
    switch len(results) {
    case 0:
        llvmc.BuildRetVoid(e.b)
    case 1:
        abi := proc_c_abi(e, e.p.type)
        switch abi.ret.kind {
        case .Direct:
            llvmc.BuildRet(e.b, value(e, instr.args[0], results[0]))
        case .Coerce:
            tmp := abi_temp(e, results[0])
            emit_store_value(e, tmp, instr.args[0], results[0])
            llvmc.BuildRet(e.b, llvmc.BuildLoad2(e.b, coerce_type(e, abi.ret), tmp, tname(e)))
        case .Indirect:
            emit_store_value(e, e.sret, instr.args[0], results[0])
            llvmc.BuildRetVoid(e.b)
        case .Ignore:
            llvmc.BuildRetVoid(e.b)
        }
    case:
        // More than one result of a #c_call procedure: an LLVM struct of the Seam types, built in memory.
        tuple := types.Type{kind = .Tuple, results = results}
        ret_t := ty(e, &tuple)
        tmp   := llvmc.BuildAlloca(e.ab, ret_t, e.names ? "abi" : "")
        llvmc.SetAlignment(tmp, 8)
        for rt, i in results {
            emit_store_value(e, emit_elem_ptr(e, tmp, &tuple, i), instr.args[i], rt)
        }
        llvmc.BuildRet(e.b, llvmc.BuildLoad2(e.b, ret_t, tmp, tname(e)))
    }
}

@(private = "file")
emit_make_tuple :: proc(e: ^Emitter, instr: ir.Instr) {
    dst := e.regs[instr.dst]
    for rt, i in instr.type.results {
        emit_store_value(e, emit_elem_ptr(e, dst, instr.type, i), instr.args[i], rt)
    }
}

// True for the types whose values the emitter keeps in memory: an IR register of such a type is the
// address of an alloca, and instructions copy the value with memcpy, not with an aggregate load or store.
@(private = "file")
is_mem_type :: proc(t: ^types.Type) -> bool {
    #partial switch types.underlying(t).kind {
    case .String, .Slice, .Dynamic_Array, .Array, .Struct, .Union, .Tuple:
        return true
    }
    return false
}

// Marks the registers that hold aggregate values: the aggregate parameters that are not by reference
// and the results of instructions with an aggregate type. Field_Addr and Index_Addr have the type of
// the element, but their result is an address; Cmp has the type of the operands.
@(private = "file")
mark_mem_regs :: proc(e: ^Emitter, p: ^ir.Proc) {
    e.mem_regs = make([]bool, len(p.reg_types), context.temp_allocator)
    for t, i in p.type.params {
        e.mem_regs[i] = is_mem_type(t) && !ir.param_by_ref(p.type, i)
    }
    for block in p.blocks {
        for instr in block.instrs {
            if instr.dst != ir.NO_REG && instr.op != .Cmp && instr.op != .Field_Addr && instr.op != .Index_Addr && is_mem_type(instr.type) {
                e.mem_regs[instr.dst] = true
            }
        }
    }
}

// The alloca of an aggregate register in the entry block. The alignment is at least 8, so the
// 8-byte parts of the ABI load and store without a smaller alignment.
@(private = "file")
mem_alloca :: proc(e: ^Emitter, t: ^types.Type, name: cstring) -> llvmc.ValueRef {
    // A tuple has no size in the type table; LLVM lays out its literal struct.
    lt := t.size == 0 && types.underlying(t).kind != .Tuple ? e.t_i8 : ty(e, t)
    a  := llvmc.BuildAlloca(e.ab, lt, name)
    llvmc.SetAlignment(a, u32(max(t.align, 8)))
    return a
}

@(private = "file")
emit_memcpy :: proc(e: ^Emitter, dst, src: llvmc.ValueRef, t: ^types.Type) {
    assert(types.underlying(t).kind != .Tuple)
    if t.size == 0 {
        return
    }
    align := u32(max(t.align, 1))
    llvmc.BuildMemCpy(e.b, dst, align, src, align, i64_const(e, i64(t.size)))
}

// Writes the value v of the aggregate type t to the address dst.
@(private = "file")
emit_copy_value :: proc(e: ^Emitter, dst: llvmc.ValueRef, v: ir.Value, t: ^types.Type) {
    if t.size == 0 {
        return
    }
    #partial switch x in v {
    case ir.Reg:
        emit_memcpy(e, dst, e.regs[x], t)
        return
    case ir.Zero:
        llvmc.BuildMemSet(e.b, dst, llvmc.ConstNull(e.t_i8), i64_const(e, i64(t.size)), u32(max(t.align, 1)))
        return
    case ir.String_Ref:
        data, count := emit_string_parts(e, v)
        llvmc.BuildStore(e.b, data, dst)
        llvmc.BuildStore(e.b, count, gep_i8(e, e.b, dst, 8, tname(e)))
        return
    }
    // A constant aggregate.
    st := llvmc.BuildStore(e.b, value(e, v, t), dst)
    llvmc.SetAlignment(st, u32(max(t.align, 1)))
}

// Writes the value v of type t to the address dst: a scalar with a store, an aggregate as emit_copy_value.
@(private = "file")
emit_store_value :: proc(e: ^Emitter, dst: llvmc.ValueRef, v: ir.Value, t: ^types.Type) {
    if is_mem_type(t) {
        emit_copy_value(e, dst, v, t)
        return
    }
    llvmc.BuildStore(e.b, value(e, v, t), dst)
}

// The address of the memory of the aggregate value v of type t. A constant goes to a new copy.
@(private = "file")
value_ptr :: proc(e: ^Emitter, v: ir.Value, t: ^types.Type) -> llvmc.ValueRef {
    if r, is_reg := v.(ir.Reg); is_reg {
        return e.regs[r]
    }
    tmp := abi_temp(e, t)
    emit_copy_value(e, tmp, v, t)
    return tmp
}

// The address of element i of a tuple, string or slice at ptr.
@(private = "file")
emit_elem_ptr :: proc(e: ^Emitter, ptr: llvmc.ValueRef, t: ^types.Type, i: int) -> llvmc.ValueRef {
    u := types.underlying(t)
    if u.kind == .Tuple {
        idx := [2]llvmc.ValueRef{llvmc.ConstInt(e.t_i32, 0, false), llvmc.ConstInt(e.t_i32, u64(i), false)}
        return llvmc.BuildGEP2(e.b, ty(e, u), ptr, &idx[0], 2, tname(e))
    }
    return gep_i8(e, e.b, ptr, i * 8, tname(e))
}

// getelementptr i8, ptr, i64 offset
@(private = "file")
gep_i8 :: proc(e: ^Emitter, b: llvmc.BuilderRef, ptr: llvmc.ValueRef, offset: int, name: cstring) -> llvmc.ValueRef {
    idx := i64_const(e, i64(offset))
    return llvmc.BuildGEP2(b, e.t_i8, ptr, &idx, 1, name)
}

// Loads a value of type t from ptr into register dst: a scalar with a load, an aggregate with memcpy.
@(private = "file")
emit_load_to_reg :: proc(e: ^Emitter, dst: ir.Reg, ptr: llvmc.ValueRef, t: ^types.Type) {
    if is_mem_type(t) {
        emit_memcpy(e, e.regs[dst], ptr, t)
        return
    }
    e.regs[dst] = llvmc.BuildLoad2(e.b, ty(e, t), ptr, rname(e, dst))
}

// The LLVM type of a Seam type.
@(private = "file")
ty :: proc(e: ^Emitter, t_in: ^types.Type) -> llvmc.TypeRef {
    t := types.underlying(t_in)
    #partial switch t.kind {
    case .Void:
        return e.t_void
    case .Bool:
        return e.t_i8
    case .Int:
        return int_type(e, t.size * 8)
    case .Enum:
        return int_type(e, t.elem.size * 8)
    case .Relative_Ptr:
        return int_type(e, t.offset_type.size * 8)
    case .Float:
        return t.size == 4 ? e.t_f32 : e.t_f64
    case .Pointer, .Proc:
        return e.t_ptr
    case .String, .Slice:
        return e.t_str
    case .Dynamic_Array:
        return e.t_dyn
    case .Array:
        return llvmc.ArrayType2(ty(e, t.elem), u64(t.len))
    case .Struct, .Union:
        return e.structs[e.struct_map[t]].llvm
    case .Tuple:
        return tuple_type(e, t.results)
    }
    unreachable()
}

@(private = "file")
int_type :: proc(e: ^Emitter, bits: int) -> llvmc.TypeRef {
    switch bits {
    case 8:
        return e.t_i8
    case 16:
        return e.t_i16
    case 32:
        return e.t_i32
    case 64:
        return e.t_i64
    }
    return llvmc.IntTypeInContext(e.ctx, u32(bits))
}

@(private = "file")
part_type :: proc(e: ^Emitter, p: Part) -> llvmc.TypeRef {
    switch p.kind {
    case .Int:
        return int_type(e, p.bits)
    case .Float:
        return e.t_f32
    case .Double:
        return e.t_f64
    case .V2_Float:
        return llvmc.VectorType(e.t_f32, 2)
    case .Ptr:
        return e.t_ptr
    }
    unreachable()
}

// The LLVM type of a Coerce value in memory: its part, or a struct of its two parts.
@(private = "file")
coerce_type :: proc(e: ^Emitter, a: Abi_Arg) -> llvmc.TypeRef {
    if a.count == 1 {
        return part_type(e, a.parts[0])
    }
    return struct_type(e, {part_type(e, a.parts[0]), part_type(e, a.parts[1])})
}

// The LLVM return type of a Seam procedure: void, one element, or a literal struct of the elements.
@(private = "file")
ret_type :: proc(e: ^Emitter, elems: []Part) -> llvmc.TypeRef {
    switch len(elems) {
    case 0:
        return e.t_void
    case 1:
        return part_type(e, elems[0])
    }
    types := make([]llvmc.TypeRef, len(elems), context.temp_allocator)
    for p, i in elems {
        types[i] = part_type(e, p)
    }
    return llvmc.StructTypeInContext(e.ctx, raw_data(types), u32(len(types)), false)
}

@(private = "file")
proc_return_type :: proc(e: ^Emitter, pt: ^types.Type) -> llvmc.TypeRef {
    results := ir.value_results(pt)
    switch len(results) {
    case 0:
        return e.t_void
    case 1:
        return ty(e, results[0])
    }
    return tuple_type(e, results)
}

@(private = "file")
tuple_type :: proc(e: ^Emitter, elems: []^types.Type) -> llvmc.TypeRef {
    lts := make([]llvmc.TypeRef, len(elems), context.temp_allocator)
    for rt, i in elems {
        lts[i] = ty(e, rt)
    }
    return llvmc.StructTypeInContext(e.ctx, raw_data(lts), u32(len(lts)), false)
}

@(private = "file")
struct_type :: proc(e: ^Emitter, elems: []llvmc.TypeRef) -> llvmc.TypeRef {
    return llvmc.StructTypeInContext(e.ctx, raw_data(elems), u32(len(elems)), false)
}

@(private = "file")
const_struct :: proc(e: ^Emitter, vals: ..llvmc.ValueRef) -> llvmc.ValueRef {
    return llvmc.ConstStructInContext(e.ctx, raw_data(vals), u32(len(vals)), false)
}

@(private = "file")
i64_const :: proc(e: ^Emitter, v: i64) -> llvmc.ValueRef {
    return llvmc.ConstInt(e.t_i64, u64(v), true)
}

// An integer constant of the low size bytes of v.
@(private = "file")
int_const :: proc(e: ^Emitter, t: llvmc.TypeRef, size: int, v: i128) -> llvmc.ValueRef {
    raw := u64(v)
    if size < 8 {
        raw &= (u64(1) << uint(size * 8)) - 1
    }
    return llvmc.ConstInt(t, raw, false)
}

// The LLVM value of val. t is the Seam type of val; it can be nil for addresses.
@(private = "file")
value :: proc(e: ^Emitter, val: ir.Value, t: ^types.Type) -> llvmc.ValueRef {
    switch x in val {
    case ir.Reg:
        // An aggregate register is an address; its value is read with memcpy or field loads.
        assert(t == nil || !is_mem_type(t) || !e.mem_regs[x])
        if v := e.regs[x]; v != nil {
            return v
        }
        // A use in a block that the first block does not reach, before its definition.
        return llvmc.GetPoison(ty(e, e.p.reg_types[x]))
    case ir.Slot:
        return e.slots[x]
    case ir.Global:
        return e.globals[x]
    case ir.Proc_Ref:
        return proc_value(e, x)
    case ir.String_Ref:
        if e.strings[x] == nil {
            return llvmc.ConstNull(e.t_str)
        }
        return const_struct(e, e.strings[x], i64_const(e, i64(len(e.m.strings[x]))))
    case ir.Zero:
        return llvmc.ConstNull(ty(e, t))
    case ir.Const_Int:
        return const_int(e, x.value, t)
    case ir.Const_Float:
        return llvmc.ConstReal(ty(e, t), t.size == 4 ? f64(f32(x.value)) : x.value)
    case ir.Agg_Ref:
        return agg_value(e, x)
    }
    unreachable()
}

@(private = "file")
const_int :: proc(e: ^Emitter, value: i128, t: ^types.Type) -> llvmc.ValueRef {
    tu := types.underlying(t)
    #partial switch tu.kind {
    case .Bool:
        return llvmc.ConstInt(e.t_i8, value != 0 ? 1 : 0, false)
    case .Pointer, .Proc:
        if value == 0 {
            return llvmc.ConstNull(e.t_ptr)
        }
        return llvmc.ConstIntToPtr(llvmc.ConstInt(e.t_i64, u64(value), false), e.t_ptr)
    }
    base := int_base(t)
    return int_const(e, ty(e, base), base.size, value)
}

// The padding bytes lo..<hi of a constant struct: zero, or the bytes of its #bits fields.
@(private = "file")
padding_value :: proc(e: ^Emitter, bytes: []byte, lo, hi: int) -> llvmc.ValueRef {
    if bytes == nil {
        return llvmc.ConstNull(llvmc.ArrayType2(e.t_i8, u64(hi - lo)))
    }
    return llvmc.ConstStringInContext2(e.ctx, raw_data(bytes[lo:]), uint(hi - lo), true)
}

@(private = "file")
agg_value :: proc(e: ^Emitter, ref: ir.Agg_Ref) -> llvmc.ValueRef {
    agg := e.m.aggregates[ref]
    t   := types.underlying(agg.type)
    #partial switch t.kind {
    case .Struct:
        // The padding bytes hold the #bits fields.
        bytes: []byte
        if types.has_bitfields(t) {
            bytes = make([]byte, t.size, context.temp_allocator)
            encode_const_bytes(e.m, bytes, 0, ref, agg.type)
        }
        vals    := make([dynamic]llvmc.ValueRef, context.temp_allocator)
        cur_off := 0
        for f, i in t.fields {
            if f.bit_size > 0 {
                continue
            }
            if f.offset > cur_off {
                append(&vals, padding_value(e, bytes, cur_off, f.offset))
                cur_off = f.offset
            }
            append(&vals, value(e, agg.elems[i], f.type))
            cur_off += f.type.size
        }
        if t.size > cur_off {
            append(&vals, padding_value(e, bytes, cur_off, t.size))
        }
        return llvmc.ConstNamedStruct(ty(e, t), raw_data(vals), u32(len(vals)))
    case .Array:
        if t.len == 0 {
            return llvmc.ConstNull(ty(e, t))
        }
        vals := make([]llvmc.ValueRef, len(agg.elems), context.temp_allocator)
        for elem, i in agg.elems {
            vals[i] = value(e, elem, t.elem)
        }
        return llvmc.ConstArray2(ty(e, t.elem), raw_data(vals), u64(len(vals)))
    case .Union:
        if t.size == 0 || len(agg.elems) == 0 {
            return llvmc.ConstNull(ty(e, t))
        }
        buf := make([]byte, t.size, context.temp_allocator)
        f   := t.fields[agg.union_field]
        encode_const_bytes(e.m, buf, 0, agg.elems[0], f.type)
        bytes := llvmc.ConstStringInContext2(e.ctx, raw_data(buf), uint(len(buf)), true)
        return llvmc.ConstNamedStruct(ty(e, t), &bytes, 1)
    case .Slice:
        if len(agg.elems) != 2 {
            return llvmc.ConstNull(e.t_str)
        }
        return const_struct(e, addr(e, agg.elems[0]), value(e, agg.elems[1], types.t_s64))
    }
    return llvmc.ConstNull(ty(e, t))
}

@(private = "file")
encode_const_bytes :: proc(m: ^ir.Module, buf: []byte, offset: int, val: ir.Value, t: ^types.Type) {
    if val == nil || t.size == 0 {
        return
    }
    #partial switch x in val {
    case ir.Zero:
    case ir.Const_Int:
        raw: u64
        if types.underlying(t).kind == .Bool {
            raw = x.value != 0 ? 1 : 0
        } else {
            raw = u64(x.value)
        }
        for i in 0 ..< min(t.size, 8) {
            buf[offset + i] = byte((raw >> uint(i * 8)) & 0xFF)
        }
    case ir.Const_Float:
        raw: u64
        if t.size == 4 {
            raw = u64(transmute(u32)f32(x.value))
        } else {
            raw = transmute(u64)x.value
        }
        for i in 0 ..< t.size {
            buf[offset + i] = byte((raw >> uint(i * 8)) & 0xFF)
        }
    case ir.Agg_Ref:
        agg := m.aggregates[x]
        au  := types.underlying(agg.type)
        #partial switch au.kind {
        case .Struct:
            for elem, i in agg.elems {
                f := au.fields[i]
                if f.bit_size == 0 {
                    encode_const_bytes(m, buf, offset + f.offset, elem, f.type)
                    continue
                }
                // A #bits field: its bits go into the storage unit; the other bits keep their value.
                v, is_int := elem.(ir.Const_Int)
                if !is_int {
                    continue
                }
                for k in 0 ..< f.bit_size {
                    bit := f.bit_offset + k
                    if (u128(v.value) >> u128(k)) & 1 != 0 {
                        buf[offset + f.offset + bit / 8] |= 1 << uint(bit % 8)
                    }
                }
            }
        case .Array:
            for elem, i in agg.elems {
                encode_const_bytes(m, buf, offset + i * au.elem.size, elem, au.elem)
            }
        case .Union:
            if len(agg.elems) == 1 {
                f := au.fields[agg.union_field]
                encode_const_bytes(m, buf, offset, agg.elems[0], f.type)
            }
        }
    }
}

// The LLVM pointer of an address operand.
@(private = "file")
addr :: proc(e: ^Emitter, val: ir.Value) -> llvmc.ValueRef {
    #partial switch x in val {
    case ir.Slot:
        return e.slots[x]
    case ir.Global:
        return e.globals[x]
    case ir.Reg:
        if v := e.regs[x]; v != nil {
            return v
        }
        return llvmc.GetPoison(e.t_ptr)
    case ir.Proc_Ref:
        return proc_value(e, x)
    case ir.Zero:
        return llvmc.ConstNull(e.t_ptr)
    case ir.Const_Int:
        if x.value == 0 {
            return llvmc.ConstNull(e.t_ptr)
        }
        return llvmc.ConstIntToPtr(llvmc.ConstInt(e.t_i64, u64(x.value), false), e.t_ptr)
    }
    unreachable()
}

@(private = "file")
enum_member_bits :: proc(value: i128, backing: ^types.Type) -> i64 {
    if backing.signed {
        switch backing.size {
        case 1:
            return i64(i8(u8(value)))
        case 2:
            return i64(i16(u16(value)))
        case 4:
            return i64(i32(u32(value)))
        case 8:
            return i64(u64(value))
        }
    }
    switch backing.size {
    case 1:
        return i64(u8(value))
    case 2:
        return i64(u16(value))
    case 4:
        return i64(u32(value))
    case 8:
        return i64(u64(value))
    }
    unreachable()
}

@(private = "file")
address_pointee :: proc(e: ^Emitter, val: ir.Value) -> ^types.Type {
    #partial switch x in val {
    case ir.Slot:
        return types.underlying(e.p.slots[x].type)
    case ir.Global:
        return types.underlying(e.m.globals[x].type)
    case ir.Reg:
        t := types.underlying(e.p.reg_types[x])
        return t.kind == .Pointer ? types.underlying(t.elem) : t
    }
    unreachable()
}

@(private = "file")
value_type :: proc(e: ^Emitter, val: ir.Value) -> ^types.Type {
    #partial switch x in val {
    case ir.Reg:
        return e.p.reg_types[x]
    case ir.Proc_Ref:
        return e.m.procs[x].type
    case ir.String_Ref:
        return types.t_string
    }
    unreachable()
}

@(private = "file")
int_base :: proc(t: ^types.Type) -> ^types.Type {
    u := types.underlying(t)
    if u.kind == .Enum {
        return u.elem
    }
    if u.kind == .Relative_Ptr {
        return u.offset_type
    }
    return u
}

@(private = "file")
next_tmp :: proc(e: ^Emitter) -> int {
    id := e.next_temp
    e.next_temp += 1
    return id
}

// The name of a temporary value: %tN, or no name.
@(private = "file")
tname :: proc(e: ^Emitter) -> cstring {
    id := next_tmp(e)
    return e.names ? fmt.ctprintf("t%d", id) : ""
}

// The name of a register: %rN, or no name.
@(private = "file")
rname :: proc(e: ^Emitter, r: ir.Reg) -> cstring {
    return e.names ? fmt.ctprintf("r%d", r) : ""
}

@(private = "file")
vname :: proc(e: ^Emitter, format: string, args: ..any) -> cstring {
    return e.names ? fmt.ctprintf(format, ..args) : ""
}

// True for a #cold Seam procedure: it uses coldcc (preserve_most), so its callers keep their values
// in registers across the call. #c_call and #export procedures keep the C convention.
@(private = "file")
is_coldcc :: proc(p: ^ir.Proc) -> bool {
    return p.cold && p.c_name == "" && !types.underlying(p.type).c_call
}

// A procedure used as a value. A coldcc procedure is used through its wrapper with the default
// convention, because a call through a procedure value does not know the convention of the callee.
@(private = "file")
proc_value :: proc(e: ^Emitter, ref: ir.Proc_Ref) -> llvmc.ValueRef {
    p := e.m.procs[ref]
    if !is_coldcc(p) {
        return e.procs[ref]
    }
    if fn, ok := e.cold_wrappers[ref]; ok {
        return fn
    }
    sig := seam_sig(e, p.type)
    fn  := llvmc.AddFunction(e.mod, fmt.ctprintf("seam.%s.value", p.name), sig.type)
    llvmc.SetLinkage(fn, .Internal)
    add_fn_attr(e, fn, .Uwtable, 2)
    apply_sig(fn, sig)
    e.cold_wrappers[ref] = fn
    append(&e.cold_values, ref)
    return fn
}

// The wrappers of the coldcc procedures used as values: they call the procedure with the same arguments.
@(private = "file")
emit_cold_wrappers :: proc(e: ^Emitter) {
    for ref in e.cold_values {
        p   := e.m.procs[ref]
        fn  := e.cold_wrappers[ref]
        sig := seam_sig(e, p.type)
        if e.names {
            name_seam_params(e, fn, p.type)
        }
        llvmc.PositionBuilderAtEnd(e.b, llvmc.AppendBasicBlockInContext(e.ctx, fn, "entry"))
        args := make([]llvmc.ValueRef, sig.n_params, context.temp_allocator)
        for &a, i in args {
            a = llvmc.GetParam(fn, u32(i))
        }
        call := llvmc.BuildCall2(e.b, sig.type, e.procs[ref], raw_data(args), u32(len(args)), sig.ret_void ? "" : vname(e, "v"))
        llvmc.SetInstructionCallConv(call, .Cold)
        llvmc.SetTailCallKind(call, .Tail)
        apply_call_sig(call, sig)
        if sig.ret_void {
            llvmc.BuildRetVoid(e.b)
        } else {
            llvmc.BuildRet(e.b, call)
        }
    }
}

@(private = "file")
set_prof :: proc(e: ^Emitter, br: llvmc.ValueRef, w: ir.Branch_Weight) {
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

@(private = "file")
collect_source_files :: proc(e: ^Emitter) {
    add_file :: proc(e: ^Emitter, f: ^source.Source_File) {
        if f == nil {
            return
        }
        if _, exists := e.file_index[f]; exists {
            return
        }
        e.file_index[f] = len(e.source_files)
        append(&e.source_files, f)
    }
    add_file(e, e.m.file)
    for p in e.m.procs {
        add_file(e, p.file)
    }
}

// The compile unit, one file per source file, one subprogram per defined procedure and the module flags.
@(private = "file")
init_debug :: proc(e: ^Emitter) {
    e.dib = llvmc.CreateDIBuilder(e.mod)
    e.file_mds = make([]llvmc.MetadataRef, len(e.source_files), context.temp_allocator)
    for f, i in e.source_files {
        e.file_mds[i] = di_file(e, f.path)
    }
    producer := "seam"
    llvmc.DIBuilderCreateCompileUnit(e.dib, .C11, e.file_mds[0], raw_data(producer), len(producer), b32(e.opts.release), nil, 0, 0, nil, 0, .Full, 0, false, false, nil, 0, nil, 0)

    use_codeview := e.opts.debug_format == .CodeView || (e.opts.debug_format == .Default && ODIN_OS == .Windows)
    if use_codeview {
        module_flag(e, .Warning, "CodeView", 1)
    } else {
        module_flag(e, .Warning, "Dwarf Version", 5)
    }
    module_flag(e, .Warning, "Debug Info Version", 3)
    module_flag(e, .Warning, "uwtable", 2)

    sub_type := llvmc.DIBuilderCreateSubroutineType(e.dib, e.file_mds[0], nil, 0, 0)
    e.proc_sps = make([]llvmc.MetadataRef, len(e.m.procs), context.temp_allocator)
    for p, i in e.m.procs {
        if ir.is_foreign(p) {
            continue
        }
        pf      := p.file != nil ? p.file : e.m.file
        file    := e.file_mds[e.file_index[pf]]
        line    := u32(source.line_col(pf, p.span.lo).line)
        name    := p.debug_name != "" ? p.debug_name : p.name
        linkage := p.export ? p.c_name : fmt.tprintf("seam.%s", p.name)
        e.proc_sps[i] = llvmc.DIBuilderCreateFunction(e.dib, file, raw_data(name), len(name), raw_data(linkage), len(linkage), file, line, sub_type, !p.export, true, line, 0, b32(e.opts.release))
    }
}

@(private = "file")
module_flag :: proc(e: ^Emitter, behavior: llvmc.ModuleFlagBehavior, key: string, v: u64) {
    llvmc.AddModuleFlag(e.mod, behavior, raw_data(key), len(key), llvmc.ValueAsMetadata(llvmc.ConstInt(e.t_i32, v, false)))
}

@(private = "file")
di_file :: proc(e: ^Emitter, path: string) -> llvmc.MetadataRef {
    file_path := path
    if os.exists(file_path) {
        if abs, err := os.get_absolute_path(file_path, context.temp_allocator); err == nil {
            file_path = abs
        }
    }
    dir, name := os.split_path(file_path)
    if dir == "" {
        dir = "."
    }
    // Strip trailing separator from dir unless it is a root like "/" or "C:\".
    if len(dir) > 1 && (dir[len(dir) - 1] == '/' || dir[len(dir) - 1] == '\\') {
        if !(len(dir) == 3 && dir[1] == ':') {
            dir = dir[:len(dir) - 1]
        }
    }
    return llvmc.DIBuilderCreateFile(e.dib, raw_data(name), len(name), raw_data(dir), len(dir))
}

@(private = "file")
get_loc :: proc(e: ^Emitter, span: source.Span) -> llvmc.MetadataRef {
    f   := e.p.file != nil ? e.p.file : e.m.file
    lc  := source.line_col(f, span.lo)
    key := Loc_Key{sp = e.proc_idx, line = lc.line, col = lc.col}
    if loc, exists := e.locs[key]; exists {
        return loc
    }
    loc := llvmc.DIBuilderCreateDebugLocation(e.ctx, u32(lc.line), u32(lc.col), e.proc_sps[e.proc_idx], nil)
    e.locs[key] = loc
    return loc
}
