// Debug metadata: the compile unit, files, types, procedures, lexical scopes, variables and locations.
package llvm

import "core:fmt"
import "core:os"

import "seam:compiler-bootstrap/lir"
import "seam:compiler-bootstrap/llvmc"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// The compile unit, one file per source file, the globals of the source, one subprogram per defined
// procedure and the module flags.
@(private)
init_debug :: proc(e: ^Emitter) {
    e.dib = llvmc.CreateDIBuilder(e.mod)
    e.di_file = file_md(e, e.m.file)
    producer := "seam"
    e.di_cu = llvmc.DIBuilderCreateCompileUnit(e.dib, .C11, e.di_file, raw_data(producer), len(producer), b32(e.opts.release), nil, 0, 0, nil, 0, .Full, 0, false, false, nil, 0, nil, 0)

    use_codeview := e.opts.debug_format == .CodeView || (e.opts.debug_format == .Default && ODIN_OS == .Windows)
    if use_codeview {
        module_flag(e, .Warning, "CodeView", 1)
    } else {
        module_flag(e, .Warning, "Dwarf Version", 5)
    }
    module_flag(e, .Warning, "Debug Info Version", 3)
    module_flag(e, .Warning, "uwtable", 2)

    declare_global_variables(e)

    e.proc_sps = make([]llvmc.MetadataRef, len(e.m.procs), context.temp_allocator)
    for p, i in e.m.procs {
        if p.linkage == .Foreign || p.debug_type == nil {
            continue
        }
        pf    := proc_file(e, p)
        file  := file_md(e, pf)
        line  := u32(source.line_col(pf, p.span.lo).line)
        name  := p.debug_name != "" ? p.debug_name : p.name
        local := p.linkage == .Internal
        e.proc_sps[i] = llvmc.DIBuilderCreateFunction(e.dib, file, raw_data(name), len(name), raw_data(p.name), len(p.name), file, line, di_subroutine(e, p.debug_type), b32(local), true, line, 0, b32(e.opts.release))
        e.inline_sps[{pf, p.span, p.name}] = e.proc_sps[i]
    }
}

