// LLVM IR text emitter for Seam IR (pinned to LLVM 23).
package llvm

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"

import "seam:compiler/diag"
import "seam:compiler/ir"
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
    c_target:         C_Target, // calling convention of #c_call procedures
    sanitize_thread:  bool,     // procedures get the sanitize_thread attribute
}

DEFAULT_EMIT_OPTIONS :: Emit_Options{
    emit_entry_point = true,
    emit_debug       = true,
}

@(private = "file")
Struct_Entry :: struct {
    type:          ^types.Type,
    name:          string,
    field_indices: []int, // Seam field index -> LLVM packed struct element index
}

@(private = "file")
Enum_Entry :: struct {
    type: ^types.Type,
    id:   int,
}

@(private = "file")
Loc_Key :: struct {
    sp_id: int,
    line:  int,
    col:   int,
}

@(private = "file")
Loc_Entry :: struct {
    id:    int,
    sp_id: int,
    line:  int,
    col:   int,
}

@(private = "file")
Emitter :: struct {
    m:                ^ir.Module,
    opts:             Emit_Options,
    b:                strings.Builder,
    structs:          [dynamic]Struct_Entry,
    struct_map:       map[^types.Type]int,
    struct_names:     map[string]int,
    print_enums:      [dynamic]Enum_Entry,
    print_enum_id:    map[^types.Type]int,
    source_files:     [dynamic]^source.Source_File,
    file_index:       map[^source.Source_File]int,
    // Debug and profile metadata state.
    debug_enabled:    bool,
    next_md:          int,
    cu_id:            int,
    file_id:          int,
    sub_type_id:      int,
    empty_md_id:      int,
    prof_likely_id:   int,
    prof_unlikely_id: int,
    file_md_ids:      []int,
    proc_sp_ids:      []int,
    loc_map:          map[Loc_Key]int,
    locs:             [dynamic]Loc_Entry,
    // Per-procedure state.
    p:                ^ir.Proc,
    next_temp:        int,
    cur_dbg_id:       int, // 0 when no !dbg attachment
    // C calling convention.
    abi_cache:        map[^types.Type]^C_Abi,
    seam_abi_cache:   map[^types.Type]^Seam_Abi,
    mem_regs:         []bool, // the registers of the current procedure that are addresses of aggregate values
    // The coldcc procedures used as values: each gets a wrapper with the default convention.
    cold_values:      [dynamic]ir.Proc_Ref,
    cold_value_set:   map[ir.Proc_Ref]bool,
    abi_allocas:      strings.Builder, // entry block allocas for C argument copies: %abi.N
    next_abi:         int,
}

