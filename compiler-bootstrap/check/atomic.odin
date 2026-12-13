package check

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/types"

// The kinds of value an atomic built-in accepts.
@(private = "file")
Atomic_Class :: enum u8 {
    Invalid,
    Int,
    Enum,
    Pointer,
    Bool,
    Float,
}

@(private = "file")
atomic_class :: proc(t: ^types.Type) -> Atomic_Class {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Int:
        return .Int
    case .Enum:
        return .Enum
    case .Pointer:
        return .Pointer
    case .Bool:
        return .Bool
    case .Float:
        return .Float
    }
    return .Invalid
}

// The value arguments after the pointer, and the order arguments after them.
@(private = "file")
atomic_arity :: proc(b: Builtin) -> (values: int, orders: int) {
    #partial switch b {
    case .Atomic_Load:
        return 0, 1
    case .Atomic_Compare_Exchange, .Atomic_Compare_Exchange_Weak:
        return 2, 2
    case .Atomic_Fence, .Atomic_Signal_Fence:
        return 0, 1
    case .Cpu_Relax:
        return 0, 0
    }
    return 1, 1
}

// Checks a call of an atomic built-in and records it in atomic_calls.
check_atomic :: proc(c: ^Checker, v: ^ast.Call, b: Builtin) -> Operand {
    name            := ATOMIC_BUILTIN_NAMES[b]
    nvalues, norder := atomic_arity(b)
    has_ptr         := b != .Atomic_Fence && b != .Atomic_Signal_Fence && b != .Cpu_Relax
    min_args        := (has_ptr ? 1 : 0) + nvalues
    max_args        := min_args + norder
    if len(v.args) < min_args || len(v.args) > max_args {
        if min_args == max_args {
            error(c, v.span, "'%s' expects %d argument(s), found %d", name, min_args, len(v.args))
        } else {
            error(c, v.span, "'%s' expects %d to %d arguments, found %d", name, min_args, max_args, len(v.args))
        }
        for arg in v.args {
            check_expr(c, arg, nil)
        }
        return invalid()
    }

    ok    := true
    info  := Atomic_Call{order = .Seq_Cst}
    class := Atomic_Class.Invalid
    next  := 0
    if has_ptr {
        arg := v.args[0]
        next = 1
        x := check_expr(c, arg, nil)
        if !use_as_value(c, &x, arg) || is_bad(x) {
            ok = false
        } else if xu := types.underlying(x.type); xu.kind != .Pointer || xu.elem == nil || types.underlying(xu.elem).kind == .Void {
            error(c, arg.span, "'%s' expects a pointer to a value (*T), found %s", name, type_name(x.type))
            ok = false
        } else {
            info.type = xu.elem
            class = atomic_class(info.type)
            if class == .Invalid {
                error(c, arg.span, "'%s' does not accept *%s: atomics work on integers, enums, pointers, bool and floats", name, type_name(info.type))
                ok = false
            } else if !atomic_accepts(b, class, info.type) {
                error(c, arg.span, "'%s' does not accept *%s", name, type_name(info.type))
                ok = false
            }
        }
    }

    // The value arguments convert to T; a pointer offset is s64.
    for _ in 0 ..< nvalues {
        arg := v.args[next]
        next += 1
        if !ok {
            check_expr(c, arg, nil)
            continue
        }
        target := info.type
        if class == .Pointer && (b == .Atomic_Add || b == .Atomic_Sub) {
            target = types.t_s64
        }
        x := check_expr(c, arg, target)
        if !use_as_value(c, &x, arg) || is_bad(x) {
            ok = false
            continue
        }
        convert(c, &x, target, arg)
        if is_bad(x) {
            ok = false
        }
    }

    // The order arguments: constants of MemoryOrder.
    orders: [2]types.Memory_Order = {.Seq_Cst, .Seq_Cst}
    given := 0
    for next < len(v.args) {
        arg := v.args[next]
        next += 1
        mo := c.out.table.t_memory_order
        if mo == nil {
            error(c, arg.span, "'%s' has no order parameter in the Thread module", name)
            return invalid()
        }
        x := check_expr(c, arg, mo)
        if !use_as_value(c, &x, arg) || is_bad(x) {
            ok = false
            given += 1
            continue
        }
        convert(c, &x, mo, arg)
        if is_bad(x) {
            ok = false
        } else if val, is_int := x.value.(i128); x.mode != .Const || !is_int {
            error(c, arg.span, "the memory order of '%s' must be a constant", name)
            ok = false
        } else {
            orders[given] = types.Memory_Order(val)
            if !atomic_order_allowed(c, arg, name, b, given, orders[given]) {
                ok = false
            }
        }
        given += 1
    }
    info.order = orders[0]
    if b == .Atomic_Compare_Exchange || b == .Atomic_Compare_Exchange_Weak {
        if given >= 2 {
            info.fail_order = orders[1]
        } else {
            #partial switch info.order {
            case .Release:
                info.fail_order = .Relaxed
            case .Acq_Rel:
                info.fail_order = .Acquire
            case:
                info.fail_order = info.order
            }
        }
    }
    if !ok {
        return invalid()
    }
    c.out.atomic_calls[v] = info

    #partial switch b {
    case .Atomic_Store, .Atomic_Fence, .Atomic_Signal_Fence, .Cpu_Relax:
        return {mode = .No_Value}
    case .Atomic_Compare_Exchange, .Atomic_Compare_Exchange_Weak:
        results := [2]^types.Type{info.type, types.t_bool}
        return {mode = .Value, type = types.tuple(&c.out.table, results[:])}
    }
    return {mode = .Value, type = info.type}
}

