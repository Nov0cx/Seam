package ir

import "core:fmt"
import "core:strings"

import "seam:compiler-bootstrap/types"

// The module as text, for tests and for reading.
to_string :: proc(m: ^Module, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    for g, i in m.globals {
        fmt.sbprintf(&b, "%sglobal g%d %s: ", g.thread_local ? "thread_local " : "", i, g.name)
        types.write(&b, g.type)
        if g.value != nil {
            strings.write_string(&b, " = ")
            write_value(&b, m, g.value)
        }
        if g.data != nil {
            // data x"0102..." [offset: target+addend, ...]
            strings.write_string(&b, " = data x\"")
            for byte in g.data.bytes {
                fmt.sbprintf(&b, "%02x", byte)
            }
            strings.write_byte(&b, '"')
            if len(g.data.relocs) > 0 {
                strings.write_string(&b, " [")
                for r, j in g.data.relocs {
                    if j > 0 {
                        strings.write_string(&b, ", ")
                    }
                    fmt.sbprintf(&b, "%d: ", r.offset)
                    write_value(&b, m, r.target)
                    if r.addend != 0 {
                        fmt.sbprintf(&b, "+%d", r.addend)
                    }
                }
                strings.write_byte(&b, ']')
            }
        }
        strings.write_byte(&b, '\n')
    }
    for s, i in m.strings {
        fmt.sbprintf(&b, "string str%d = %q\n", i, s)
    }
    for a, i in m.aggregates {
        fmt.sbprintf(&b, "agg agg%d: ", i)
        types.write(&b, a.type)
        strings.write_string(&b, " = {")
        for elem, j in a.elems {
            if j > 0 {
                strings.write_string(&b, ", ")
            }
            write_value(&b, m, elem)
        }
        strings.write_string(&b, "}\n")
    }
    for p, i in m.procs {
        if i > 0 || len(m.globals) > 0 || len(m.strings) > 0 || len(m.aggregates) > 0 {
            strings.write_byte(&b, '\n')
        }
        write_proc(&b, m, p)
    }
    return strings.to_string(b)
}

write_proc :: proc(b: ^strings.Builder, m: ^Module, p: ^Proc) {
    if is_foreign(p) {
        strings.write_string(b, "foreign ")
    }
    fmt.sbprintf(b, "proc %s(", p.name)
    for t, i in p.type.params {
        if i > 0 {
            strings.write_string(b, ", ")
        }
        fmt.sbprintf(b, "r%d: ", i)
        if param_by_ref(p.type, i) {
            strings.write_string(b, "ref ")
        }
        types.write(b, t)
    }
    if has_context_param(m, p.type) {
        if len(p.type.params) > 0 {
            strings.write_string(b, ", ")
        }
        fmt.sbprintf(b, "r%d: context ", context_param(p))
        types.write(b, m.context_ptr)
    }
    for t, i in p.type.results {
        if result_by_ref(p.type, i) {
            if result_param(m, p, i) > 0 {
                strings.write_string(b, ", ")
            }
            fmt.sbprintf(b, "r%d: result ", result_param(m, p, i))
            types.write(b, t)
        }
    }
    strings.write_byte(b, ')')
    if p.type.c_call {
        strings.write_string(b, " #c_call")
    }
    if len(p.type.results) > 0 {
        strings.write_string(b, " -> ")
        for t, i in p.type.results {
            if i > 0 {
                strings.write_string(b, ", ")
            }
            types.write(b, t)
        }
    }
    if p.cold {
        strings.write_string(b, " #cold")
    }
    if p.export {
        fmt.sbprintf(b, " #export \"%s\"", p.c_name)
    }
    if is_foreign(p) {
        fmt.sbprintf(b, " = \"%s\"\n", p.c_name)
        return
    }
    strings.write_byte(b, '\n')
    for s, i in p.slots {
        fmt.sbprintf(b, "    slot s%d: ", i)
        types.write(b, s.type)
        if s.name != "" {
            fmt.sbprintf(b, " ; %s", s.name)
        }
        strings.write_byte(b, '\n')
    }
    for block, i in p.blocks {
        fmt.sbprintf(b, "b%d:\n", i)
        for instr in block.instrs {
            strings.write_string(b, "    ")
            write_instr(b, m, instr)
            strings.write_byte(b, '\n')
        }
    }
}

write_instr :: proc(b: ^strings.Builder, m: ^Module, i: Instr) {
    if i.dst != NO_REG {
        fmt.sbprintf(b, "r%d = ", i.dst)
    }
    strings.write_string(b, op_names[i.op])
    if i.tail {
        strings.write_string(b, " tail")
    }
    if i.op == .Cmp {
        fmt.sbprintf(b, " %s", cmp_names[i.cmp])
    }
    #partial switch i.op {
    case .Atomic_RMW:
        fmt.sbprintf(b, " %s", atomic_op_names[Atomic_Op(i.index)])
    case .Atomic_Cmpxchg:
        if i.index & CMPXCHG_WEAK != 0 {
            strings.write_string(b, " weak")
        }
    }
    #partial switch i.op {
    case .Atomic_Load, .Atomic_Store, .Atomic_RMW:
        fmt.sbprintf(b, " %s", order_names[i.order])
    case .Atomic_Cmpxchg:
        fmt.sbprintf(b, " %s %s", order_names[i.order], order_names[Memory_Order(i.index & 0xFF)])
    case .Fence:
        fmt.sbprintf(b, "%s %s", i.index == 1 ? " single_thread" : "", order_names[i.order])
        return
    case .Cpu_Relax:
        return
    }
    #partial switch i.op {
    case .Br:
        fmt.sbprintf(b, " b%d", i.then_block)
        return
    case .Br_If:
        strings.write_byte(b, ' ')
        write_value(b, m, i.args[0])
        fmt.sbprintf(b, ", b%d, b%d", i.then_block, i.else_block)
        switch i.weight {
        case .None:
        case .Likely:
            strings.write_string(b, " #likely")
        case .Unlikely:
            strings.write_string(b, " #unlikely")
        }
        return
    case .Ret, .Unreachable:
    case .Compiler_Call:
        fmt.sbprintf(b, " %s", COMPILER_PROC_NAMES[Compiler_Proc(i.index)])
    case .Code_Quote:
        fmt.sbprintf(b, " code%d", i.index)
    case:
        if i.type != nil {
            strings.write_byte(b, ' ')
            types.write(b, i.type)
        }
    }
    for a, n in i.args {
        strings.write_string(b, n == 0 ? " " : ", ")
        write_value(b, m, a)
    }
    #partial switch i.op {
    case .Field_Addr, .Extract, .Shift_Check, .Slice_Bounds_Check:
        fmt.sbprintf(b, ", %d", i.index)
    }
}

