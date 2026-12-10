package codegen

import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lir"
import "seam:compiler-bootstrap/types"

// Appends an instruction to the current block, at the current source location.
@(private)
emit :: proc(g: ^Gen, instr: lir.Instr) -> lir.Reg {
    i := instr
    i.span = g.span
    i.scope = g.scope
    return lir.emit(g.out, g.lp, g.cur, i)
}

// A new block. It follows the blocks of the current block of Seam IR in the layout.
@(private)
new_block :: proc(g: ^Gen) -> lir.Block_Id {
    b := lir.add_block(g.lp)
    if g.cur_seam_block >= 0 {
        append(&g.block_extra[g.cur_seam_block], b)
    }
    return b
}

// The address base + offset.
@(private)
ptr_add :: proc(g: ^Gen, base: lir.Value, offset: int) -> lir.Value {
    if offset == 0 {
        return base
    }
    return emit(g, {op = .Ptr_Add, type = lir.PTR, args = {base}, offset = i64(offset)})
}

// True for the types whose values are in memory: a register of Seam IR of such a type is the
// address of the value, and the value is copied, never loaded or stored as a whole.
@(private)
is_mem_type :: proc(t: ^types.Type) -> bool {
    #partial switch types.underlying(t).kind {
    case .String, .Slice, .Dynamic_Array, .Array, .Struct, .Union, .Tuple:
        return true
    }
    return false
}

// A slot for an aggregate value. The alignment is at least 8, so the 8-byte parts of the calling
// conventions load and store at their natural alignment.
@(private)
mem_slot :: proc(g: ^Gen, t: ^types.Type, slot_name: string) -> lir.Slot {
    size, align := mem_size_align(t)
    return lir.add_slot(g.lp, size, max(align, 8), slot_name)
}

// The integer or float type of the operations on values of type t: an enum is its backing type, a
// relative pointer its offset type.
@(private)
int_base :: proc(t: ^types.Type) -> ^types.Type {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Enum:
        return u.elem
    case .Relative_Ptr:
        return u.offset_type
    }
    return u
}

// A constant of the machine type of t from the value of Seam IR.
@(private)
const_int :: proc(value: i128, t: ^types.Type) -> lir.Value {
    if types.underlying(t).kind == .Bool {
        return lir.Const_Int{value != 0 ? 1 : 0}
    }
    return lir.Const_Int{i64(u64(value))}
}

// The scalar value v of type t. An aggregate value is not a scalar; see value_addr.
@(private)
val :: proc(g: ^Gen, v: ir.Value, t: ^types.Type) -> lir.Value {
    switch x in v {
    case ir.Reg:
        assert(!g.is_mem[x] || t == nil || !is_mem_type(t))
        return g.vals[x]
    case ir.Slot:
        return g.slots[x]
    case ir.Global:
        return g.globals[x]
    case ir.Proc_Ref:
        return proc_value(g, x)
    case ir.Const_Int:
        return const_int(x.value, t)
    case ir.Const_Float:
        return lir.Const_Float{t.size == 4 ? f64(f32(x.value)) : x.value}
    case ir.Zero:
        if machine_type(t).kind == .Float {
            return lir.Const_Float{0}
        }
        return lir.Const_Int{0}
    case ir.String_Ref, ir.Agg_Ref:
    }
    unreachable()
}

// The value of an address operand.
@(private)
addr :: proc(g: ^Gen, v: ir.Value) -> lir.Value {
    #partial switch x in v {
    case ir.Slot:
        return g.slots[x]
    case ir.Global:
        return g.globals[x]
    case ir.Reg:
        return g.vals[x]
    case ir.Proc_Ref:
        return proc_value(g, x)
    case ir.Zero:
        return lir.Const_Int{0}
    case ir.Const_Int:
        return lir.Const_Int{i64(u64(x.value))}
    }
    unreachable()
}

// The Seam type of an operand that is a register, a procedure or a string.
@(private)
value_type :: proc(g: ^Gen, v: ir.Value) -> ^types.Type {
    #partial switch x in v {
    case ir.Reg:
        return g.p.reg_types[x]
    case ir.Proc_Ref:
        return g.m.procs[x].type
    case ir.String_Ref:
        return types.t_string
    }
    unreachable()
}

