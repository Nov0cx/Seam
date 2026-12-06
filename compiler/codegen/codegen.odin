// Code generation decisions for one target: makes the Lowered IR from Seam IR. The calling
// conventions split values into parts, aggregate registers become stack slots, fields and elements
// become byte offsets, checks and runtime operations are expanded, and constants become bytes.
package codegen

import "core:fmt"
import "core:mem"
import "core:strings"

import "seam:compiler/diag"
import "seam:compiler/ir"
import "seam:compiler/lir"
import "seam:compiler/source"
import "seam:compiler/types"

Options :: struct {
    target:         Target,
    checks:         bool, // bounds, slice bounds and shift count checks (debug builds)
    debug:          bool, // emit debug address slots and derived variables for debug info
    entry_point:    bool, // a C main that calls the Seam main
    shared_library: bool, // the #export procedures leave a shared library
}

// The procedures of the C runtime (runtime/seam_runtime.c) that the Lowered IR calls.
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
}

@(private)
NO_GLOBAL :: lir.Global(max(u32))

@(private)
NO_BLOCK :: lir.Block_Id(max(u32))

@(private)
NO_SLOT :: lir.Slot(max(u32))

@(private)
Gen :: struct {
    m:              ^ir.Module,
    out:            ^lir.Module,
    opts:           Options,
    target:         Target,         // never Host
    allocator:      mem.Allocator,  // the Lowered IR
    procs:          []lir.Proc_Ref, // by ir.Proc_Ref
    globals:        []lir.Global,   // by ir.Global
    strings:        []lir.Global,   // by ir.String_Ref; NO_GLOBAL for an empty string
    file_strings:   map[^source.Source_File]lir.Global,
    agg_globals:    map[ir.Agg_Ref]lir.Global,
    enum_tables:    map[^types.Type]lir.Global,
    seam_sigs:      map[^types.Type]lir.Sig_Ref,
    c_sigs:         map[^types.Type]lir.Sig_Ref,
    seam_abis:      map[^types.Type]^Seam_Abi,
    c_abis:         map[^types.Type]^C_Abi,
    runtime:        [Runtime_Fn]lir.Proc_Ref,
    has_runtime:    [Runtime_Fn]bool,
    cold_wrappers:  map[ir.Proc_Ref]lir.Proc_Ref,
    // The current procedure.
    p:              ^ir.Proc,
    lp:             ^lir.Proc,
    vals:           []lir.Value,             // by ir.Reg: the value, or the address of an aggregate value
    is_mem:         []bool,                  // by ir.Reg: an aggregate value in a slot
    slots:          []lir.Slot,              // by ir.Slot
    dbg_reg_slots:  []lir.Slot,              // by ir.Reg: debug address slot (NO_SLOT when none)
    blocks:         []lir.Block_Id,          // by ir.Block_Id; NO_BLOCK when not reachable
    block_extra:    [][dynamic]lir.Block_Id, // the blocks that the expansions of each block add
    cur_seam_block: int,                     // -1 in the entry block
    cur:            lir.Block_Id,
    span:           source.Span,
    scope:          lir.Scope_Id,
    sret:           lir.Value, // the sret parameter of a #c_call procedure
}