// Reports whether the built-in b works on values of class.
@(private = "file")
atomic_accepts :: proc(b: Builtin, class: Atomic_Class, t: ^types.Type) -> bool {
    #partial switch b {
    case .Atomic_Load, .Atomic_Store, .Atomic_Exchange, .Atomic_Compare_Exchange, .Atomic_Compare_Exchange_Weak:
        return true
    case .Atomic_Add, .Atomic_Sub, .Atomic_Min, .Atomic_Max:
        return class == .Int || class == .Enum || class == .Pointer || class == .Float
    case .Atomic_And, .Atomic_Or, .Atomic_Xor, .Atomic_Nand:
        return class == .Int || class == .Enum
    case .Atomic_Increment_Wrap, .Atomic_Decrement_Wrap:
        base := types.underlying(t)
        if base.kind == .Enum {
            base = base.elem
        }
        return (class == .Int || class == .Enum) && !base.signed
    }
    return false
}

// Reports an order that the operation cannot have. index 1 is the failure order of a compare-exchange.
@(private = "file")
atomic_order_allowed :: proc(c: ^Checker, arg: ^ast.Node, name: string, b: Builtin, index: int, order: types.Memory_Order) -> bool {
    order_name := ORDER_NAMES[order]
    #partial switch b {
    case .Atomic_Load:
        if order == .Release || order == .Acq_Rel {
            error(c, arg.span, "'%s' cannot have the order .%s: a load cannot release", name, order_name)
            return false
        }
    case .Atomic_Store:
        if order == .Acquire || order == .Acq_Rel {
            error(c, arg.span, "'%s' cannot have the order .%s: a store cannot acquire", name, order_name)
            return false
        }
    case .Atomic_Compare_Exchange, .Atomic_Compare_Exchange_Weak:
        if index == 1 && (order == .Release || order == .Acq_Rel) {
            error(c, arg.span, "the failure order of '%s' cannot be .%s: a failed compare-exchange only loads", name, order_name)
            return false
        }
    case .Atomic_Fence, .Atomic_Signal_Fence:
        if order == .Relaxed {
            error(c, arg.span, "'%s' cannot have the order .Relaxed", name)
            return false
        }
    }
    return true
}

@(private = "file")
ORDER_NAMES := [types.Memory_Order]string{
    .Relaxed = "Relaxed",
    .Acquire = "Acquire",
    .Release = "Release",
    .Acq_Rel = "AcqRel",
    .Seq_Cst = "SeqCst",
}

