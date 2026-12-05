// Debug metadata: the compile unit, files, types, procedures, lexical scopes, variables and locations.
package llvm

import "core:fmt"
import "core:os"

import "seam:compiler/ir"
import "seam:compiler/llvmc"
import "seam:compiler/source"
import "seam:compiler/types"

// The compile unit, one file per source file, the globals of the source, one subprogram per defined
// procedure and the module flags.
@(private)
init_debug :: proc(e: ^Emitter) {
    e.dib = llvmc.CreateDIBuilder(e.mod)
    e.file_mds = make([]llvmc.MetadataRef, len(e.source_files), context.temp_allocator)
    for f, i in e.source_files {
        e.file_mds[i] = di_file(e, f.path)
    }
    producer := "seam"
    e.di_cu = llvmc.DIBuilderCreateCompileUnit(e.dib, .C11, e.file_mds[0], raw_data(producer), len(producer), b32(e.opts.release), nil, 0, 0, nil, 0, .Full, 0, false, false, nil, 0, nil, 0)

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
        if ir.is_foreign(p) {
            continue
        }
        pf      := proc_file(e, p)
        file    := file_md(e, pf)
        line    := u32(source.line_col(pf, p.span.lo).line)
        name    := p.debug_name != "" ? p.debug_name : p.name
        linkage := p.export ? p.c_name : fmt.tprintf("seam.%s", p.name)
        e.proc_sps[i] = llvmc.DIBuilderCreateFunction(e.dib, file, raw_data(name), len(name), raw_data(linkage), len(linkage), file, line, di_subroutine(e, p.type), !p.export, true, line, 0, b32(e.opts.release))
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
proc_file :: proc(e: ^Emitter, p: ^ir.Proc) -> ^source.Source_File {
    return p.file != nil ? p.file : e.m.file
}

@(private = "file")
file_md :: proc(e: ^Emitter, f: ^source.Source_File) -> llvmc.MetadataRef {
    return e.file_mds[e.file_index[f]]
}

// The location of span in the current procedure, in the scope s.
@(private)
get_loc :: proc(e: ^Emitter, span: source.Span, s: ir.Scope_Id) -> llvmc.MetadataRef {
    lc    := source.line_col(proc_file(e, e.p), span.lo)
    scope := e.scope_mds[s]
    key   := Loc_Key{scope, lc.line, lc.col}
    if loc, exists := e.locs[key]; exists {
        return loc
    }
    loc := llvmc.DIBuilderCreateDebugLocation(e.ctx, u32(lc.line), u32(lc.col), scope, nil)
    e.locs[key] = loc
    return loc
}

// The subprogram of the current procedure and a lexical block for each of its scopes.
@(private)
init_proc_scopes :: proc(e: ^Emitter) {
    pf   := proc_file(e, e.p)
    file := file_md(e, pf)
    e.scope_mds = make([]llvmc.MetadataRef, len(e.p.scopes) + 1, context.temp_allocator)
    e.scope_mds[0] = e.proc_sps[e.proc_idx]
    for s, i in e.p.scopes {
        lc := source.line_col(pf, s.span.lo)
        e.scope_mds[i + 1] = llvmc.DIBuilderCreateLexicalBlock(e.dib, e.scope_mds[s.parent], file, u32(lc.line), u32(lc.col))
    }
}

// Declares the variables of the current procedure. The declarations and the copies of the parameter
// addresses go before br, the branch of the entry block.
@(private)
declare_variables :: proc(e: ^Emitter, br: llvmc.ValueRef) {
    for s, i in e.p.slots {
        if s.is_var {
            declare_variable(e, br, e.slots[i], s, nil)
        }
    }
    // A by-reference parameter without a slot: the debugger reads the address from a copy.
    for r in e.p.ref_params {
        if !r.info.is_var {
            continue
        }
        a := llvmc.BuildAlloca(e.ab, e.t_ptr, vname(e, "ref%d.addr", r.index))
        llvmc.SetAlignment(a, types.POINTER_SIZE)
        llvmc.BuildStore(e.ab, e.regs[r.index], a)
        info := r.info
        info.arg = r.index + 1
        declare_variable(e, br, a, info, {llvmc.DW_OP_DEREF})
    }
}

@(private = "file")
declare_variable :: proc(e: ^Emitter, br, storage: llvmc.ValueRef, s: ir.Slot_Info, ops: []u64) {
    pf    := proc_file(e, e.p)
    file  := file_md(e, pf)
    lc    := source.line_col(pf, s.span.lo)
    line  := u32(lc.line)
    scope := e.scope_mds[s.scope]
    t     := di_type(e, s.type)
    v: llvmc.MetadataRef
    if s.arg > 0 {
        v = llvmc.DIBuilderCreateParameterVariable(e.dib, scope, raw_data(s.name), len(s.name), u32(s.arg), file, line, t, true, 0)
    } else {
        v = llvmc.DIBuilderCreateAutoVariable(e.dib, scope, raw_data(s.name), len(s.name), file, line, t, true, 0, 0)
    }
    ops  := ops
    expr := llvmc.DIBuilderCreateExpression(e.dib, raw_data(ops), len(ops))
    loc  := llvmc.DIBuilderCreateDebugLocation(e.ctx, line, u32(lc.col), scope, nil)
    llvmc.DIBuilderInsertDeclareRecordBefore(e.dib, storage, v, expr, loc, br)
}

@(private = "file")
declare_global_variables :: proc(e: ^Emitter) {
    kind := llvmc.GetMDKindIDInContext(e.ctx, raw_data(string("dbg")), 3)
    expr := llvmc.DIBuilderCreateExpression(e.dib, nil, 0)
    for g, i in e.m.globals {
        if g.file == nil {
            continue
        }
        line := u32(source.line_col(g.file, g.span.lo).line)
        gv   := llvmc.DIBuilderCreateGlobalVariableExpression(e.dib, e.di_cu, raw_data(g.name), len(g.name), nil, 0, file_md(e, g.file), line, di_type(e, g.type), true, expr, nil, 0)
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
    return llvmc.DIBuilderCreateSubroutineType(e.dib, e.file_mds[0], raw_data(list), u32(len(list)), 0)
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
        md = di_typedef(e, di_type(e, t.elem), t.name)
    case .Pointer:
        md = di_pointer(e, di_type(e, t.elem))
    case .Relative_Ptr:
        // The value is the offset from the address of the pointer.
        md = di_typedef(e, di_type(e, t.offset_type), types.to_string(t, context.temp_allocator))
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
di_typedef :: proc(e: ^Emitter, base: llvmc.MetadataRef, name: string) -> llvmc.MetadataRef {
    return llvmc.DIBuilderCreateTypedef(e.dib, base, raw_data(name), len(name), e.file_mds[0], 0, e.file_mds[0], 0)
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
di_member :: proc(e: ^Emitter, scope: llvmc.MetadataRef, m: Di_Member) -> llvmc.MetadataRef {
    return llvmc.DIBuilderCreateMemberType(e.dib, scope, raw_data(m.name), len(m.name), e.file_mds[0], 0, m.bits, 0, m.offset, 0, m.type)
}

// A struct that the language builds in: string, slice, dynamic array and the results of a call.
@(private = "file")
di_record :: proc(e: ^Emitter, name: string, bits: u64, members: []Di_Member) -> llvmc.MetadataRef {
    elems := make([]llvmc.MetadataRef, len(members), context.temp_allocator)
    for m, i in members {
        elems[i] = di_member(e, e.file_mds[0], m)
    }
    return llvmc.DIBuilderCreateStructType(e.dib, e.file_mds[0], raw_data(name), len(name), e.file_mds[0], 0, bits, 64, 0, nil, raw_data(elems), u32(len(elems)), 0, nil, nil, 0)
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
    // The LLVM struct name is unique, also for types with the same name.
    unique: string
    if i, ok := e.struct_map[t]; ok {
        unique = e.structs[i].name
    }
    name  := t.name
    file  := e.file_mds[0]
    bits  := u64(t.size) * 8
    align := u32(t.align) * 8
    tag   := u32(t.kind == .Union ? llvmc.DW_TAG_UNION_TYPE : llvmc.DW_TAG_STRUCTURE_TYPE)
    fwd   := llvmc.DIBuilderCreateReplaceableCompositeType(e.dib, tag, raw_data(name), len(name), file, file, 0, 0, bits, align, llvmc.DI_FLAG_FWD_DECL, raw_data(unique), len(unique))
    e.di_types[t] = fwd

    elems := make([]llvmc.MetadataRef, len(t.fields), context.temp_allocator)
    for f, i in t.fields {
        ft := di_type(e, f.type)
        if f.bit_size > 0 {
            storage := u64(f.offset) * 8
            elems[i] = llvmc.DIBuilderCreateBitFieldMemberType(e.dib, fwd, raw_data(f.name), len(f.name), file, 0, u64(f.bit_size), storage + u64(f.bit_offset), storage, 0, ft)
        } else {
            elems[i] = di_member(e, fwd, {f.name, ft, u64(f.type.size) * 8, u64(f.offset) * 8})
        }
    }
    md: llvmc.MetadataRef
    if t.kind == .Union {
        md = llvmc.DIBuilderCreateUnionType(e.dib, file, raw_data(name), len(name), file, 0, bits, align, 0, raw_data(elems), u32(len(elems)), 0, raw_data(unique), len(unique))
    } else {
        md = llvmc.DIBuilderCreateStructType(e.dib, file, raw_data(name), len(name), file, 0, bits, align, 0, nil, raw_data(elems), u32(len(elems)), 0, nil, raw_data(unique), len(unique))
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
    name := t.name
    return llvmc.DIBuilderCreateEnumerationType(e.dib, e.file_mds[0], raw_data(name), len(name), e.file_mds[0], 0, u64(t.size) * 8, u32(t.align) * 8, raw_data(elems), u32(len(elems)), di_type(e, t.elem))
}
