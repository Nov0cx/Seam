// Per-phase compiler timing collection and formatting.
package main

import "core:fmt"
import "core:io"
import "core:os"
import "core:time"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/comptime"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/llvm"
import "seam:compiler-bootstrap/lower"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"

Phase_Timing :: struct {
    ran:      bool,
    duration: time.Duration,
}

Timings :: struct {
    enabled:      bool,
    files:        int,
    load:         Phase_Timing,
    lex:          Phase_Timing,
    parse:        Phase_Timing,
    check:        Phase_Timing,
    lower:        Phase_Timing,
    run:          Phase_Timing, // #run in the interpreter, also inside check
    backend:      Phase_Timing,
    llvm_timings: llvm.Build_Timings,
    total:        time.Duration,
}

add_phase :: proc(p: ^Phase_Timing, d: time.Duration) {
    p.ran = true
    p.duration += d
}

load_timed :: proc(path: string, timings: ^Timings) -> (^source.Source_File, bool) {
    t0: time.Tick
    if timings != nil && timings.enabled {
        t0 = time.tick_now()
    }
    file, ok := load(path)
    if timings != nil && timings.enabled {
        add_phase(&timings.load, time.tick_since(t0))
        if ok {
            timings.files += 1
        }
    }
    return file, ok
}

lex_timed :: proc(file: ^source.Source_File, diags: ^diag.Diagnostics, timings: ^Timings, allocator := context.allocator) -> []lexer.Token {
    if timings == nil || !timings.enabled {
        return lexer.tokenize(file, diags, allocator)
    }
    t0     := time.tick_now()
    tokens := lexer.tokenize(file, diags, allocator)
    add_phase(&timings.lex, time.tick_since(t0))
    return tokens
}

parse_timed :: proc(file: ^source.Source_File, diags: ^diag.Diagnostics, timings: ^Timings, allocator := context.allocator) -> ^ast.File {
    if timings == nil || !timings.enabled {
        return parser.parse_file(file, diags, allocator)
    }
    t0     := time.tick_now()
    tokens := lexer.tokenize(file, diags, allocator)
    t1     := time.tick_now()
    root   := parser.parse_tokens(file, tokens, diags, allocator)
    t2     := time.tick_now()
    add_phase(&timings.lex, time.tick_diff(t0, t1))
    add_phase(&timings.parse, time.tick_diff(t1, t2))
    return root
}

check_timed :: proc(file: ^source.Source_File, root: ^ast.File, diags: ^diag.Diagnostics, timings: ^Timings, allocator := context.allocator, opts := check.Options{}) -> ^check.Checked_File {
    o     := opts
    // #run code prints to the output of the compiler.
    state := comptime.State{out = os.to_stream(os.stdout)}
    if o.run_eval == nil {
        comptime.install(&o, &state)
    }
    defer comptime.destroy(&state)
    if timings == nil || !timings.enabled {
        return check.check_file(file, root, diags, allocator, o)
    }
    ct: check.Timings
    o.timings = &ct
    checked := check.check_file(file, root, diags, allocator, o)
    timings.files += ct.files
    if ct.load > 0 || ct.files > 0 {
        add_phase(&timings.load, ct.load)
    }
    if ct.lex > 0 {
        add_phase(&timings.lex, ct.lex)
    }
    if ct.parse > 0 {
        add_phase(&timings.parse, ct.parse)
    }
    add_phase(&timings.check, ct.check)
    if ct.run > 0 {
        add_phase(&timings.run, ct.run)
    }
    return checked
}

lower_timed :: proc(file: ^source.Source_File, checked: ^check.Checked_File, timings: ^Timings, allocator := context.allocator) -> ^ir.Module {
    if timings == nil || !timings.enabled {
        return lower.lower_file(file, checked, allocator)
    }
    t0 := time.tick_now()
    m  := lower.lower_file(file, checked, allocator)
    add_phase(&timings.lower, time.tick_since(t0))
    return m
}

write_timings :: proc(w: io.Writer, t: ^Timings) {
    phase_sum: time.Duration
    if t.load.ran {
        phase_sum += t.load.duration
    }
    if t.lex.ran {
        phase_sum += t.lex.duration
    }
    if t.parse.ran {
        phase_sum += t.parse.duration
    }
    if t.check.ran {
        phase_sum += t.check.duration
    }
    if t.lower.ran {
        phase_sum += t.lower.duration
    }
    if t.run.ran {
        phase_sum += t.run.duration
    }
    if t.backend.ran {
        phase_sum += t.backend.duration
    }

    total := max(t.total, phase_sum)

    if t.files == 1 {
        fmt.wprintln(w, "timings (1 file):")
    } else if t.files > 1 {
        fmt.wprintfln(w, "timings (%d files):", t.files)
    } else {
        fmt.wprintln(w, "timings:")
    }

    if t.load.ran {
        write_timing_row(w, "load", t.load.duration, total)
    }
    if t.lex.ran {
        write_timing_row(w, "lex", t.lex.duration, total)
    }
    if t.parse.ran {
        write_timing_row(w, "parse", t.parse.duration, total)
    }
    if t.check.ran {
        write_timing_row(w, "check", t.check.duration, total)
    }
    if t.lower.ran {
        write_timing_row(w, "lower", t.lower.duration, total)
    }
    if t.run.ran {
        write_timing_row(w, "#run", t.run.duration, total)
    }
    if t.backend.ran {
        write_timing_row(w, "backend", t.backend.duration, total)
        write_timing_subrow(w, "llvm emit", t.llvm_timings.emit, total)
        write_timing_subrow(w, "llvm opt", t.llvm_timings.optimize, total)
        write_timing_subrow(w, "llvm obj", t.llvm_timings.codegen, total)
        write_timing_subrow(w, "runtime", t.llvm_timings.runtime, total)
        write_timing_subrow(w, "link", t.llvm_timings.link, total)
    }

    fmt.wprintln(w, "  ----------------------------------")
    fmt.wprintfln(w, "  %-11s %9.3f ms", "total", duration_ms(total))
}

@(private = "file")
write_timing_row :: proc(w: io.Writer, name: string, d, total: time.Duration) {
    fmt.wprintfln(w, "  %-11s %9.3f ms  (%5.1f%%)", name, duration_ms(d), timing_pct(d, total))
}

@(private = "file")
write_timing_subrow :: proc(w: io.Writer, name: string, d, total: time.Duration) {
    fmt.wprintfln(w, "    %-9s %9.3f ms  (%5.1f%%)", name, duration_ms(d), timing_pct(d, total))
}

@(private = "file")
duration_ms :: proc(d: time.Duration) -> f64 {
    return f64(d) / f64(time.Millisecond)
}

@(private = "file")
timing_pct :: proc(part, total: time.Duration) -> f64 {
    if total <= 0 {
        return 0
    }
    return f64(part) * 100.0 / f64(total)
}