// Emits LLVM IR text for m. Returns ok == false if entry point checks fail.
emit_module :: proc(m: ^ir.Module, diags: ^diag.Diagnostics, opts := DEFAULT_EMIT_OPTIONS, allocator := context.allocator) -> (ir_text: string, ok: bool) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)

    main_ref := ir.Proc_Ref(0)
    if opts.emit_entry_point {
        found := false
        for p, i in m.procs {
            if p.name != "main" {
                continue
            }
            if len(p.type.params) != 0 || len(p.type.results) != 0 {
                diag.error(diags, p.file != nil ? p.file : m.file, p.span, "'main' must have no parameters and no return values")
                return "", false
            }
            if p.type.c_call {
                diag.error(diags, p.file != nil ? p.file : m.file, p.span, "'main' cannot be #c_call")
                return "", false
            }
            main_ref = ir.Proc_Ref(i)
            found = true
            break
        }
        if !found {
            diag.error(diags, m.file, {0, 0}, "no 'main' procedure found")
            return "", false
        }
    }

    e := Emitter{
        m                = m,
        opts             = opts,
        b                = strings.builder_make(allocator),
        structs          = make([dynamic]Struct_Entry, context.temp_allocator),
        struct_map       = make(map[^types.Type]int, context.temp_allocator),
        struct_names     = make(map[string]int, context.temp_allocator),
        print_enums      = make([dynamic]Enum_Entry, context.temp_allocator),
        print_enum_id    = make(map[^types.Type]int, context.temp_allocator),
        source_files     = make([dynamic]^source.Source_File, context.temp_allocator),
        file_index       = make(map[^source.Source_File]int, context.temp_allocator),
        debug_enabled    = opts.emit_debug && m.file != nil,
        prof_likely_id   = -1,
        prof_unlikely_id = -1,
        loc_map          = make(map[Loc_Key]int, context.temp_allocator),
        locs             = make([dynamic]Loc_Entry, context.temp_allocator),
        abi_cache        = make(map[^types.Type]^C_Abi, context.temp_allocator),
        seam_abi_cache   = make(map[^types.Type]^Seam_Abi, context.temp_allocator),
        cold_values      = make([dynamic]ir.Proc_Ref, context.temp_allocator),
        cold_value_set   = make(map[ir.Proc_Ref]bool, context.temp_allocator),
    }

    collect_source_files(&e)
    collect_module_info(&e)
    if e.debug_enabled {
        init_debug_ids(&e)
    }

    // Header.
    if m.file != nil {
        strings.write_string(&e.b, "source_filename = \"")
        write_escaped(&e.b, m.file.path)
        strings.write_string(&e.b, "\"\n\n")
    }

    emit_struct_types(&e)
    emit_runtime_decls(&e)
    emit_strings(&e)
    emit_enum_tables(&e)
    emit_globals(&e)

    emit_foreign_decls(&e)
    for p, i in m.procs {
        if !ir.is_foreign(p) {
            emit_proc(&e, p, i)
        }
    }
    emit_cold_wrappers(&e)

    if opts.emit_entry_point {
        emit_entry_point(&e, main_ref)
    }

    if e.debug_enabled {
        emit_debug_metadata(&e)
    }
    emit_prof_metadata(&e)

    return strings.to_string(e.b), true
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
            name = fmt.tprintf("%%%s.%d", key, n + 1)
        } else {
            e.struct_names[key] = 0
            name = fmt.tprintf("%%%s", key)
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

@(private = "file")
emit_struct_types :: proc(e: ^Emitter) {
    if len(e.structs) == 0 {
        return
    }
    for entry in e.structs {
        s := entry.type
        if s.kind == .Union {
            if s.size == 0 {
                fmt.sbprintf(&e.b, "%s = type <{{}}>\n", entry.name)
            } else {
                fmt.sbprintf(&e.b, "%s = type <{{ [%d x i8] }}>\n", entry.name, s.size)
            }
            continue
        }
        fmt.sbprintf(&e.b, "%s = type <{{", entry.name)
        cur_off := 0
        first   := true
        for f in s.fields {
            if f.bit_size > 0 {
                continue
            }
            if f.offset > cur_off {
                if !first {
                    strings.write_string(&e.b, ", ")
                } else {
                    strings.write_byte(&e.b, ' ')
                }
                fmt.sbprintf(&e.b, "[%d x i8]", f.offset - cur_off)
                first = false
                cur_off = f.offset
            }
            if !first {
                strings.write_string(&e.b, ", ")
            } else {
                strings.write_byte(&e.b, ' ')
            }
            write_type(e, f.type)
            first = false
            cur_off += f.type.size
        }
        if s.size > cur_off {
            if !first {
                strings.write_string(&e.b, ", ")
            } else {
                strings.write_byte(&e.b, ' ')
            }
            fmt.sbprintf(&e.b, "[%d x i8]", s.size - cur_off)
            first = false
        }
        if !first {
            strings.write_byte(&e.b, ' ')
        }
        strings.write_string(&e.b, "}>\n")
    }
    strings.write_byte(&e.b, '\n')
}

@(private = "file")
emit_runtime_decls :: proc(e: ^Emitter) {
    strings.write_string(
        &e.b,
        `declare void @__seam_print_str(ptr, i64)
declare void @__seam_print_bool(i8)
declare void @__seam_print_s64(i64)
declare void @__seam_print_u64(i64)
declare void @__seam_print_f32(float)
declare void @__seam_print_f64(double)
declare void @__seam_print_ptr(ptr)
declare void @__seam_print_enum_s64(i64, ptr, i64)
declare void @__seam_print_enum_u64(i64, ptr, i64)
declare void @__seam_print_enum_flags_u64(i64, ptr, i64)
declare void @__seam_trap_div_zero(ptr, i64, i64) cold noreturn
declare void @__seam_trap_bounds(ptr, i64, i64, i64, i64) cold noreturn
declare void @__seam_trap_shift_s64(ptr, i64, i64, i64, i64) cold noreturn
declare void @__seam_trap_shift_u64(ptr, i64, i64, i64, i64) cold noreturn
declare void @__seam_trap_slice_bounds(ptr, i64, i64, i64, i64, i64, i64) cold noreturn
declare void @__seam_trap_assert(ptr, i64, i64, ptr, i64) cold noreturn
declare void @__seam_array_reserve(ptr, i64, i64)
declare void @__seam_array_free(ptr)
declare i8 @__seam_str_eq(ptr, i64, ptr, i64)
declare i32 @__seam_str_cmp(ptr, i64, ptr, i64)
declare void @llvm.x86.sse2.pause()
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)

`,
    )
}

// One declaration for each C symbol. The checker makes sure that all procedures with one symbol have one type.
@(private = "file")
emit_foreign_decls :: proc(e: ^Emitter) {
    seen := make(map[string]bool, context.temp_allocator)
    for p in e.m.procs {
        if !ir.is_foreign(p) || p.c_name in seen {
            continue
        }
        seen[p.c_name] = true
        abi := proc_c_abi(e, p.type)
        strings.write_string(&e.b, "declare ")
        write_abi_return_type(e, p.type, abi)
        strings.write_byte(&e.b, ' ')
        write_proc_name(&e.b, p)
        strings.write_byte(&e.b, '(')
        write_abi_params(e, p.type, abi, names = false)
        strings.write_string(&e.b, ")\n")
    }
    if len(seen) > 0 {
        strings.write_byte(&e.b, '\n')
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

// A stack copy for a C argument or result in the entry block: %abi.N. Large enough for the coerce type.
@(private = "file")
abi_temp :: proc(e: ^Emitter, t: ^types.Type) -> int {
    id := e.next_abi
    e.next_abi += 1
    fmt.sbprintf(&e.abi_allocas, "    %%abi.%d = alloca [%d x i8], align %d\n", id, max(t.size, 16), max(t.align, 8))
    return id
}

@(private = "file")
write_abi_return_type :: proc(e: ^Emitter, pt: ^types.Type, abi: ^C_Abi) {
    if len(pt.results) != 1 {
        write_proc_return_type(e, pt)
        return
    }
    switch abi.ret.kind {
    case .Direct:
        if abi.ret.ext != "" {
            fmt.sbprintf(&e.b, "%s ", abi.ret.ext)
        }
        write_type(e, pt.results[0])
    case .Coerce:
        strings.write_string(&e.b, abi.ret.coerce)
    case .Indirect, .Ignore:
        strings.write_string(&e.b, "void")
    }
}

// The parameter list of a #c_call procedure type. names writes the parameter names of a definition: %rN for direct parameters, %abi.pN for the others.
@(private = "file")
write_abi_params :: proc(e: ^Emitter, proc_type: ^types.Type, abi: ^C_Abi, names: bool) {
    pt := types.underlying(proc_type)
    n  := 0
    sep :: proc(e: ^Emitter, n: ^int) {
        if n^ > 0 {
            strings.write_string(&e.b, ", ")
        }
        n^ += 1
    }
    if len(pt.results) == 1 && abi.ret.kind == .Indirect {
        sep(e, &n)
        strings.write_string(&e.b, "ptr sret(")
        write_type(e, pt.results[0])
        fmt.sbprintf(&e.b, ") align %d", abi.ret.align)
        if names {
            strings.write_string(&e.b, " %abi.sret")
        }
    }
    for t, i in pt.params {
        kind := abi.params[i].kind
        if kind == .Ignore {
            continue
        }
        sep(e, &n)
        switch kind {
        case .Direct, .Ignore:
            write_type(e, t)
            if abi.params[i].ext != "" {
                fmt.sbprintf(&e.b, " %s", abi.params[i].ext)
            }
            if names {
                fmt.sbprintf(&e.b, " %%r%d", i)
            }
            continue
        case .Coerce:
            a := abi.params[i]
            for part, k in a.parts[:a.count] {
                if k > 0 {
                    strings.write_string(&e.b, ", ")
                }
                strings.write_string(&e.b, part)
                if names {
                    fmt.sbprintf(&e.b, " %%abi.p%d.%d", i, k)
                }
            }
            continue
        case .Indirect:
            if abi.params[i].byval {
                strings.write_string(&e.b, "ptr byval(")
                write_type(e, t)
                fmt.sbprintf(&e.b, ") align %d", abi.params[i].align)
            } else {
                strings.write_string(&e.b, "ptr")
            }
        }
        if names {
            fmt.sbprintf(&e.b, " %%abi.p%d", i)
        }
    }
    if pt.c_variadic {
        sep(e, &n)
        strings.write_string(&e.b, "...")
    }
}

// Entry block code of a #c_call procedure: makes the Seam parameter registers from the C parameters.
@(private = "file")
emit_abi_param_entry :: proc(e: ^Emitter, p: ^ir.Proc, abi: ^C_Abi) {
    for t, i in p.type.params {
        a := abi.params[i]
        switch a.kind {
        case .Direct:
        // An aggregate parameter register is the address of the value.
        case .Coerce:
            tmp := abi_temp(e, t)
            fmt.sbprintf(&e.b, "    store %s %%abi.p%d.0, ptr %%abi.%d\n", a.parts[0], i, tmp)
            if a.count == 2 {
                fmt.sbprintf(&e.b, "    %%abi.p%d.g = getelementptr i8, ptr %%abi.%d, i64 8\n", i, tmp)
                fmt.sbprintf(&e.b, "    store %s %%abi.p%d.1, ptr %%abi.p%d.g\n", a.parts[1], i, i)
            }
            fmt.sbprintf(&e.b, "    %%r%d = getelementptr i8, ptr %%abi.%d, i64 0\n", i, tmp)
        case .Indirect:
            fmt.sbprintf(&e.b, "    %%r%d = getelementptr i8, ptr %%abi.p%d, i64 0\n", i, i)
        case .Ignore:
            fmt.sbprintf(&e.b, "    %%r%d = getelementptr i8, ptr %%abi.%d, i64 0\n", i, abi_temp(e, t))
        }
    }
}

@(private = "file")
emit_strings :: proc(e: ^Emitter) {
    wrote := false
    for f, i in e.source_files {
        if i == 0 {
            fmt.sbprintf(&e.b, "@.seam.file = private unnamed_addr constant [%d x i8] c\"", len(f.path) + 1)
        } else {
            fmt.sbprintf(&e.b, "@.seam.file.%d = private unnamed_addr constant [%d x i8] c\"", i, len(f.path) + 1)
        }
        write_escaped(&e.b, f.path)
        strings.write_string(&e.b, "\\00\", align 1\n")
        wrote = true
    }
    for s, i in e.m.strings {
        if len(s) == 0 {
            continue
        }
        fmt.sbprintf(&e.b, "@.str.%d = private unnamed_addr constant [%d x i8] c\"", i, len(s))
        write_escaped(&e.b, s)
        strings.write_string(&e.b, "\", align 1\n")
        wrote = true
    }
    if wrote {
        strings.write_byte(&e.b, '\n')
    }
}

@(private = "file")
emit_enum_tables :: proc(e: ^Emitter) {
    if len(e.print_enums) == 0 {
        return
    }
    for entry in e.print_enums {
        t       := entry.type
        backing := t.elem
        for member, j in t.members {
            if len(member.name) == 0 {
                continue
            }
            fmt.sbprintf(&e.b, "@.enum.%d.name.%d = private unnamed_addr constant [%d x i8] c\"", entry.id, j, len(member.name))
            write_escaped(&e.b, member.name)
            strings.write_string(&e.b, "\", align 1\n")
        }
        fmt.sbprintf(&e.b, "@.enum.%d.table = private unnamed_addr constant [%d x {{ i64, ptr, i64 }}] [", entry.id, len(t.members))
        for member, j in t.members {
            if j > 0 {
                strings.write_string(&e.b, ", ")
            }
            val_bits := enum_member_bits(member.value, backing)
            if len(member.name) == 0 {
                fmt.sbprintf(&e.b, "{{ i64, ptr, i64 }} {{ i64 %d, ptr null, i64 0 }}", val_bits)
            } else {
                fmt.sbprintf(&e.b, "{{ i64, ptr, i64 }} {{ i64 %d, ptr @.enum.%d.name.%d, i64 %d }}", val_bits, entry.id, j, len(member.name))
            }
        }
        strings.write_string(&e.b, "], align 8\n")
    }
    strings.write_byte(&e.b, '\n')
}

@(private = "file")
emit_globals :: proc(e: ^Emitter) {
    if len(e.m.globals) == 0 {
        return
    }
    for g, i in e.m.globals {
        write_global_name(&e.b, i, g.name)
        strings.write_string(&e.b, g.thread_local ? " = internal thread_local global " : " = internal global ")
        if g.type.size == 0 {
            // Allocate 1 byte so zero-size globals have distinct addresses.
            strings.write_string(&e.b, "i8 0, align 1\n")
            continue
        }
        if g.data != nil {
            write_data_init(e, g.data)
            fmt.sbprintf(&e.b, ", align %d\n", max(g.type.align, 1))
            continue
        }
        write_type(e, g.type)
        strings.write_byte(&e.b, ' ')
        if g.value == nil {
            strings.write_string(&e.b, "zeroinitializer")
        } else {
            write_value(e, g.value, g.type)
        }
        fmt.sbprintf(&e.b, ", align %d\n", max(g.type.align, 1))
    }
    strings.write_byte(&e.b, '\n')
}

// Writes data as a packed literal struct of byte arrays and pointers: <{ [n x i8] c"...", ptr @g, ... }>.
// Accesses use the Seam type of the global; the pointer is opaque.
@(private = "file")
write_data_init :: proc(e: ^Emitter, data: ^ir.Const_Data) {
    Part :: struct {
        lo, hi: int, // a byte run; hi < 0 marks the pointer of relocs[lo]
    }
    parts := make([dynamic]Part, context.temp_allocator)
    pos   := 0
    for r, i in data.relocs {
        if r.offset > pos {
            append(&parts, Part{pos, r.offset})
        }
        append(&parts, Part{i, -1})
        pos = r.offset + types.POINTER_SIZE
    }
    if pos < len(data.bytes) {
        append(&parts, Part{pos, len(data.bytes)})
    }

    strings.write_string(&e.b, "<{ ")
    for part, i in parts {
        if i > 0 {
            strings.write_string(&e.b, ", ")
        }
        if part.hi >= 0 {
            fmt.sbprintf(&e.b, "[%d x i8]", part.hi - part.lo)
        } else {
            strings.write_string(&e.b, "ptr")
        }
    }
    strings.write_string(&e.b, " }> <{ ")
    for part, i in parts {
        if i > 0 {
            strings.write_string(&e.b, ", ")
        }
        if part.hi >= 0 {
            fmt.sbprintf(&e.b, "[%d x i8] c\"", part.hi - part.lo)
            write_escaped(&e.b, string(data.bytes[part.lo:part.hi]))
            strings.write_byte(&e.b, '"')
            continue
        }
        r := data.relocs[part.lo]
        strings.write_string(&e.b, "ptr ")
        if r.addend != 0 {
            strings.write_string(&e.b, "getelementptr (i8, ptr ")
            write_value(e, r.target, nil)
            fmt.sbprintf(&e.b, ", i64 %d)", r.addend)
        } else {
            write_value(e, r.target, nil)
        }
    }
    strings.write_string(&e.b, " }>")
}

@(private = "file")
emit_proc :: proc(e: ^Emitter, p: ^ir.Proc, proc_idx: int) {
    e.p = p
    e.next_temp = 0
    e.cur_dbg_id = 0
    e.next_abi = 0
    e.abi_allocas = strings.builder_make(context.temp_allocator)
    abi := proc_c_abi(e, p.type)
    mark_mem_regs(e, p)

    // The body first: C calls and returns add copies to the entry block.
    out := e.b
    e.b = strings.builder_make(context.temp_allocator)
    for block, bi in p.blocks {
        fmt.sbprintf(&e.b, "b%d:\n", bi)
        for instr in block.instrs {
            if e.debug_enabled {
                e.cur_dbg_id = get_loc_id(e, e.proc_sp_ids[proc_idx], instr.span)
            }
            emit_instr(e, instr)
            if instr.tail {
                // The call also returns: the Extracts and the Ret after it are not needed.
                break
            }
        }
    }
    body := strings.to_string(e.b)
    e.b = strings.builder_make(context.temp_allocator)
    e.cur_dbg_id = 0
    sabi: ^Seam_Abi
    if abi != nil {
        emit_abi_param_entry(e, p, abi)
    } else {
        sabi = proc_seam_abi(e, p.type)
        emit_seam_param_entry(e, p, sabi)
    }
    param_entry := strings.to_string(e.b)
    e.b = out

    if is_coldcc(p) {
        strings.write_string(&e.b, "define internal coldcc ")
    } else if !p.export {
        strings.write_string(&e.b, "define internal ")
    } else if !e.opts.shared_library {
        strings.write_string(&e.b, "define dso_local ")
    } else if (e.opts.c_target == .Host ? host_c_target() : e.opts.c_target) == .Win64 {
        strings.write_string(&e.b, "define dllexport ")
    } else {
        // Not dso_local: an ELF shared library symbol can be preempted.
        strings.write_string(&e.b, "define ")
    }
    if abi != nil {
        write_abi_return_type(e, p.type, abi)
    } else {
        strings.write_string(&e.b, sabi.ret)
    }
    strings.write_byte(&e.b, ' ')
    write_proc_name(&e.b, p)
    strings.write_byte(&e.b, '(')
    if abi != nil {
        write_abi_params(e, p.type, abi, names = true)
    } else {
        write_seam_params(e, p.type, sabi)
    }
    strings.write_string(&e.b, ") uwtable")
    if e.opts.sanitize_thread {
        strings.write_string(&e.b, " sanitize_thread")
    }
    if p.cold {
        strings.write_string(&e.b, " cold")
    }
    if e.debug_enabled {
        fmt.sbprintf(&e.b, " !dbg !%d", e.proc_sp_ids[proc_idx])
    }
    strings.write_string(&e.b, " {\n")

    // Dedicated entry block holds one alloca per stack slot.
    strings.write_string(&e.b, "entry:\n")
    for s, i in p.slots {
        if s.type.size == 0 {
            // Allocate 1 byte so zero-size slots get distinct stack addresses.
            fmt.sbprintf(&e.b, "    %%s%d = alloca i8, align 1\n", i)
        } else {
            fmt.sbprintf(&e.b, "    %%s%d = alloca ", i)
            write_type(e, s.type)
            fmt.sbprintf(&e.b, ", align %d\n", max(s.type.align, 1))
        }
    }
    // An aggregate register is the address of its value: an alloca, written by its instruction.
    for is_mem, r in e.mem_regs {
        if is_mem && r >= ir.param_count(e.m, p) {
            fmt.sbprintf(&e.b, "    %%r%d = alloca ", r)
            write_mem_alloca_type(e, p.reg_types[r])
        }
    }
    strings.write_string(&e.b, strings.to_string(e.abi_allocas))
    strings.write_string(&e.b, param_entry)
    strings.write_string(&e.b, "    br label %b0\n")
    strings.write_string(&e.b, body)
    strings.write_string(&e.b, "}\n\n")
}

@(private = "file")
emit_entry_point :: proc(e: ^Emitter, main_ref: ir.Proc_Ref) {
    p := e.m.procs[main_ref]
    strings.write_string(&e.b, "define dso_local i32 @main() uwtable {\n")
    strings.write_string(&e.b, "entry:\n")
    with_ctx := ir.has_context_param(e.m, p.type)
    if with_ctx {
        // main gets a copy of the default context.
        ctx_t := e.m.globals[e.m.default_context].type
        align := max(ctx_t.align, 1)
        strings.write_string(&e.b, "    %ctx = alloca ")
        write_type(e, ctx_t)
        fmt.sbprintf(&e.b, ", align %d\n", align)
        if ctx_t.size > 0 {
            fmt.sbprintf(&e.b, "    call void @llvm.memcpy.p0.p0.i64(ptr align %d %%ctx, ptr align %d ", align, align)
            write_value(e, e.m.default_context, e.m.context_ptr)
            fmt.sbprintf(&e.b, ", i64 %d, i1 false)\n", ctx_t.size)
        }
    }
    strings.write_string(&e.b, is_coldcc(p) ? "    call coldcc void " : "    call void ")
    write_proc_name(&e.b, p)
    strings.write_string(&e.b, with_ctx ? "(ptr swiftself %ctx)\n" : "()\n")
    strings.write_string(&e.b, "    ret i32 0\n")
    strings.write_string(&e.b, "}\n")
}

@(private = "file")
emit_instr :: proc(e: ^Emitter, instr: ir.Instr) {
    switch instr.op {
    case .Add, .Sub, .Mul, .Div_S, .Div_U, .Div_F, .Rem_S, .Rem_U, .And, .Or, .Xor, .Shl, .Shr_S, .Shr_U:
        emit_binary(e, instr)
    case .Neg:
        base := int_base(instr.type)
        fmt.sbprintf(&e.b, "    %%r%d = ", instr.dst)
        if base.kind == .Float {
            strings.write_string(&e.b, "fneg ")
            write_type(e, instr.type)
            strings.write_byte(&e.b, ' ')
            write_value(e, instr.args[0], instr.type)
        } else {
            strings.write_string(&e.b, "sub ")
            write_type(e, instr.type)
            strings.write_string(&e.b, " 0, ")
            write_value(e, instr.args[0], instr.type)
        }
        write_dbg_end(e)
    case .Not:
        fmt.sbprintf(&e.b, "    %%r%d = xor ", instr.dst)
        write_type(e, instr.type)
        strings.write_byte(&e.b, ' ')
        write_value(e, instr.args[0], instr.type)
        strings.write_string(&e.b, types.underlying(instr.type).kind == .Bool ? ", 1" : ", -1")
        write_dbg_end(e)
    case .Cmp:
        emit_cmp(e, instr)
    case .Trunc, .Zext, .Sext, .F_Trunc, .F_Ext, .S_To_F, .U_To_F, .F_To_S, .F_To_U, .Ptr_To_Int, .Int_To_Ptr, .Ptr_Cast:
        emit_conv(e, instr)
    case .Load:
        if is_mem_type(instr.type) {
            emit_memcpy(e, fmt.tprintf("%%r%d", instr.dst), addr_text(e, instr.args[0]), instr.type)
            break
        }
        fmt.sbprintf(&e.b, "    %%r%d = load ", instr.dst)
        write_type(e, instr.type)
        strings.write_string(&e.b, ", ptr ")
        write_addr(e, instr.args[0])
        fmt.sbprintf(&e.b, ", align %d", max(instr.type.align, 1))
        write_dbg_end(e)
    case .Store:
        if is_mem_type(instr.type) {
            emit_copy_value(e, addr_text(e, instr.args[0]), instr.args[1], instr.type)
            break
        }
        strings.write_string(&e.b, "    store ")
        write_type(e, instr.type)
        strings.write_byte(&e.b, ' ')
        write_value(e, instr.args[1], instr.type)
        strings.write_string(&e.b, ", ptr ")
        write_addr(e, instr.args[0])
        fmt.sbprintf(&e.b, ", align %d", max(instr.type.align, 1))
        write_dbg_end(e)
    case .Atomic_Load, .Atomic_Store, .Atomic_RMW, .Atomic_Cmpxchg:
        emit_atomic(e, instr)
    case .Fence:
        fmt.sbprintf(&e.b, "    fence %s%s", instr.index == 1 ? "syncscope(\"singlethread\") " : "", llvm_order(instr.order))
        write_dbg_end(e)
    case .Cpu_Relax:
        strings.write_string(&e.b, "    call void @llvm.x86.sse2.pause()")
        write_dbg_end(e)
    case .Field_Addr:
        base := address_pointee(e, instr.args[0])
        if base.kind == .Struct && base.fields[instr.index].bit_size > 0 {
            // The storage unit of a #bits field is in the padding bytes.
            fmt.sbprintf(&e.b, "    %%r%d = getelementptr i8, ptr ", instr.dst)
            write_addr(e, instr.args[0])
            fmt.sbprintf(&e.b, ", i64 %d", base.fields[instr.index].offset)
            write_dbg_end(e)
            break
        }
        if base.kind == .Union {
            fmt.sbprintf(&e.b, "    %%r%d = getelementptr i8, ptr ", instr.dst)
            write_addr(e, instr.args[0])
            strings.write_string(&e.b, ", i64 0")
            write_dbg_end(e)
            break
        }
        fmt.sbprintf(&e.b, "    %%r%d = getelementptr ", instr.dst)
        write_type(e, base)
        strings.write_string(&e.b, ", ptr ")
        write_addr(e, instr.args[0])
        if base.kind == .Struct {
            entry := e.structs[e.struct_map[base]]
            fmt.sbprintf(&e.b, ", i32 0, i32 %d", entry.field_indices[instr.index])
        } else {
            fmt.sbprintf(&e.b, ", i32 0, i32 %d", instr.index)
        }
        write_dbg_end(e)
    case .Index_Addr:
        fmt.sbprintf(&e.b, "    %%r%d = getelementptr ", instr.dst)
        write_type(e, instr.type)
        strings.write_string(&e.b, ", ptr ")
        write_addr(e, instr.args[0])
        strings.write_string(&e.b, ", i64 ")
        write_value(e, instr.args[1], types.t_s64)
        write_dbg_end(e)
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
    case .Array_Reserve:
        elem_size := types.underlying(instr.type).elem.size
        strings.write_string(&e.b, "    call void @__seam_array_reserve(ptr ")
        write_addr(e, instr.args[0])
        strings.write_string(&e.b, ", i64 ")
        write_value(e, instr.args[1], types.t_s64)
        fmt.sbprintf(&e.b, ", i64 %d)", elem_size)
        write_dbg_end(e)
    case .Array_Free:
        strings.write_string(&e.b, "    call void @__seam_array_free(ptr ")
        write_addr(e, instr.args[0])
        strings.write_byte(&e.b, ')')
        write_dbg_end(e)
    case .Print:
        emit_print(e, instr)
    case .Br:
        fmt.sbprintf(&e.b, "    br label %%b%d", instr.then_block)
        write_dbg_end(e)
    case .Br_If:
        emit_br_if(e, instr)
    case .Ret:
        emit_ret(e, instr)
    case .Unreachable:
        strings.write_string(&e.b, "    unreachable")
        write_dbg_end(e)
    }
}

@(private = "file")
llvm_order :: proc(order: ir.Memory_Order) -> string {
    switch order {
    case .Relaxed:
        return "monotonic"
    case .Acquire:
        return "acquire"
    case .Release:
        return "release"
    case .Acq_Rel:
        return "acq_rel"
    case .Seq_Cst:
        return "seq_cst"
    }
    return ""
}

@(private = "file")
emit_atomic :: proc(e: ^Emitter, instr: ir.Instr) {
    t     := instr.op == .Atomic_Cmpxchg ? instr.type.results[0] : instr.type
    base  := int_base(t)
    align := max(t.size, 1)
    order := llvm_order(instr.order)
    #partial switch instr.op {
    case .Atomic_Load:
        fmt.sbprintf(&e.b, "    %%r%d = load atomic ", instr.dst)
        write_type(e, t)
        strings.write_string(&e.b, ", ptr ")
        write_addr(e, instr.args[0])
        fmt.sbprintf(&e.b, " %s, align %d", order, align)
        write_dbg_end(e)
    case .Atomic_Store:
        strings.write_string(&e.b, "    store atomic ")
        write_type(e, t)
        strings.write_byte(&e.b, ' ')
        write_value(e, instr.args[1], t)
        strings.write_string(&e.b, ", ptr ")
        write_addr(e, instr.args[0])
        fmt.sbprintf(&e.b, " %s, align %d", order, align)
        write_dbg_end(e)
    case .Atomic_RMW:
        emit_atomic_rmw(e, instr, t, base, order, align)
    case .Atomic_Cmpxchg:
        // cmpxchg works on integers and pointers: a float compares and stores its bits.
        is_float := base.kind == .Float
        int_t    := base.size == 4 ? "i32" : "i64"
        expected := emit_float_bits(e, instr.args[1], t, is_float)
        desired  := emit_float_bits(e, instr.args[2], t, is_float)
        pair     := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = cmpxchg %sptr ", pair, instr.index & ir.CMPXCHG_WEAK != 0 ? "weak " : "")
        write_addr(e, instr.args[0])
        vt := is_float ? int_t : type_text(e, t)
        fmt.sbprintf(&e.b, ", %s %s, %s %s %s %s, align %d", vt, expected, vt, desired, order, llvm_order(ir.Memory_Order(instr.index & 0xFF)), align)
        write_dbg_end(e)
        pair_type := strings.concatenate({"{ ", vt, ", i1 }"}, context.temp_allocator)
        old       := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = extractvalue %s %%t%d, 0", old, pair_type, pair)
        write_dbg_end(e)
        if is_float {
            bits := old
            old = next_tmp(e)
            fmt.sbprintf(&e.b, "    %%t%d = bitcast %s %%t%d to ", old, vt, bits)
            write_type(e, t)
            write_dbg_end(e)
        }
        ok := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = extractvalue %s %%t%d, 1", ok, pair_type, pair)
        write_dbg_end(e)
        ok8 := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = zext i1 %%t%d to i8", ok8, ok)
        write_dbg_end(e)
        dst    := fmt.tprintf("%%r%d", instr.dst)
        old_at := emit_elem_ptr(e, dst, instr.type, 0)
        ok_at  := emit_elem_ptr(e, dst, instr.type, 1)
        strings.write_string(&e.b, "    store ")
        write_type(e, t)
        fmt.sbprintf(&e.b, " %%t%d, ptr %s", old, old_at)
        write_dbg_end(e)
        fmt.sbprintf(&e.b, "    store i8 %%t%d, ptr %s", ok8, ok_at)
        write_dbg_end(e)
    case:
        unreachable()
    }
}

// The operand as text; a float operand becomes an integer of its size when as_bits is set.
@(private = "file")
emit_float_bits :: proc(e: ^Emitter, val: ir.Value, t: ^types.Type, as_bits: bool) -> string {
    if !as_bits {
        return value_text(e, val, t)
    }
    tmp := next_tmp(e)
    fmt.sbprintf(&e.b, "    %%t%d = bitcast ", tmp)
    write_type(e, t)
    strings.write_byte(&e.b, ' ')
    write_value(e, val, t)
    fmt.sbprintf(&e.b, " to %s", t.size == 4 ? "i32" : "i64")
    write_dbg_end(e)
    return fmt.tprintf("%%t%d", tmp)
}

// The text that write_value writes for val.
@(private = "file")
value_text :: proc(e: ^Emitter, val: ir.Value, t: ^types.Type) -> string {
    saved := e.b
    e.b = strings.builder_make(context.temp_allocator)
    write_value(e, val, t)
    text := strings.to_string(e.b)
    e.b = saved
    return text
}

// The text that write_type writes for t.
@(private = "file")
type_text :: proc(e: ^Emitter, t: ^types.Type) -> string {
    saved := e.b
    e.b = strings.builder_make(context.temp_allocator)
    write_type(e, t)
    text := strings.to_string(e.b)
    e.b = saved
    return text
}

@(private = "file")
emit_atomic_rmw :: proc(e: ^Emitter, instr: ir.Instr, t, base: ^types.Type, order: string, align: int) {
    aop := ir.Atomic_Op(instr.index)
    if base.kind == .Pointer && aop != .Xchg {
        // Pointer arithmetic and compares run on the address as i64.
        operand: string
        if aop == .Add || aop == .Sub {
            operand = value_text(e, instr.args[1], types.t_s64)
        } else {
            tmp := next_tmp(e)
            fmt.sbprintf(&e.b, "    %%t%d = ptrtoint ptr ", tmp)
            write_value(e, instr.args[1], t)
            strings.write_string(&e.b, " to i64")
            write_dbg_end(e)
            operand = fmt.tprintf("%%t%d", tmp)
        }
        name: string
        #partial switch aop {
        case .Add:
            name = "add"
        case .Sub:
            name = "sub"
        case .Min:
            name = "umin"
        case .Max:
            name = "umax"
        }
        old := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = atomicrmw %s ptr ", old, name)
        write_addr(e, instr.args[0])
        fmt.sbprintf(&e.b, ", i64 %s %s, align %d", operand, order, align)
        write_dbg_end(e)
        fmt.sbprintf(&e.b, "    %%r%d = inttoptr i64 %%t%d to ptr", instr.dst, old)
        write_dbg_end(e)
        return
    }
    float := base.kind == .Float
    name: string
    switch aop {
    case .Xchg:
        name = "xchg"
    case .Add:
        name = float ? "fadd" : "add"
    case .Sub:
        name = float ? "fsub" : "sub"
    case .And:
        name = "and"
    case .Or:
        name = "or"
    case .Xor:
        name = "xor"
    case .Nand:
        name = "nand"
    case .Min:
        name = float ? "fmin" : base.signed ? "min" : "umin"
    case .Max:
        name = float ? "fmax" : base.signed ? "max" : "umax"
    case .Inc_Wrap:
        name = "uinc_wrap"
    case .Dec_Wrap:
        name = "udec_wrap"
    }
    fmt.sbprintf(&e.b, "    %%r%d = atomicrmw %s ptr ", instr.dst, name)
    write_addr(e, instr.args[0])
    strings.write_string(&e.b, ", ")
    write_type(e, t)
    strings.write_byte(&e.b, ' ')
    write_value(e, instr.args[1], t)
    fmt.sbprintf(&e.b, " %s, align %d", order, align)
    write_dbg_end(e)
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
    base  := int_base(instr.type)
    float := base.kind == .Float
    op: string
    #partial switch instr.op {
    case .Add:
        op = float ? "fadd" : "add"
    case .Sub:
        op = float ? "fsub" : "sub"
    case .Mul:
        op = float ? "fmul" : "mul"
    case .Div_F:
        op = "fdiv"
    case .And:
        op = "and"
    case .Or:
        op = "or"
    case .Xor:
        op = "xor"
    }
    fmt.sbprintf(&e.b, "    %%r%d = %s ", instr.dst, op)
    write_type(e, instr.type)
    strings.write_byte(&e.b, ' ')
    write_value(e, instr.args[0], instr.type)
    strings.write_string(&e.b, ", ")
    write_value(e, instr.args[1], instr.type)
    write_dbg_end(e)
}

