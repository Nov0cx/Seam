// Seam IR interpreter. Slots, globals and strings live in real host memory
// with the layout from types, so pointers are real host addresses.
package interp

import "core:fmt"
import "core:io"
import "core:mem"
import vmem "core:mem/virtual"
import "core:strings"

import "seam:compiler/diag"
import "seam:compiler/ir"
import "seam:compiler/source"
import "seam:compiler/types"

DEFAULT_MAX_CALL_DEPTH :: 1024

// Gives the source file with a path, or nil.
File_Resolver :: struct {
    find: proc(user_data: rawptr, path: string) -> ^source.Source_File,
    data: rawptr,
}

// Runs a #compiler procedure. args are the addresses of the arguments, then of the result.
// Errors go to the machine through call_error; the call returns false after one.
Compiler_Handler :: struct {
    call: proc(data: rawptr, mach: ^Machine, id: ir.Compiler_Proc, args: []uintptr, span: source.Span) -> bool,
    data: rawptr,
}

Options :: struct {
    max_call_depth: int,              // 0 uses DEFAULT_MAX_CALL_DEPTH
    max_steps:      i64,              // executed instructions; 0: no limit
    max_memory:     int,              // bytes of globals, strings and dynamic arrays; 0: no limit
    resolver:       Foreign_Resolver, // #foreign calls; without resolve they are an error
    files:          File_Resolver,    // the files of compilerReport locations
    compiler:       Compiler_Handler, // #compiler calls; without call they are an error
}
@(private = "file")
Raw_Slice :: struct {
    data:  uintptr,
    count: i64,
}
#assert(size_of(Raw_Slice) == 16)
#assert(offset_of(Raw_Slice, data) == 0)
#assert(offset_of(Raw_Slice, count) == 8)

@(private = "file")
Raw_Dyn_Array :: struct {
    data:      uintptr,
    count:     i64,
    allocated: i64,
}
#assert(size_of(Raw_Dyn_Array) == 24)
#assert(offset_of(Raw_Dyn_Array, data) == 0)
#assert(offset_of(Raw_Dyn_Array, count) == 8)
#assert(offset_of(Raw_Dyn_Array, allocated) == 16)

@(private = "file")
Reg_Value :: struct {
    bits:  u64,
    bytes: []byte,
    tuple: []Reg_Value,
}

@(private = "file")
Tuple_Layout :: struct {
    reg:          ir.Reg,
    elem_offsets: []int, // byte offset in frame's reg_buf; -1 when not an aggregate
}

@(private = "file")
Proc_Layout :: struct {
    slot_offsets: []int,
    slots_size:   int,
    slots_align:  int,
    reg_offsets:  []int, // byte offset in frame's reg_buf; -1 when not an aggregate
    reg_buf_size: int,
    tuples:       []Tuple_Layout,
}

@(private)
Frame :: struct {
    p:        ^ir.Proc,
    regs:     []Reg_Value,
    slots:    []uintptr,
    block:    ir.Block_Id,
    pc:       int,
    mark:     vmem.Arena_Temp,
    out_dst:  ^Reg_Value,
    out_type: ^types.Type,
}

// The state of one interpreter. Fields are internal: use machine_init, machine_call, machine_region
// and machine_destroy.
Machine :: struct {
    m:              ^ir.Module,
    diags:          ^diag.Diagnostics,
    out:            io.Writer,
    max_call_depth: int,
    max_steps:      i64,
    steps:          i64,
    max_memory:     int,
    data_arena:     vmem.Arena,
    stack_arena:    vmem.Arena,
    globals:        []uintptr,
    string_ptrs:    []uintptr,
    strings_start:  uintptr,
    strings_end:    uintptr,
    layouts:        []Proc_Layout,
    frames:         [dynamic]Frame,
    tail_args:      [dynamic][2]u64, // the arguments of a tail call while its caller frame is removed
    resolver:       Foreign_Resolver,
    files:          File_Resolver,
    compiler:       Compiler_Handler,
    foreign_fns:    map[ir.Proc_Ref]rawptr,
}

// Finds and runs 'main' in m. Output from Print goes to out.
// Runtime errors are added to diags.
run_main :: proc(m: ^ir.Module, diags: ^diag.Diagnostics, out: io.Writer, opts := Options{}) -> bool {
    for p, i in m.procs {
        if p.name != "main" {
            continue
        }
        if len(p.type.params) != 0 || len(p.type.results) != 0 {
            diag.error(diags, p.file != nil ? p.file : m.file, p.span, "'main' must have no parameters and no return values")
            return false
        }
        if p.type.c_call {
            diag.error(diags, p.file != nil ? p.file : m.file, p.span, "'main' cannot be #c_call")
            return false
        }
        return run_proc(m, ir.Proc_Ref(i), diags, out, opts)
    }
    diag.error(diags, m.file, {0, 0}, "no 'main' procedure found")
    return false
}

// Runs a parameterless procedure in m. A procedure with a context gets a copy of the default context.
// Output from Print goes to out. Runtime errors are added to diags.
run_proc :: proc(m: ^ir.Module, ref: ir.Proc_Ref, diags: ^diag.Diagnostics, out: io.Writer, opts := Options{}) -> bool {
    mach: Machine
    if !machine_init(&mach, m, diags, out, opts) {
        return false
    }
    defer machine_destroy(&mach)
    return machine_call(&mach, ref, nil)
}

// Makes the memory of m (globals and strings) and the frame layouts. Call machine_destroy after it, also
// when it fails.
machine_init :: proc(mach: ^Machine, m: ^ir.Module, diags: ^diag.Diagnostics, out: io.Writer, opts := Options{}) -> bool {
    mach^ = {
        m              = m,
        diags          = diags,
        out            = out,
        max_call_depth = opts.max_call_depth > 0 ? opts.max_call_depth : DEFAULT_MAX_CALL_DEPTH,
        max_steps      = opts.max_steps,
        max_memory     = opts.max_memory,
        resolver       = opts.resolver,
        files          = opts.files,
        compiler       = opts.compiler,
    }
    if vmem.arena_init_growing(&mach.data_arena) != nil || vmem.arena_init_growing(&mach.stack_arena) != nil {
        diag.error(diags, m.file, {0, 0}, "out of memory")
        return false
    }
    if !init_module(mach) {
        return false
    }
    mach.frames = make([dynamic]Frame, 0, min(mach.max_call_depth, 64), vmem.arena_allocator(&mach.data_arena))
    return check_memory(mach, {})
}

machine_destroy :: proc(mach: ^Machine) {
    vmem.arena_destroy(&mach.stack_arena)
    vmem.arena_destroy(&mach.data_arena)
}

// Runs the procedure ref. args are the bits of its parameters: integers, floats as bits, pointers.
// A procedure with a context gets a copy of the default context.
machine_call :: proc(mach: ^Machine, ref: ir.Proc_Ref, args: []u64) -> bool {
    m := mach.m
    p := m.procs[ref]
    assert(len(args) == len(p.type.params))
    if !push_frame(mach, ref, nil, nil, nil, nil, p.span) {
        return false
    }
    for a, i in args {
        mach.frames[0].regs[i].bits = a
    }
    if ir.has_context_param(m, p.type) {
        // The code gets a copy of the default context whose allocator is the machine allocator.
        // Dynamic arrays allocate in data_arena.
        ctx_t := m.globals[m.default_context].type
        ctx   := machine_alloc(mach, ctx_t.size, ctx_t.align)
        if ctx == 0 {
            return false
        }
        mem.copy(rawptr(ctx), rawptr(mach.globals[m.default_context]), ctx_t.size)
        for f in types.underlying(ctx_t).fields {
            if f.name == "Allocator" && f.type.size == 16 {
                (^[2]u64)(ctx + uintptr(f.offset))^ = {MACHINE_ALLOCATOR, 0}
            }
        }
        mach.frames[0].regs[ir.context_param(p)].bits = u64(ctx)
    }
    return exec_loop(mach)
}