// The subprogram of an inlined callee: reuses the module procedure's subprogram when present.
@(private = "file")
inline_sp :: proc(e: ^Emitter, inl: ^lir.Inline_Info) -> llvmc.MetadataRef {
    if inl.has_callee {
        return e.proc_sps[inl.callee]
    }
    pf  := inl.file != nil ? inl.file : e.m.file
    key := Inline_SP_Key{pf, inl.span, inl.name}
    if sp, ok := e.inline_sps[key]; ok {
        return sp
    }
    file := file_md(e, pf)
    line := u32(source.line_col(pf, inl.span.lo).line)
    name := inl.debug_name != "" ? inl.debug_name : inl.name
    sp   := llvmc.DIBuilderCreateFunction(e.dib, file, raw_data(name), len(name), raw_data(inl.name), len(inl.name), file, line, di_subroutine(e, inl.type), true, true, line, 0, b32(e.opts.release))
    e.inline_sps[key] = sp
    return sp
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
proc_file :: proc(e: ^Emitter, p: ^lir.Proc) -> ^source.Source_File {
    return p.file != nil ? p.file : e.m.file
}

@(private = "file")
file_md :: proc(e: ^Emitter, f: ^source.Source_File) -> llvmc.MetadataRef {
    if f == nil {
        return e.di_file
    }
    if md, ok := e.di_files[f]; ok {
        return md
    }
    md := di_file(e, f.path)
    e.di_files[f] = md
    return md
}

@(private = "file")
decl_file_line :: proc(e: ^Emitter, f: ^source.Source_File, span: source.Span) -> (llvmc.MetadataRef, u32) {
    if f == nil {
        return e.di_file, 0
    }
    return file_md(e, f), u32(source.line_col(f, span.lo).line)
}

// The location of span in the current procedure, in the scope s.
@(private)
get_loc :: proc(e: ^Emitter, span: source.Span, s: lir.Scope_Id) -> llvmc.MetadataRef {
    lc         := source.line_col(e.scope_files[s], span.lo)
    scope      := e.scope_mds[s]
    inlined_at := e.scope_inlined_at[s]
    key        := Loc_Key{scope, inlined_at, lc.line, lc.col}
    if loc, exists := e.locs[key]; exists {
        return loc
    }
    loc := llvmc.DIBuilderCreateDebugLocation(e.ctx, u32(lc.line), u32(lc.col), scope, inlined_at)
    e.locs[key] = loc
    return loc
}

// The subprogram of the current procedure, its lexical blocks and its inline scopes.
@(private)
init_proc_scopes :: proc(e: ^Emitter) {
    pf := proc_file(e, e.p)
    n  := len(e.p.scopes) + 1
    e.scope_mds = make([]llvmc.MetadataRef, n, context.temp_allocator)
    e.scope_inlined_at = make([]llvmc.MetadataRef, n, context.temp_allocator)
    e.scope_files = make([]^source.Source_File, n, context.temp_allocator)
    e.scope_mds[0] = e.proc_sps[e.proc_idx]
    e.scope_files[0] = pf
    for s, i in e.p.scopes {
        id := i + 1
        if s.inlined != nil {
            call_lc := source.line_col(e.scope_files[s.parent], s.span.lo)
            e.scope_inlined_at[id] = llvmc.DIBuilderCreateDebugLocation(e.ctx, u32(call_lc.line), u32(call_lc.col), e.scope_mds[s.parent], e.scope_inlined_at[s.parent])
            e.scope_mds[id] = inline_sp(e, s.inlined)
            e.scope_files[id] = s.inlined.file != nil ? s.inlined.file : e.m.file
            continue
        }
        sf := e.scope_files[s.parent]
        lc := source.line_col(sf, s.span.lo)
        e.scope_inlined_at[id] = e.scope_inlined_at[s.parent]
        e.scope_files[id] = sf
        e.scope_mds[id] = llvmc.DIBuilderCreateLexicalBlock(e.dib, e.scope_mds[s.parent], file_md(e, sf), u32(lc.line), u32(lc.col))
    }
}

// Declares the variables of the current procedure before term, the terminator of the entry block.
@(private)
declare_variables :: proc(e: ^Emitter, term: llvmc.ValueRef) {
    for s, i in e.p.slots {
        if s.var.type == nil {
            continue
        }
        // A slot with the address of a by-reference parameter: the debugger reads through it.
        ops := s.var.deref ? []u64{llvmc.DW_OP_DEREF} : nil
        declare_variable(e, term, e.slots[i], s.var, ops)
    }
    // Derived variables: 'context' and members brought in by 'using' parameters.
    ops := make([dynamic]u64, context.temp_allocator)
    for dv in e.p.debug_vars {
        clear(&ops)
        if dv.var.deref {
            append(&ops, llvmc.DW_OP_DEREF)
        }
        for step in dv.steps {
            if step.offset != 0 {
                append(&ops, llvmc.DW_OP_PLUS_UCONST, u64(step.offset))
            }
            if step.deref {
                append(&ops, llvmc.DW_OP_DEREF)
            }
        }
        declare_variable(e, term, e.slots[dv.slot], dv.var, ops[:])
    }
}

@(private = "file")
declare_variable :: proc(e: ^Emitter, term, storage: llvmc.ValueRef, v: lir.Var_Info, ops: []u64) {
    pf         := e.scope_files[v.scope]
    file       := file_md(e, pf)
    lc         := source.line_col(pf, v.span.lo)
    line       := u32(lc.line)
    scope      := e.scope_mds[v.scope]
    inlined_at := e.scope_inlined_at[v.scope]
    t          := di_type(e, v.type)
    md: llvmc.MetadataRef
    if v.arg > 0 {
        md = llvmc.DIBuilderCreateParameterVariable(e.dib, scope, raw_data(v.name), len(v.name), u32(v.arg), file, line, t, true, 0)
    } else {
        md = llvmc.DIBuilderCreateAutoVariable(e.dib, scope, raw_data(v.name), len(v.name), file, line, t, true, 0, 0)
    }
    ops  := ops
    expr := llvmc.DIBuilderCreateExpression(e.dib, raw_data(ops), len(ops))
    loc  := llvmc.DIBuilderCreateDebugLocation(e.ctx, line, u32(lc.col), scope, inlined_at)
    llvmc.DIBuilderInsertDeclareRecordBefore(e.dib, storage, md, expr, loc, term)
}

@(private = "file")
declare_global_variables :: proc(e: ^Emitter) {
    kind := llvmc.GetMDKindIDInContext(e.ctx, raw_data(string("dbg")), 3)
    expr := llvmc.DIBuilderCreateExpression(e.dib, nil, 0)
    for g, i in e.m.globals {
        if g.file == nil || g.debug_type == nil {
            continue
        }
        line := u32(source.line_col(g.file, g.span.lo).line)
        name := g.debug_name != "" ? g.debug_name : g.name
        gv   := llvmc.DIBuilderCreateGlobalVariableExpression(e.dib, e.di_cu, raw_data(name), len(name), nil, 0, file_md(e, g.file), line, di_type(e, g.debug_type), true, expr, nil, 0)
        llvmc.GlobalSetMetadata(e.globals[i], kind, gv)
    }
}

// The type of procedures of type t: the result, or a tuple of the results, then the parameters.
@(private = "file")
di_subroutine :: proc(e: ^Emitter, t_in: ^types.Type) -> llvmc.MetadataRef {
    t    := types.underlying(t_in)
    list := make([dynamic]llvmc.MetadataRef, 0, len(t.params) + 1, context.temp_allocator)
    switch len(t.results) {
    case 0:
        append(&list, nil)
    case 1:
        append(&list, di_type(e, t.results[0]))
    case:
        append(&list, di_tuple(e, t.results))
    }
    for p in t.params {
        append(&list, di_type(e, p))
    }
    return llvmc.DIBuilderCreateSubroutineType(e.dib, e.di_file, raw_data(list), u32(len(list)), 0)
}

// The debug type of t; nil for void. A distinct type is a typedef of its base.
@(private = "file")
di_type :: proc(e: ^Emitter, t: ^types.Type) -> llvmc.MetadataRef {
    if t == nil || t.kind == .Void || t.kind == .Invalid {
        return nil
    }
    if md, ok := e.di_types[t]; ok {
        return md
    }
    md: llvmc.MetadataRef
    bits  := u64(t.size) * 8
    align := u32(t.align) * 8
    #partial switch t.kind {
    case .Bool:
        md = di_basic(e, t.name, bits, .Boolean)
    case .Int:
        md = di_basic(e, t.name, bits, t.signed ? .Signed : .Unsigned)
    case .Float:
        md = di_basic(e, t.name, bits, .Float)
    case .Distinct:
        file, line := decl_file_line(e, t.file, t.span)
        md = di_typedef(e, di_type(e, t.elem), t.name, file, line)
    case .Pointer:
        md = di_pointer(e, di_type(e, t.elem))
    case .Relative_Ptr:
        // The value is the offset from the address of the pointer.
        md = di_typedef(e, di_type(e, t.offset_type), types.to_string(t, context.temp_allocator), e.di_file, 0)
    case .Array:
        range := llvmc.DIBuilderGetOrCreateSubrange(e.dib, 0, i64(t.len))
        md = llvmc.DIBuilderCreateArrayType(e.dib, bits, align, di_type(e, t.elem), &range, 1)
    case .Proc:
        md = di_pointer(e, di_subroutine(e, t))
    case .String:
        md = di_record(e, "string", bits, {{"Data", di_pointer(e, di_type(e, types.t_u8)), 64, 0}, di_count(e, "Count", 64)})
    case .Slice:
        md = di_record(e, types.to_string(t, context.temp_allocator), bits, {{"Data", di_pointer(e, di_type(e, t.elem)), 64, 0}, di_count(e, "Count", 64)})
    case .Dynamic_Array:
        allocator := di_record(e, "Allocator", 128, {{"Proc", di_pointer(e, nil), 64, 0}, {"Data", di_pointer(e, nil), 64, 64}})
        md = di_record(e, types.to_string(t, context.temp_allocator), bits, {
            {"Data", di_pointer(e, di_type(e, t.elem)), 64, 0},
            di_count(e, "Count", 64),
            di_count(e, "Allocated", 128),
            {"Allocator", allocator, 128, 192},
        })
    case .Struct, .Union:
        return di_composite(e, t) // caches before the members
    case .Enum:
        md = di_enum(e, t)
    case .Tuple:
        md = di_tuple(e, t.results)
    }
    e.di_types[t] = md
    return md
}