@(private = "file")
trap_location :: proc(e: ^Emitter, span: source.Span) -> (file_ptr: string, line: int, col: int) {
    f := e.p != nil && e.p.file != nil ? e.p.file : e.m.file
    if f == nil {
        return "null", 0, 0
    }
    lc  := source.line_col(f, span.lo)
    idx := e.file_index[f]
    sym := idx == 0 ? "@.seam.file" : fmt.tprintf("@.seam.file.%d", idx)
    return sym, lc.line, lc.col
}

// Emits integer division or remainder. Traps on division by zero in all builds,
// and wraps signed min / -1 to min (and min % -1 to 0) without LLVM UB.
@(private = "file")
emit_div_rem :: proc(e: ^Emitter, instr: ir.Instr) {
    base      := int_base(instr.type)
    is_signed := instr.op == .Div_S || instr.op == .Rem_S
    op: string
    #partial switch instr.op {
    case .Div_S:
        op = "sdiv"
    case .Div_U:
        op = "udiv"
    case .Rem_S:
        op = "srem"
    case .Rem_U:
        op = "urem"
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

    if need_zero_check {
        t_zero := next_tmp(e)
        lbl    := next_tmp(e)
        strings.write_string(&e.b, "    %t")
        fmt.sbprintf(&e.b, "%d = icmp eq ", t_zero)
        write_type(e, instr.type)
        strings.write_byte(&e.b, ' ')
        write_value(e, instr.args[1], instr.type)
        strings.write_string(&e.b, ", 0")
        write_dbg_end(e)

        fmt.sbprintf(&e.b, "    br i1 %%t%d, label %%trap.%d, label %%ok.%d", t_zero, lbl, lbl)
        write_prof(e, .Unlikely)
        write_dbg_end(e)

        file_ptr, line, col := trap_location(e, instr.span)
        fmt.sbprintf(&e.b, "trap.%d:\n", lbl)
        fmt.sbprintf(&e.b, "    call void @__seam_trap_div_zero(ptr %s, i64 %d, i64 %d)", file_ptr, line, col)
        write_dbg_end(e)
        strings.write_string(&e.b, "    unreachable")
        write_dbg_end(e)

        fmt.sbprintf(&e.b, "ok.%d:\n", lbl)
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
        t_min := next_tmp(e)
        t_m1  := next_tmp(e)
        t_ovf := next_tmp(e)
        t_div := next_tmp(e)

        fmt.sbprintf(&e.b, "    %%t%d = icmp eq ", t_min)
        write_type(e, instr.type)
        strings.write_byte(&e.b, ' ')
        write_value(e, instr.args[0], instr.type)
        fmt.sbprintf(&e.b, ", %d", min_val)
        write_dbg_end(e)

        fmt.sbprintf(&e.b, "    %%t%d = icmp eq ", t_m1)
        write_type(e, instr.type)
        strings.write_byte(&e.b, ' ')
        write_value(e, instr.args[1], instr.type)
        strings.write_string(&e.b, ", -1")
        write_dbg_end(e)

        fmt.sbprintf(&e.b, "    %%t%d = and i1 %%t%d, %%t%d", t_ovf, t_min, t_m1)
        write_dbg_end(e)

        // Replace -1 with 1 on min / -1 so sdiv yields min and srem yields 0 without UB.
        fmt.sbprintf(&e.b, "    %%t%d = select i1 %%t%d, ", t_div, t_ovf)
        write_type(e, instr.type)
        strings.write_string(&e.b, " 1, ")
        write_type(e, instr.type)
        strings.write_byte(&e.b, ' ')
        write_value(e, instr.args[1], instr.type)
        write_dbg_end(e)

        fmt.sbprintf(&e.b, "    %%r%d = %s ", instr.dst, op)
        write_type(e, instr.type)
        strings.write_byte(&e.b, ' ')
        write_value(e, instr.args[0], instr.type)
        fmt.sbprintf(&e.b, ", %%t%d", t_div)
        write_dbg_end(e)
        return
    }

    fmt.sbprintf(&e.b, "    %%r%d = %s ", instr.dst, op)
    write_type(e, instr.type)
    strings.write_byte(&e.b, ' ')
    write_value(e, instr.args[0], instr.type)
    strings.write_string(&e.b, ", ")
    write_value(e, instr.args[1], instr.type)
    write_dbg_end(e)
}