// The procedure value of the machine allocator, which machine_call puts into context.Allocator.
// It is no procedure of the module: Call runs machine_allocator_call for it.
MACHINE_ALLOCATOR :: max(u64)

// An AllocatorProc call to the machine allocator. Blocks come from machine_alloc and live until
// machine_destroy, so a #run result can point into them. Free does nothing.
@(private = "file")
machine_allocator_call :: proc(interp: ^Machine, frame: ^Frame, instr: ^ir.Instr) -> bool {
    // The values of AllocatorMode in modules/Memory/Memory.sm.
    ALLOCATE  :: 0
    RESIZE    :: 1
    CAPS      :: 6
    CAPS_FREE :: 1

    args     := instr.args[1:]
    mode     := eval_scalar(interp, frame, args[0], types.t_u8)
    size     := to_signed(eval_scalar(interp, frame, args[1], types.t_s64), 8)
    old_size := to_signed(eval_scalar(interp, frame, args[2], types.t_s64), 8)
    old      := uintptr(eval_scalar(interp, frame, args[3], types.t_u64))
    align    := to_signed(eval_scalar(interp, frame, args[4], types.t_s64), 8)
    result: uintptr
    switch mode {
    case ALLOCATE, RESIZE:
        if size < 0 {
            return runtime_error(interp, instr.span, "allocation of a negative size %d", size)
        }
        if align <= 0 || align & (align - 1) != 0 {
            align = 16
        }
        result = machine_alloc(interp, int(size), int(align))
        if result == 0 {
            return false
        }
        if mode == RESIZE && old != 0 {
            mem.copy(rawptr(result), rawptr(old), int(min(old_size, size)))
        }
    case CAPS:
        result = CAPS_FREE
    }
    if instr.dst != ir.NO_REG {
        frame.regs[instr.dst].bits = u64(result)
    }
    return true
}

// Zeroed memory that lives until machine_destroy. Returns 0 and adds an error when there is no memory.
machine_alloc :: proc(mach: ^Machine, size, align: int) -> uintptr {
    buf, err := mem.alloc_bytes(max(size, 1), max(align, 1), vmem.arena_allocator(&mach.data_arena))
    if err != nil {
        diag.error(mach.diags, mach.m.file, {0, 0}, "out of memory")
        return 0
    }
    if !check_memory(mach, {}) {
        return 0
    }
    return uintptr(raw_data(buf))
}

Region_Kind :: enum u8 {
    None,   // not memory of the machine
    Global, // index: the global
    String, // index: the string constant
    Data,   // memory from machine_alloc or a dynamic array
    Stack,  // slots of a frame, also of a frame that returned
}

Region :: struct {
    kind:  Region_Kind,
    index: int,
    base:  uintptr, // Global and String: the start of the item
}

// The memory that [addr, addr+size) is in. A range that is only partly in one item is None.
machine_region :: proc(mach: ^Machine, addr: uintptr, size: int) -> Region {
    end := addr + uintptr(max(size, 0))
    for g, i in mach.globals {
        g_end := g + uintptr(max(mach.m.globals[i].type.size, 1))
        if addr >= g && addr < g_end {
            return end <= g_end ? {.Global, i, g} : {}
        }
    }
    for s, i in mach.string_ptrs {
        s_end := s + uintptr(len(mach.m.strings[i]))
        if s != 0 && addr >= s && addr < s_end {
            return end <= s_end ? {.String, i, s} : {}
        }
    }
    in_arena :: proc(arena: ^vmem.Arena, addr, end: uintptr) -> bool {
        for b := arena.curr_block; b != nil; b = b.prev {
            base := uintptr(b.base)
            if addr >= base && end <= base + uintptr(b.reserved) {
                return true
            }
        }
        return false
    }
    if in_arena(&mach.data_arena, addr, end) {
        return {kind = .Data}
    }
    if in_arena(&mach.stack_arena, addr, end) {
        return {kind = .Stack}
    }
    return {}
}

@(private = "file")
check_memory :: proc(mach: ^Machine, span: source.Span) -> bool {
    if mach.max_memory > 0 && int(vmem.arena_total_used(&mach.data_arena)) > mach.max_memory {
        return runtime_error(mach, span, "memory limit of %d bytes exceeded", mach.max_memory)
    }
    return true
}
@(private = "file")
init_module :: proc(interp: ^Machine) -> bool {
    m     := interp.m
    alloc := vmem.arena_allocator(&interp.data_arena)

    // String constants in one contiguous block of real host memory.
    interp.string_ptrs = make([]uintptr, len(m.strings), alloc)
    total_str := 0
    for s in m.strings {
        total_str += len(s)
    }
    if total_str > 0 {
        buf, err := mem.alloc_bytes(total_str, 1, alloc)
        if err != nil {
            diag.error(interp.diags, m.file, {0, 0}, "out of memory")
            return false
        }
        base := uintptr(raw_data(buf))
        interp.strings_start = base
        interp.strings_end = base + uintptr(total_str)
        pos := 0
        for s, i in m.strings {
            if len(s) == 0 {
                continue
            }
            copy(buf[pos:], s)
            interp.string_ptrs[i] = base + uintptr(pos)
            pos += len(s)
        }
    }

    // Pass 1: lay out all globals in real host memory so forward references resolve.
    interp.globals = make([]uintptr, len(m.globals), alloc)
    if len(m.globals) > 0 {
        offsets := make([]int, len(m.globals), alloc)
        offset  := 0
        align   := 1
        for g, i in m.globals {
            a := max(g.type.align, 1)
            offset = types.align_forward(offset, a)
            offsets[i] = offset
            offset += max(g.type.size, 1)
            align = max(align, a)
        }
        buf, err := mem.alloc_bytes(offset, align, alloc)
        if err != nil {
            diag.error(interp.diags, m.file, {0, 0}, "out of memory")
            return false
        }
        base := uintptr(raw_data(buf))
        for off, i in offsets {
            interp.globals[i] = base + uintptr(off)
        }
    }

    // Pass 2: write global initializers.
    for g, i in m.globals {
        if g.data != nil {
            write_const_data(interp, interp.globals[i], g.data)
        } else {
            write_const_mem(interp, interp.globals[i], g.value, g.type)
        }
    }

    // Precompute frame layouts for all procedures.
    interp.layouts = make([]Proc_Layout, len(m.procs), alloc)
    for p, i in m.procs {
        interp.layouts[i] = build_proc_layout(p, alloc)
    }
    return true
}

// Writes a constant into the bits of a #bits field; the other bits of the unit keep their value.
@(private = "file")
write_const_bits :: proc(interp: ^Machine, unit: uintptr, val: ir.Value, f: types.Field) {
    if _, is_zero := val.(ir.Zero); is_zero || val == nil {
        return
    }
    size := f.type.size
    mask := ((u64(1) << u64(f.bit_size)) - 1) << u64(f.bit_offset)
    if f.bit_size == 64 {
        mask = max(u64)
    }
    old: u64
    mem.copy(&old, rawptr(unit), size)
    v := eval_scalar(interp, nil, val, f.type) << u64(f.bit_offset)
    old = (old & ~mask) | (v & mask)
    mem.copy(rawptr(unit), &old, size)
}