// Makes the Lowered IR of m. Returns ok == false and adds an error to diags when the entry point is
// not valid.
lower_module :: proc(m: ^ir.Module, diags: ^diag.Diagnostics, opts: Options, allocator := context.allocator) -> (out: ^lir.Module, ok: bool) {
    main_ref := ir.Proc_Ref(0)
    if opts.entry_point {
        main_ref = find_main(m, diags) or_return
    }
    g := Gen{
        m             = m,
        opts          = opts,
        target        = opts.target == .Host ? host_target() : opts.target,
        allocator     = allocator,
        file_strings  = make(map[^source.Source_File]lir.Global, context.temp_allocator),
        agg_globals   = make(map[ir.Agg_Ref]lir.Global, context.temp_allocator),
        enum_tables   = make(map[^types.Type]lir.Global, context.temp_allocator),
        seam_sigs     = make(map[^types.Type]lir.Sig_Ref, context.temp_allocator),
        c_sigs        = make(map[^types.Type]lir.Sig_Ref, context.temp_allocator),
        seam_abis     = make(map[^types.Type]^Seam_Abi, context.temp_allocator),
        c_abis        = make(map[^types.Type]^C_Abi, context.temp_allocator),
        cold_wrappers = make(map[ir.Proc_Ref]lir.Proc_Ref, context.temp_allocator),
    }
    {
        context.allocator = allocator
        g.out = lir.make_module(m.file)
    }
    declare_file_strings(&g)
    declare_strings(&g)
    declare_globals(&g)
    declare_procs(&g)
    init_globals(&g)
    for p, i in m.procs {
        if !ir.is_foreign(p) {
            gen_proc(&g, i)
        }
    }
    if opts.entry_point {
        gen_entry_point(&g, main_ref)
    }
    return g.out, true
}

@(private = "file")
find_main :: proc(m: ^ir.Module, diags: ^diag.Diagnostics) -> (ir.Proc_Ref, bool) {
    for p, i in m.procs {
        if p.name != "main" {
            continue
        }
        if len(p.type.params) != 0 || len(p.type.results) != 0 {
            diag.error(diags, p.file != nil ? p.file : m.file, p.span, "'main' must have no parameters and no return values")
            return 0, false
        }
        if p.type.c_call {
            diag.error(diags, p.file != nil ? p.file : m.file, p.span, "'main' cannot be #c_call")
            return 0, false
        }
        return ir.Proc_Ref(i), true
    }
    diag.error(diags, m.file, {0, 0}, "no 'main' procedure found")
    return 0, false
}

@(private)
name :: proc(g: ^Gen, format: string, args: ..any) -> string {
    return fmt.aprintf(format, ..args, allocator = g.allocator)
}

@(private)
private_constant :: proc(g: ^Gen, name: string, bytes: []byte, align: int, relocs: []lir.Reloc = nil) -> lir.Global {
    return lir.add_global(g.out, {name = name, size = len(bytes), align = align, bytes = bytes, relocs = relocs, private = true})
}

// The path of each source file as a C string, for the traps: in the order of the module file, the
// globals and the procedures.
@(private = "file")
declare_file_strings :: proc(g: ^Gen) {
    add :: proc(g: ^Gen, f: ^source.Source_File) {
        if f == nil || f in g.file_strings {
            return
        }
        n     := len(g.file_strings)
        bytes := make([]byte, len(f.path) + 1, g.allocator)
        copy(bytes, f.path)
        g.file_strings[f] = private_constant(g, n == 0 ? ".seam.file" : name(g, ".seam.file.%d", n), bytes, 1)
    }
    add(g, g.m.file)
    for gl in g.m.globals {
        add(g, gl.file)
    }
    for p in g.m.procs {
        add(g, p.file)
        for s in p.scopes {
            if s.inlined != nil {
                add(g, s.inlined.file)
            }
        }
    }
}

@(private = "file")
declare_strings :: proc(g: ^Gen) {
    g.strings = make([]lir.Global, len(g.m.strings), context.temp_allocator)
    for s, i in g.m.strings {
        if len(s) == 0 {
            g.strings[i] = NO_GLOBAL
            continue
        }
        g.strings[i] = private_constant(g, name(g, ".str.%d", i), transmute([]byte)strings.clone(s, g.allocator), 1)
    }
}

