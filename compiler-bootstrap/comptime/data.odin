package comptime

import "core:mem"
import "core:slice"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/interp"
import "seam:compiler-bootstrap/lower"
import "seam:compiler-bootstrap/types"

// Copies a result that is not a constant out of the machine: the result and all memory it reaches
// through pointers, slices and strings, by type. Memory reached twice is copied once.
//
// 1. A walk over typed views (address, type) finds the pointer slots and the memory ranges to copy.
// 2. Overlapping ranges become one block. The result stays block 0.
// 3. Each pointer slot becomes a relocation to a block, a program global or a procedure.
@(private)
Serializer :: struct {
    mach:   ^interp.Machine,
    rm:     ^lower.Run_Module,
    run:    ^check.Run_Info,
    diags:  ^diag.Diagnostics,
    table:  ^types.Table,
    ok:     bool,
    views:  [dynamic]View,
    seen:   map[View]bool,
    ranges: [dynamic]Range,
    slots:  [dynamic]Slot,
    blocks: [dynamic]Block,
}

@(private)
View :: struct {
    addr: uintptr,
    type: ^types.Type,
}

// Memory to copy.
@(private)
Range :: struct {
    lo, hi: uintptr,
    align:  int,
    root:   bool,
}

// A pointer at addr in copied memory. A procedure value has lit set.
@(private)
Slot :: struct {
    addr:   uintptr,
    target: uintptr,
    lit:    ^ast.Proc_Lit,
}

@(private)
Block :: struct {
    lo, hi: uintptr,
    align:  int,
}

@(private)
serialize :: proc(mach: ^interp.Machine, rm: ^lower.Run_Module, run: ^check.Run_Info, root: uintptr, diags: ^diag.Diagnostics, table: ^types.Table) -> (^check.Run_Data, bool) {
    s := Serializer{
        mach   = mach,
        rm     = rm,
        run    = run,
        diags  = diags,
        table  = table,
        ok     = true,
        views  = make([dynamic]View, context.temp_allocator),
        seen   = make(map[View]bool, context.temp_allocator),
        ranges = make([dynamic]Range, context.temp_allocator),
        slots  = make([dynamic]Slot, context.temp_allocator),
        blocks = make([dynamic]Block, context.temp_allocator),
    }
    t := run.result
    append(&s.ranges, Range{root, root + uintptr(t.size), max(t.align, 1), true})
    append(&s.views, View{root, t})
    for len(s.views) > 0 && s.ok {
        v := pop(&s.views)
        walk(&s, v.addr, v.type)
    }
    if !s.ok {
        return nil, false
    }
    make_blocks(&s)
    return make_data(&s), s.ok
}

@(private)
fail :: proc(s: ^Serializer, format: string, args: ..any) {
    if s.ok {
        diag.error(s.diags, s.run.file, s.run.node.span, format, ..args)
    }
    s.ok = false
}

@(private)
type_str :: proc(t: ^types.Type) -> string {
    return types.to_string(t, context.temp_allocator)
}

// True when values of t contain a pointer, slice, string, procedure or a type that is an error.
@(private)
needs_walk :: proc(t: ^types.Type) -> bool {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Bool, .Int, .Float, .Enum, .Void:
        return false
    case .Array:
        return needs_walk(u.elem)
    case .Struct, .Union:
        if u.is_any {
            return true
        }
        for f in u.fields {
            if needs_walk(f.type) {
                return true
            }
        }
        return false
    }
    return true
}

// Finds the pointer slots in the value of type t at addr and queues the memory they reach.
@(private)
walk :: proc(s: ^Serializer, addr: uintptr, t: ^types.Type) {
    if !needs_walk(t) {
        return
    }
    u := types.underlying(t)
    #partial switch u.kind {
    case .Pointer:
        target := (^uintptr)(addr)^
        elem   := types.underlying(u.elem)
        if target == 0 {
            return
        }
        if types.is_type_value(t) {
            reach(s, addr, target, s.table.t_type_info, 1)
            return
        }
        if elem.kind == .Void {
            fail(s, "the #run result has a '*void' pointer; its memory has no type, so it cannot be copied")
            return
        }
        reach(s, addr, target, u.elem, 1)
    case .String, .Slice:
        raw := (^mem.Raw_Slice)(addr)^
        if raw.len == 0 || raw.data == nil {
            // An empty slice keeps no pointer.
            mem.zero(rawptr(addr), size_of(uintptr))
            return
        }
        elem := u.kind == .String ? types.t_u8 : u.elem
        reach(s, addr, uintptr(raw.data), types.array_of(s.table, elem, raw.len), 1)
    case .Proc:
        bits := (^u64)(addr)^
        if bits == 0 {
            return
        }
        idx := int(bits - 1)
        if idx < 0 || idx >= len(s.rm.lits) || s.rm.lits[idx] == nil {
            fail(s, "the #run result has a procedure value that is not a procedure of the program")
            return
        }
        for d in s.rm.lits[idx].type.directives {
            if d.name == "compile_time" {
                fail(s, "the #run result refers to a #compile_time procedure, which the program does not have")
                return
            }
        }
        append(&s.slots, Slot{addr = addr, lit = s.rm.lits[idx]})
    case .Array:
        for i in 0 ..< u.len {
            walk(s, addr + uintptr(i * u.elem.size), u.elem)
        }
    case .Struct:
        if u.is_any {
            fail(s, "a #run result cannot contain an 'Any'")
            return
        }
        for f in u.fields {
            if f.bit_size == 0 {
                walk(s, addr + uintptr(f.offset), f.type)
            }
        }
    case .Union:
        fail(s, "a #run result cannot contain the union %s with pointers: the active field is not known", type_str(t))
    case .Dynamic_Array:
        // @Incomplete: a [..] T result needs an allocator that can grow static memory (Allocators step).
        fail(s, "a #run result cannot contain the dynamic array %s; use a slice", type_str(t))
    case .Relative_Ptr:
        // @Incomplete: copy relative pointers with their targets at the same distance.
        if (^u8)(addr)^ != 0 || u.offset_type.size > 1 {
            off: i64
            mem.copy(&off, rawptr(addr), u.offset_type.size)
            if off != 0 {
                fail(s, "a #run result cannot contain the relative pointer %s yet", type_str(t))
            }
        }
    case:
        fail(s, "a #run result cannot contain a value of type %s", type_str(t))
    }
}