@(private = "file")
write_const_data :: proc(interp: ^Machine, addr: uintptr, data: ^ir.Const_Data) {
    mem.copy(rawptr(addr), raw_data(data.bytes), len(data.bytes))
    for r in data.relocs {
        ptr: u64
        #partial switch t in r.target {
        case ir.Global:
            ptr = u64(interp.globals[t] + uintptr(r.addend))
        case ir.Proc_Ref:
            ptr = eval_scalar(interp, nil, r.target, nil)
        }
        mem.copy(rawptr(addr + uintptr(r.offset)), &ptr, size_of(ptr))
    }
}

@(private = "file")
write_const_mem :: proc(interp: ^Machine, addr: uintptr, val: ir.Value, t: ^types.Type) {
    if val == nil || t.size == 0 {
        return
    }
    switch x in val {
    case ir.Zero:
    // Memory from the arena is already zeroed.
    case ir.String_Ref:
        raw := Raw_Slice{interp.string_ptrs[x], i64(len(interp.m.strings[x]))}
        mem.copy(rawptr(addr), &raw, size_of(Raw_Slice))
    case ir.Agg_Ref:
        agg := interp.m.aggregates[x]
        au  := types.underlying(agg.type)
        #partial switch au.kind {
        case .Struct:
            for elem, i in agg.elems {
                f := au.fields[i]
                if f.bit_size > 0 {
                    write_const_bits(interp, addr + uintptr(f.offset), elem, f)
                } else {
                    write_const_mem(interp, addr + uintptr(f.offset), elem, f.type)
                }
            }
        case .Array:
            for elem, i in agg.elems {
                write_const_mem(interp, addr + uintptr(i * au.elem.size), elem, au.elem)
            }
        case .Union:
            if len(agg.elems) == 1 {
                f := au.fields[agg.union_field]
                write_const_mem(interp, addr, agg.elems[0], f.type)
            }
        case .Slice:
            if len(agg.elems) == 2 {
                raw := Raw_Slice{
                    data  = uintptr(eval_scalar(interp, nil, agg.elems[0], types.t_u64)),
                    count = i64(eval_scalar(interp, nil, agg.elems[1], types.t_s64)),
                }
                mem.copy(rawptr(addr), &raw, size_of(Raw_Slice))
            }
        }
    case ir.Const_Int, ir.Const_Float, ir.Global, ir.Proc_Ref:
        v := eval_scalar(interp, nil, val, t)
        mem.copy(rawptr(addr), &v, t.size)
    case ir.Reg, ir.Slot:
        unreachable()
    }
}

@(private = "file")
build_proc_layout :: proc(p: ^ir.Proc, alloc: mem.Allocator) -> Proc_Layout {
    if ir.is_foreign(p) {
        return {}
    }
    layout := Proc_Layout{
        slot_offsets = make([]int, len(p.slots), alloc),
        slots_align  = 1,
        reg_offsets  = make([]int, len(p.reg_types), alloc),
    }
    for i in 0 ..< len(layout.reg_offsets) {
        layout.reg_offsets[i] = -1
    }

    offset := 0
    for s, i in p.slots {
        a := max(s.type.align, 1)
        offset = types.align_forward(offset, a)
        layout.slot_offsets[i] = offset
        offset += max(s.type.size, 1)
        layout.slots_align = max(layout.slots_align, a)
    }
    layout.slots_size = offset

    reg_buf := 0
    for t, i in p.type.params {
        if is_aggregate(t) && t.size > 0 && !ir.param_by_ref(p.type, i) {
            reg_buf = types.align_forward(reg_buf, max(t.align, 1))
            layout.reg_offsets[i] = reg_buf
            reg_buf += t.size
        }
    }

    tuples := make([dynamic]Tuple_Layout, alloc)
    for block in p.blocks {
        for instr in block.instrs {
            if instr.dst == ir.NO_REG || instr.op == .Field_Addr || instr.op == .Index_Addr {
                continue
            }
            r := int(instr.dst)
            t := p.reg_types[r]
            if t.kind == .Tuple {
                elem_offsets := make([]int, len(t.results), alloc)
                for rt, j in t.results {
                    if is_aggregate(rt) && rt.size > 0 {
                        reg_buf = types.align_forward(reg_buf, max(rt.align, 1))
                        elem_offsets[j] = reg_buf
                        reg_buf += rt.size
                    } else {
                        elem_offsets[j] = -1
                    }
                }
                append(&tuples, Tuple_Layout{reg = instr.dst, elem_offsets = elem_offsets})
            } else if is_aggregate(t) && t.size > 0 {
                reg_buf = types.align_forward(reg_buf, max(t.align, 1))
                layout.reg_offsets[r] = reg_buf
                reg_buf += t.size
            }
        }
    }
    layout.reg_buf_size = reg_buf
    layout.tuples = tuples[:]
    return layout
}

@(private = "file")
push_frame :: proc(interp: ^Machine, ref: ir.Proc_Ref, caller: ^Frame, call_args: []ir.Value, out_dst: ^Reg_Value, out_type: ^types.Type, call_span: source.Span) -> bool {
    if len(interp.frames) >= interp.max_call_depth {
        return runtime_error(interp, call_span, "call depth limit exceeded")
    }

    mark        := vmem.arena_temp_begin(&interp.stack_arena)
    p           := interp.m.procs[ref]
    layout      := &interp.layouts[ref]
    stack_alloc := vmem.arena_allocator(&interp.stack_arena)

    frame := Frame{
        p        = p,
        regs     = make([]Reg_Value, len(p.reg_types), stack_alloc),
        slots    = make([]uintptr, len(p.slots), stack_alloc),
        mark     = mark,
        out_dst  = out_dst,
        out_type = out_type,
    }

    if layout.slots_size > 0 {
        raw, err := mem.alloc_bytes(layout.slots_size, layout.slots_align, stack_alloc)
        if err != nil {
            vmem.arena_temp_end(mark)
            return runtime_error(interp, call_span, "out of memory")
        }
        base := uintptr(raw_data(raw))
        for off, i in layout.slot_offsets {
            frame.slots[i] = base + uintptr(off)
        }
    }

    reg_buf: []byte
    if layout.reg_buf_size > 0 {
        err: mem.Allocator_Error
        reg_buf, err = mem.alloc_bytes(layout.reg_buf_size, 8, stack_alloc)
        if err != nil {
            vmem.arena_temp_end(mark)
            return runtime_error(interp, call_span, "out of memory")
        }
        for off, i in layout.reg_offsets {
            if off >= 0 {
                frame.regs[i].bytes = reg_buf[off:off + p.reg_types[i].size]
            }
        }
    }
    for tl in layout.tuples {
        tt    := p.reg_types[tl.reg]
        tuple := make([]Reg_Value, len(tt.results), stack_alloc)
        for off, j in tl.elem_offsets {
            if off >= 0 {
                tuple[j].bytes = reg_buf[off:off + tt.results[j].size]
            }
        }
        frame.regs[tl.reg].tuple = tuple
    }

    // Parameters are the first registers of the frame.
    if caller != nil {
        for arg, i in call_args {
            if ir.is_addr_param(interp.m, p, ir.Reg(i)) {
                frame.regs[i].bits = u64(eval_addr(interp, caller, arg))
            } else {
                write_reg(interp, caller, &frame.regs[i], arg, p.reg_types[i])
            }
        }
    }

    append(&interp.frames, frame)
    return true
}

