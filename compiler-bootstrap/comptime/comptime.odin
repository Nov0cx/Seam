// Compile-time execution: the checker calls evaluate for each #run. The code is lowered to its own
// module and runs in a new interpreter machine. The result is copied out before the machine goes away.
package comptime

import "core:dynlib"
import "core:io"
import "core:mem"
import vmem "core:mem/virtual"
import "core:strings"
import "core:time"

import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/interp"
import "seam:compiler-bootstrap/lower"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// About 15 seconds in a debug build of the compiler.
DEFAULT_MAX_STEPS  :: 250_000_000
DEFAULT_MAX_MEMORY :: 1 << 30

State :: struct {
    // The cache and the list of runs. They live longer than the memory of a #run or of a workspace.
    // Empty: the context.allocator of the first install.
    allocator: mem.Allocator,
    out:       io.Writer,      // where print in #run code writes
    opts:      interp.Options, // opts.compiler runs #compiler calls
    base_dir:  string,         // base directory for relative paths in compilerReadFile / compilerListFiles
    cache:     Foreign_Cache,
    runs:      [dynamic]^Active_Run, // the #runs that run now; a #compiler call can start a nested one
    records:   [dynamic]Run_Record,  // completed #run blocks, in start order
}

// Sets the #run callback of opts. state must live until check_file returns; then call destroy.
install :: proc(opts: ^check.Options, state: ^State) {
    if state.opts.max_steps == 0 {
        state.opts.max_steps = DEFAULT_MAX_STEPS
    }
    if state.opts.max_memory == 0 {
        state.opts.max_memory = DEFAULT_MAX_MEMORY
    }
    if state.allocator.procedure == nil {
        state.allocator = context.allocator
    }
    if state.runs.allocator.procedure == nil {
        state.runs = make([dynamic]^Active_Run, state.allocator)
        state.records = make([dynamic]Run_Record, state.allocator)
        state.cache.libs = make(map[string]dynlib.Library, state.allocator)
        state.cache.symbols = make(map[string]rawptr, state.allocator)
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

    t0        := time.tick_now()
    rec_index := len(state.records)
    append(&state.records, Run_Record{file = run.file, span = run.node.span, reason = run.reason, cacheable = true})

    mach: interp.Machine
    defer interp.machine_destroy(&mach)
    opts := state.opts
    if opts.compiler.call == nil {
        opts.compiler = {call_without_workspaces, state}
    }
    opts.files = {find_file, s}
    opts.code = {quote_code, state}
    ok     := interp.machine_init(&mach, m, diags, state.out, opts)
    active := Active_Run{mach = &mach, rm = &rm, session = s, file = run.file, allocator = vmem.arena_allocator(&arena)}
    active.code_nodes = make(map[uintptr]Code_Origin, active.allocator)
    active.inputs = make([dynamic]Declared_Input, active.allocator)
    append(&state.runs, &active)
    defer {
        pop(&state.runs)
        delete(active.type_infos)
    }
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
        if run.modify != nil {
            ok = read_modify(&mach, &rm, run, out, diags)
        } else {
            ok = read_result(&mach, &rm, run, out, diags, &checked.table)
        }
    }
    flush_c_output(state)

    rec := &state.records[rec_index]
    rec.duration = time.tick_since(t0)
    rec.peak_memory = interp.machine_peak_memory(&mach)
    rec.ok = ok
    if len(active.inputs) > 0 {
        rec.inputs = make([]Declared_Input, len(active.inputs), state.allocator)
        for inp, i in active.inputs {
            copy := inp
            if copy.key != "" {
                copy.key = strings.clone(copy.key, state.allocator)
            }
            if copy.value != "" {
                copy.value = strings.clone(copy.value, state.allocator)
            }
            rec.inputs[i] = copy
        }
    }
    fcalls := interp.machine_foreign_calls(&mach)
    if len(fcalls) > 0 {
        rec.foreign_calls = make([]string, len(fcalls), state.allocator)
        for name, i in fcalls {
            rec.foreign_calls[i] = strings.clone(name, state.allocator)
        }
        rec.cacheable = false
    }

    if !ok {
        diag.add(diags, .Note, run.file, run.node.span, "while running this %s", run.modify != nil ? "#modify" : "#run")
    }
    return {ok = ok}
}