// The pointer at slot points to count values of type t at target.
@(private)
reach :: proc(s: ^Serializer, slot, target: uintptr, t: ^types.Type, count: int) {
    size := t.size * count
    r    := interp.machine_region(s.mach, target, max(size, 1))
    #partial switch r.kind {
    case .Global:
        if s.rm.entities[r.index] != nil || s.rm.type_infos[r.index] != nil && target == r.base {
            // A pointer to a program global or to a Type_Info points to the one of the program, not to a copy.
            append(&s.slots, Slot{addr = slot, target = target})
            return
        }
        if !s.rm.type_info_data[r.index] {
            fail(s, "the #run result points to memory of the compiler")
            return
        }
    case .String, .Data:
    case .Stack:
        fail(s, "the #run result points to a local variable, which does not live after the #run")
        return
    case:
        fail(s, "the #run result points to memory that the interpreter does not own (for example memory from C)")
        return
    }
    append(&s.slots, Slot{addr = slot, target = target})
    v := View{target, t}
    if v in s.seen {
        return
    }
    s.seen[v] = true
    append(&s.ranges, Range{target, target + uintptr(size), max(t.align, 1), false})
    append(&s.views, v)
}

// Merges overlapping ranges into blocks. The root range is block 0 and stays alone.
@(private)
make_blocks :: proc(s: ^Serializer) {
    root := s.ranges[0]
    append(&s.blocks, Block{root.lo, root.hi, root.align})
    rest := s.ranges[1:]
    slice.sort_by(rest, proc(a, b: Range) -> bool {
        return a.lo < b.lo
    })
    for r in rest {
        if len(s.blocks) > 1 {
            last := &s.blocks[len(s.blocks) - 1]
            if r.lo < last.hi || (r.lo == last.hi && r.lo == r.hi) {
                last.hi = max(last.hi, r.hi)
                last.align = max(last.align, r.align)
                continue
            }
        }
        append(&s.blocks, Block{r.lo, r.hi, r.align})
    }
    // A block starts at the alignment of its largest member, so the members keep their alignment.
    for &b, i in s.blocks {
        if i > 0 {
            b.lo = b.lo & ~uintptr(b.align - 1)
        }
    }
}

// The block that holds [addr, addr+1), as an index and an offset.
@(private)
find_block :: proc(s: ^Serializer, addr: uintptr) -> (int, int) {
    for b, i in s.blocks {
        if addr >= b.lo && (addr < b.hi || (addr == b.lo && b.lo == b.hi)) {
            return i, int(addr - b.lo)
        }
    }
    return -1, 0
}

@(private)
make_data :: proc(s: ^Serializer) -> ^check.Run_Data {
    data := new(check.Run_Data)
    data.blocks = make([]check.Run_Block, len(s.blocks))
    relocs := make([][dynamic]check.Run_Reloc, len(s.blocks), context.temp_allocator)
    for &r in relocs {
        r = make([dynamic]check.Run_Reloc, context.temp_allocator)
    }

    for b, i in s.blocks {
        blk := &data.blocks[i]
        if i == 0 {
            blk.type = s.run.result
        } else {
            blk.type = block_type(s, b)
        }
        blk.bytes = make([]byte, blk.type.size)
        copy(blk.bytes, ([^]byte)(b.lo)[:int(b.hi - b.lo)])
    }

    for sl in s.slots {
        bi, off := find_block(s, sl.addr)
        assert(bi >= 0)
        rel := check.Run_Reloc{offset = off}
        switch {
        case sl.lit != nil:
            rel.kind = .Proc
            rel.lit = sl.lit
        case:
            r := interp.machine_region(s.mach, sl.target, 1)
            if r.kind == .Global && s.rm.entities[r.index] != nil {
                rel.kind = .Global
                rel.global = s.rm.entities[r.index]
                rel.addend = int(sl.target - r.base)
            } else if r.kind == .Global && s.rm.type_infos[r.index] != nil {
                rel.kind = .Type_Info
                rel.type = s.rm.type_infos[r.index]
            } else {
                tb, toff := find_block(s, sl.target)
                assert(tb > 0)
                rel.kind = .Block
                rel.block = tb
                rel.addend = toff
            }
        }
        mem.zero(&data.blocks[bi].bytes[off], size_of(uintptr))
        append(&relocs[bi], rel)
    }
    for &blk, i in data.blocks {
        slice.sort_by(relocs[i][:], proc(a, b: check.Run_Reloc) -> bool {
            return a.offset < b.offset
        })
        blk.relocs = slice.clone(relocs[i][:])
    }
    return data
}

// An array type with the size of the block (rounded up) and its alignment.
@(private)
block_type :: proc(s: ^Serializer, b: Block) -> ^types.Type {
    elem: ^types.Type
    switch b.align {
    case 1:
        elem = types.t_u8
    case 2:
        elem = types.t_u16
    case 4:
        elem = types.t_u32
    case:
        elem = types.t_u64
    }
    n := (int(b.hi - b.lo) + elem.size - 1) / elem.size
    return types.array_of(s.table, elem, max(n, 1))
}