// Replaces frame, the last frame, with a frame of the callee that gives its results to the caller of
// frame. A by-value argument is at most 16 bytes.
@(private = "file")
tail_call :: proc(interp: ^Machine, frame: ^Frame, ref: ir.Proc_Ref, instr: ir.Instr) -> bool {
    p    := interp.m.procs[ref]
    args := instr.args[1:]
    if interp.tail_args.allocator.procedure == nil {
        interp.tail_args = make([dynamic][2]u64, vmem.arena_allocator(&interp.data_arena))
    }
    resize(&interp.tail_args, len(args))
    for arg, i in args {
        staged := &interp.tail_args[i]
        t      := p.reg_types[i]
        switch {
        case ir.is_addr_param(interp.m, p, ir.Reg(i)):
            staged[0] = u64(eval_addr(interp, frame, arg))
        case is_aggregate(t):
            if t.size > 0 {
                store_aggregate(interp, frame, uintptr(staged), arg, t)
            }
        case:
            staged[0] = eval_scalar(interp, frame, arg, t)
        }
    }

    out_dst, out_type, mark := frame.out_dst, frame.out_type, frame.mark
    pop(&interp.frames)
    vmem.arena_temp_end(mark)
    if !push_frame(interp, ref, nil, nil, out_dst, out_type, instr.span) {
        return false
    }
    callee := &interp.frames[len(interp.frames) - 1]
    for &staged, i in interp.tail_args {
        t := p.reg_types[i]
        if is_aggregate(t) && !ir.is_addr_param(interp.m, p, ir.Reg(i)) {
            mem.copy(raw_data(callee.regs[i].bytes), &staged, t.size)
        } else {
            callee.regs[i].bits = staged[0]
        }
    }
    return true
}

@(private = "file")
exec_loop :: proc(interp: ^Machine) -> bool {
    for len(interp.frames) > 0 {
        frame := &interp.frames[len(interp.frames) - 1]
        instr := frame.p.blocks[frame.block].instrs[frame.pc]
        frame.pc += 1
        if interp.max_steps > 0 {
            interp.steps += 1
            if interp.steps > interp.max_steps {
                return runtime_error(interp, instr.span, "step limit of %d instructions exceeded", interp.max_steps)
            }
        }

        switch instr.op {
        case .Add, .Sub, .Mul, .Div_S, .Div_U, .Div_F, .Rem_S, .Rem_U, .And, .Or, .Xor, .Shl, .Shr_S, .Shr_U:
            res, ok := exec_binary(interp, frame, instr)
            if !ok {
                return false
            }
            frame.regs[instr.dst].bits = res

        case .Neg:
            base := int_base(instr.type)
            a    := eval_scalar(interp, frame, instr.args[0], instr.type)
            if base.kind == .Float {
                if base.size == 4 {
                    frame.regs[instr.dst].bits = u64(transmute(u32)(-transmute(f32)u32(a)))
                } else {
                    frame.regs[instr.dst].bits = transmute(u64)(-transmute(f64)a)
                }
            } else {
                frame.regs[instr.dst].bits = (0 - a) & mask_for_size(base.size)
            }

        case .Not:
            a := eval_scalar(interp, frame, instr.args[0], instr.type)
            if types.underlying(instr.type).kind == .Bool {
                frame.regs[instr.dst].bits = a == 0 ? 1 : 0
            } else {
                frame.regs[instr.dst].bits = (~a) & mask_for_size(int_base(instr.type).size)
            }

        case .Cmp:
            frame.regs[instr.dst].bits = exec_cmp(interp, frame, instr) ? 1 : 0

        case .Trunc, .Zext, .Sext, .F_Trunc, .F_Ext, .S_To_F, .U_To_F, .F_To_S, .F_To_U, .Ptr_To_Int, .Int_To_Ptr, .Ptr_Cast:
            frame.regs[instr.dst].bits = exec_conv(interp, frame, instr)

        case .Load:
            addr := eval_addr(interp, frame, instr.args[0])
            if addr == 0 {
                return runtime_error(interp, instr.span, "null pointer dereference")
            }
            t := instr.type
            if t.size == 0 {
                // Nothing to read for zero-size types.
            } else if is_aggregate(t) {
                mem.copy(raw_data(frame.regs[instr.dst].bytes), rawptr(addr), t.size)
            } else {
                v: u64 = 0
                mem.copy(&v, rawptr(addr), t.size)
                frame.regs[instr.dst].bits = v
            }

        case .Store:
            addr := eval_addr(interp, frame, instr.args[0])
            if addr == 0 {
                return runtime_error(interp, instr.span, "null pointer dereference")
            }
            t := instr.type
            if t.size == 0 {
                // Nothing to write for zero-size types.
            } else if !check_writable(interp, addr, t.size, instr.span) {
                return false
            } else if is_aggregate(t) {
                store_aggregate(interp, frame, addr, instr.args[1], t)
            } else {
                v := eval_scalar(interp, frame, instr.args[1], t)
                mem.copy(rawptr(addr), &v, t.size)
            }

        // #run code has one thread: atomics are plain memory operations.
        case .Atomic_Load, .Atomic_Store, .Atomic_RMW, .Atomic_Cmpxchg:
            if !exec_atomic(interp, frame, instr) {
                return false
            }

        case .Fence, .Cpu_Relax:

        case .Field_Addr:
            base_addr := eval_addr(interp, frame, instr.args[0])
            if base_addr == 0 {
                return runtime_error(interp, instr.span, "null pointer dereference")
            }
            base_type := address_pointee(interp, frame, instr.args[0])
            offset    := field_offset(base_type, instr.index)
            frame.regs[instr.dst].bits = u64(base_addr + uintptr(offset))

        case .Index_Addr:
            base_addr := eval_addr(interp, frame, instr.args[0])
            idx       := to_signed(eval_scalar(interp, frame, instr.args[1], types.t_s64), 8)
            byte_off  := idx * i64(instr.type.size)
            frame.regs[instr.dst].bits = u64(base_addr + uintptr(byte_off))

        case .Extract:
            exec_extract(interp, frame, instr)

        case .Make_Tuple:
            dst := &frame.regs[instr.dst]
            for arg, i in instr.args {
                write_reg(interp, frame, &dst.tuple[i], arg, instr.type.results[i])
            }

        case .Call:
            bits := eval_proc_bits(frame, instr.args[0])
            if bits == 0 {
                return runtime_error(interp, instr.span, "call to null procedure")
            }
            if bits == MACHINE_ALLOCATOR {
                if !machine_allocator_call(interp, frame, &instr) {
                    return false
                }
                continue
            }
            if bits - 1 >= u64(len(interp.m.procs)) {
                return runtime_error(interp, instr.span, "call of a procedure value that is not a procedure of the program")
            }
            callee_ref := ir.Proc_Ref(bits - 1)
            if callee := interp.m.procs[callee_ref]; ir.is_foreign(callee) {
                if !call_foreign(interp, frame, callee_ref, callee, instr) {
                    return false
                }
                continue
            }
            if instr.tail {
                if !tail_call(interp, frame, callee_ref, instr) {
                    return false
                }
                continue
            }
            dst := instr.dst != ir.NO_REG ? &frame.regs[instr.dst] : nil
            if !push_frame(interp, callee_ref, frame, instr.args[1:], dst, instr.type, instr.span) {
                return false
            }

        case .Bounds_Check:
            idx   := to_signed(eval_scalar(interp, frame, instr.args[0], types.t_s64), 8)
            count := to_signed(eval_scalar(interp, frame, instr.args[1], types.t_s64), 8)
            if idx < 0 || idx >= count {
                return runtime_error(interp, instr.span, "index %d out of bounds 0..<%d", idx, count)
            }

        case .Slice_Bounds_Check:
            lo        := to_signed(eval_scalar(interp, frame, instr.args[0], types.t_s64), 8)
            hi        := to_signed(eval_scalar(interp, frame, instr.args[1], types.t_s64), 8)
            inclusive := instr.index != 0
            if len(instr.args) == 3 {
                count := to_signed(eval_scalar(interp, frame, instr.args[2], types.t_s64), 8)
                bad   := lo < 0 || lo > hi || (inclusive ? hi >= count : hi > count)
                if bad {
                    return runtime_error(interp, instr.span, "slice bounds %d%s%d out of range 0..<%d", lo, inclusive ? "..=" : "..<", hi, count)
                }
            } else if lo < 0 || lo > hi {
                return runtime_error(interp, instr.span, "slice bounds %d%s%d are invalid", lo, inclusive ? "..=" : "..<", hi)
            }

        case .Array_Reserve:
            addr := eval_addr(interp, frame, instr.args[0])
            if addr == 0 {
                return runtime_error(interp, instr.span, "null pointer dereference")
            }
            new_cap := to_signed(eval_scalar(interp, frame, instr.args[1], types.t_s64), 8)
            if new_cap < 0 {
                return runtime_error(interp, instr.span, "negative array capacity %d", new_cap)
            }
            arr: Raw_Dyn_Array
            mem.copy(&arr, rawptr(addr), size_of(Raw_Dyn_Array))
            if new_cap > arr.allocated {
                elem_t    := types.underlying(instr.type).elem
                elem_size := max(elem_t.size, 0)
                elem_aln  := max(elem_t.align, 1)
                if elem_size > 0 {
                    alloc    := vmem.arena_allocator(&interp.data_arena)
                    buf, err := mem.alloc_bytes(int(new_cap) * elem_size, elem_aln, alloc)
                    if err != nil {
                        return runtime_error(interp, instr.span, "out of memory")
                    }
                    if arr.count > 0 && arr.data != 0 {
                        mem.copy(raw_data(buf), rawptr(arr.data), int(arr.count) * elem_size)
                    }
                    arr.data = uintptr(raw_data(buf))
                }
                arr.allocated = new_cap
                if !check_writable(interp, addr, size_of(Raw_Dyn_Array), instr.span) {
                    return false
                }
                mem.copy(rawptr(addr), &arr, size_of(Raw_Dyn_Array))
                if !check_memory(interp, instr.span) {
                    return false
                }
            }

        case .Array_Free:
            addr := eval_addr(interp, frame, instr.args[0])
            if addr == 0 {
                return runtime_error(interp, instr.span, "null pointer dereference")
            }
            if !check_writable(interp, addr, size_of(Raw_Dyn_Array), instr.span) {
                return false
            }
            mem.zero(rawptr(addr), size_of(Raw_Dyn_Array))

        case .Shift_Check:
            base := int_base(instr.type)
            raw  := eval_scalar(interp, frame, instr.args[0], instr.type)
            bits := u64(instr.index)
            if base.signed {
                sv := to_signed(raw, base.size)
                if sv < 0 || u64(sv) >= bits {
                    return runtime_error(interp, instr.span, "shift count %d out of range 0..<%d", sv, instr.index)
                }
            } else {
                uv := raw & mask_for_size(base.size)
                if uv >= bits {
                    return runtime_error(interp, instr.span, "shift count %d out of range 0..<%d", uv, instr.index)
                }
            }

        case .Compiler_Report:
            return exec_compiler_report(interp, frame, instr)

        case .Compiler_Call:
            id := ir.Compiler_Proc(instr.index)
            if interp.compiler.call == nil {
                return runtime_error(interp, instr.span, "'%s' needs a build of a program; this compiler command has no workspaces", ir.COMPILER_PROC_NAMES[id])
            }
            // On the stack: the handler can run a whole compilation, which can free temp memory.
            addrs: [8]uintptr
            assert(len(instr.args) <= len(addrs))
            for arg, i in instr.args {
                addrs[i] = eval_addr(interp, frame, arg)
            }
            if !interp.compiler.call(interp.compiler.data, interp, id, addrs[:len(instr.args)], instr.span) {
                return false
            }

        case .Assert_Check:
            cond := eval_scalar(interp, frame, instr.args[0], types.t_bool)
            if cond == 0 {
                if len(instr.args) == 2 {
                    raw := eval_string_raw(interp, frame, instr.args[1])
                    bs  := raw.count > 0 && raw.data != 0 ? ([^]byte)(raw.data)[:raw.count] : nil
                    if len(bs) > 0 {
                        return runtime_error(interp, instr.span, "assertion failed: %s", string(bs))
                    }
                }
                return runtime_error(interp, instr.span, "assertion failed")
            }

        case .Print:
            if !exec_print(interp, frame, instr) {
                return false
            }

        case .Br:
            frame.block = instr.then_block
            frame.pc = 0

        case .Br_If:
            cond := eval_scalar(interp, frame, instr.args[0], types.t_bool)
            frame.block = cond != 0 ? instr.then_block : instr.else_block
            frame.pc = 0

        case .Ret:
            if frame.out_dst != nil {
                if frame.out_type.kind == .Tuple {
                    for arg, i in instr.args {
                        write_reg(interp, frame, &frame.out_dst.tuple[i], arg, frame.out_type.results[i])
                    }
                } else {
                    write_reg(interp, frame, frame.out_dst, instr.args[0], frame.out_type)
                }
            }
            mark := frame.mark
            pop(&interp.frames)
            vmem.arena_temp_end(mark)

        case .Unreachable:
            return runtime_error(interp, instr.span, "reached unreachable code")
        }
    }
    return true
}