// Emits an array/slice/string bounds check trap in debug builds. Omitted in release builds.
@(private = "file")
emit_bounds_check :: proc(e: ^Emitter, instr: ir.Instr) {
    if e.opts.release {
        return
    }
    t_lt  := next_tmp(e)
    t_ge  := next_tmp(e)
    t_bad := next_tmp(e)
    lbl   := next_tmp(e)

    fmt.sbprintf(&e.b, "    %%t%d = icmp slt i64 ", t_lt)
    write_value(e, instr.args[0], types.t_s64)
    strings.write_string(&e.b, ", 0")
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "    %%t%d = icmp sge i64 ", t_ge)
    write_value(e, instr.args[0], types.t_s64)
    strings.write_string(&e.b, ", ")
    write_value(e, instr.args[1], types.t_s64)
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "    %%t%d = or i1 %%t%d, %%t%d", t_bad, t_lt, t_ge)
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "    br i1 %%t%d, label %%trap.%d, label %%ok.%d", t_bad, lbl, lbl)
    write_prof(e, .Unlikely)
    write_dbg_end(e)

    file_ptr, line, col := trap_location(e, instr.span)
    fmt.sbprintf(&e.b, "trap.%d:\n", lbl)
    fmt.sbprintf(&e.b, "    call void @__seam_trap_bounds(ptr %s, i64 %d, i64 %d, i64 ", file_ptr, line, col)
    write_value(e, instr.args[0], types.t_s64)
    strings.write_string(&e.b, ", i64 ")
    write_value(e, instr.args[1], types.t_s64)
    strings.write_byte(&e.b, ')')
    write_dbg_end(e)
    strings.write_string(&e.b, "    unreachable")
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "ok.%d:\n", lbl)
}

// Emits a slice bounds check trap in debug builds. Omitted in release builds.
@(private = "file")
emit_slice_bounds_check :: proc(e: ^Emitter, instr: ir.Instr) {
    if e.opts.release {
        return
    }
    inclusive := instr.index != 0
    has_count := len(instr.args) == 3

    t_lt0 := next_tmp(e)
    t_gt  := next_tmp(e)
    t_b1  := next_tmp(e)
    t_bad := t_b1
    lbl   := next_tmp(e)

    fmt.sbprintf(&e.b, "    %%t%d = icmp slt i64 ", t_lt0)
    write_value(e, instr.args[0], types.t_s64)
    strings.write_string(&e.b, ", 0")
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "    %%t%d = icmp sgt i64 ", t_gt)
    write_value(e, instr.args[0], types.t_s64)
    strings.write_string(&e.b, ", ")
    write_value(e, instr.args[1], types.t_s64)
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "    %%t%d = or i1 %%t%d, %%t%d", t_b1, t_lt0, t_gt)
    write_dbg_end(e)

    if has_count {
        t_hi := next_tmp(e)
        t_bad = next_tmp(e)
        pred := inclusive ? "sge" : "sgt"
        fmt.sbprintf(&e.b, "    %%t%d = icmp %s i64 ", t_hi, pred)
        write_value(e, instr.args[1], types.t_s64)
        strings.write_string(&e.b, ", ")
        write_value(e, instr.args[2], types.t_s64)
        write_dbg_end(e)

        fmt.sbprintf(&e.b, "    %%t%d = or i1 %%t%d, %%t%d", t_bad, t_b1, t_hi)
        write_dbg_end(e)
    }

    fmt.sbprintf(&e.b, "    br i1 %%t%d, label %%trap.%d, label %%ok.%d", t_bad, lbl, lbl)
    write_prof(e, .Unlikely)
    write_dbg_end(e)

    file_ptr, line, col := trap_location(e, instr.span)
    fmt.sbprintf(&e.b, "trap.%d:\n", lbl)
    fmt.sbprintf(&e.b, "    call void @__seam_trap_slice_bounds(ptr %s, i64 %d, i64 %d, i64 ", file_ptr, line, col)
    write_value(e, instr.args[0], types.t_s64)
    strings.write_string(&e.b, ", i64 ")
    write_value(e, instr.args[1], types.t_s64)
    strings.write_string(&e.b, ", i64 ")
    if has_count {
        write_value(e, instr.args[2], types.t_s64)
    } else {
        strings.write_string(&e.b, "-1")
    }
    fmt.sbprintf(&e.b, ", i64 %d)", inclusive ? 1 : 0)
    write_dbg_end(e)
    strings.write_string(&e.b, "    unreachable")
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "ok.%d:\n", lbl)
}

// Emits a shift count trap in debug builds. Omitted in release builds.
@(private = "file")
emit_shift_check :: proc(e: ^Emitter, instr: ir.Instr) {
    if e.opts.release {
        return
    }
    base  := int_base(instr.type)
    t_bad := next_tmp(e)
    lbl   := next_tmp(e)

    // Unsigned compare catches both negative signed counts and counts >= bits,
    // because bits <= 64 < 128 fits as a positive value in every integer width.
    fmt.sbprintf(&e.b, "    %%t%d = icmp uge ", t_bad)
    write_type(e, instr.type)
    strings.write_byte(&e.b, ' ')
    write_value(e, instr.args[0], instr.type)
    fmt.sbprintf(&e.b, ", %d", instr.index)
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "    br i1 %%t%d, label %%trap.%d, label %%ok.%d", t_bad, lbl, lbl)
    write_prof(e, .Unlikely)
    write_dbg_end(e)

    file_ptr, line, col := trap_location(e, instr.span)
    fmt.sbprintf(&e.b, "trap.%d:\n", lbl)
    w64 := emit_widen_to_i64(e, instr.args[0], base, base.signed)
    fn  := base.signed ? "@__seam_trap_shift_s64" : "@__seam_trap_shift_u64"
    fmt.sbprintf(&e.b, "    call void %s(ptr %s, i64 %d, i64 %d, i64 %s, i64 %d)", fn, file_ptr, line, col, w64, instr.index)
    write_dbg_end(e)
    strings.write_string(&e.b, "    unreachable")
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "ok.%d:\n", lbl)
}

@(private = "file")
emit_assert_check :: proc(e: ^Emitter, instr: ir.Instr) {
    t_fail := next_tmp(e)
    lbl    := next_tmp(e)

    fmt.sbprintf(&e.b, "    %%t%d = icmp eq i8 ", t_fail)
    write_value(e, instr.args[0], types.t_bool)
    strings.write_string(&e.b, ", 0")
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "    br i1 %%t%d, label %%trap.%d, label %%ok.%d", t_fail, lbl, lbl)
    write_prof(e, .Unlikely)
    write_dbg_end(e)

    file_ptr, line, col := trap_location(e, instr.span)
    fmt.sbprintf(&e.b, "trap.%d:\n", lbl)
    mp, ml := "null", "0"
    if len(instr.args) == 2 {
        mp, ml = emit_string_parts(e, instr.args[1])
    }
    fmt.sbprintf(&e.b, "    call void @__seam_trap_assert(ptr %s, i64 %d, i64 %d, ptr %s, i64 %s)", file_ptr, line, col, mp, ml)
    write_dbg_end(e)
    strings.write_string(&e.b, "    unreachable")
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "ok.%d:\n", lbl)
}

// Emits shl/ashr/lshr with the shift count masked to 0..<bits so LLVM never produces poison.
@(private = "file")
emit_shift :: proc(e: ^Emitter, instr: ir.Instr) {
    base := int_base(instr.type)
    bits := base.size * 8
    mask := bits - 1
    op: string
    #partial switch instr.op {
    case .Shl:
        op = "shl"
    case .Shr_S:
        op = "ashr"
    case .Shr_U:
        op = "lshr"
    }

    if ci, is_const := instr.args[1].(ir.Const_Int); is_const {
        masked := u64(ci.value) & u64(mask)
        fmt.sbprintf(&e.b, "    %%r%d = %s ", instr.dst, op)
        write_type(e, instr.type)
        strings.write_byte(&e.b, ' ')
        write_value(e, instr.args[0], instr.type)
        fmt.sbprintf(&e.b, ", %d", masked)
        write_dbg_end(e)
        return
    }

    t_masked := next_tmp(e)
    fmt.sbprintf(&e.b, "    %%t%d = and ", t_masked)
    write_type(e, instr.type)
    strings.write_byte(&e.b, ' ')
    write_value(e, instr.args[1], instr.type)
    fmt.sbprintf(&e.b, ", %d", mask)
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "    %%r%d = %s ", instr.dst, op)
    write_type(e, instr.type)
    strings.write_byte(&e.b, ' ')
    write_value(e, instr.args[0], instr.type)
    fmt.sbprintf(&e.b, ", %%t%d", t_masked)
    write_dbg_end(e)
}

