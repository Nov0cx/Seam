package interp

import "base:runtime"
import "core:io"
import "core:mem"
import "core:os"

import "seam:compiler-bootstrap/ffi"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/types"

// Finds the address of the C function of a #foreign procedure. err is the message when there is none.
Foreign_Resolver :: struct {
    resolve:   proc(user_data: rawptr, m: ^ir.Module, p: ^ir.Proc) -> (fn: rawptr, err: string),
    user_data: rawptr,
}

@(private = "file")
INTERP_STDOUT_HANDLE :: ~u64(0) - 10
@(private = "file")
INTERP_STDERR_HANDLE :: ~u64(0) - 11

// Calls a #foreign procedure through libffi. The arguments are instr.args[1:].
@(private)
call_foreign :: proc(interp: ^Machine, frame: ^Frame, ref: ir.Proc_Ref, callee: ^ir.Proc, instr: ir.Instr) -> bool {
    args := instr.args[1:]
    switch callee.c_name {
    case "CreateThread", "_beginthreadex", "pthread_create":
        return runtime_error(interp, instr.span, "threads cannot be started in #run ('%s')", callee.c_name)
    case "GetStdHandle":
        if len(args) == 1 {
            which := u32(eval_scalar(interp, frame, args[0], types.t_u32))
            if which == 0xFFFF_FFF5 {
                if instr.dst != ir.NO_REG {
                    frame.regs[instr.dst].bits = INTERP_STDOUT_HANDLE
                }
                return true
            }
            if which == 0xFFFF_FFF4 {
                if instr.dst != ir.NO_REG {
                    frame.regs[instr.dst].bits = INTERP_STDERR_HANDLE
                }
                return true
            }
        }
    case "WriteFile":
        if len(args) == 5 {
            handle := eval_scalar(interp, frame, args[0], types.t_u64)
            if handle == INTERP_STDOUT_HANDLE || handle == INTERP_STDERR_HANDLE {
                buf     := uintptr(eval_scalar(interp, frame, args[1], types.t_u64))
                count   := u32(eval_scalar(interp, frame, args[2], types.t_u32))
                written := uintptr(eval_scalar(interp, frame, args[3], types.t_u64))
                if count > 0 && buf != 0 {
                    bs := ([^]byte)(buf)[:count]
                    if handle == INTERP_STDOUT_HANDLE {
                        if interp.out.procedure != nil {
                            io.write(interp.out, bs)
                        }
                    } else {
                        io.write(os.to_stream(os.stderr), bs)
                    }
                }
                if written != 0 {
                    (^u32)(written)^ = count
                }
                if instr.dst != ir.NO_REG {
                    frame.regs[instr.dst].bits = 1
                }
                return true
            }
        }
    case "write":
        if len(args) == 3 {
            fd := i32(eval_scalar(interp, frame, args[0], types.t_s32))
            if fd == 1 || fd == 2 {
                buf   := uintptr(eval_scalar(interp, frame, args[1], types.t_u64))
                count := eval_scalar(interp, frame, args[2], types.t_u64)
                if count > 0 && buf != 0 {
                    bs := ([^]byte)(buf)[:count]
                    if fd == 1 {
                        if interp.out.procedure != nil {
                            io.write(interp.out, bs)
                        }
                    } else {
                        io.write(os.to_stream(os.stderr), bs)
                    }
                }
                if instr.dst != ir.NO_REG {
                    frame.regs[instr.dst].bits = count
                }
                return true
            }
        }
    case "ExitProcess", "exit":
        code: u64
        if len(args) >= 1 {
            code = eval_scalar(interp, frame, args[0], types.t_u32)
        }
        return runtime_error(interp, instr.span, "process exited with code %d", code)
    }
    fn, found := interp.foreign_fns[ref]
    if !found {
        if interp.resolver.resolve == nil {
            return runtime_error(interp, instr.span, "cannot call the #foreign procedure '%s': this interpreter has no C functions", callee.c_name)
        }
        err: string
        fn, err = interp.resolver.resolve(interp.resolver.user_data, interp.m, callee)
        if fn == nil {
            return runtime_error(interp, instr.span, "cannot call the #foreign procedure '%s': %s", callee.c_name, err)
        }
        interp.foreign_fns[ref] = fn
    }

    already_recorded := false
    for name in interp.foreign_calls {
        if name == callee.c_name {
            already_recorded = true
            break
        }
    }
    if !already_recorded {
        append(&interp.foreign_calls, callee.c_name)
    }

    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    alloc := context.temp_allocator
    pt    := callee.type

    atypes  := make([]^ffi.Type, len(args), alloc)
    avalues := make([]rawptr, len(args), alloc)
    for arg, i in args {
        t := i < len(pt.params) ? pt.params[i] : value_type(interp, frame, arg)
        if types.underlying(t).kind == .Proc {
            if eval_scalar(interp, frame, arg, t) != 0 {
                return runtime_error(interp, instr.span, "a Seam procedure cannot be passed to the C function '%s' in #run", callee.c_name)
            }
        }
        ft, msg := ffi_type_of(t, alloc)
        if ft == nil {
            return runtime_error(interp, instr.span, "cannot pass %s to the C function '%s' in #run: %s", types.to_string(t, alloc), callee.c_name, msg)
        }
        atypes[i] = ft
        buf := make([]byte, max(t.size, ffi.ARG_SIZE), alloc)
        if is_aggregate(t) {
            if t.size > 0 {
                store_aggregate(interp, frame, uintptr(raw_data(buf)), arg, t)
            }
        } else {
            bits := eval_scalar(interp, frame, arg, t)
            mem.copy(raw_data(buf), &bits, 8)
        }
        avalues[i] = raw_data(buf)
    }

    rt := types.t_void
    if len(pt.results) == 1 {
        rt = pt.results[0]
    }
    rtype, msg := ffi_type_of(rt, alloc)
    if rtype == nil {
        return runtime_error(interp, instr.span, "cannot return %s from the C function '%s' in #run: %s", types.to_string(rt, alloc), callee.c_name, msg)
    }

    cif: ffi.Cif
    status: ffi.Status
    if pt.c_variadic {
        status = ffi.prep_cif_var(&cif, ffi.DEFAULT_ABI, u32(len(pt.params)), u32(len(args)), rtype, raw_data(atypes))
    } else {
        status = ffi.prep_cif(&cif, ffi.DEFAULT_ABI, u32(len(args)), rtype, raw_data(atypes))
    }
    if status != .OK {
        return runtime_error(interp, instr.span, "libffi cannot call '%s': %v", callee.c_name, status)
    }
    ret, _ := mem.alloc_bytes(max(rt.size, ffi.ARG_SIZE), 16, alloc)
    ffi.call(&cif, fn, raw_data(ret), raw_data(avalues))

    if instr.dst == ir.NO_REG || rt == types.t_void {
        return true
    }
    dst := &frame.regs[instr.dst]
    if is_aggregate(rt) {
        copy(dst.bytes, ret[:rt.size])
    } else {
        bits: u64
        mem.copy(&bits, raw_data(ret), 8)
        dst.bits = bits & mask_for_size(int_base(rt).size)
    }
    return true
}