@(private = "file")
check_writable :: proc(interp: ^Machine, addr: uintptr, size: int, span: source.Span) -> bool {
    if addr < interp.strings_end && size > 0 && addr + uintptr(size) > interp.strings_start {
        return runtime_error(interp, span, "write to read-only string memory")
    }
    return true
}

@(private = "file")
exec_atomic :: proc(interp: ^Machine, frame: ^Frame, instr: ir.Instr) -> bool {
    addr := eval_addr(interp, frame, instr.args[0])
    if addr == 0 {
        return runtime_error(interp, instr.span, "null pointer dereference")
    }
    t    := instr.op == .Atomic_Cmpxchg ? instr.type.results[0] : instr.type
    size := t.size
    if instr.op != .Atomic_Load && !check_writable(interp, addr, size, instr.span) {
        return false
    }
    mask := mask_for_size(size)
    old: u64
    mem.copy(&old, rawptr(addr), size)

    #partial switch instr.op {
    case .Atomic_Load:
        frame.regs[instr.dst].bits = old
    case .Atomic_Store:
        v := eval_scalar(interp, frame, instr.args[1], t)
        mem.copy(rawptr(addr), &v, size)
    case .Atomic_Cmpxchg:
        expected := eval_scalar(interp, frame, instr.args[1], t) & mask
        desired  := eval_scalar(interp, frame, instr.args[2], t)
        swapped  := old == expected
        if swapped {
            mem.copy(rawptr(addr), &desired, size)
        }
        dst := &frame.regs[instr.dst]
        dst.tuple[0].bits = old
        dst.tuple[1].bits = swapped ? 1 : 0
    case .Atomic_RMW:
        aop   := ir.Atomic_Op(instr.index)
        base  := int_base(t)
        arg_t := t
        if base.kind == .Pointer && (aop == .Add || aop == .Sub) {
            arg_t = types.t_s64
        }
        x   := eval_scalar(interp, frame, instr.args[1], arg_t)
        res := atomic_rmw_result(aop, base, old, x) & mask
        mem.copy(rawptr(addr), &res, size)
        frame.regs[instr.dst].bits = old
    }
    return true
}