// The type of the value at an address operand: the type of a slot or a global, or the element type
// of a pointer register.
@(private)
address_pointee :: proc(g: ^Gen, v: ir.Value) -> ^types.Type {
    #partial switch x in v {
    case ir.Slot:
        return types.underlying(g.p.slots[x].type)
    case ir.Global:
        return types.underlying(g.m.globals[x].type)
    case ir.Reg:
        t := types.underlying(g.p.reg_types[x])
        return t.kind == .Pointer ? types.underlying(t.elem) : t
    }
    unreachable()
}

// The data pointer and the count of a string value.
@(private)
string_parts :: proc(g: ^Gen, v: ir.Value) -> (data, count: lir.Value) {
    #partial switch x in v {
    case ir.String_Ref:
        if g.strings[x] == NO_GLOBAL {
            return lir.Const_Int{0}, lir.Const_Int{0}
        }
        return g.strings[x], lir.Const_Int{i64(len(g.m.strings[x]))}
    case ir.Zero:
        return lir.Const_Int{0}, lir.Const_Int{0}
    case ir.Reg:
        base := g.vals[x]
        data = emit(g, {op = .Load, type = lir.PTR, args = {base}, align = 8})
        count = emit(g, {op = .Load, type = lir.I64, args = {ptr_add(g, base, 8)}, align = 8})
        return
    }
    unreachable()
}

// The address of the memory of the aggregate value v of type t. A constant is in a private global
// or in a new slot. The memory is only read.
@(private)
value_addr :: proc(g: ^Gen, v: ir.Value, t: ^types.Type) -> lir.Value {
    #partial switch x in v {
    case ir.Reg:
        return g.vals[x]
    case ir.Agg_Ref:
        return agg_global(g, x)
    }
    tmp := mem_slot(g, t, "tmp")
    copy_value(g, tmp, v, t)
    return tmp
}

// Copies size bytes of a value of type t from src to dst.
@(private)
copy_mem :: proc(g: ^Gen, dst, src: lir.Value, t: ^types.Type) {
    size, align := mem_size_align(t)
    if size == 0 {
        return
    }
    emit(g, {op = .Copy, args = {dst, src}, size = i64(size), align = u32(align)})
}

// Writes the aggregate value v of type t to the address dst.
@(private)
copy_value :: proc(g: ^Gen, dst: lir.Value, v: ir.Value, t: ^types.Type) {
    size, align := mem_size_align(t)
    if size == 0 {
        return
    }
    #partial switch x in v {
    case ir.Reg:
        copy_mem(g, dst, g.vals[x], t)
    case ir.Zero:
        emit(g, {op = .Fill, args = {dst}, size = i64(size), align = u32(align)})
    case ir.String_Ref:
        data, count := string_parts(g, v)
        emit(g, {op = .Store, type = lir.PTR, args = {dst, data}, align = 8})
        emit(g, {op = .Store, type = lir.I64, args = {ptr_add(g, dst, 8), count}, align = 8})
    case ir.Agg_Ref:
        copy_mem(g, dst, agg_global(g, x), t)
    case:
        unreachable()
    }
}

// Writes the value v of type t to the address dst: a scalar with a store, an aggregate as copy_value.
@(private)
store_value :: proc(g: ^Gen, dst: lir.Value, v: ir.Value, t: ^types.Type) {
    if is_mem_type(t) {
        copy_value(g, dst, v, t)
        return
    }
    emit(g, {op = .Store, type = machine_type(t), args = {dst, val(g, v, t)}, align = u32(max(t.align, 1))})
}

// Reads a value of type t at ptr into the register dst of Seam IR.
@(private)
load_to_reg :: proc(g: ^Gen, dst: ir.Reg, ptr: lir.Value, t: ^types.Type) {
    if is_mem_type(t) {
        copy_mem(g, g.vals[dst], ptr, t)
        return
    }
    g.vals[dst] = emit(g, {op = .Load, type = machine_type(t), args = {ptr}, align = u32(max(t.align, 1))})
}
