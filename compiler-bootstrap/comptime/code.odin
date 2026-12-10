package comptime

import "core:mem"

import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/interp"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// Makes the Code value of a #code with #unquote from the values at args.
@(private)
quote_code :: proc(data: rawptr, mach: ^interp.Machine, template: int, args: []uintptr, span: source.Span) -> bool {
    state     := (^State)(data)
    active    := active_run(state, mach)
    _, utypes := check.code_unquotes(active.session, check.Code_Handle(template))
    splices   := make([]check.Splice, len(utypes), context.temp_allocator)
    for t, i in utypes {
        at := args[i]
        u  := types.underlying(t)
        switch {
        case types.is_code(t):
            splices[i] = check.Code_Handle((^i64)(at)^)
        case types.is_type_value(t):
            tt := type_at(mach, active.rm, at)
            if tt == nil {
                return interp.call_error(mach, span, "the value of '#unquote' is not a type")
            }
            splices[i] = tt
        case u.kind == .Pointer:
            h := code_of_node(active, (^uintptr)(at)^, span)
            if h == 0 {
                return false
            }
            splices[i] = h
        case u.kind == .Slice || u.kind == .Dynamic_Array:
            raw := (^mem.Raw_Slice)(at)^
            if raw.len > 0 && interp.machine_region(mach, uintptr(raw.data), raw.len * size_of(i64)).kind == .None {
                return interp.call_error(mach, span, "the list of '#unquote(..x)' is not memory of the program")
            }
            splices[i] = check.Code_List(([^]check.Code_Handle)(raw.data)[:raw.len])
        case u.kind == .Bool:
            splices[i] = (^u8)(at)^ != 0
        case u.kind == .Int:
            splices[i] = read_int(at, u.size, u.signed)
        case u.kind == .Float:
            splices[i] = u.size == 4 ? f64((^f32)(at)^) : (^f64)(at)^
        case u.kind == .String:
            raw := (^mem.Raw_String)(at)^
            if raw.len > 0 && interp.machine_region(mach, uintptr(raw.data), raw.len).kind == .None {
                return interp.call_error(mach, span, "the string of '#unquote' is not memory of the program")
            }
            splices[i] = string(raw.data[:raw.len])
        }
    }
    h := check.add_quote(active.session, check.Code_Handle(template), splices)
    (^i64)(args[len(args) - 1])^ = i64(h)
    return true
}
