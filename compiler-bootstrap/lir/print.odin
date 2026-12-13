package lir

import "core:fmt"
import "core:strings"

// The module as text, for tests and for reading.
to_string :: proc(m: ^Module, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    for g, i in m.globals {
        write_global(&b, m, i, g)
    }
    for p, i in m.procs {
        if i > 0 || len(m.globals) > 0 {
            strings.write_byte(&b, '\n')
        }
        write_proc(&b, m, p)
    }
    return strings.to_string(b)
}

// global g0 name: size 16 align 8 = x"0102..." [0: g1+8, 8: @f]
write_global :: proc(b: ^strings.Builder, m: ^Module, i: int, g: Global_Info) {
    if g.private {
        strings.write_string(b, "private ")
    }
    if g.thread_local {
        strings.write_string(b, "thread_local ")
    }
    fmt.sbprintf(b, "global g%d %s: size %d align %d", i, g.name, g.size, g.align)
    if g.bytes != nil {
        strings.write_string(b, " = x\"")
        for byte in g.bytes {
            fmt.sbprintf(b, "%02x", byte)
        }
        strings.write_byte(b, '"')
    }
    if len(g.relocs) > 0 {
        strings.write_string(b, " [")
        for r, j in g.relocs {
            if j > 0 {
                strings.write_string(b, ", ")
            }
            fmt.sbprintf(b, "%d: ", r.offset)
            write_value(b, m, r.target)
            if r.addend != 0 {
                fmt.sbprintf(b, "+%d", r.addend)
            }
        }
        strings.write_byte(b, ']')
    }
    strings.write_byte(b, '\n')
}

// proc seam.f(r0: i64 noalias, ...) -> i64, f64 seam cold
write_proc :: proc(b: ^strings.Builder, m: ^Module, p: ^Proc) {
    sig := m.sigs[p.sig]
    switch p.linkage {
    case .Internal:
    case .Export:
        strings.write_string(b, "export ")
    case .Dll_Export:
        strings.write_string(b, "dll_export ")
    case .Foreign:
        strings.write_string(b, "foreign ")
    }
    fmt.sbprintf(b, "proc %s", p.name)
    write_sig(b, sig, named = true)
    if p.cold_conv {
        strings.write_string(b, " cold_conv")
    }
    if p.cold {
        strings.write_string(b, " cold")
    }
    if p.noreturn {
        strings.write_string(b, " noreturn")
    }
    strings.write_byte(b, '\n')
    if p.linkage == .Foreign {
        return
    }
    for s, i in p.slots {
        fmt.sbprintf(b, "    slot s%d: size %d align %d", i, s.size, s.align)
        if s.var.type != nil {
            fmt.sbprintf(b, " var %s", s.var.name)
            if s.var.arg > 0 {
                fmt.sbprintf(b, " arg %d", s.var.arg)
            }
            if s.var.deref {
                strings.write_string(b, " deref")
            }
        } else if s.name != "" {
            fmt.sbprintf(b, " ; %s", s.name)
        }
        strings.write_byte(b, '\n')
    }
    for dv in p.debug_vars {
        fmt.sbprintf(b, "    var %s = s%d", dv.var.name, dv.slot)
        if dv.var.deref {
            strings.write_string(b, " deref")
        }
        for step in dv.steps {
            if step.offset != 0 {
                fmt.sbprintf(b, " +%d", step.offset)
            }
            if step.deref {
                strings.write_string(b, " deref")
            }
        }
        strings.write_byte(b, '\n')
    }
    for block, i in p.blocks {
        fmt.sbprintf(b, "b%d:\n", i)
        for instr in block.instrs {
            strings.write_string(b, "    ")
            write_instr(b, m, p, instr)
            strings.write_byte(b, '\n')
        }
    }
}