@(private = "file")
emit_string_parts :: proc(e: ^Emitter, arg: ir.Value) -> (ptr_s, len_s: string) {
    #partial switch x in arg {
    case ir.String_Ref:
        s := e.m.strings[x]
        if len(s) == 0 {
            return "null", "0"
        }
        return fmt.tprintf("@.str.%d", x), fmt.tprintf("%d", len(s))
    case ir.Zero:
        return "null", "0"
    case ir.Reg:
        t_ptr := next_tmp(e)
        t_len := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = load ptr, ptr %%r%d", t_ptr, x)
        write_dbg_end(e)
        fmt.sbprintf(&e.b, "    %%t%d.p = getelementptr i8, ptr %%r%d, i64 8", t_len, x)
        write_dbg_end(e)
        fmt.sbprintf(&e.b, "    %%t%d = load i64, ptr %%t%d.p", t_len, t_len)
        write_dbg_end(e)
        return fmt.tprintf("%%t%d", t_ptr), fmt.tprintf("%%t%d", t_len)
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
            fmt.sbprintf(&e.b, "    %%r%d = call i8 @__seam_str_eq(ptr %s, i64 %s, ptr %s, i64 %s)", instr.dst, ap, al, bp, bl)
            write_dbg_end(e)
            return
        case .Ne:
            t_eq := next_tmp(e)
            fmt.sbprintf(&e.b, "    %%t%d = call i8 @__seam_str_eq(ptr %s, i64 %s, ptr %s, i64 %s)", t_eq, ap, al, bp, bl)
            write_dbg_end(e)
            fmt.sbprintf(&e.b, "    %%r%d = xor i8 %%t%d, 1", instr.dst, t_eq)
            write_dbg_end(e)
            return
        }
        t_cmp := next_tmp(e)
        t_res := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = call i32 @__seam_str_cmp(ptr %s, i64 %s, ptr %s, i64 %s)", t_cmp, ap, al, bp, bl)
        write_dbg_end(e)
        pred: string
        #partial switch instr.cmp {
        case .Lt_U:
            pred = "slt"
        case .Le_U:
            pred = "sle"
        case .Gt_U:
            pred = "sgt"
        case .Ge_U:
            pred = "sge"
        }
        fmt.sbprintf(&e.b, "    %%t%d = icmp %s i32 %%t%d, 0", t_res, pred, t_cmp)
        write_dbg_end(e)
        fmt.sbprintf(&e.b, "    %%r%d = zext i1 %%t%d to i8", instr.dst, t_res)
        write_dbg_end(e)
        return
    }
    tmp := next_tmp(e)
    if base.kind == .Float {
        pred: string
        #partial switch instr.cmp {
        case .Eq:
            pred = "oeq"
        case .Ne:
            pred = "une"
        case .Lt_F:
            pred = "olt"
        case .Le_F:
            pred = "ole"
        case .Gt_F:
            pred = "ogt"
        case .Ge_F:
            pred = "oge"
        }
        fmt.sbprintf(&e.b, "    %%t%d = fcmp %s ", tmp, pred)
    } else {
        pred: string
        #partial switch instr.cmp {
        case .Eq:
            pred = "eq"
        case .Ne:
            pred = "ne"
        case .Lt_S:
            pred = "slt"
        case .Le_S:
            pred = "sle"
        case .Gt_S:
            pred = "sgt"
        case .Ge_S:
            pred = "sge"
        case .Lt_U:
            pred = "ult"
        case .Le_U:
            pred = "ule"
        case .Gt_U:
            pred = "ugt"
        case .Ge_U:
            pred = "uge"
        }
        fmt.sbprintf(&e.b, "    %%t%d = icmp %s ", tmp, pred)
    }
    write_type(e, instr.type)
    strings.write_byte(&e.b, ' ')
    write_value(e, instr.args[0], instr.type)
    strings.write_string(&e.b, ", ")
    write_value(e, instr.args[1], instr.type)
    write_dbg_end(e)

    fmt.sbprintf(&e.b, "    %%r%d = zext i1 %%t%d to i8", instr.dst, tmp)
    write_dbg_end(e)
}

@(private = "file")
emit_conv :: proc(e: ^Emitter, instr: ir.Instr) {
    arg := instr.args[0]
    if instr.op == .Ptr_Cast {
        fmt.sbprintf(&e.b, "    %%r%d = bitcast ptr ", instr.dst)
        write_addr(e, arg)
        strings.write_string(&e.b, " to ptr")
        write_dbg_end(e)
        return
    }
    if instr.op == .Ptr_To_Int {
        fmt.sbprintf(&e.b, "    %%r%d = ptrtoint ptr ", instr.dst)
        write_addr(e, arg)
        strings.write_string(&e.b, " to ")
        write_type(e, instr.type)
        write_dbg_end(e)
        return
    }

    // Constant integer operand to trunc/zext/sext has no source register width;
    // fold into a width-matched identity add.
    if _, is_ci := arg.(ir.Const_Int); is_ci && (instr.op == .Trunc || instr.op == .Zext || instr.op == .Sext) {
        fmt.sbprintf(&e.b, "    %%r%d = add ", instr.dst)
        write_type(e, instr.type)
        strings.write_string(&e.b, " 0, ")
        write_value(e, arg, instr.type)
        write_dbg_end(e)
        return
    }

    from := conv_source_type(e, instr)
    op: string
    #partial switch instr.op {
    case .Trunc:
        op = "trunc"
    case .Zext:
        op = "zext"
    case .Sext:
        op = "sext"
    case .F_Trunc:
        op = "fptrunc"
    case .F_Ext:
        op = "fpext"
    case .S_To_F:
        op = "sitofp"
    case .U_To_F:
        op = "uitofp"
    case .F_To_S:
        op = "fptosi"
    case .F_To_U:
        op = "fptoui"
    case .Int_To_Ptr:
        op = "inttoptr"
    }
    fmt.sbprintf(&e.b, "    %%r%d = %s ", instr.dst, op)
    write_type(e, from)
    strings.write_byte(&e.b, ' ')
    write_value(e, arg, from)
    strings.write_string(&e.b, " to ")
    write_type(e, instr.type)
    write_dbg_end(e)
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
    args     := instr.args[1:]
    ret_kind := Abi_Kind.Direct
    if len(callee_type.results) == 1 {
        ret_kind = abi.ret.kind
    }

    // Copies for C parameters that do not pass directly: the ids of the %t part loads or of the %abi copy.
    ids  := make([][2]int, len(callee_type.params), context.temp_allocator)
    sret := -1
    if ret_kind == .Indirect {
        sret = abi_temp(e, callee_type.results[0])
    }
    for t, i in callee_type.params {
        #partial switch abi.params[i].kind {
        case .Coerce:
            ids[i] = emit_load_parts(e, args[i], t, abi.params[i])
        case .Indirect:
            ids[i][0] = abi_temp(e, t)
            emit_store_to_abi(e, args[i], t, fmt.tprintf("%%abi.%d", ids[i][0]))
        }
    }

    res := -1
    strings.write_string(&e.b, "    ")
    if instr.dst != ir.NO_REG {
        switch ret_kind {
        case .Direct:
            if is_mem_type(instr.type) {
                res = next_tmp(e)
                fmt.sbprintf(&e.b, "%%t%d = ", res)
            } else {
                fmt.sbprintf(&e.b, "%%r%d = ", instr.dst)
            }
        case .Coerce:
            res = next_tmp(e)
            fmt.sbprintf(&e.b, "%%t%d = ", res)
        case .Indirect, .Ignore:
        }
    }
    strings.write_string(&e.b, "call ")
    write_abi_return_type(e, callee_type, abi)
    if callee_type.c_variadic {
        // A varargs call names the function type.
        strings.write_string(&e.b, " (")
        write_abi_params(e, callee_type, abi, names = false)
        strings.write_byte(&e.b, ')')
    }
    strings.write_byte(&e.b, ' ')
    write_value(e, instr.args[0], callee_type)
    strings.write_byte(&e.b, '(')
    n := 0
    if sret >= 0 {
        strings.write_string(&e.b, "ptr sret(")
        write_type(e, callee_type.results[0])
        fmt.sbprintf(&e.b, ") align %d %%abi.%d", abi.ret.align, sret)
        n += 1
    }
    for arg, i in args {
        // The arguments after the parameters are C varargs.
        pt := i < len(callee_type.params) ? callee_type.params[i] : value_type(e, arg)
        a  := Abi_Arg{kind = .Direct}
        if i < len(callee_type.params) {
            a = abi.params[i]
        }
        if a.kind == .Ignore {
            continue
        }
        if n > 0 {
            strings.write_string(&e.b, ", ")
        }
        n += 1
        switch a.kind {
        case .Direct, .Ignore:
            write_type(e, pt)
            if a.ext != "" {
                fmt.sbprintf(&e.b, " %s", a.ext)
            }
            strings.write_byte(&e.b, ' ')
            write_value(e, arg, pt)
        case .Coerce:
            fmt.sbprintf(&e.b, "%s %%t%d", a.parts[0], ids[i][0])
            if a.count == 2 {
                fmt.sbprintf(&e.b, ", %s %%t%d", a.parts[1], ids[i][1])
            }
        case .Indirect:
            if a.byval {
                strings.write_string(&e.b, "ptr byval(")
                write_type(e, pt)
                fmt.sbprintf(&e.b, ") align %d %%abi.%d", a.align, ids[i][0])
            } else {
                fmt.sbprintf(&e.b, "ptr %%abi.%d", ids[i][0])
            }
        }
    }
    strings.write_byte(&e.b, ')')
    write_dbg_end(e)

    if instr.dst == ir.NO_REG {
        return
    }
    #partial switch ret_kind {
    case .Direct:
        if res >= 0 {
            // More than one result: an LLVM struct of the Seam types.
            fmt.sbprintf(&e.b, "    store %s %%t%d, ptr %%r%d", type_text(e, instr.type), res, instr.dst)
            write_dbg_end(e)
        }
    case .Coerce:
        tmp := abi_temp(e, instr.type)
        fmt.sbprintf(&e.b, "    store %s %%t%d, ptr %%abi.%d", abi.ret.coerce, res, tmp)
        write_dbg_end(e)
        emit_memcpy(e, fmt.tprintf("%%r%d", instr.dst), fmt.tprintf("%%abi.%d", tmp), instr.type)
    case .Indirect:
        emit_memcpy(e, fmt.tprintf("%%r%d", instr.dst), fmt.tprintf("%%abi.%d", sret), instr.type)
    }
}

// Stores a Seam value to a C argument copy.
@(private = "file")
emit_store_to_abi :: proc(e: ^Emitter, v: ir.Value, t: ^types.Type, ptr: string) {
    emit_store_value(e, ptr, v, t)
}

// The parameters of a Seam procedure definition: the by-reference result addresses, the parameters
// (a Coerce parameter as its parts %abi.pN.K) and the context.
@(private = "file")
write_seam_params :: proc(e: ^Emitter, pt: ^types.Type, abi: ^Seam_Abi) {
    n := 0
    sep :: proc(e: ^Emitter, n: ^int) {
        if n^ > 0 {
            strings.write_string(&e.b, ", ")
        }
        n^ += 1
    }
    has_ctx := ir.has_context_param(e.m, pt)
    r       := len(pt.params) + (has_ctx ? 1 : 0)
    for _, i in pt.results {
        if ir.result_by_ref(pt, i) {
            sep(e, &n)
            fmt.sbprintf(&e.b, "ptr noalias %%r%d", r)
            r += 1
        }
    }
    for t, i in pt.params {
        a := abi.params[i]
        if a.kind == .Coerce {
            for part, k in a.parts[:a.count] {
                sep(e, &n)
                fmt.sbprintf(&e.b, "%s %%abi.p%d.%d", part, i, k)
            }
            continue
        }
        if a.kind == .Ignore {
            continue
        }
        sep(e, &n)
        if ir.param_by_ref(pt, i) {
            strings.write_string(&e.b, "ptr readonly")
        } else {
            write_type(e, t)
        }
        fmt.sbprintf(&e.b, " %%r%d", i)
    }
    if has_ctx {
        sep(e, &n)
        // The context is in the dedicated swiftself register (r13 on x86-64).
        fmt.sbprintf(&e.b, "ptr swiftself %%r%d", len(pt.params))
    }
}

// Entry block code of a Seam procedure: makes the parameter registers from the parts.
@(private = "file")
emit_seam_param_entry :: proc(e: ^Emitter, p: ^ir.Proc, abi: ^Seam_Abi) {
    for t, i in p.type.params {
        a := abi.params[i]
        if a.kind == .Direct {
            continue
        }
        // An aggregate parameter register is the address of the value.
        fmt.sbprintf(&e.b, "    %%r%d = alloca ", i)
        write_mem_alloca_type(e, t)
        for part, k in a.parts[:a.count] {
            if k == 0 {
                fmt.sbprintf(&e.b, "    store %s %%abi.p%d.0, ptr %%r%d\n", part, i, i)
            } else {
                fmt.sbprintf(&e.b, "    %%abi.p%d.g = getelementptr i8, ptr %%r%d, i64 8\n", i, i)
                fmt.sbprintf(&e.b, "    store %s %%abi.p%d.1, ptr %%abi.p%d.g\n", part, i, i)
            }
        }
    }
}