// The type of a value that is an argument of a C varargs call.
@(private = "file")
value_type :: proc(interp: ^Machine, frame: ^Frame, val: ir.Value) -> ^types.Type {
    #partial switch x in val {
    case ir.Reg:
        return frame.p.reg_types[x]
    case ir.Proc_Ref:
        return interp.m.procs[x].type
    case ir.String_Ref:
        return types.t_string
    }
    unreachable()
}

// The libffi type of t. A struct becomes a list of its scalar fields in order; the #bits fields
// at one offset are their storage unit. Returns nil and a message for a type that C cannot take.
@(private = "file")
ffi_type_of :: proc(t: ^types.Type, alloc: mem.Allocator) -> (^ffi.Type, string) {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Void:
        return &ffi.type_void, ""
    case .Bool:
        return &ffi.type_uint8, ""
    case .Int, .Enum:
        b := int_base(u)
        switch b.size {
        case 1:
            return b.signed ? &ffi.type_sint8 : &ffi.type_uint8, ""
        case 2:
            return b.signed ? &ffi.type_sint16 : &ffi.type_uint16, ""
        case 4:
            return b.signed ? &ffi.type_sint32 : &ffi.type_uint32, ""
        case 8:
            return b.signed ? &ffi.type_sint64 : &ffi.type_uint64, ""
        }
    case .Float:
        return u.size == 4 ? &ffi.type_float : &ffi.type_double, ""
    case .Pointer, .Proc:
        return &ffi.type_pointer, ""
    case .String, .Slice:
        elems := make([dynamic]^ffi.Type, alloc)
        append(&elems, &ffi.type_pointer, &ffi.type_sint64)
        return struct_type(u, elems, alloc), ""
    case .Struct, .Array:
        elems := make([dynamic]^ffi.Type, alloc)
        if msg := flatten(u, &elems, alloc); msg != "" {
            return nil, msg
        }
        return struct_type(u, elems, alloc), ""
    case .Union:
        return nil, "a union has no C calling convention that libffi knows"
    }
    return nil, "the type has no C form"
}

@(private = "file")
struct_type :: proc(u: ^types.Type, elems: [dynamic]^ffi.Type, alloc: mem.Allocator) -> ^ffi.Type {
    list := make([]^ffi.Type, len(elems) + 1, alloc)
    copy(list, elems[:])
    ft := new(ffi.Type, alloc)
    ft^ = {size = uint(u.size), alignment = u16(u.align), type = ffi.TYPE_STRUCT, elements = raw_data(list)}
    return ft
}

// Appends the scalar members of t, in memory order.
@(private = "file")
flatten :: proc(t: ^types.Type, elems: ^[dynamic]^ffi.Type, alloc: mem.Allocator) -> string {
    u := types.underlying(t)
    #partial switch u.kind {
    case .Array:
        for _ in 0 ..< u.len {
            if msg := flatten(u.elem, elems, alloc); msg != "" {
                return msg
            }
        }
        return ""
    case .Struct:
        if u.is_any {
            return "an Any has no C form"
        }
        last_bits := -1
        for f in u.fields {
            if f.bit_size > 0 {
                if f.offset == last_bits {
                    continue
                }
                last_bits = f.offset
            }
            if msg := flatten(f.type, elems, alloc); msg != "" {
                return msg
            }
        }
        return ""
    }
    ft, msg := ffi_type_of(u, alloc)
    if ft == nil {
        return msg
    }
    append(elems, ft)
    return ""
}