@(private = "file")
di_basic :: proc(e: ^Emitter, name: string, bits: u64, encoding: llvmc.DwarfTypeEncoding) -> llvmc.MetadataRef {
    return llvmc.DIBuilderCreateBasicType(e.dib, raw_data(name), len(name), bits, encoding, 0)
}

@(private = "file")
di_pointer :: proc(e: ^Emitter, elem: llvmc.MetadataRef) -> llvmc.MetadataRef {
    return llvmc.DIBuilderCreatePointerType(e.dib, elem, types.POINTER_SIZE * 8, 0, 0, nil, 0)
}

@(private = "file")
di_typedef :: proc(e: ^Emitter, base: llvmc.MetadataRef, name: string, file: llvmc.MetadataRef, line: u32) -> llvmc.MetadataRef {
    return llvmc.DIBuilderCreateTypedef(e.dib, base, raw_data(name), len(name), file, line, file, 0)
}

@(private = "file")
Di_Member :: struct {
    name:   string,
    type:   llvmc.MetadataRef,
    bits:   u64,
    offset: u64, // in bits
}

@(private = "file")
di_count :: proc(e: ^Emitter, name: string, offset: u64) -> Di_Member {
    return {name, di_type(e, types.t_s64), 64, offset}
}

@(private = "file")
di_member :: proc(e: ^Emitter, scope: llvmc.MetadataRef, m: Di_Member, file: llvmc.MetadataRef, line: u32) -> llvmc.MetadataRef {
    return llvmc.DIBuilderCreateMemberType(e.dib, scope, raw_data(m.name), len(m.name), file, line, m.bits, 0, m.offset, 0, m.type)
}