// (i64, ptr sret(24, 8), ...) -> i64 c. named: the parameter registers are written before the types.
write_sig :: proc(b: ^strings.Builder, sig: Sig, named := false) {
    strings.write_byte(b, '(')
    for param, i in sig.params {
        if i > 0 {
            strings.write_string(b, ", ")
        }
        if named {
            fmt.sbprintf(b, "r%d: ", i)
        }
        write_type(b, param.type)
        write_attrs(b, param)
    }
    if sig.variadic {
        strings.write_string(b, len(sig.params) > 0 ? ", ..." : "...")
    }
    strings.write_byte(b, ')')
    if len(sig.results) > 0 {
        strings.write_string(b, " -> ")
        for t, i in sig.results {
            if i > 0 {
                strings.write_string(b, ", ")
            }
            write_type(b, t)
        }
        write_attrs(b, Param{attrs = sig.result_attrs})
    }
    if sig.conv == .C {
        strings.write_string(b, " c")
    }
}

@(private = "file")
write_attrs :: proc(b: ^strings.Builder, param: Param) {
    for a in param.attrs {
        switch a {
        case .Sret:
            fmt.sbprintf(b, " sret(%d, %d)", param.mem_size, param.mem_align)
        case .Byval:
            fmt.sbprintf(b, " byval(%d, %d)", param.mem_size, param.mem_align)
        case .Noalias, .Readonly, .Signext, .Zeroext, .Context:
            fmt.sbprintf(b, " %s", attr_names[a])
        }
    }
}

write_type :: proc(b: ^strings.Builder, t: Type) {
    switch t.kind {
    case .Int:
        fmt.sbprintf(b, "i%d", t.bits)
    case .Float:
        fmt.sbprintf(b, "f%d", t.bits)
    case .Ptr:
        strings.write_string(b, "ptr")
    case .F32x2:
        strings.write_string(b, "f32x2")
    }
}

write_instr :: proc(b: ^strings.Builder, m: ^Module, p: ^Proc, i: Instr) {
    for k in 0 ..< int(i.n_dst) {
        fmt.sbprintf(b, k == 0 ? "r%d" : ", r%d", int(i.dst) + k)
    }
    if i.n_dst > 0 {
        strings.write_string(b, " = ")
    }
    strings.write_string(b, op_names[i.op])
    #partial switch i.op {
    case .Cmp:
        fmt.sbprintf(b, " %s", cmp_names[i.cmp])
    case .Atomic_RMW:
        fmt.sbprintf(b, " %s", rmw_names[i.rmw])
    }
    if .Weak in i.flags {
        strings.write_string(b, " weak")
    }
    if .Must_Tail in i.flags {
        strings.write_string(b, " must_tail")
    } else if .Tail in i.flags {
        strings.write_string(b, " tail")
    }
    if .Cold_Call in i.flags {
        strings.write_string(b, " cold_conv")
    }
    #partial switch i.op {
    case .Atomic_Load, .Atomic_Store, .Atomic_RMW:
        fmt.sbprintf(b, " %s", order_names[i.order])
    case .Atomic_Cmpxchg:
        fmt.sbprintf(b, " %s %s", order_names[i.order], order_names[i.fail_order])
    case .Fence:
        fmt.sbprintf(b, "%s %s", .Single_Thread in i.flags ? " single_thread" : "", order_names[i.order])
        return
    case .Cpu_Relax, .Unreachable:
        return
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
            strings.write_string(b, " likely")
        case .Unlikely:
            strings.write_string(b, " unlikely")
        }
        return
    case .Call:
        sig := m.sigs[i.sig]
        strings.write_byte(b, ' ')
        write_value(b, m, i.args[0])
        strings.write_byte(b, '(')
        for a, n in i.args[1:] {
            if n > 0 {
                strings.write_string(b, ", ")
            }
            write_value(b, m, a)
        }
        strings.write_string(b, ") ")
        write_sig(b, sig)
        return
    case .Ret, .Copy, .Fill, .Ptr_Add:
    case:
        strings.write_byte(b, ' ')
        if is_conversion(i.op) {
            write_type(b, i.from)
            strings.write_string(b, " to ")
        }
        write_type(b, i.type)
    }
    for a, n in i.args {
        strings.write_string(b, n == 0 ? " " : ", ")
        write_value(b, m, a)
    }
    #partial switch i.op {
    case .Ptr_Add:
        if len(i.args) == 2 {
            fmt.sbprintf(b, " * %d", i.scale)
        }
        if i.offset != 0 || len(i.args) == 1 {
            fmt.sbprintf(b, " + %d", i.offset)
        }
    case .Copy, .Fill:
        fmt.sbprintf(b, ", %d", i.size)
    }
    #partial switch i.op {
    case .Load, .Store, .Copy, .Fill:
        fmt.sbprintf(b, " align %d", i.align)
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
    case Slot:
        fmt.sbprintf(b, "s%d", x)
    case Global:
        fmt.sbprintf(b, "g%d", x)
    case Proc_Ref:
        fmt.sbprintf(b, "@%s", m.procs[x].name)
    }
}

