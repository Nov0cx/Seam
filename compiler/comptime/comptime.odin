// Compile-time execution: the checker calls evaluate for each #run. The code is lowered to its own
// module and runs in a new interpreter machine. The result is copied out before the machine goes away.
package comptime

import "core:io"
import "core:mem"
import vmem "core:mem/virtual"
import "core:strings"

import "seam:compiler/check"
import "seam:compiler/diag"
import "seam:compiler/interp"
import "seam:compiler/lower"
import "seam:compiler/types"

// About 15 seconds in a debug build of the compiler.
DEFAULT_MAX_STEPS  :: 250_000_000
DEFAULT_MAX_MEMORY :: 1 << 30

State :: struct {
    out:   io.Writer, // where print in #run code writes
    opts:  interp.Options,
    cache: Foreign_Cache,
}

// Sets the #run callback of opts. state must live until check_file returns; then call destroy.
install :: proc(opts: ^check.Options, state: ^State) {
    if state.opts.max_steps == 0 {
        state.opts.max_steps = DEFAULT_MAX_STEPS
    }
    if state.opts.max_memory == 0 {
        state.opts.max_memory = DEFAULT_MAX_MEMORY
    }
    state.opts.resolver = {resolve_foreign, state}
    opts.run_eval = evaluate
    opts.run_user_data = state
}

// Runs the code of run and sets run.value or run.data. Values live in context.allocator.
evaluate :: proc(s: ^check.Session, run: ^check.Run_Info, diags: ^diag.Diagnostics, user_data: rawptr) -> check.Run_Outcome {
    state   := (^State)(user_data)
    checked := check.session_output(s)

    arena: vmem.Arena
    if vmem.arena_init_growing(&arena) != nil {
        diag.error(diags, run.file, run.node.span, "out of memory")
        return {}
    }
    defer vmem.arena_destroy(&arena)

    rm := lower.lower_run(run.file, checked, run, vmem.arena_allocator(&arena))
    if rm.missing != nil {
        return {missing = rm.missing}
    }
    m, ref := rm.m, rm.ref

    mach: interp.Machine
    defer interp.machine_destroy(&mach)
    ok := interp.machine_init(&mach, m, diags, state.out, state.opts)
    out: uintptr
    if ok && run.result != types.t_void {
        out = interp.machine_alloc(&mach, run.result.size, run.result.align)
        ok = out != 0
    }
    if ok {
        args: []u64
        if out != 0 {
            args = {u64(out)}
        }
        ok = interp.machine_call(&mach, ref, args)
    }
    if ok && out != 0 {
        ok = read_result(&mach, &rm, run, out, diags, &checked.table)
    }
    flush_c_output(state)
    if !ok {
        diag.add(diags, .Note, run.file, run.node.span, "while running this #run")
    }
    return {ok = ok}
}

// Copies the result at addr out of the machine.
@(private)
read_result :: proc(mach: ^interp.Machine, rm: ^lower.Run_Module, run: ^check.Run_Info, addr: uintptr, diags: ^diag.Diagnostics, table: ^types.Table) -> bool {
    t := types.underlying(run.result)
    #partial switch t.kind {
    case .Bool:
        run.value = (^u8)(addr)^ != 0
        return true
    case .Int, .Enum:
        base := t.kind == .Enum ? types.underlying(t.elem) : t
        run.value = read_int(addr, base.size, base.signed)
        return true
    case .Float:
        run.value = t.size == 4 ? f64((^f32)(addr)^) : (^f64)(addr)^
        return true
    case .String:
        raw := (^mem.Raw_String)(addr)^
        if raw.len == 0 {
            run.value = ""
            return true
        }
        r := interp.machine_region(mach, uintptr(raw.data), raw.len)
        if r.kind != .Global && r.kind != .String && r.kind != .Data {
            diag.error(diags, run.file, run.node.span, "the string result of #run points to memory that does not live after the #run")
            return false
        }
        run.value = strings.clone(string(raw.data[:raw.len]))
        return true
    }
    data, ok := serialize(mach, rm, run, addr, diags, table)
    run.data = data
    return ok
}

@(private)
read_int :: proc(addr: uintptr, size: int, signed: bool) -> i128 {
    switch size {
    case 1:
        return signed ? i128((^i8)(addr)^) : i128((^u8)(addr)^)
    case 2:
        return signed ? i128((^i16)(addr)^) : i128((^u16)(addr)^)
    case 4:
        return signed ? i128((^i32)(addr)^) : i128((^u32)(addr)^)
    }
    return signed ? i128((^i64)(addr)^) : i128((^u64)(addr)^)
}