@(private)
find_file :: proc(user_data: rawptr, path: string) -> ^source.Source_File {
    return check.session_file((^check.Session)(user_data), path)
}

// Reads the answer of a #modify block and the polymorph names at its end.
@(private)
read_modify :: proc(mach: ^interp.Machine, rm: ^lower.Run_Module, run: ^check.Run_Info, addr: uintptr, diags: ^diag.Diagnostics) -> bool {
    m      := run.modify
    fields := run.result.fields
    m.accepted = (^u8)(addr + uintptr(fields[0].offset))^ != 0
    message, ok := read_string(mach, run, addr + uintptr(fields[1].offset), diags)
    if !ok {
        return false
    }
    m.message = message
    if !m.accepted {
        return true
    }
    for &arg, i in m.out {
        fi := m.fields[i]
        if fi < 0 {
            continue
        }
        at := addr + uintptr(fields[fi].offset)
        if arg.is_type {
            t := type_at(mach, rm, at)
            if t == nil {
                diag.error(diags, run.file, run.node.span, "#modify left '%s' without a type", fields[fi].name)
                return false
            }
            arg.type = t
            continue
        }
        base := types.underlying(arg.type)
        if base.kind == .Enum {
            base = types.underlying(base.elem)
        }
        #partial switch base.kind {
        case .Bool:
            arg.value = (^u8)(at)^ != 0
        case .Int:
            arg.value = read_int(at, base.size, base.signed)
        case .Float:
            arg.value = base.size == 4 ? f64((^f32)(at)^) : (^f64)(at)^
        case .String:
            value := read_string(mach, run, at, diags) or_return
            arg.value = value
        case:
            // Only null is a constant of the other types.
            if (^uintptr)(at)^ != 0 {
                diag.error(diags, run.file, run.node.span, "#modify cannot rewrite '%s' to a value that is not a constant", fields[fi].name)
                return false
            }
        }
    }
    return true
}

// The type of the Type value at addr, or nil.
@(private)
type_at :: proc(mach: ^interp.Machine, rm: ^lower.Run_Module, addr: uintptr) -> ^types.Type {
    target := (^uintptr)(addr)^
    if target == 0 {
        return nil
    }
    r := interp.machine_region(mach, target, 1)
    if r.kind != .Global || target != r.base {
        return nil
    }
    return rm.type_infos[r.index]
}

// A copy of the string at addr.
@(private)
read_string :: proc(mach: ^interp.Machine, run: ^check.Run_Info, addr: uintptr, diags: ^diag.Diagnostics) -> (string, bool) {
    raw := (^mem.Raw_String)(addr)^
    if raw.len == 0 {
        return "", true
    }
    r := interp.machine_region(mach, uintptr(raw.data), raw.len)
    if r.kind != .Global && r.kind != .String && r.kind != .Data {
        diag.error(diags, run.file, run.node.span, "the string result of %s points to memory that does not live after it", run.modify != nil ? "#modify" : "#run")
        return "", false
    }
    return strings.clone(string(raw.data[:raw.len])), true
}

// Copies the result at addr out of the machine.
@(private)
read_result :: proc(mach: ^interp.Machine, rm: ^lower.Run_Module, run: ^check.Run_Info, addr: uintptr, diags: ^diag.Diagnostics, table: ^types.Table) -> bool {
    if types.is_type_value(run.result) {
        run.type_value = type_at(mach, rm, addr)
        if run.type_value != nil {
            return true
        }
        diag.error(diags, run.file, run.node.span, "the Type result of #run is not a type")
        return false
    }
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
        value, ok := read_string(mach, run, addr, diags)
        run.value = value
        return ok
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
