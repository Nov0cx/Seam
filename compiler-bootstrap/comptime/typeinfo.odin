// Values written into the machine of a running #run by the compiler: strings, TypeInfo and notes
// of types that the #run module does not have (the types of another workspace).
package comptime

import "core:mem"

import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/interp"
import "seam:compiler-bootstrap/lower"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// A #run that runs now.
Active_Run :: struct {
    mach:       ^interp.Machine,
    rm:         ^lower.Run_Module,
    session:    ^check.Session,
    type_infos: map[^types.Type]uintptr, // TypeInfo in the machine; filled at the first use
    file:       ^source.Source_File,     // the file of the #run
    allocator:  mem.Allocator,           // memory that lives as long as the run
    code_nodes: map[uintptr]Code_Origin, // the nodes that compilerGetNodes wrote
    inputs:     [dynamic]Declared_Input, // declared inputs recorded during this #run
}

// The running #run of mach, or nil.
active_run :: proc(state: ^State, mach: ^interp.Machine) -> ^Active_Run {
    #reverse for r in state.runs {
        if r.mach == mach {
            return r
        }
    }
    return nil
}

// Writes values into the machine of a run. After an allocation fails, ok is false and nothing
// more is written.
Machine_Writer :: struct {
    run: ^Active_Run,
    tbl: ^types.Table, // the layouts of TypeInfo, Note and Any
    ok:  bool,
}

machine_writer :: proc(run: ^Active_Run) -> Machine_Writer {
    return {run = run, tbl = &check.session_output(run.session).table, ok = true}
}

// Zeroed memory in the machine; 0 after a failure.
machine_alloc :: proc(w: ^Machine_Writer, size, align: int) -> uintptr {
    if !w.ok {
        return 0
    }
    addr := interp.machine_alloc(w.run.mach, size, align)
    w.ok = addr != 0
    return addr
}

// A copy of s in the machine, as a string value.
machine_string :: proc(w: ^Machine_Writer, s: string) -> mem.Raw_String {
    if len(s) == 0 {
        return {}
    }
    data := machine_alloc(w, len(s), 1)
    if data == 0 {
        return {}
    }
    mem.copy(rawptr(data), raw_data(s), len(s))
    return {data = ([^]u8)(data), len = len(s)}
}

// The TypeInfo of t in the machine. A type whose TypeInfo the #run module has gives that global,
// so primitive types compare equal to the Type values of the #run code.
machine_type_info :: proc(w: ^Machine_Writer, t: ^types.Type) -> uintptr {
    run := w.run
    if run.type_infos == nil {
        run.type_infos = make(map[^types.Type]uintptr)
        for ty, g in run.rm.type_infos {
            if ty != nil {
                run.type_infos[ty] = run.mach.globals[g]
            }
        }
    }
    if addr, ok := run.type_infos[t]; ok {
        return addr
    }
    tbl := w.tbl

    ti   := tbl.t_type_info
    tag  := u64(0)
    kind := t == types.t_type ? types.Kind.Void : t.kind
    #partial switch kind {
    case .Int:
        ti, tag = tbl.t_type_info_int, 1
    case .Float:
        tag = 2
    case .Bool:
        tag = 3
    case .String:
        tag = 4
    case .Pointer:
        ti, tag = tbl.t_type_info_ptr, 5
    case .Relative_Ptr:
        ti, tag = tbl.t_type_info_rel_ptr, 6
    case .Proc:
        ti, tag = tbl.t_type_info_proc, 7
    case .Struct:
        if t.is_any {
            tag = 13
        } else {
            ti, tag = tbl.t_type_info_struct, 8
        }
    case .Union:
        ti, tag = tbl.t_type_info_struct, 9
    case .Array, .Slice, .Dynamic_Array:
        ti, tag = tbl.t_type_info_array, 10
    case .Enum:
        ti, tag = tbl.t_type_info_enum, 11
    case .Distinct:
        ti, tag = tbl.t_type_info_distinct, 12
    }
    if t == types.t_type {
        tag = 14
    }

    // In the cache before the parts, so that cyclic types refer to it.
    addr := machine_alloc(w, ti.size, ti.align)
    if addr == 0 {
        return 0
    }
    run.type_infos[t] = addr
    put(addr, tbl.t_type_info, 0, tag)
    put(addr, tbl.t_type_info, 1, u64(t.size))

    #partial switch kind {
    case .Int:
        put(addr, ti, 1, u64(t.signed))
    case .Pointer:
        put(addr, ti, 1, u64(machine_type_info(w, t.elem)))
    case .Relative_Ptr:
        put(addr, ti, 1, u64(machine_type_info(w, t.elem)))
        put(addr, ti, 2, u64(machine_type_info(w, t.offset_type)))
    case .Proc:
        put_slice(addr, ti, 1, type_info_array(w, t.params), len(t.params))
        put_slice(addr, ti, 2, type_info_array(w, t.results), len(t.results))
        put(addr, ti, 3, u64(t.is_variadic))
        put(addr, ti, 4, u64(t.c_call))
        put(addr, ti, 5, u64(t.c_variadic))
    case .Struct, .Union:
        if t.is_any {
            break
        }
        mt      := tbl.t_type_info_member
        members := len(t.fields) > 0 ? machine_alloc(w, mt.size * len(t.fields), mt.align) : 0
        for f, i in t.fields {
            if !w.ok {
                break
            }
            m := members + uintptr(i * mt.size)
            put_string(w, m, mt, 0, f.name)
            put(m, mt, 1, u64(machine_type_info(w, f.type)))
            put(m, mt, 2, u64(f.offset))
            put(m, mt, 3, u64(f.bit_offset))
            put(m, mt, 4, u64(f.bit_size))
            put(m, mt, 5, u64(f.is_using))
            data, count := machine_notes(w, f.notes)
            put_slice(m, mt, 6, data, count)
        }
        put_string(w, addr, ti, 1, t.name)
        put_slice(addr, ti, 2, members, len(t.fields))
        data, count := machine_notes(w, t.notes)
        put_slice(addr, ti, 3, data, count)
    case .Array, .Slice, .Dynamic_Array:
        put(addr, ti, 1, u64(machine_type_info(w, t.elem)))
        put(addr, ti, 2, t.kind == .Array ? u64(t.len) : transmute(u64)i64(-1))
        put(addr, ti, 3, u64(t.kind == .Dynamic_Array))
    case .Enum:
        n            := len(t.members)
        names        := n > 0 ? machine_alloc(w, n * size_of(mem.Raw_String), 8) : 0
        values       := n > 0 ? machine_alloc(w, n * 8, 8) : 0
        notes_t      := types.slice_of(tbl, tbl.t_note)
        member_notes := n > 0 ? machine_alloc(w, n * notes_t.size, 8) : 0
        any_notes    := false
        for m, i in t.members {
            if !w.ok {
                break
            }
            (^mem.Raw_String)(names + uintptr(i * size_of(mem.Raw_String)))^ = machine_string(w, m.name)
            (^i64)(values + uintptr(i * 8))^ = i64(m.value)
            data, count := machine_notes(w, m.notes)
            (^mem.Raw_Slice)(member_notes + uintptr(i * notes_t.size))^ = {rawptr(data), count}
            any_notes ||= count > 0
        }
        put_string(w, addr, ti, 1, t.name)
        put(addr, ti, 2, u64(machine_type_info(w, t.elem)))
        put_slice(addr, ti, 3, names, n)
        put_slice(addr, ti, 4, values, n)
        put(addr, ti, 5, u64(t.is_flags))
        data, count := machine_notes(w, t.notes)
        put_slice(addr, ti, 6, data, count)
        if any_notes {
            put_slice(addr, ti, 7, member_notes, n)
        }
    case .Distinct:
        put_string(w, addr, ti, 1, t.name)
        put(addr, ti, 2, u64(machine_type_info(w, t.elem)))
        data, count := machine_notes(w, t.notes)
        put_slice(addr, ti, 3, data, count)
    }
    return w.ok ? addr : 0
}