// The globals first, without bytes: an initializer can name any global.
@(private = "file")
declare_globals :: proc(g: ^Gen) {
    g.globals = make([]lir.Global, len(g.m.globals), context.temp_allocator)
    for gl, i in g.m.globals {
        info := lir.Global_Info{
            name         = name(g, "seam.g.%d.%s", i, gl.name),
            size         = max(gl.type.size, 1),
            align        = gl.type.size == 0 ? 1 : max(gl.type.align, 1),
            thread_local = gl.thread_local,
        }
        if gl.file != nil {
            info.debug_type = gl.type
            info.debug_name = gl.name
            info.file = gl.file
            info.span = gl.span
        }
        g.globals[i] = lir.add_global(g.out, info)
    }
}

@(private = "file")
init_globals :: proc(g: ^Gen) {
    for gl, i in g.m.globals {
        out := &g.out.globals[g.globals[i]]
        switch {
        case gl.type.size == 0:
        case gl.data != nil:
            out.bytes = make([]byte, gl.type.size, g.allocator)
            copy(out.bytes, gl.data.bytes)
            relocs := make([]lir.Reloc, len(gl.data.relocs), g.allocator)
            for r, k in gl.data.relocs {
                relocs[k] = {offset = r.offset, target = addr(g, r.target), addend = r.addend}
            }
            out.relocs = relocs
        case gl.value != nil:
            out.bytes, out.relocs = encode_value(g, gl.value, gl.type)
        }
    }
}

// The bytes and pointers of a constant value of type t.
@(private)
encode_value :: proc(g: ^Gen, v: ir.Value, t: ^types.Type) -> ([]byte, []lir.Reloc) {
    bytes  := make([]byte, t.size, g.allocator)
    relocs := make([dynamic]lir.Reloc, g.allocator)
    encode(g, bytes, &relocs, 0, v, t)
    return bytes, relocs[:]
}

@(private = "file")
encode :: proc(g: ^Gen, buf: []byte, relocs: ^[dynamic]lir.Reloc, offset: int, v: ir.Value, t: ^types.Type) {
    if v == nil || t.size == 0 {
        return
    }
    put :: proc(buf: []byte, offset: int, raw: u64, size: int) {
        for i in 0 ..< min(size, 8) {
            buf[offset + i] = byte(raw >> uint(i * 8))
        }
    }
    u := types.underlying(t)
    switch x in v {
    case ir.Zero:
    case ir.Const_Int:
        put(buf, offset, u.kind == .Bool ? (x.value != 0 ? 1 : 0) : u64(x.value), t.size)
    case ir.Const_Float:
        put(buf, offset, t.size == 4 ? u64(transmute(u32)f32(x.value)) : transmute(u64)x.value, t.size)
    case ir.Global, ir.Proc_Ref, ir.Slot:
        append(relocs, lir.Reloc{offset = offset, target = addr(g, v)})
    case ir.String_Ref:
        if g.strings[x] != NO_GLOBAL {
            append(relocs, lir.Reloc{offset = offset, target = g.strings[x]})
        }
        if u.kind == .String || u.kind == .Slice {
            put(buf, offset + 8, u64(len(g.m.strings[x])), 8)
        }
    case ir.Reg:
        unreachable()
    case ir.Agg_Ref:
        agg := g.m.aggregates[x]
        au  := types.underlying(agg.type)
        #partial switch au.kind {
        case .Struct:
            for elem, i in agg.elems {
                f := au.fields[i]
                if f.bit_size == 0 {
                    encode(g, buf, relocs, offset + f.offset, elem, f.type)
                    continue
                }
                // A #bits field: its bits go into the storage unit; the other bits keep their value.
                c, is_int := elem.(ir.Const_Int)
                if !is_int {
                    continue
                }
                for k in 0 ..< f.bit_size {
                    bit := f.bit_offset + k
                    if (u128(c.value) >> u128(k)) & 1 != 0 {
                        buf[offset + f.offset + bit / 8] |= 1 << uint(bit % 8)
                    }
                }
            }
        case .Array:
            for elem, i in agg.elems {
                encode(g, buf, relocs, offset + i * au.elem.size, elem, au.elem)
            }
        case .Union:
            if len(agg.elems) == 1 {
                encode(g, buf, relocs, offset, agg.elems[0], au.fields[agg.union_field].type)
            }
        case .Slice:
            if len(agg.elems) == 2 {
                // The data pointer: an address, or 8 bytes of an integer constant.
                encode(g, buf, relocs, offset, agg.elems[0], types.t_u64)
                encode(g, buf, relocs, offset + 8, agg.elems[1], types.t_s64)
            }
        }
    }
}