// Loads the parts of the aggregate value v of type t: the ids of the %t registers.
@(private = "file")
emit_load_parts :: proc(e: ^Emitter, v: ir.Value, t: ^types.Type, a: Abi_Arg) -> (ids: [2]int) {
    base  := value_ptr(e, v, t)
    align := min(max(t.align, 1), 8)
    for k in 0 ..< a.count {
        ptr := base
        if k > 0 {
            gep := next_tmp(e)
            fmt.sbprintf(&e.b, "    %%t%d = getelementptr i8, ptr %s, i64 8", gep, base)
            write_dbg_end(e)
            ptr = fmt.tprintf("%%t%d", gep)
        }
        ids[k] = next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = load %s, ptr %s, align %d", ids[k], a.parts[k], ptr, align)
        write_dbg_end(e)
    }
    return
}

@(private = "file")
emit_seam_call :: proc(e: ^Emitter, instr: ir.Instr, pt: ^types.Type) {
    abi   := proc_seam_abi(e, pt)
    args  := instr.args[1:]
    n_ref := ir.by_ref_result_count(pt)
    parts := make([][2]int, len(pt.params), context.temp_allocator)
    for t, i in pt.params {
        if abi.params[i].kind == .Coerce {
            parts[i] = emit_load_parts(e, args[i], t, abi.params[i])
        }
    }

    values := ir.value_results(pt)
    // One Direct result is the call itself.
    direct := len(values) == 1 && abi.results[0].kind == .Direct
    res    := -1
    strings.write_string(&e.b, "    ")
    if instr.tail {
        // A tail call returns the return value of the callee, which has the return type of the caller.
        if abi.ret_count > 0 {
            res = next_tmp(e)
            fmt.sbprintf(&e.b, "%%t%d = ", res)
        }
        strings.write_string(&e.b, "musttail ")
    } else if instr.dst != ir.NO_REG && abi.ret_count > 0 {
        if direct {
            fmt.sbprintf(&e.b, "%%r%d = ", instr.dst)
        } else {
            res = next_tmp(e)
            fmt.sbprintf(&e.b, "%%t%d = ", res)
        }
    }
    if ref, is_ref := instr.args[0].(ir.Proc_Ref); is_ref {
        // A direct call: a #cold procedure uses coldcc.
        callee := e.m.procs[ref]
        fmt.sbprintf(&e.b, "call %s%s ", is_coldcc(callee) ? "coldcc " : "", abi.ret)
        write_proc_name(&e.b, callee)
    } else {
        fmt.sbprintf(&e.b, "call %s ", abi.ret)
        write_value(e, instr.args[0], pt)
    }
    strings.write_byte(&e.b, '(')
    n := 0
    sep :: proc(e: ^Emitter, n: ^int) {
        if n^ > 0 {
            strings.write_string(&e.b, ", ")
        }
        n^ += 1
    }
    // The destinations of the by-reference results are the last IR arguments and the first LLVM arguments.
    for dst in args[len(args) - n_ref:] {
        sep(e, &n)
        strings.write_string(&e.b, "ptr noalias ")
        write_addr(e, dst)
    }
    for t, i in pt.params {
        a := abi.params[i]
        if a.kind == .Coerce {
            for part, k in a.parts[:a.count] {
                sep(e, &n)
                fmt.sbprintf(&e.b, "%s %%t%d", part, parts[i][k])
            }
            continue
        }
        if a.kind == .Ignore {
            continue
        }
        sep(e, &n)
        if ir.param_by_ref(pt, i) {
            strings.write_string(&e.b, "ptr readonly ")
            write_addr(e, args[i])
            continue
        }
        write_type(e, t)
        strings.write_byte(&e.b, ' ')
        write_value(e, args[i], t)
    }
    if ir.has_context_param(e.m, pt) {
        sep(e, &n)
        strings.write_string(&e.b, "ptr swiftself ")
        write_value(e, args[len(pt.params)], e.m.context_ptr)
    }
    strings.write_byte(&e.b, ')')
    write_dbg_end(e)

    if instr.tail {
        if res < 0 {
            strings.write_string(&e.b, "    ret void")
        } else {
            fmt.sbprintf(&e.b, "    ret %s %%t%d", abi.ret, res)
        }
        write_dbg_end(e)
        return
    }
    if instr.dst == ir.NO_REG || direct || len(values) == 0 {
        return
    }
    // The results go to the memory of the destination: a single aggregate or the tuple.
    dst    := fmt.tprintf("%%r%d", instr.dst)
    single := len(values) == 1
    for t, i in values {
        r     := abi.results[i]
        ptr   := single ? dst : emit_elem_ptr(e, dst, instr.type, i)
        align := min(max(t.align, 1), 8)
        #partial switch r.kind {
        case .Direct:
            val := fmt.tprintf("%%t%d", res)
            if abi.ret_count > 1 {
                x := next_tmp(e)
                fmt.sbprintf(&e.b, "    %%t%d = extractvalue %s %%t%d, %d", x, abi.ret, res, r.first)
                write_dbg_end(e)
                val = fmt.tprintf("%%t%d", x)
            }
            strings.write_string(&e.b, "    store ")
            write_type(e, t)
            fmt.sbprintf(&e.b, " %s, ptr %s", val, ptr)
            write_dbg_end(e)
        case .Coerce:
            for part, k in r.parts[:r.count] {
                val := fmt.tprintf("%%t%d", res)
                if abi.ret_count > 1 {
                    x := next_tmp(e)
                    fmt.sbprintf(&e.b, "    %%t%d = extractvalue %s %%t%d, %d", x, abi.ret, res, r.first + k)
                    write_dbg_end(e)
                    val = fmt.tprintf("%%t%d", x)
                }
                part_ptr := ptr
                if k > 0 {
                    gep := next_tmp(e)
                    fmt.sbprintf(&e.b, "    %%t%d = getelementptr i8, ptr %s, i64 8", gep, ptr)
                    write_dbg_end(e)
                    part_ptr = fmt.tprintf("%%t%d", gep)
                }
                fmt.sbprintf(&e.b, "    store %s %s, ptr %s, align %d", part, val, part_ptr, align)
                write_dbg_end(e)
            }
        }
    }
}

@(private = "file")
emit_seam_ret :: proc(e: ^Emitter, instr: ir.Instr) {
    abi    := proc_seam_abi(e, e.p.type)
    values := ir.value_results(e.p.type)
    if abi.ret_count == 0 {
        strings.write_string(&e.b, "    ret void")
        write_dbg_end(e)
        return
    }
    if abi.ret_count == 1 {
        for t, i in values {
            r := abi.results[i]
            #partial switch r.kind {
            case .Direct:
                strings.write_string(&e.b, "    ret ")
                write_type(e, t)
                strings.write_byte(&e.b, ' ')
                write_value(e, instr.args[i], t)
                write_dbg_end(e)
                return
            case .Coerce:
                ids := emit_load_parts(e, instr.args[i], t, r)
                fmt.sbprintf(&e.b, "    ret %s %%t%d", abi.ret, ids[0])
                write_dbg_end(e)
                return
            }
        }
        unreachable()
    }
    prev := -1
    // Starts the line of the next insertvalue into the return value.
    insert :: proc(e: ^Emitter, abi: ^Seam_Abi, prev: ^int) {
        cur := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = insertvalue %s ", cur, abi.ret)
        if prev^ < 0 {
            strings.write_string(&e.b, "poison, ")
        } else {
            fmt.sbprintf(&e.b, "%%t%d, ", prev^)
        }
        prev^ = cur
    }
    for t, i in values {
        r := abi.results[i]
        #partial switch r.kind {
        case .Direct:
            insert(e, abi, &prev)
            write_type(e, t)
            strings.write_byte(&e.b, ' ')
            write_value(e, instr.args[i], t)
            fmt.sbprintf(&e.b, ", %d", r.first)
            write_dbg_end(e)
        case .Coerce:
            ids := emit_load_parts(e, instr.args[i], t, r)
            for part, k in r.parts[:r.count] {
                insert(e, abi, &prev)
                fmt.sbprintf(&e.b, "%s %%t%d, %d", part, ids[k], r.first + k)
                write_dbg_end(e)
            }
        }
    }
    fmt.sbprintf(&e.b, "    ret %s %%t%d", abi.ret, prev)
    write_dbg_end(e)
}

@(private = "file")
emit_print :: proc(e: ^Emitter, instr: ir.Instr) {
    t   := types.underlying(instr.type)
    arg := instr.args[0]
    #partial switch t.kind {
    case .String:
        #partial switch x in arg {
        case ir.String_Ref:
            s := e.m.strings[x]
            if len(s) == 0 {
                strings.write_string(&e.b, "    call void @__seam_print_str(ptr null, i64 0)")
            } else {
                fmt.sbprintf(&e.b, "    call void @__seam_print_str(ptr @.str.%d, i64 %d)", x, len(s))
            }
            write_dbg_end(e)
        case ir.Zero:
            strings.write_string(&e.b, "    call void @__seam_print_str(ptr null, i64 0)")
            write_dbg_end(e)
        case ir.Reg:
            data, count := emit_string_parts(e, arg)
            fmt.sbprintf(&e.b, "    call void @__seam_print_str(ptr %s, i64 %s)", data, count)
            write_dbg_end(e)
        }
    case .Bool:
        strings.write_string(&e.b, "    call void @__seam_print_bool(i8 ")
        write_value(e, arg, t)
        strings.write_byte(&e.b, ')')
        write_dbg_end(e)
    case .Int:
        v64 := emit_widen_to_i64(e, arg, t, t.signed)
        fn  := t.signed ? "@__seam_print_s64" : "@__seam_print_u64"
        fmt.sbprintf(&e.b, "    call void %s(i64 %s)", fn, v64)
        write_dbg_end(e)
    case .Float:
        if t.size == 4 {
            strings.write_string(&e.b, "    call void @__seam_print_f32(float ")
        } else {
            strings.write_string(&e.b, "    call void @__seam_print_f64(double ")
        }
        write_value(e, arg, t)
        strings.write_byte(&e.b, ')')
        write_dbg_end(e)
    case .Pointer:
        strings.write_string(&e.b, "    call void @__seam_print_ptr(ptr ")
        write_addr(e, arg)
        strings.write_byte(&e.b, ')')
        write_dbg_end(e)
    case .Enum:
        backing := t.elem
        v64     := emit_widen_to_i64(e, arg, backing, backing.signed)
        if t.is_flags {
            if len(t.members) == 0 {
                fmt.sbprintf(&e.b, "    call void @__seam_print_enum_flags_u64(i64 %s, ptr null, i64 0)", v64)
            } else {
                eid := e.print_enum_id[t]
                fmt.sbprintf(&e.b, "    call void @__seam_print_enum_flags_u64(i64 %s, ptr @.enum.%d.table, i64 %d)", v64, eid, len(t.members))
            }
        } else if len(t.members) == 0 {
            fn := backing.signed ? "@__seam_print_s64" : "@__seam_print_u64"
            fmt.sbprintf(&e.b, "    call void %s(i64 %s)", fn, v64)
        } else {
            eid := e.print_enum_id[t]
            fn  := backing.signed ? "@__seam_print_enum_s64" : "@__seam_print_enum_u64"
            fmt.sbprintf(&e.b, "    call void %s(i64 %s, ptr @.enum.%d.table, i64 %d)", fn, v64, eid, len(t.members))
        }
        write_dbg_end(e)
    }
}

@(private = "file")
emit_widen_to_i64 :: proc(e: ^Emitter, val: ir.Value, t: ^types.Type, signed: bool) -> string {
    #partial switch x in val {
    case ir.Zero:
        return "0"
    case ir.Const_Int:
        bits := enum_member_bits(x.value, t)
        return fmt.tprintf("%d", bits)
    case ir.Reg:
        if t.size == 8 {
            return fmt.tprintf("%%r%d", x)
        }
        tmp := next_tmp(e)
        op  := signed ? "sext" : "zext"
        fmt.sbprintf(&e.b, "    %%t%d = %s ", tmp, op)
        write_type(e, t)
        fmt.sbprintf(&e.b, " %%r%d to i64", x)
        write_dbg_end(e)
        return fmt.tprintf("%%t%d", tmp)
    }
    unreachable()
}