// A [] Note of notes in the machine. The value of each argument is an Any that points to a copy
// of the constant.
machine_notes :: proc(w: ^Machine_Writer, notes: []types.Note) -> (data: uintptr, count: int) {
    if len(notes) == 0 {
        return 0, 0
    }
    tbl := w.tbl
    nt  := tbl.t_note
    at  := tbl.t_note_arg
    data = machine_alloc(w, nt.size * len(notes), nt.align)
    for n, i in notes {
        if !w.ok {
            break
        }
        note := data + uintptr(i * nt.size)
        put_string(w, note, nt, 0, n.name)
        args := len(n.args) > 0 ? machine_alloc(w, at.size * len(n.args), at.align) : 0
        for a, j in n.args {
            if !w.ok {
                break
            }
            arg   := args + uintptr(j * at.size)
            value := machine_alloc(w, a.type.size, a.type.align)
            if value != 0 {
                write_const(w, value, a.type, a.value)
            }
            put_string(w, arg, at, 0, a.name)
            any := arg + uintptr(at.fields[1].offset)
            put(any, tbl.t_any, 0, u64(machine_type_info(w, a.type)))
            put(any, tbl.t_any, 1, u64(value))
        }
        put_slice(note, nt, 1, args, len(n.args))
    }
    return data, len(notes)
}

@(private = "file")
type_info_array :: proc(w: ^Machine_Writer, list: []^types.Type) -> uintptr {
    if len(list) == 0 {
        return 0
    }
    arr := machine_alloc(w, 8 * len(list), 8)
    for t, i in list {
        if !w.ok {
            break
        }
        (^uintptr)(arr + uintptr(i * 8))^ = machine_type_info(w, t)
    }
    return arr
}

@(private = "file")
write_const :: proc(w: ^Machine_Writer, addr: uintptr, t: ^types.Type, value: types.Const_Value) {
    switch v in value {
    case i128:
        write_bits(addr, types.underlying(t).size, u64(v))
    case f64:
        if types.underlying(t).size == 4 {
            (^f32)(addr)^ = f32(v)
        } else {
            (^f64)(addr)^ = v
        }
    case bool:
        (^u8)(addr)^ = u8(v)
    case string:
        (^mem.Raw_String)(addr)^ = machine_string(w, v)
    }
}

// Writes bits into field index of a struct of type st at addr.
put :: proc(addr: uintptr, st: ^types.Type, index: int, bits: u64) {
    if addr == 0 {
        return
    }
    f := st.fields[index]
    write_bits(addr + uintptr(f.offset), f.type.size, bits)
}

put_slice :: proc(addr: uintptr, st: ^types.Type, index: int, data: uintptr, count: int) {
    if addr == 0 {
        return
    }
    (^mem.Raw_Slice)(addr + uintptr(st.fields[index].offset))^ = {rawptr(data), count}
}

put_string :: proc(w: ^Machine_Writer, addr: uintptr, st: ^types.Type, index: int, s: string) {
    if addr == 0 {
        return
    }
    (^mem.Raw_String)(addr + uintptr(st.fields[index].offset))^ = machine_string(w, s)
}

@(private = "file")
write_bits :: proc(addr: uintptr, size: int, bits: u64) {
    switch size {
    case 1:
        (^u8)(addr)^ = u8(bits)
    case 2:
        (^u16)(addr)^ = u16(bits)
    case 4:
        (^u32)(addr)^ = u32(bits)
    case 8:
        (^u64)(addr)^ = bits
    }
}