// A private constant with the bytes of a constant aggregate.
@(private)
agg_global :: proc(g: ^Gen, ref: ir.Agg_Ref) -> lir.Global {
    if gl, ok := g.agg_globals[ref]; ok {
        return gl
    }
    t             := g.m.aggregates[ref].type
    bytes, relocs := encode_value(g, ref, t)
    if len(bytes) == 0 {
        bytes = make([]byte, 1, g.allocator)
    }
    gl := lir.add_global(g.out, {name = name(g, ".agg.%d", ref), size = len(bytes), align = max(t.align, 1), bytes = bytes, relocs = relocs, private = true})
    g.agg_globals[ref] = gl
    return gl
}

// The table of the members of an enum for print: {value: s64, name: *u8, count: s64} for each member.
@(private)
enum_table :: proc(g: ^Gen, t: ^types.Type) -> lir.Global {
    if gl, ok := g.enum_tables[t]; ok {
        return gl
    }
    id     := len(g.enum_tables)
    bytes  := make([]byte, 24 * len(t.members), g.allocator)
    relocs := make([dynamic]lir.Reloc, g.allocator)
    for member, j in t.members {
        bits := u64(enum_member_bits(member.value, t.elem))
        for k in 0 ..< 8 {
            bytes[24 * j + k] = byte(bits >> uint(k * 8))
        }
        if len(member.name) == 0 {
            continue
        }
        str := private_constant(g, name(g, ".enum.%d.name.%d", id, j), transmute([]byte)strings.clone(member.name, g.allocator), 1)
        append(&relocs, lir.Reloc{offset = 24 * j + 8, target = str})
        n := u64(len(member.name))
        for k in 0 ..< 8 {
            bytes[24 * j + 16 + k] = byte(n >> uint(k * 8))
        }
    }
    gl := private_constant(g, name(g, ".enum.%d.table", id), bytes, 8, relocs[:])
    g.enum_tables[t] = gl
    return gl
}

// The value of an enum member as the s64 or u64 bits of its backing type.
@(private)
enum_member_bits :: proc(value: i128, backing: ^types.Type) -> i64 {
    if backing.signed {
        switch backing.size {
        case 1:
            return i64(i8(u8(value)))
        case 2:
            return i64(i16(u16(value)))
        case 4:
            return i64(i32(u32(value)))
        }
        return i64(u64(value))
    }
    switch backing.size {
    case 1:
        return i64(u8(value))
    case 2:
        return i64(u16(value))
    case 4:
        return i64(u32(value))
    }
    return i64(u64(value))
}

// The symbol of a procedure.
@(private = "file")
proc_symbol :: proc(g: ^Gen, p: ^ir.Proc) -> string {
    if p.c_name != "" {
        return p.c_name
    }
    return name(g, "seam.%s", p.name)
}

// True for a #cold Seam procedure: it uses the cold convention (preserve_most), so its callers keep
// their values in registers across the call. #c_call and #export procedures keep the C convention.
@(private)
is_cold_conv :: proc(p: ^ir.Proc) -> bool {
    return p.cold && p.c_name == "" && !types.underlying(p.type).c_call
}