op_names := [Op]string{
    .Add            = "add",
    .Sub            = "sub",
    .Mul            = "mul",
    .Div_S          = "div_s",
    .Div_U          = "div_u",
    .Div_F          = "div_f",
    .Rem_S          = "rem_s",
    .Rem_U          = "rem_u",
    .Neg            = "neg",
    .And            = "and",
    .Or             = "or",
    .Xor            = "xor",
    .Shl            = "shl",
    .Shr_S          = "shr_s",
    .Shr_U          = "shr_u",
    .Cmp            = "cmp",
    .Select         = "select",
    .Trunc          = "trunc",
    .Zext           = "zext",
    .Sext           = "sext",
    .F_Trunc        = "f_trunc",
    .F_Ext          = "f_ext",
    .S_To_F         = "s_to_f",
    .U_To_F         = "u_to_f",
    .F_To_S         = "f_to_s",
    .F_To_U         = "f_to_u",
    .Ptr_To_Int     = "ptr_to_int",
    .Int_To_Ptr     = "int_to_ptr",
    .Bitcast        = "bitcast",
    .Load           = "load",
    .Store          = "store",
    .Ptr_Add        = "ptr_add",
    .Copy           = "copy",
    .Fill           = "fill",
    .Atomic_Load    = "atomic_load",
    .Atomic_Store   = "atomic_store",
    .Atomic_RMW     = "atomic_rmw",
    .Atomic_Cmpxchg = "atomic_cmpxchg",
    .Fence          = "fence",
    .Cpu_Relax      = "cpu_relax",
    .Math_Sqrt      = "math_sqrt",
    .Math_Floor     = "math_floor",
    .Math_Ceil      = "math_ceil",
    .Math_Trunc     = "math_trunc",
    .Math_Round     = "math_round",
    .Math_Abs       = "math_abs",
    .Math_Fma       = "math_fma",
    .Syscall        = "syscall",
    .Call           = "call",
    .Br             = "br",
    .Br_If          = "br_if",
    .Ret            = "ret",
    .Unreachable    = "unreachable",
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

rmw_names := [Rmw_Op]string{
    .Xchg     = "xchg",
    .Add      = "add",
    .Sub      = "sub",
    .And      = "and",
    .Or       = "or",
    .Xor      = "xor",
    .Nand     = "nand",
    .Min_S    = "min_s",
    .Max_S    = "max_s",
    .Min_U    = "min_u",
    .Max_U    = "max_u",
    .F_Add    = "f_add",
    .F_Sub    = "f_sub",
    .F_Min    = "f_min",
    .F_Max    = "f_max",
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

attr_names := [Param_Attr]string{
    .Noalias  = "noalias",
    .Readonly = "readonly",
    .Sret     = "sret",
    .Byval    = "byval",
    .Signext  = "signext",
    .Zeroext  = "zeroext",
    .Context  = "context",
}