@(private = "file")
emit_br_if :: proc(e: ^Emitter, instr: ir.Instr) {
    #partial switch x in instr.args[0] {
    case ir.Reg:
        tmp := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = trunc i8 %%r%d to i1", tmp, x)
        write_dbg_end(e)
        fmt.sbprintf(&e.b, "    br i1 %%t%d, label %%b%d, label %%b%d", tmp, instr.then_block, instr.else_block)
        write_prof(e, instr.weight)
        write_dbg_end(e)
    case ir.Const_Int:
        cond := x.value != 0 ? "true" : "false"
        fmt.sbprintf(&e.b, "    br i1 %s, label %%b%d, label %%b%d", cond, instr.then_block, instr.else_block)
        write_prof(e, instr.weight)
        write_dbg_end(e)
    case ir.Zero:
        fmt.sbprintf(&e.b, "    br i1 false, label %%b%d, label %%b%d", instr.then_block, instr.else_block)
        write_prof(e, instr.weight)
        write_dbg_end(e)
    }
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
        strings.write_string(&e.b, "    ret void")
        write_dbg_end(e)
    case 1:
        abi  := proc_c_abi(e, e.p.type)
        kind := abi.ret.kind
        switch kind {
        case .Direct:
            strings.write_string(&e.b, "    ret ")
            write_type(e, results[0])
            strings.write_byte(&e.b, ' ')
            write_value(e, instr.args[0], results[0])
            write_dbg_end(e)
        case .Coerce:
            tmp := abi_temp(e, results[0])
            emit_store_to_abi(e, instr.args[0], results[0], fmt.tprintf("%%abi.%d", tmp))
            t := next_tmp(e)
            fmt.sbprintf(&e.b, "    %%t%d = load %s, ptr %%abi.%d", t, abi.ret.coerce, tmp)
            write_dbg_end(e)
            fmt.sbprintf(&e.b, "    ret %s %%t%d", abi.ret.coerce, t)
            write_dbg_end(e)
        case .Indirect:
            emit_store_to_abi(e, instr.args[0], results[0], "%abi.sret")
            strings.write_string(&e.b, "    ret void")
            write_dbg_end(e)
        case .Ignore:
            strings.write_string(&e.b, "    ret void")
            write_dbg_end(e)
        }
    case:
        // More than one result of a #c_call procedure: an LLVM struct of the Seam types, built in memory.
        tuple := types.Type{kind = .Tuple, results = results}
        ret_t := type_text(e, &tuple)
        tmp   := e.next_abi
        e.next_abi += 1
        fmt.sbprintf(&e.abi_allocas, "    %%abi.%d = alloca %s, align 8\n", tmp, ret_t)
        for rt, i in results {
            emit_store_value(e, emit_elem_ptr(e, fmt.tprintf("%%abi.%d", tmp), &tuple, i), instr.args[i], rt)
        }
        val := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = load %s, ptr %%abi.%d", val, ret_t, tmp)
        write_dbg_end(e)
        fmt.sbprintf(&e.b, "    ret %s %%t%d", ret_t, val)
        write_dbg_end(e)
    }
}

@(private = "file")
emit_make_tuple :: proc(e: ^Emitter, instr: ir.Instr) {
    dst := fmt.tprintf("%%r%d", instr.dst)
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

// The type and alignment of the alloca of an aggregate register, without the leading "alloca ".
// The alignment is at least 8, so the 8-byte parts of the ABI load and store without a smaller alignment.
@(private = "file")
write_mem_alloca_type :: proc(e: ^Emitter, t: ^types.Type) {
    // A tuple has no size in the type table; LLVM lays out its literal struct.
    if t.size == 0 && types.underlying(t).kind != .Tuple {
        strings.write_string(&e.b, "i8, align 8\n")
        return
    }
    write_type(e, t)
    fmt.sbprintf(&e.b, ", align %d\n", max(t.align, 8))
}

// The text of an address operand.
@(private = "file")
addr_text :: proc(e: ^Emitter, v: ir.Value) -> string {
    b := e.b
    e.b = strings.builder_make(context.temp_allocator)
    write_addr(e, v)
    text := strings.to_string(e.b)
    e.b = b
    return text
}

@(private = "file")
emit_memcpy :: proc(e: ^Emitter, dst, src: string, t: ^types.Type) {
    assert(types.underlying(t).kind != .Tuple)
    if t.size == 0 {
        return
    }
    align := max(t.align, 1)
    fmt.sbprintf(&e.b, "    call void @llvm.memcpy.p0.p0.i64(ptr align %d %s, ptr align %d %s, i64 %d, i1 false)", align, dst, align, src, t.size)
    write_dbg_end(e)
}

// Writes the value v of the aggregate type t to the address dst.
@(private = "file")
emit_copy_value :: proc(e: ^Emitter, dst: string, v: ir.Value, t: ^types.Type) {
    if t.size == 0 {
        return
    }
    #partial switch x in v {
    case ir.Reg:
        emit_memcpy(e, dst, fmt.tprintf("%%r%d", x), t)
        return
    case ir.Zero:
        fmt.sbprintf(&e.b, "    call void @llvm.memset.p0.i64(ptr align %d %s, i8 0, i64 %d, i1 false)", max(t.align, 1), dst, t.size)
        write_dbg_end(e)
        return
    case ir.String_Ref:
        data, count := emit_string_parts(e, v)
        fmt.sbprintf(&e.b, "    store ptr %s, ptr %s", data, dst)
        write_dbg_end(e)
        tmp := next_tmp(e)
        fmt.sbprintf(&e.b, "    %%t%d = getelementptr i8, ptr %s, i64 8", tmp, dst)
        write_dbg_end(e)
        fmt.sbprintf(&e.b, "    store i64 %s, ptr %%t%d", count, tmp)
        write_dbg_end(e)
        return
    }
    // A constant aggregate.
    strings.write_string(&e.b, "    store ")
    write_type(e, t)
    strings.write_byte(&e.b, ' ')
    write_value(e, v, t)
    fmt.sbprintf(&e.b, ", ptr %s, align %d", dst, max(t.align, 1))
    write_dbg_end(e)
}

// Writes the value v of type t to the address dst: a scalar with a store, an aggregate as emit_copy_value.
@(private = "file")
emit_store_value :: proc(e: ^Emitter, dst: string, v: ir.Value, t: ^types.Type) {
    if is_mem_type(t) {
        emit_copy_value(e, dst, v, t)
        return
    }
    strings.write_string(&e.b, "    store ")
    write_type(e, t)
    strings.write_byte(&e.b, ' ')
    write_value(e, v, t)
    fmt.sbprintf(&e.b, ", ptr %s", dst)
    write_dbg_end(e)
}

// The address of the memory of the aggregate value v of type t. A constant goes to a new copy.
@(private = "file")
value_ptr :: proc(e: ^Emitter, v: ir.Value, t: ^types.Type) -> string {
    if r, is_reg := v.(ir.Reg); is_reg {
        return fmt.tprintf("%%r%d", r)
    }
    tmp := fmt.tprintf("%%abi.%d", abi_temp(e, t))
    emit_copy_value(e, tmp, v, t)
    return tmp
}

// The address of element i of a tuple, string or slice at ptr.
@(private = "file")
emit_elem_ptr :: proc(e: ^Emitter, ptr: string, t: ^types.Type, i: int) -> string {
    u   := types.underlying(t)
    tmp := next_tmp(e)
    if u.kind == .Tuple {
        fmt.sbprintf(&e.b, "    %%t%d = getelementptr ", tmp)
        write_type(e, u)
        fmt.sbprintf(&e.b, ", ptr %s, i32 0, i32 %d", ptr, i)
    } else {
        fmt.sbprintf(&e.b, "    %%t%d = getelementptr i8, ptr %s, i64 %d", tmp, ptr, i * 8)
    }
    write_dbg_end(e)
    return fmt.tprintf("%%t%d", tmp)
}

// Loads a value of type t from ptr into register dst: a scalar with a load, an aggregate with memcpy.
@(private = "file")
emit_load_to_reg :: proc(e: ^Emitter, dst: ir.Reg, ptr: string, t: ^types.Type) {
    if is_mem_type(t) {
        emit_memcpy(e, fmt.tprintf("%%r%d", dst), ptr, t)
        return
    }
    fmt.sbprintf(&e.b, "    %%r%d = load ", dst)
    write_type(e, t)
    fmt.sbprintf(&e.b, ", ptr %s", ptr)
    write_dbg_end(e)
}

@(private = "file")
write_type :: proc(e: ^Emitter, t_in: ^types.Type) {
    t := types.underlying(t_in)
    #partial switch t.kind {
    case .Void:
        strings.write_string(&e.b, "void")
    case .Bool:
        strings.write_string(&e.b, "i8")
    case .Int:
        fmt.sbprintf(&e.b, "i%d", t.size * 8)
    case .Enum:
        fmt.sbprintf(&e.b, "i%d", t.elem.size * 8)
    case .Relative_Ptr:
        fmt.sbprintf(&e.b, "i%d", t.offset_type.size * 8)
    case .Float:
        strings.write_string(&e.b, t.size == 4 ? "float" : "double")
    case .Pointer, .Proc:
        strings.write_string(&e.b, "ptr")
    case .String, .Slice:
        strings.write_string(&e.b, "{ ptr, i64 }")
    case .Dynamic_Array:
        strings.write_string(&e.b, "{ ptr, i64, i64 }")
    case .Array:
        fmt.sbprintf(&e.b, "[%d x ", t.len)
        write_type(e, t.elem)
        strings.write_byte(&e.b, ']')
    case .Struct, .Union:
        strings.write_string(&e.b, e.structs[e.struct_map[t]].name)
    case .Tuple:
        write_tuple_type(e, t.results)
    case:
        unreachable()
    }
}

@(private = "file")
write_proc_return_type :: proc(e: ^Emitter, pt: ^types.Type) {
    results := ir.value_results(pt)
    switch len(results) {
    case 0:
        strings.write_string(&e.b, "void")
    case 1:
        write_type(e, results[0])
    case:
        write_tuple_type(e, results)
    }
}

@(private = "file")
write_tuple_type :: proc(e: ^Emitter, elems: []^types.Type) {
    strings.write_string(&e.b, "{ ")
    for rt, i in elems {
        if i > 0 {
            strings.write_string(&e.b, ", ")
        }
        write_type(e, rt)
    }
    strings.write_string(&e.b, " }")
}

@(private = "file")
write_value :: proc(e: ^Emitter, val: ir.Value, t: ^types.Type) {
    switch x in val {
    case ir.Reg:
        // An aggregate register is an address; its value is read with memcpy or field loads.
        assert(t == nil || !is_mem_type(t) || !e.mem_regs[x])
        fmt.sbprintf(&e.b, "%%r%d", x)
    case ir.Slot:
        fmt.sbprintf(&e.b, "%%s%d", x)
    case ir.Global:
        write_global_name(&e.b, int(x), e.m.globals[x].name)
    case ir.Proc_Ref:
        write_proc_value(e, x)
    case ir.String_Ref:
        s := e.m.strings[x]
        if len(s) == 0 {
            strings.write_string(&e.b, "zeroinitializer")
        } else {
            fmt.sbprintf(&e.b, "{{ ptr @.str.%d, i64 %d }}", x, len(s))
        }
    case ir.Zero:
        #partial switch types.underlying(t).kind {
        case .Pointer, .Proc:
            strings.write_string(&e.b, "null")
        case .Int, .Enum, .Relative_Ptr, .Bool:
            strings.write_byte(&e.b, '0')
        case .Float:
            strings.write_string(&e.b, "0.0")
        case:
            strings.write_string(&e.b, "zeroinitializer")
        }
    case ir.Const_Int:
        write_const_int(&e.b, x.value, t)
    case ir.Const_Float:
        write_const_float(&e.b, x.value, t)
    case ir.Agg_Ref:
        write_agg_value(e, x)
    }
}

// The padding bytes lo..<hi of a constant struct: zero, or the bytes of its #bits fields.
@(private = "file")
write_padding_value :: proc(e: ^Emitter, bytes: []byte, lo, hi: int) {
    if bytes == nil {
        fmt.sbprintf(&e.b, "[%d x i8] zeroinitializer", hi - lo)
        return
    }
    fmt.sbprintf(&e.b, "[%d x i8] c\"", hi - lo)
    write_escaped(&e.b, string(bytes[lo:hi]))
    strings.write_byte(&e.b, '"')
}