// All procedures first, without bodies: a body or an initializer can name any procedure. One
// declaration for each C symbol; the checker makes sure that they have one type.
@(private = "file")
declare_procs :: proc(g: ^Gen) {
    g.procs = make([]lir.Proc_Ref, len(g.m.procs), context.temp_allocator)
    foreign_procs := make(map[string]lir.Proc_Ref, context.temp_allocator)
    for p, i in g.m.procs {
        sig := proc_sig(g, p.type)
        if ir.is_foreign(p) {
            if ref, seen := foreign_procs[p.c_name]; seen {
                g.procs[i] = ref
                continue
            }
            _, ref := lir.add_proc(g.out, p.c_name, sig, .Foreign, g.allocator)
            foreign_procs[p.c_name] = ref
            g.procs[i] = ref
            continue
        }
        linkage := lir.Linkage.Internal
        if p.export {
            linkage = g.opts.shared_library && g.target == .Win64 ? .Dll_Export : .Export
        }
        lp, ref := lir.add_proc(g.out, proc_symbol(g, p), sig, linkage, g.allocator)
        lp.cold = p.cold
        lp.cold_conv = is_cold_conv(p)
        lp.debug_type = p.type
        lp.debug_name = p.debug_name != "" ? p.debug_name : p.name
        lp.file = p.file != nil ? p.file : g.m.file
        lp.span = p.span
        g.procs[i] = ref
    }
}

// A procedure used as a value. A procedure with the cold convention is used through a wrapper with
// the default convention, because a call through a procedure value does not know the convention.
@(private)
proc_value :: proc(g: ^Gen, ref: ir.Proc_Ref) -> lir.Proc_Ref {
    p := g.m.procs[ref]
    if !is_cold_conv(p) {
        return g.procs[ref]
    }
    if w, ok := g.cold_wrappers[ref]; ok {
        return w
    }
    callee := g.out.procs[g.procs[ref]]
    lp, w  := lir.add_proc(g.out, name(g, "seam.%s.value", p.name), callee.sig, .Internal, g.allocator)
    g.cold_wrappers[ref] = w
    lp.param_names = seam_param_names(g, p.type)
    lir.make_body(g.out, lp)
    sig  := g.out.sigs[callee.sig]
    args := make([]lir.Value, len(sig.params) + 1, context.temp_allocator)
    args[0] = g.procs[ref]
    for _, i in sig.params {
        args[i + 1] = lir.param(i)
    }
    r       := lir.emit(g.out, lp, 0, {op = .Call, sig = callee.sig, flags = {.Cold_Call, .Tail}, args = args, scope = lir.NO_SCOPE})
    results := make([]lir.Value, len(sig.results), context.temp_allocator)
    for &x, k in results {
        x = r + lir.Reg(k)
    }
    lir.emit(g.out, lp, 0, {op = .Ret, args = results, scope = lir.NO_SCOPE})
    return w
}

// The C main: it calls the Seam main with a copy of the default context.
@(private = "file")
gen_entry_point :: proc(g: ^Gen, main_ref: ir.Proc_Ref) {
    p     := g.m.procs[main_ref]
    sig   := lir.add_sig(g.out, {conv = .C, results = {lir.I32}})
    lp, _ := lir.add_proc(g.out, "main", sig, .Export, g.allocator)
    lir.make_body(g.out, lp)
    g.lp = lp
    g.cur = 0
    g.cur_seam_block = -1
    g.scope = lir.NO_SCOPE
    args := make([dynamic]lir.Value, context.temp_allocator)
    append(&args, g.procs[main_ref])
    if ir.has_context_param(g.m, p.type) {
        ctx_t := g.m.globals[g.m.default_context].type
        ctx   := lir.add_slot(lp, ctx_t.size, ctx_t.align, "ctx")
        copy_mem(g, ctx, g.globals[g.m.default_context], ctx_t)
        append(&args, ctx)
    }
    flags: lir.Instr_Flags
    if is_cold_conv(p) {
        flags = {.Cold_Call}
    }
    emit(g, {op = .Call, sig = g.out.procs[g.procs[main_ref]].sig, flags = flags, args = args[:]})
    emit(g, {op = .Ret, args = {lir.Const_Int{0}}})
}