// name :: (...) #intrinsic; a procedure of the Thread, Math or Syscall module that the compiler implements.
// The entity becomes the built-in with the name. The type of a parameter named 'order' is MemoryOrder.
@(private)
resolve_intrinsic_proc :: proc(c: ^Checker, e: ^Entity, pt: ^ast.Proc_Type) {
    dir := find_proc_directive(pt, "intrinsic")
    if e.module == nil || (e.module.name != "Thread" && e.module.name != "Math" && e.module.name != "Syscall") {
        error(c, dir.span, "'#intrinsic' is only allowed in the Thread, Math and Syscall modules")
        return
    }
    b := Builtin.None
    if e.module.name == "Syscall" {
        if e.name == "syscall" {
            b = .Syscall
        }
    } else if e.module.name == "Thread" {
        for name, id in ATOMIC_BUILTIN_NAMES {
            if name != "" && name == e.name {
                b = id
                break
            }
        }
    } else {
        for name, id in MATH_BUILTIN_NAMES {
            if name != "" && name == e.name {
                b = id
                break
            }
        }
    }
    if b == .None {
        error(c, e.span, "the compiler has no intrinsic '%s'", e.name)
        return
    }
    if e.module.name == "Thread" {
        for f in pt.params {
            if f.name == nil || f.name.name != "order" || f.type == nil {
                continue
            }
            t := check_type(c, f.type)
            if c.yielded {
                return
            }
            if !is_memory_order_type(t) {
                error(c, f.type.span, "the order parameter must have the type MemoryOrder :: enum u8 { Relaxed; Acquire; Release; AcqRel; SeqCst; }")
                return
            }
            c.out.table.t_memory_order = t
        }
    }
    e.kind = .Builtin
    e.builtin = b
    e.type = types.t_void
}

SYSCALL_MAX_ARGS :: 6

// Checks syscall(number, args..): integers, enums and pointers, which the lowering makes s64.
@(private)
check_syscall :: proc(c: ^Checker, call: ^ast.Call) -> Operand {
    ok := true
    if len(call.args) < 1 || len(call.args) > SYSCALL_MAX_ARGS + 1 {
        error(c, call.span, "'syscall' expects a number and 0 to %d arguments, found %d argument(s)", SYSCALL_MAX_ARGS, len(call.args))
        ok = false
    }
    for arg in call.args {
        x := check_expr(c, arg, nil)
        if c.yielded {
            return invalid()
        }
        if !use_as_value(c, &x, arg) || is_bad(x) {
            ok = false
            continue
        }
        if x.type.kind == .Untyped_Null {
            if !convert(c, &x, types.pointer_to(&c.out.table, types.t_void), arg) {
                ok = false
            }
            continue
        }
        if x.type.kind == .Untyped_Int {
            if !convert(c, &x, types.t_s64, arg) {
                ok = false
            }
            continue
        }
        u := types.underlying(x.type)
        if u.kind != .Int && u.kind != .Enum && u.kind != .Pointer {
            error(c, arg.span, "'syscall' expects an integer, an enum or a pointer, found %s", type_name(x.type))
            ok = false
        }
    }
    if !ok {
        return invalid()
    }
    if types.TARGET_OS != .Linux {
        error(c, call.span, "'syscall' is only available on Linux targets; Windows code calls system DLLs")
        return invalid()
    }
    return {mode = .Value, type = types.t_s64}
}

// Checks a call to a Math #intrinsic procedure (unary float op or ternary fma).
@(private)
check_math_intrinsic :: proc(c: ^Checker, call: ^ast.Call, b: Builtin) -> Operand {
    name := MATH_BUILTIN_NAMES[b]
    want := b == .Math_Fma ? 3 : 1
    if len(call.args) != want {
        error(c, call.span, "'%s' expects %d %s, got %d", name, want, want == 1 ? "argument" : "arguments", len(call.args))
        return invalid()
    }
    args: [3]Operand
    for arg, i in call.args {
        op := check_expr(c, arg, nil)
        if c.yielded {
            return invalid()
        }
        if !use_as_value(c, &op, arg) || is_bad(op) {
            return invalid()
        }
        if !types.is_float(op.type) {
            error(c, arg.span, "'%s' expects a float argument, got %s", name, type_name(op.type))
            return invalid()
        }
        args[i] = op
    }
    res_type := args[0].type
    if types.is_untyped(res_type) {
        res_type = types.default_type(res_type)
    }
    for i in 0 ..< want {
        if !convert(c, &args[i], res_type, call.args[i]) {
            return invalid()
        }
    }
    return {mode = .Value, type = res_type}
}

// Reports whether t is an enum with the members of types.Memory_Order, in order.
@(private = "file")
is_memory_order_type :: proc(t: ^types.Type) -> bool {
    if t.kind != .Enum || len(t.members) != len(types.Memory_Order) {
        return false
    }
    for m, i in t.members {
        if m.name != ORDER_NAMES[types.Memory_Order(i)] || m.value != i128(i) {
            return false
        }
    }
    return true
}