write_value :: proc(b: ^strings.Builder, m: ^Module, v: Value) {
    switch x in v {
    case Reg:
        fmt.sbprintf(b, "r%d", x)
    case Const_Int:
        fmt.sbprintf(b, "%d", x.value)
    case Const_Float:
        fmt.sbprintf(b, "%v", x.value)
    case Zero:
        strings.write_string(b, "zero")
    case Slot:
        fmt.sbprintf(b, "s%d", x)
    case Global:
        fmt.sbprintf(b, "g%d", x)
    case Proc_Ref:
        fmt.sbprintf(b, "@%s", m.procs[x].name)
    case String_Ref:
        fmt.sbprintf(b, "str%d", x)
    case Agg_Ref:
        fmt.sbprintf(b, "agg%d", x)
    }
}

op_names := [Op]string{
    .Add                = "add",
    .Sub                = "sub",
    .Mul                = "mul",
    .Div_S              = "div_s",
    .Div_U              = "div_u",
    .Div_F              = "div_f",
    .Rem_S              = "rem_s",
    .Rem_U              = "rem_u",
    .Neg                = "neg",
    .And                = "and",
    .Or                 = "or",
    .Xor                = "xor",
    .Not                = "not",
    .Shl                = "shl",
    .Shr_S              = "shr_s",
    .Shr_U              = "shr_u",
    .Cmp                = "cmp",
    .Trunc              = "trunc",
    .Zext               = "zext",
    .Sext               = "sext",
    .F_Trunc            = "f_trunc",
    .F_Ext              = "f_ext",
    .S_To_F             = "s_to_f",
    .U_To_F             = "u_to_f",
    .F_To_S             = "f_to_s",
    .F_To_U             = "f_to_u",
    .Ptr_To_Int         = "ptr_to_int",
    .Int_To_Ptr         = "int_to_ptr",
    .Ptr_Cast           = "ptr_cast",
    .Load               = "load",
    .Store              = "store",
    .Field_Addr         = "field_addr",
    .Index_Addr         = "index_addr",
    .Extract            = "extract",
    .Make_Tuple         = "make_tuple",
    .Call               = "call",
    .Bounds_Check       = "bounds_check",
    .Slice_Bounds_Check = "slice_bounds_check",
    .Shift_Check        = "shift_check",
    .Compiler_Report    = "compiler_report",
    .Compiler_Call      = "compiler_call",
    .Code_Quote         = "code_quote",
    .Atomic_Load        = "atomic_load",
    .Atomic_Store       = "atomic_store",
    .Atomic_RMW         = "atomic_rmw",
    .Atomic_Cmpxchg     = "atomic_cmpxchg",
    .Fence              = "fence",
    .Cpu_Relax          = "cpu_relax",
    .Math_Sqrt          = "math_sqrt",
    .Math_Floor         = "math_floor",
    .Math_Ceil          = "math_ceil",
    .Math_Trunc         = "math_trunc",
    .Math_Round         = "math_round",
    .Math_Abs           = "math_abs",
    .Math_Fma           = "math_fma",
    .Syscall            = "syscall",
    .Br                 = "br",
    .Br_If              = "br_if",
    .Ret                = "ret",
    .Unreachable        = "unreachable",
}

atomic_op_names := [Atomic_Op]string{
    .Xchg     = "xchg",
    .Add      = "add",
    .Sub      = "sub",
    .And      = "and",
    .Or       = "or",
    .Xor      = "xor",
    .Nand     = "nand",
    .Min      = "min",
    .Max      = "max",
    .Inc_Wrap = "inc_wrap",
    .Dec_Wrap = "dec_wrap",
}

order_names := [Memory_Order]string{
    .Relaxed = "relaxed",
    .Acquire = "acquire",
    .Release = "release",
    .Acq_Rel = "acq_rel",
    .Seq_Cst = "seq_cst",
}

cmp_names := [Cmp_Kind]string{
    .Eq   = "eq",
    .Ne   = "ne",
    .Lt_S = "lt_s",
    .Le_S = "le_s",
    .Gt_S = "gt_s",
    .Ge_S = "ge_s",
    .Lt_U = "lt_u",
    .Le_U = "le_u",
    .Gt_U = "gt_u",
    .Ge_U = "ge_u",
    .Lt_F = "lt_f",
    .Le_F = "le_f",
    .Gt_F = "gt_f",
    .Ge_F = "ge_f",
}
