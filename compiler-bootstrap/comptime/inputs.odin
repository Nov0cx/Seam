// Declared compile-time inputs (compilerReadFile, compilerListFiles, compilerGetEnv,
// CompileTimeCommandLine) and #run trace / profile records.
package comptime

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/interp"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/source"

Input_Kind :: enum u8 {
    Command_Line,
    Read_File,
    List_Files,
    Get_Env,
}

Declared_Input :: struct {
    kind:  Input_Kind,
    key:   string, // path, directory or env variable name
    value: string, // env value or formatted command-line arguments
    found: bool,
    count: int, // bytes read, directory entries, or argument count
}

Run_Record :: struct {
    file:          ^source.Source_File,
    span:          source.Span,
    reason:        check.Run_Reason,
    duration:      time.Duration,
    peak_memory:   int,
    inputs:        []Declared_Input,
    foreign_calls: []string,
    cacheable:     bool, // false when the #run made an untracked #foreign call
    ok:            bool,
}

@(private = "file")
Seam_Slice :: struct {
    data:  uintptr,
    count: int,
}

// Runs compilerReadFile, compilerListFiles or compilerGetEnv.
// args are the addresses of the arguments, then of each result.
call_input :: proc(state: ^State, mach: ^interp.Machine, id: ir.Compiler_Proc, args: []uintptr, span: source.Span) -> bool {
    run := active_run(state, mach)
    if run == nil {
        return interp.call_error(mach, span, "'%s' can only run in #run code", ir.COMPILER_PROC_NAMES[id])
    }
    w := machine_writer(run)

    #partial switch id {
    case .Read_File:
        raw_path, ok := read_machine_string(mach, args[0], span)
        if !ok {
            return false
        }
        full_path := resolve_input_path(state, run, raw_path)
        data, err := os.read_entire_file(full_path, context.temp_allocator)
        if err != nil {
            (^mem.Raw_String)(args[1])^ = {}
            (^u8)(args[2])^ = 0
            record_input(run, {kind = .Read_File, key = raw_path, found = false})
            return true
        }
        (^mem.Raw_String)(args[1])^ = machine_string(&w, string(data))
        if !w.ok {
            return false
        }
        (^u8)(args[2])^ = 1
        record_input(run, {kind = .Read_File, key = raw_path, found = true, count = len(data)})
        return true

    case .List_Files:
        raw_dir, ok := read_machine_string(mach, args[0], span)
        if !ok {
            return false
        }
        full_dir     := resolve_input_path(state, run, raw_dir)
        entries, err := os.read_all_directory_by_path(full_dir, context.temp_allocator)
        if err != nil {
            (^Seam_Slice)(args[1])^ = {}
            (^u8)(args[2])^ = 0
            record_input(run, {kind = .List_Files, key = raw_dir, found = false})
            return true
        }
        names := make([]string, len(entries), context.temp_allocator)
        for entry, i in entries {
            names[i] = entry.name
        }
        slice.sort(names)
        if len(names) > 0 {
            buf := machine_alloc(&w, len(names) * size_of(mem.Raw_String), 8)
            if !w.ok {
                return false
            }
            for name, i in names {
                (^mem.Raw_String)(buf + uintptr(i * size_of(mem.Raw_String)))^ = machine_string(&w, name)
            }
            if !w.ok {
                return false
            }
            (^Seam_Slice)(args[1])^ = {buf, len(names)}
        } else {
            (^Seam_Slice)(args[1])^ = {}
        }
        (^u8)(args[2])^ = 1
        record_input(run, {kind = .List_Files, key = raw_dir, found = true, count = len(names)})
        return true

    case .Get_Env:
        name, ok := read_machine_string(mach, args[0], span)
        if !ok {
            return false
        }
        val, found := os.lookup_env(name, context.temp_allocator)
        if !found {
            (^mem.Raw_String)(args[1])^ = {}
            (^u8)(args[2])^ = 0
            record_input(run, {kind = .Get_Env, key = name, found = false})
            return true
        }
        (^mem.Raw_String)(args[1])^ = machine_string(&w, val)
        if !w.ok {
            return false
        }
        (^u8)(args[2])^ = 1
        record_input(run, {kind = .Get_Env, key = name, value = val, found = true})
        return true
    }
    return false
}

// Records CompileTimeCommandLine as a declared input of run.
record_command_line :: proc(run: ^Active_Run, cli_args: []string) {
    if run == nil {
        return
    }
    b := strings.builder_make(run.allocator)
    strings.write_byte(&b, '[')
    for arg, i in cli_args {
        if i > 0 {
            strings.write_string(&b, ", ")
        }
        fmt.sbprintf(&b, "%q", arg)
    }
    strings.write_byte(&b, ']')
    record_input(run, {kind = .Command_Line, value = strings.to_string(b), found = true, count = len(cli_args)})
}