// The new value of an Atomic_RMW from the old value and the operand x.
@(private = "file")
atomic_rmw_result :: proc(aop: ir.Atomic_Op, base: ^types.Type, old, x: u64) -> u64 {
    size := base.size
    mask := mask_for_size(size)
    if base.kind == .Float {
        if size == 4 {
            a := transmute(f32)u32(old)
            b := transmute(f32)u32(x)
            r: f32
            #partial switch aop {
            case .Xchg:
                r = b
            case .Add:
                r = a + b
            case .Sub:
                r = a - b
            case .Min:
                r = float_min(a, b)
            case .Max:
                r = float_max(a, b)
            }
            return u64(transmute(u32)r)
        }
        a := transmute(f64)old
        b := transmute(f64)x
        r: f64
        #partial switch aop {
        case .Xchg:
            r = b
        case .Add:
            r = a + b
        case .Sub:
            r = a - b
        case .Min:
            r = float_min(a, b)
        case .Max:
            r = float_max(a, b)
        }
        return transmute(u64)r
    }
    a := old & mask
    b := x & mask
    switch aop {
    case .Xchg:
        return b
    case .Add:
        return a + x
    case .Sub:
        return a - x
    case .And:
        return a & b
    case .Or:
        return a | b
    case .Xor:
        return a ~ b
    case .Nand:
        return ~(a & b)
    case .Min, .Max:
        less := base.signed ? to_signed(a, size) < to_signed(b, size) : a < b
        return (aop == .Min) == less ? a : b
    case .Inc_Wrap:
        return a >= b ? 0 : a + 1
    case .Dec_Wrap:
        return a == 0 || a > b ? b : a - 1
    }
    unreachable()
}

// LLVM minnum and maxnum: a NaN operand gives the other operand.
@(private = "file")
float_min :: proc(a, b: $T) -> T {
    if a != a {
        return b
    }
    if b != b {
        return a
    }
    return a < b ? a : b
}

@(private = "file")
float_max :: proc(a, b: $T) -> T {
    if a != a {
        return b
    }
    if b != b {
        return a
    }
    return a > b ? a : b
}

@(private = "file")
exec_binary :: proc(interp: ^Machine, frame: ^Frame, instr: ir.Instr) -> (u64, bool) {
    base := int_base(instr.type)
    a    := eval_scalar(interp, frame, instr.args[0], instr.type)
    b    := eval_scalar(interp, frame, instr.args[1], instr.type)

    if base.kind == .Float {
        if base.size == 4 {
            fa := transmute(f32)u32(a)
            fb := transmute(f32)u32(b)
            res: f32
            #partial switch instr.op {
            case .Add:
                res = fa + fb
            case .Sub:
                res = fa - fb
            case .Mul:
                res = fa * fb
            case .Div_F:
                res = fa / fb
            }
            return u64(transmute(u32)res), true
        }
        fa := transmute(f64)a
        fb := transmute(f64)b
        res: f64
        #partial switch instr.op {
        case .Add:
            res = fa + fb
        case .Sub:
            res = fa - fb
        case .Mul:
            res = fa * fb
        case .Div_F:
            res = fa / fb
        }
        return transmute(u64)res, true
    }

    size := base.size
    mask := mask_for_size(size)
    bits := u64(size * 8)

    #partial switch instr.op {
    case .Add:
        return (a + b) & mask, true
    case .Sub:
        return (a - b) & mask, true
    case .Mul:
        return (a * b) & mask, true
    case .Div_S:
        sa := to_signed(a, size)
        sb := to_signed(b, size)
        if sb == 0 {
            return 0, runtime_error(interp, instr.span, "division by zero")
        }
        if sb == -1 && sa == min_signed(size) {
            return from_signed(sa, size), true
        }
        return from_signed(sa / sb, size), true
    case .Div_U:
        ua := a & mask
        ub := b & mask
        if ub == 0 {
            return 0, runtime_error(interp, instr.span, "division by zero")
        }
        return (ua / ub) & mask, true
    case .Rem_S:
        sa := to_signed(a, size)
        sb := to_signed(b, size)
        if sb == 0 {
            return 0, runtime_error(interp, instr.span, "division by zero")
        }
        if sb == -1 && sa == min_signed(size) {
            return 0, true
        }
        return from_signed(sa % sb, size), true
    case .Rem_U:
        ua := a & mask
        ub := b & mask
        if ub == 0 {
            return 0, runtime_error(interp, instr.span, "division by zero")
        }
        return (ua % ub) & mask, true
    case .And:
        return (a & b) & mask, true
    case .Or:
        return (a | b) & mask, true
    case .Xor:
        return (a ~ b) & mask, true
    case .Shl:
        ua := a & mask
        ub := b & (bits - 1)
        return (ua << uint(ub)) & mask, true
    case .Shr_U:
        ua := a & mask
        ub := b & (bits - 1)
        return ua >> uint(ub), true
    case .Shr_S:
        sa := to_signed(a, size)
        ub := b & (bits - 1)
        return from_signed(sa >> uint(ub), size), true
    }
    unreachable()
}

// compilerReport: a compile error at the given location. It always stops the run.
@(private = "file")
exec_compiler_report :: proc(interp: ^Machine, frame: ^Frame, instr: ir.Instr) -> bool {
    text :: proc(r: Raw_Slice) -> string {
        return r.count > 0 && r.data != 0 ? string(([^]byte)(r.data)[:r.count]) : ""
    }
    message := strings.clone(text(eval_string_raw(interp, frame, instr.args[0])), interp.diags.allocator)
    path    := text(eval_string_raw(interp, frame, instr.args[1]))
    line    := int(i64(eval_scalar(interp, frame, instr.args[2], types.t_s64)))
    column  := int(i64(eval_scalar(interp, frame, instr.args[3], types.t_s64)))
    files   := interp.files
    if files.find != nil {
        file := files.find(files.data, path)
        if file != nil && line >= 1 && line <= len(file.line_starts) && column >= 1 {
            lo := min(file.line_starts[line - 1] + u32(column - 1), u32(len(file.text)))
            diag.error(interp.diags, file, {lo, lo + 1}, "%s", message)
            return false
        }
    }
    return runtime_error(interp, instr.span, "%s:%d:%d: %s", path, line, column, message)
}

@(private = "file")
eval_string_raw :: proc(interp: ^Machine, frame: ^Frame, val: ir.Value) -> Raw_Slice {
    #partial switch x in val {
    case ir.String_Ref:
        return {interp.string_ptrs[x], i64(len(interp.m.strings[x]))}
    case ir.Zero:
        return {}
    case ir.Reg:
        raw: Raw_Slice
        mem.copy(&raw, raw_data(frame.regs[x].bytes), size_of(Raw_Slice))
        return raw
    }
    unreachable()
}