// A struct that the language builds in: string, slice, dynamic array and the results of a call.
@(private = "file")
di_record :: proc(e: ^Emitter, name: string, bits: u64, members: []Di_Member) -> llvmc.MetadataRef {
    elems := make([]llvmc.MetadataRef, len(members), context.temp_allocator)
    for m, i in members {
        elems[i] = di_member(e, e.di_file, m, e.di_file, 0)
    }
    return llvmc.DIBuilderCreateStructType(e.dib, e.di_file, raw_data(name), len(name), e.di_file, 0, bits, 64, 0, nil, raw_data(elems), u32(len(elems)), 0, nil, nil, 0)
}

@(private = "file")
di_tuple :: proc(e: ^Emitter, results: []^types.Type) -> llvmc.MetadataRef {
    members := make([]Di_Member, len(results), context.temp_allocator)
    offset  := 0
    for r, i in results {
        align := max(r.align, 1)
        offset = (offset + align - 1) / align * align
        members[i] = {fmt.tprintf("_%d", i), di_type(e, r), u64(r.size) * 8, u64(offset) * 8}
        offset += r.size
    }
    return di_record(e, "", u64(offset) * 8, members)
}

// A struct or union of the source. A forward declaration is in the cache while the members are made,
// because a member can point to the type itself.
@(private = "file")
di_composite :: proc(e: ^Emitter, t: ^types.Type) -> llvmc.MetadataRef {
    // The identifier is unique, also for types with the same name.
    prefix := t.kind == .Union ? "union" : "struct"
    key    := fmt.tprintf("%s.%s", prefix, t.symbol_name != "" ? t.symbol_name : (t.name != "" ? t.name : "anon"))
    unique := key
    if n, used := e.di_names[key]; used {
        e.di_names[key] = n + 1
        unique = fmt.tprintf("%s.%d", key, n + 1)
    } else {
        e.di_names[key] = 0
    }
    name       := t.name
    file, line := decl_file_line(e, t.file, t.span)
    bits       := u64(t.size) * 8
    align      := u32(t.align) * 8
    tag        := u32(t.kind == .Union ? llvmc.DW_TAG_UNION_TYPE : llvmc.DW_TAG_STRUCTURE_TYPE)
    fwd        := llvmc.DIBuilderCreateReplaceableCompositeType(e.dib, tag, raw_data(name), len(name), file, file, line, 0, bits, align, llvmc.DI_FLAG_FWD_DECL, raw_data(unique), len(unique))
    e.di_types[t] = fwd

    elems := make([]llvmc.MetadataRef, len(t.fields), context.temp_allocator)
    for f, i in t.fields {
        ft           := di_type(e, f.type)
        ffile, fline := decl_file_line(e, f.file, f.span)
        if f.bit_size > 0 {
            storage := u64(f.offset) * 8
            elems[i] = llvmc.DIBuilderCreateBitFieldMemberType(e.dib, fwd, raw_data(f.name), len(f.name), ffile, fline, u64(f.bit_size), storage + u64(f.bit_offset), storage, 0, ft)
        } else {
            elems[i] = di_member(e, fwd, {f.name, ft, u64(f.type.size) * 8, u64(f.offset) * 8}, ffile, fline)
        }
    }
    md: llvmc.MetadataRef
    if t.kind == .Union {
        md = llvmc.DIBuilderCreateUnionType(e.dib, file, raw_data(name), len(name), file, line, bits, align, 0, raw_data(elems), u32(len(elems)), 0, raw_data(unique), len(unique))
    } else {
        md = llvmc.DIBuilderCreateStructType(e.dib, file, raw_data(name), len(name), file, line, bits, align, 0, nil, raw_data(elems), u32(len(elems)), 0, nil, raw_data(unique), len(unique))
    }
    llvmc.MetadataReplaceAllUsesWith(fwd, md)
    e.di_types[t] = md
    return md
}

@(private = "file")
di_enum :: proc(e: ^Emitter, t: ^types.Type) -> llvmc.MetadataRef {
    elems := make([]llvmc.MetadataRef, len(t.members), context.temp_allocator)
    for m, i in t.members {
        elems[i] = llvmc.DIBuilderCreateEnumerator(e.dib, raw_data(m.name), len(m.name), i64(m.value), b32(!t.elem.signed))
    }
    name       := t.name
    file, line := decl_file_line(e, t.file, t.span)
    return llvmc.DIBuilderCreateEnumerationType(e.dib, file, raw_data(name), len(name), file, line, u64(t.size) * 8, u32(t.align) * 8, raw_data(elems), u32(len(elems)), di_type(e, t.elem))
}