@(private = "file")
record_input :: proc(run: ^Active_Run, inp: Declared_Input) {
    copy := inp
    if copy.key != "" {
        copy.key = strings.clone(copy.key, run.allocator)
    }
    if copy.value != "" {
        copy.value = strings.clone(copy.value, run.allocator)
    }
    append(&run.inputs, copy)
}

@(private = "file")
read_machine_string :: proc(mach: ^interp.Machine, addr: uintptr, span: source.Span) -> (string, bool) {
    raw := (^mem.Raw_String)(addr)^
    if raw.len <= 0 {
        return "", true
    }
    if interp.machine_region(mach, uintptr(raw.data), raw.len).kind == .None {
        return "", interp.call_error(mach, span, "the string is not memory of the program")
    }
    return strings.clone(string(raw.data[:raw.len]), context.temp_allocator), true
}

@(private = "file")
resolve_input_path :: proc(state: ^State, run: ^Active_Run, path: string) -> string {
    if os.is_absolute_path(path) {
        return path
    }
    base := state.base_dir
    if base == "" && run.file != nil {
        base = os.dir(run.file.path)
    }
    if base == "" || base == "." {
        return path
    }
    joined, err := os.join_path({base, path}, context.temp_allocator)
    if err != nil {
        return path
    }
    return joined
}

// Writes the -trace-run report for all recorded #run blocks.
write_trace_run :: proc(w: io.Writer, records: []Run_Record) {
    for rec in records {
        loc := format_location(rec.file, rec.span)
        fmt.wprintfln(w, "%s  %s", loc, check.RUN_REASON_NAMES[rec.reason])
        for inp in rec.inputs {
            switch inp.kind {
            case .Command_Line:
                fmt.wprintfln(w, "  input: CompileTimeCommandLine = %s", inp.value)
            case .Read_File:
                if inp.found {
                    fmt.wprintfln(w, "  input: compilerReadFile(%q) (%d bytes)", inp.key, inp.count)
                } else {
                    fmt.wprintfln(w, "  input: compilerReadFile(%q) (not found)", inp.key)
                }
            case .List_Files:
                if inp.found {
                    fmt.wprintfln(w, "  input: compilerListFiles(%q) (%d entries)", inp.key, inp.count)
                } else {
                    fmt.wprintfln(w, "  input: compilerListFiles(%q) (not found)", inp.key)
                }
            case .Get_Env:
                if inp.found {
                    fmt.wprintfln(w, "  input: compilerGetEnv(%q) = %q", inp.key, inp.value)
                } else {
                    fmt.wprintfln(w, "  input: compilerGetEnv(%q) (not set)", inp.key)
                }
            }
        }
        if len(rec.foreign_calls) > 0 {
            fmt.wprint(w, "  untracked #foreign: ")
            for name, i in rec.foreign_calls {
                if i > 0 {
                    fmt.wprint(w, ", ")
                }
                fmt.wprint(w, name)
            }
            fmt.wprintln(w, " (not cacheable)")
        }
    }
}

// Writes the -profile-run report for all recorded #run blocks.
write_profile_run :: proc(w: io.Writer, records: []Run_Record) {
    if len(records) == 0 {
        fmt.wprintln(w, "compile-time profile: no #run blocks")
        return
    }
    fmt.wprintln(w, "compile-time profile:")
    total_dur: time.Duration
    max_peak := 0
    for rec in records {
        loc     := format_location(rec.file, rec.span)
        ms      := time.duration_milliseconds(rec.duration)
        mem_str := format_bytes(rec.peak_memory)
        fmt.wprintfln(w, "  %-36s %-18s %8.2f ms  %10s", loc, check.RUN_REASON_NAMES[rec.reason], ms, mem_str)
        total_dur += rec.duration
        if rec.peak_memory > max_peak {
            max_peak = rec.peak_memory
        }
    }
    fmt.wprintfln(w, "  %-55s %8.2f ms  %10s (peak)", "total", time.duration_milliseconds(total_dur), format_bytes(max_peak))
}

@(private = "file")
format_location :: proc(file: ^source.Source_File, span: source.Span) -> string {
    if file == nil {
        return "<unknown>:0:0"
    }
    lc := source.line_col(file, span.lo)
    return fmt.tprintf("%s:%d:%d", file.path, lc.line, lc.col)
}

@(private = "file")
format_bytes :: proc(n: int) -> string {
    if n >= 1024 * 1024 {
        return fmt.tprintf("%.1f MiB", f64(n) / (1024.0 * 1024.0))
    }
    if n >= 1024 {
        return fmt.tprintf("%.1f KiB", f64(n) / 1024.0)
    }
    return fmt.tprintf("%d B", n)
}