@(private = "file")
exec_cmp :: proc(interp: ^Machine, frame: ^Frame, instr: ir.Instr) -> bool {
    base := int_base(instr.type)
    if base.kind == .String {
        sa    := eval_string_raw(interp, frame, instr.args[0])
        sb    := eval_string_raw(interp, frame, instr.args[1])
        ba    := sa.count > 0 && sa.data != 0 ? ([^]byte)(sa.data)[:sa.count] : nil
        bb    := sb.count > 0 && sb.data != 0 ? ([^]byte)(sb.data)[:sb.count] : nil
        a_str := string(ba)
        b_str := string(bb)
        #partial switch instr.cmp {
        case .Eq:
            return a_str == b_str
        case .Ne:
            return a_str != b_str
        case .Lt_U:
            return a_str < b_str
        case .Le_U:
            return a_str <= b_str
        case .Gt_U:
            return a_str > b_str
        case .Ge_U:
            return a_str >= b_str
        }
        unreachable()
    }
    a := eval_scalar(interp, frame, instr.args[0], instr.type)
    b := eval_scalar(interp, frame, instr.args[1], instr.type)

    if base.kind == .Float {
        if base.size == 4 {
            fa := transmute(f32)u32(a)
            fb := transmute(f32)u32(b)
            #partial switch instr.cmp {
            case .Eq:
                return fa == fb
            case .Ne:
                return fa != fb
            case .Lt_F:
                return fa < fb
            case .Le_F:
                return fa <= fb
            case .Gt_F:
                return fa > fb
            case .Ge_F:
                return fa >= fb
            }
            unreachable()
        }
        fa := transmute(f64)a
        fb := transmute(f64)b
        #partial switch instr.cmp {
        case .Eq:
            return fa == fb
        case .Ne:
            return fa != fb
        case .Lt_F:
            return fa < fb
        case .Le_F:
            return fa <= fb
        case .Gt_F:
            return fa > fb
        case .Ge_F:
            return fa >= fb
        }
        unreachable()
    }

    #partial switch instr.cmp {
    case .Eq:
        return a == b
    case .Ne:
        return a != b
    case .Lt_S:
        return to_signed(a, base.size) < to_signed(b, base.size)
    case .Le_S:
        return to_signed(a, base.size) <= to_signed(b, base.size)
    case .Gt_S:
        return to_signed(a, base.size) > to_signed(b, base.size)
    case .Ge_S:
        return to_signed(a, base.size) >= to_signed(b, base.size)
    case .Lt_U:
        return a < b
    case .Le_U:
        return a <= b
    case .Gt_U:
        return a > b
    case .Ge_U:
        return a >= b
    }
    unreachable()
}

@(private = "file")
exec_conv :: proc(interp: ^Machine, frame: ^Frame, instr: ir.Instr) -> u64 {
    arg := instr.args[0]
    to  := int_base(instr.type)

    #partial switch instr.op {
    case .Trunc:
        return eval_int_bits(frame, arg) & mask_for_size(to.size)
    case .Zext:
        // Registers are already stored masked to their source width.
        return eval_int_bits(frame, arg) & mask_for_size(to.size)
    case .Sext:
        return from_signed(eval_int_signed(frame, arg), to.size)
    case .F_Trunc:
        return u64(transmute(u32)f32(eval_float_as_f64(frame, arg)))
    case .F_Ext:
        if c, is_const := arg.(ir.Const_Float); is_const {
            return transmute(u64)f64(f32(c.value))
        }
        return transmute(u64)eval_float_as_f64(frame, arg)
    case .S_To_F:
        sa := eval_int_signed(frame, arg)
        if to.size == 4 {
            return u64(transmute(u32)f32(sa))
        }
        return transmute(u64)f64(sa)
    case .U_To_F:
        ua := eval_int_bits(frame, arg)
        if to.size == 4 {
            return u64(transmute(u32)f32(ua))
        }
        return transmute(u64)f64(ua)
    case .F_To_S:
        f := eval_float_as_f64(frame, arg)
        return from_signed(i64(f), to.size)
    case .F_To_U:
        f := eval_float_as_f64(frame, arg)
        return u64(f) & mask_for_size(to.size)
    case .Ptr_To_Int:
        return u64(eval_addr(interp, frame, arg)) & mask_for_size(to.size)
    case .Int_To_Ptr:
        return eval_int_bits(frame, arg)
    case .Ptr_Cast:
        return u64(eval_addr(interp, frame, arg))
    }
    unreachable()
}

@(private = "file")
exec_extract :: proc(interp: ^Machine, frame: ^Frame, instr: ir.Instr) {
    dst := &frame.regs[instr.dst]
    t   := instr.type

    #partial switch x in instr.args[0] {
    case ir.String_Ref:
        if instr.index == 0 {
            dst.bits = u64(interp.string_ptrs[x])
        } else {
            dst.bits = u64(len(interp.m.strings[x]))
        }
    case ir.Zero:
        if is_aggregate(t) {
            if t.size > 0 {
                mem.zero(raw_data(dst.bytes), t.size)
            }
        } else {
            dst.bits = 0
        }
    case ir.Reg:
        base := frame.p.reg_types[x]
        if base.kind == .Tuple {
            elem := &frame.regs[x].tuple[instr.index]
            if is_aggregate(t) {
                if t.size > 0 {
                    mem.copy(raw_data(dst.bytes), raw_data(elem.bytes), t.size)
                }
            } else {
                dst.bits = elem.bits
            }
        } else {
            // String, Slice or Dynamic_Array: {data, count, [allocated]} at offsets 0, 8, 16.
            offset := instr.index * 8
            v: u64 = 0
            mem.copy(&v, raw_data(frame.regs[x].bytes[offset:]), 8)
            dst.bits = v
        }
    case:
        unreachable()
    }
}

@(private = "file")
exec_print :: proc(interp: ^Machine, frame: ^Frame, instr: ir.Instr) -> bool {
    t := types.underlying(instr.type)
    #partial switch t.kind {
    case .String:
        raw: Raw_Slice
        #partial switch x in instr.args[0] {
        case ir.String_Ref:
            raw = {interp.string_ptrs[x], i64(len(interp.m.strings[x]))}
        case ir.Zero:
            raw = {}
        case ir.Reg:
            mem.copy(&raw, raw_data(frame.regs[x].bytes), size_of(Raw_Slice))
        case:
            unreachable()
        }
        if raw.count > 0 {
            if raw.data == 0 {
                return runtime_error(interp, instr.span, "null pointer dereference")
            }
            io.write(interp.out, ([^]byte)(raw.data)[:raw.count])
        }
    case .Bool:
        v := eval_scalar(interp, frame, instr.args[0], t)
        io.write_string(interp.out, v != 0 ? "true" : "false")
    case .Int:
        v := eval_scalar(interp, frame, instr.args[0], t)
        if t.signed {
            fmt.wprintf(interp.out, "%d", to_signed(v, t.size))
        } else {
            fmt.wprintf(interp.out, "%d", v & mask_for_size(t.size))
        }
    case .Float:
        v := eval_scalar(interp, frame, instr.args[0], t)
        if t.size == 4 {
            fmt.wprintf(interp.out, "%g", transmute(f32)u32(v))
        } else {
            fmt.wprintf(interp.out, "%g", transmute(f64)v)
        }
    case .Enum:
        backing := t.elem
        v       := eval_scalar(interp, frame, instr.args[0], t)
        if t.is_flags {
            uval := v & mask_for_size(backing.size)
            print_enum_flags(interp.out, uval, t.members)
            break
        }
        ival  := backing.signed ? i128(to_signed(v, backing.size)) : i128(v & mask_for_size(backing.size))
        found := false
        for member in t.members {
            if member.value == ival {
                io.write_string(interp.out, member.name)
                found = true
                break
            }
        }
        if !found {
            fmt.wprintf(interp.out, "%v", ival)
        }
    case .Pointer:
        v := eval_scalar(interp, frame, instr.args[0], t)
        if v == 0 {
            io.write_string(interp.out, "null")
        } else {
            fmt.wprintf(interp.out, "0x%x", v)
        }
    case:
        unreachable()
    }
    return true
}