@(private = "file")
write_agg_value :: proc(e: ^Emitter, ref: ir.Agg_Ref) {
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
        strings.write_string(&e.b, "<{")
        cur_off := 0
        first   := true
        for f, i in t.fields {
            if f.bit_size > 0 {
                continue
            }
            if f.offset > cur_off {
                strings.write_string(&e.b, first ? " " : ", ")
                write_padding_value(e, bytes, cur_off, f.offset)
                first = false
                cur_off = f.offset
            }
            strings.write_string(&e.b, first ? " " : ", ")
            write_type(e, f.type)
            strings.write_byte(&e.b, ' ')
            write_value(e, agg.elems[i], f.type)
            first = false
            cur_off += f.type.size
        }
        if t.size > cur_off {
            strings.write_string(&e.b, first ? " " : ", ")
            write_padding_value(e, bytes, cur_off, t.size)
            first = false
        }
        if !first {
            strings.write_byte(&e.b, ' ')
        }
        strings.write_string(&e.b, "}>")
    case .Array:
        if t.len == 0 {
            strings.write_string(&e.b, "zeroinitializer")
            return
        }
        strings.write_string(&e.b, "[ ")
        for elem, i in agg.elems {
            if i > 0 {
                strings.write_string(&e.b, ", ")
            }
            write_type(e, t.elem)
            strings.write_byte(&e.b, ' ')
            write_value(e, elem, t.elem)
        }
        strings.write_string(&e.b, " ]")
    case .Union:
        if t.size == 0 || len(agg.elems) == 0 {
            strings.write_string(&e.b, "zeroinitializer")
            return
        }
        buf := make([]byte, t.size, context.temp_allocator)
        f   := t.fields[agg.union_field]
        encode_const_bytes(e.m, buf, 0, agg.elems[0], f.type)
        fmt.sbprintf(&e.b, "<{{ [%d x i8] c\"", t.size)
        write_escaped(&e.b, string(buf))
        strings.write_string(&e.b, "\" }}>")
    case .Slice:
        if len(agg.elems) != 2 {
            strings.write_string(&e.b, "zeroinitializer")
            return
        }
        strings.write_string(&e.b, "{ ptr ")
        write_addr(e, agg.elems[0])
        strings.write_string(&e.b, ", i64 ")
        write_value(e, agg.elems[1], types.t_s64)
        strings.write_string(&e.b, " }")
    case:
        strings.write_string(&e.b, "zeroinitializer")
    }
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

@(private = "file")
write_addr :: proc(e: ^Emitter, val: ir.Value) {
    #partial switch x in val {
    case ir.Slot:
        fmt.sbprintf(&e.b, "%%s%d", x)
    case ir.Global:
        write_global_name(&e.b, int(x), e.m.globals[x].name)
    case ir.Reg:
        fmt.sbprintf(&e.b, "%%r%d", x)
    case ir.Proc_Ref:
        write_proc_value(e, x)
    case ir.Zero:
        strings.write_string(&e.b, "null")
    case ir.Const_Int:
        if x.value == 0 {
            strings.write_string(&e.b, "null")
        } else {
            fmt.sbprintf(&e.b, "inttoptr (i64 %d to ptr)", i64(u64(x.value)))
        }
    case:
        unreachable()
    }
}

@(private = "file")
write_const_int :: proc(b: ^strings.Builder, value: i128, t: ^types.Type) {
    tu := types.underlying(t)
    if tu.kind == .Bool {
        strings.write_byte(b, value != 0 ? '1' : '0')
        return
    }
    if tu.kind == .Pointer || tu.kind == .Proc {
        if value == 0 {
            strings.write_string(b, "null")
        } else {
            fmt.sbprintf(b, "inttoptr (i64 %d to ptr)", i64(u64(value)))
        }
        return
    }
    base := int_base(t)
    if base.signed {
        switch base.size {
        case 1:
            fmt.sbprintf(b, "%d", i8(u8(value)))
        case 2:
            fmt.sbprintf(b, "%d", i16(u16(value)))
        case 4:
            fmt.sbprintf(b, "%d", i32(u32(value)))
        case 8:
            fmt.sbprintf(b, "%d", i64(u64(value)))
        }
    } else {
        switch base.size {
        case 1:
            fmt.sbprintf(b, "%d", u8(value))
        case 2:
            fmt.sbprintf(b, "%d", u16(value))
        case 4:
            fmt.sbprintf(b, "%d", u32(value))
        case 8:
            fmt.sbprintf(b, "%d", u64(value))
        }
    }
}

@(private = "file")
write_const_float :: proc(b: ^strings.Builder, value: f64, t: ^types.Type) {
    bits: u64
    if t.size == 4 {
        bits = transmute(u64)f64(f32(value))
    } else {
        bits = transmute(u64)value
    }
    fmt.sbprintf(b, "0x%016X", bits)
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

@(private = "file")
write_proc_name :: proc(b: ^strings.Builder, p: ^ir.Proc) {
    if p.c_name != "" {
        fmt.sbprintf(b, "@\"%s\"", p.c_name)
        return
    }
    fmt.sbprintf(b, "@seam.%s", p.name)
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
write_proc_value :: proc(e: ^Emitter, ref: ir.Proc_Ref) {
    p := e.m.procs[ref]
    if !is_coldcc(p) {
        write_proc_name(&e.b, p)
        return
    }
    if !e.cold_value_set[ref] {
        e.cold_value_set[ref] = true
        append(&e.cold_values, ref)
    }
    fmt.sbprintf(&e.b, "@seam.%s.value", p.name)
}

// The wrappers of the coldcc procedures used as values: they call the procedure with the same arguments.
@(private = "file")
emit_cold_wrappers :: proc(e: ^Emitter) {
    for ref in e.cold_values {
        p   := e.m.procs[ref]
        abi := proc_seam_abi(e, p.type)
        out := e.b
        e.b = strings.builder_make(context.temp_allocator)
        write_seam_params(e, p.type, abi)
        params := strings.to_string(e.b)
        e.b = out
        fmt.sbprintf(&e.b, "define internal %s @seam.%s.value(%s) uwtable {{\nentry:\n", abi.ret, p.name, params)
        if abi.ret == "void" {
            strings.write_string(&e.b, "    tail call coldcc void ")
            write_proc_name(&e.b, p)
            fmt.sbprintf(&e.b, "(%s)\n    ret void\n}}\n\n", params)
        } else {
            fmt.sbprintf(&e.b, "    %%v = tail call coldcc %s ", abi.ret)
            write_proc_name(&e.b, p)
            fmt.sbprintf(&e.b, "(%s)\n    ret %s %%v\n}}\n\n", params, abi.ret)
        }
    }
}

@(private = "file")
write_global_name :: proc(b: ^strings.Builder, idx: int, name: string) {
    fmt.sbprintf(b, "@seam.g.%d.%s", idx, name)
}

@(private = "file")
write_escaped :: proc(b: ^strings.Builder, s: string) {
    for i in 0 ..< len(s) {
        ch := s[i]
        if ch == '\\' {
            strings.write_string(b, "\\\\")
        } else if ch >= 0x20 && ch <= 0x7E && ch != '"' {
            strings.write_byte(b, ch)
        } else {
            fmt.sbprintf(b, "\\%02X", ch)
        }
    }
}

@(private = "file")
get_prof_id :: proc(e: ^Emitter, w: ir.Branch_Weight) -> int {
    switch w {
    case .None:
        return -1
    case .Likely:
        if e.prof_likely_id < 0 {
            e.prof_likely_id = e.next_md
            e.next_md += 1
        }
        return e.prof_likely_id
    case .Unlikely:
        if e.prof_unlikely_id < 0 {
            e.prof_unlikely_id = e.next_md
            e.next_md += 1
        }
        return e.prof_unlikely_id
    }
    return -1
}

@(private = "file")
write_prof :: proc(e: ^Emitter, w: ir.Branch_Weight) {
    if id := get_prof_id(e, w); id >= 0 {
        fmt.sbprintf(&e.b, ", !prof !%d", id)
    }
}

@(private = "file")
emit_prof_metadata :: proc(e: ^Emitter) {
    if e.prof_likely_id < 0 && e.prof_unlikely_id < 0 {
        return
    }
    if !e.debug_enabled {
        strings.write_byte(&e.b, '\n')
    }
    if e.prof_likely_id >= 0 {
        fmt.sbprintf(&e.b, "!%d = !{{!\"branch_weights\", i32 2000, i32 1}}\n", e.prof_likely_id)
    }
    if e.prof_unlikely_id >= 0 {
        fmt.sbprintf(&e.b, "!%d = !{{!\"branch_weights\", i32 1, i32 2000}}\n", e.prof_unlikely_id)
    }
}

@(private = "file")
write_dbg_end :: proc(e: ^Emitter) {
    if e.cur_dbg_id > 0 {
        fmt.sbprintf(&e.b, ", !dbg !%d\n", e.cur_dbg_id)
    } else {
        strings.write_byte(&e.b, '\n')
    }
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

@(private = "file")
init_debug_ids :: proc(e: ^Emitter) {
    // Fixed IDs:
    // !0 = DICompileUnit
    // !1 = DIFile (entry file)
    // !2 = Debug format module flag (CodeView or Dwarf Version)
    // !3 = Debug Info Version
    // !4 = uwtable module flag
    // !5 = DISubroutineType (empty)
    // !6 = empty metadata tuple !{}
    e.cu_id = 0
    e.file_id = 1
    e.sub_type_id = 5
    e.empty_md_id = 6
    e.next_md = 7

    e.file_md_ids = make([]int, len(e.source_files), context.temp_allocator)
    if len(e.source_files) > 0 {
        e.file_md_ids[0] = e.file_id
    }
    for i in 1 ..< len(e.source_files) {
        e.file_md_ids[i] = e.next_md
        e.next_md += 1
    }

    e.proc_sp_ids = make([]int, len(e.m.procs), context.temp_allocator)
    for i in 0 ..< len(e.m.procs) {
        e.proc_sp_ids[i] = e.next_md
        e.next_md += 1
    }
}

@(private = "file")
get_loc_id :: proc(e: ^Emitter, sp_id: int, span: source.Span) -> int {
    f   := e.p != nil && e.p.file != nil ? e.p.file : e.m.file
    lc  := source.line_col(f, span.lo)
    key := Loc_Key{sp_id = sp_id, line = lc.line, col = lc.col}
    if id, exists := e.loc_map[key]; exists {
        return id
    }
    id := e.next_md
    e.next_md += 1
    e.loc_map[key] = id
    append(&e.locs, Loc_Entry{id = id, sp_id = sp_id, line = lc.line, col = lc.col})
    return id
}

@(private = "file")
write_di_file :: proc(e: ^Emitter, md_id: int, path: string) {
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
    fmt.sbprintf(&e.b, "!%d = !DIFile(filename: \"", md_id)
    write_escaped(&e.b, name)
    strings.write_string(&e.b, "\", directory: \"")
    write_escaped(&e.b, dir)
    strings.write_string(&e.b, "\")\n")
}

@(private = "file")
emit_debug_metadata :: proc(e: ^Emitter) {
    use_codeview := e.opts.debug_format == .CodeView || (e.opts.debug_format == .Default && ODIN_OS == .Windows)

    strings.write_string(&e.b, "\n!llvm.dbg.cu = !{!0}\n")
    strings.write_string(&e.b, "!llvm.module.flags = !{!2, !3, !4}\n\n")
    fmt.sbprintf(&e.b, "!0 = distinct !DICompileUnit(language: DW_LANG_C11, file: !1, producer: \"seam\", isOptimized: %s, runtimeVersion: 0, emissionKind: FullDebug)\n", e.opts.release ? "true" : "false")
    write_di_file(e, 1, e.source_files[0].path)
    if use_codeview {
        strings.write_string(&e.b, "!2 = !{i32 2, !\"CodeView\", i32 1}\n")
    } else {
        strings.write_string(&e.b, "!2 = !{i32 7, !\"Dwarf Version\", i32 5}\n")
    }
    strings.write_string(&e.b, "!3 = !{i32 2, !\"Debug Info Version\", i32 3}\n")
    strings.write_string(&e.b, "!4 = !{i32 7, !\"uwtable\", i32 2}\n")
    strings.write_string(&e.b, "!5 = !DISubroutineType(types: !6)\n")
    strings.write_string(&e.b, "!6 = !{}\n")

    for i in 1 ..< len(e.source_files) {
        write_di_file(e, e.file_md_ids[i], e.source_files[i].path)
    }

    for p, i in e.m.procs {
        if ir.is_foreign(p) {
            continue
        }
        pf   := p.file != nil ? p.file : e.m.file
        f_md := e.file_md_ids[e.file_index[pf]]
        lc   := source.line_col(pf, p.span.lo)
        disp := p.debug_name != "" ? p.debug_name : p.name
        fmt.sbprintf(&e.b, "!%d = distinct !DISubprogram(name: \"", e.proc_sp_ids[i])
        write_escaped(&e.b, disp)
        if p.export {
            strings.write_string(&e.b, "\", linkageName: \"")
            write_escaped(&e.b, p.c_name)
        } else {
            strings.write_string(&e.b, "\", linkageName: \"seam.")
            write_escaped(&e.b, p.name)
        }
        flags := p.export ? "DISPFlagDefinition" : "DISPFlagLocalToUnit | DISPFlagDefinition"
        fmt.sbprintf(&e.b, "\", scope: !%d, file: !%d, line: %d, type: !5, scopeLine: %d, spFlags: %s, unit: !0, retainedNodes: !6)\n", f_md, f_md, lc.line, lc.line, flags)
    }

    for loc in e.locs {
        fmt.sbprintf(&e.b, "!%d = !DILocation(line: %d, column: %d, scope: !%d)\n", loc.id, loc.line, loc.col, loc.sp_id)
    }
}