@(private = "file")
print_enum_flags :: proc(w: io.Writer, value: u64, members: []types.Enum_Member) {
    if value == 0 {
        for m in members {
            if m.value == 0 {
                io.write_string(w, m.name)
                return
            }
        }
        io.write_byte(w, '0')
        return
    }
    rem     := value
    printed := false
    // Pass 1: single-bit flags in declaration order.
    for m in members {
        mv := u64(m.value)
        if mv != 0 && (mv & (mv - 1)) == 0 && (rem & mv) == mv {
            if printed {
                io.write_string(w, " | ")
            }
            io.write_string(w, m.name)
            rem &= ~mv
            printed = true
        }
    }
    // Pass 2: multi-bit masks if any bits remain.
    if rem != 0 {
        for m in members {
            mv := u64(m.value)
            if mv != 0 && (mv & (mv - 1)) != 0 && (rem & mv) == mv {
                if printed {
                    io.write_string(w, " | ")
                }
                io.write_string(w, m.name)
                rem &= ~mv
                printed = true
            }
        }
    }
    if rem != 0 {
        if printed {
            io.write_string(w, " | ")
        }
        fmt.wprintf(w, "%d", rem)
    }
}

@(private = "file")
write_reg :: proc(interp: ^Machine, src_frame: ^Frame, dst: ^Reg_Value, val: ir.Value, t: ^types.Type) {
    if is_aggregate(t) {
        if t.size == 0 {
            return
        }
        store_aggregate(interp, src_frame, uintptr(raw_data(dst.bytes)), val, t)
    } else {
        dst.bits = eval_scalar(interp, src_frame, val, t)
    }
}

@(private)
store_aggregate :: proc(interp: ^Machine, frame: ^Frame, addr: uintptr, val: ir.Value, t: ^types.Type) {
    #partial switch x in val {
    case ir.Zero:
        mem.zero(rawptr(addr), t.size)
    case ir.String_Ref:
        raw := Raw_Slice{interp.string_ptrs[x], i64(len(interp.m.strings[x]))}
        mem.copy(rawptr(addr), &raw, size_of(Raw_Slice))
    case ir.Reg:
        mem.copy(rawptr(addr), raw_data(frame.regs[x].bytes), t.size)
    case:
        unreachable()
    }
}

@(private)
eval_scalar :: proc(interp: ^Machine, frame: ^Frame, val: ir.Value, t: ^types.Type) -> u64 {
    switch x in val {
    case ir.Reg:
        return frame.regs[x].bits
    case ir.Const_Int:
        tu := types.underlying(t)
        if tu.kind == .Bool {
            return x.value != 0 ? 1 : 0
        }
        if tu.kind == .Pointer {
            return u64(x.value)
        }
        if tu.kind == .Proc {
            return 0
        }
        return u64(x.value) & mask_for_size(int_base(t).size)
    case ir.Const_Float:
        if t.size == 4 {
            return u64(transmute(u32)f32(x.value))
        }
        return transmute(u64)x.value
    case ir.Zero:
        return 0
    case ir.Slot:
        return u64(frame.slots[x])
    case ir.Global:
        return u64(interp.globals[x])
    case ir.Proc_Ref:
        return u64(x) + 1
    case ir.String_Ref, ir.Agg_Ref:
        unreachable()
    }
    return 0
}

@(private = "file")
eval_addr :: proc(interp: ^Machine, frame: ^Frame, val: ir.Value) -> uintptr {
    #partial switch x in val {
    case ir.Slot:
        return frame.slots[x]
    case ir.Global:
        return interp.globals[x]
    case ir.Reg:
        return uintptr(frame.regs[x].bits)
    case ir.Const_Int:
        return uintptr(x.value)
    case ir.Zero:
        return 0
    }
    unreachable()
}

@(private = "file")
eval_proc_bits :: proc(frame: ^Frame, val: ir.Value) -> u64 {
    #partial switch x in val {
    case ir.Proc_Ref:
        return u64(x) + 1
    case ir.Reg:
        return frame.regs[x].bits
    case ir.Const_Int, ir.Zero:
        return 0
    }
    unreachable()
}

@(private = "file")
eval_int_bits :: proc(frame: ^Frame, val: ir.Value) -> u64 {
    #partial switch x in val {
    case ir.Reg:
        return frame.regs[x].bits
    case ir.Const_Int:
        return u64(x.value)
    case ir.Zero:
        return 0
    }
    unreachable()
}

@(private = "file")
eval_int_signed :: proc(frame: ^Frame, val: ir.Value) -> i64 {
    #partial switch x in val {
    case ir.Reg:
        return to_signed(frame.regs[x].bits, int_base(frame.p.reg_types[x]).size)
    case ir.Const_Int:
        return i64(x.value)
    case ir.Zero:
        return 0
    }
    unreachable()
}

@(private = "file")
eval_float_as_f64 :: proc(frame: ^Frame, val: ir.Value) -> f64 {
    #partial switch x in val {
    case ir.Reg:
        ft := frame.p.reg_types[x]
        if ft.size == 4 {
            return f64(transmute(f32)u32(frame.regs[x].bits))
        }
        return transmute(f64)frame.regs[x].bits
    case ir.Const_Float:
        return x.value
    case ir.Zero:
        return 0
    }
    unreachable()
}

// Pointee type of a Field_Addr base address (Struct, String or Slice).
@(private = "file")
address_pointee :: proc(interp: ^Machine, frame: ^Frame, val: ir.Value) -> ^types.Type {
    #partial switch x in val {
    case ir.Slot:
        return types.underlying(frame.p.slots[x].type)
    case ir.Global:
        return types.underlying(interp.m.globals[x].type)
    case ir.Reg:
        t := types.underlying(frame.p.reg_types[x])
        return t.kind == .Pointer ? types.underlying(t.elem) : t
    }
    unreachable()
}

@(private = "file")
field_offset :: proc(base: ^types.Type, index: int) -> int {
    bu := types.underlying(base)
    if bu.kind == .Struct || bu.kind == .Union {
        return bu.fields[index].offset
    }
    // String, Slice and Dynamic_Array: data at 0, count at 8, allocated at 16.
    return index * 8
}

// A compile error at span in the running procedure, for a Compiler_Handler. Returns false.
call_error :: proc(mach: ^Machine, span: source.Span, format: string, args: ..any) -> bool {
    return runtime_error(mach, span, format, ..args)
}

@(private)
runtime_error :: proc(interp: ^Machine, span: source.Span, format: string, args: ..any) -> bool {
    file := interp.m.file
    if len(interp.frames) > 0 && interp.frames[len(interp.frames) - 1].p.file != nil {
        file = interp.frames[len(interp.frames) - 1].p.file
    }
    diag.error(interp.diags, file, span, format, ..args)
    return false
}

@(private)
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

@(private)
is_aggregate :: proc(t: ^types.Type) -> bool {
    #partial switch types.underlying(t).kind {
    case .Struct, .Union, .Array, .String, .Slice, .Dynamic_Array:
        return true
    }
    return false
}

@(private)
mask_for_size :: proc(size: int) -> u64 {
    switch size {
    case 1:
        return 0xFF
    case 2:
        return 0xFFFF
    case 4:
        return 0xFFFF_FFFF
    case 8:
        return 0xFFFF_FFFF_FFFF_FFFF
    }
    unreachable()
}

@(private = "file")
to_signed :: proc(v: u64, size: int) -> i64 {
    switch size {
    case 1:
        return i64(i8(u8(v)))
    case 2:
        return i64(i16(u16(v)))
    case 4:
        return i64(i32(u32(v)))
    case 8:
        return i64(v)
    }
    unreachable()
}

@(private = "file")
from_signed :: proc(v: i64, size: int) -> u64 {
    return u64(v) & mask_for_size(size)
}

@(private = "file")
min_signed :: proc(size: int) -> i64 {
    switch size {
    case 1:
        return i64(min(i8))
    case 2:
        return i64(min(i16))
    case 4:
        return i64(min(i32))
    case 8:
        return min(i64)
    }
    unreachable()
}
