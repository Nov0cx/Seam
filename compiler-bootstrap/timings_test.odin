package main

import "core:strings"
import "core:testing"
import "core:time"

import "seam:compiler-bootstrap/llvm"

@(test)
timings_report_formatting :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    // Only phases that ran are printed; backend prints its sub-phases.
    tm := Timings{
        enabled      = true,
        files        = 3,
        load         = {ran = true, duration = 1 * time.Millisecond},
        lex          = {ran = true, duration = 2 * time.Millisecond},
        parse        = {ran = true, duration = 3 * time.Millisecond},
        check        = {ran = true, duration = 4 * time.Millisecond},
        lower        = {ran = true, duration = 5 * time.Millisecond},
        backend      = {ran = true, duration = 85 * time.Millisecond},
        llvm_timings = llvm.Build_Timings{
            emit     = 2 * time.Millisecond,
            optimize = 10 * time.Millisecond,
            codegen  = 20 * time.Millisecond,
            runtime  = 3 * time.Millisecond,
            link     = 50 * time.Millisecond,
        },
        total        = 100 * time.Millisecond,
    }

    b := strings.builder_make(context.temp_allocator)
    write_timings(strings.to_writer(&b), &tm)
    out := strings.to_string(b)

    testing.expect(t, strings.contains(out, "timings (3 files):"))
    testing.expect(t, strings.contains(out, "  load"))
    testing.expect(t, strings.contains(out, "  lex"))
    testing.expect(t, strings.contains(out, "  parse"))
    testing.expect(t, strings.contains(out, "  check"))
    testing.expect(t, strings.contains(out, "  lower"))
    testing.expect(t, !strings.contains(out, "  #run"))
    testing.expect(t, strings.contains(out, "  backend"))
    testing.expect(t, strings.contains(out, "    llvm emit"))
    testing.expect(t, strings.contains(out, "    runtime"))
    testing.expect(t, strings.contains(out, "    llvm opt"))
    testing.expect(t, strings.contains(out, "    llvm obj"))
    testing.expect(t, strings.contains(out, "    link"))
    testing.expect(t, strings.contains(out, "  total         100.000 ms"))

    // Zero total must not produce NaN or Inf, and singular file count formats cleanly.
    zero := Timings{
        enabled = true,
        files   = 1,
        load    = {ran = true, duration = 0},
        lex     = {ran = true, duration = 0},
        total   = 0,
    }
    bz   := strings.builder_make(context.temp_allocator)
    write_timings(strings.to_writer(&bz), &zero)
    out_zero := strings.to_string(bz)

    testing.expect(t, strings.contains(out_zero, "timings (1 file):"))
    testing.expect(t, !strings.contains(out_zero, "NaN"))
    testing.expect(t, !strings.contains(out_zero, "Inf"))
    testing.expect(t, strings.contains(out_zero, "(  0.0%)"))
    testing.expect(t, !strings.contains(out_zero, "  parse"))
    testing.expect(t, !strings.contains(out_zero, "  backend"))

    // Total smaller than sum of phases clamps to phase sum.
    clamped := Timings{
        enabled = true,
        lex     = {ran = true, duration = 10 * time.Millisecond},
        parse   = {ran = true, duration = 10 * time.Millisecond},
        total   = 5 * time.Millisecond,
    }
    bc      := strings.builder_make(context.temp_allocator)
    write_timings(strings.to_writer(&bc), &clamped)
    out_clamped := strings.to_string(bc)

    testing.expect(t, strings.contains(out_clamped, "( 50.0%)"))
    testing.expect(t, strings.contains(out_clamped, "  total          20.000 ms"))
}

@(test)
timings_flag_parsing :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    p1, tm1, ok1 := parse_path_args("parse", {"-timings", "a.sm"})
    testing.expect(t, ok1)
    testing.expect_value(t, p1, "a.sm")
    testing.expect(t, tm1)

    p2, tm2, ok2 := parse_path_args("check", {"seam-sketch"})
    testing.expect(t, ok2)
    testing.expect_value(t, p2, "seam-sketch")
    testing.expect(t, !tm2)

    p3, paths3, warns3, tm3, ok3 := parse_program_args("ir", {"main.sm", "-module-path", "mods", "-library-path", "libs", "-timings", "-Werror"})
    testing.expect(t, ok3)
    testing.expect_value(t, p3, "main.sm")
    testing.expect_value(t, len(paths3.modules), 1)
    testing.expect_value(t, len(paths3.libraries), 1)
    testing.expect(t, warns3.warnings_as_errors)
    testing.expect(t, !warns3.no_warnings)
    testing.expect(t, tm3)

    b4, ok4 := parse_build_args("build", {"-timings", "main.sm", "-o", "app.exe", "-release", "-library-path", "l", "-module-path", "m"})
    testing.expect(t, ok4)
    testing.expect_value(t, b4.path, "main.sm")
    testing.expect_value(t, b4.opts.output_path, "app.exe")
    testing.expect(t, b4.opts.release)
    testing.expect_value(t, len(b4.paths.modules), 1)
    testing.expect_value(t, b4.paths.libraries[0], "l")
    testing.expect(t, b4.show_timings)

    // run: the output goes to the temporary directory; the arguments after '--' go to the program.
    b5, ok5 := parse_build_args("run", {"main.sm", "-release", "--", "-x", "y"})
    testing.expect(t, ok5)
    testing.expect_value(t, b5.path, "main.sm")
    testing.expect(t, b5.opts.release)
    testing.expect_value(t, len(b5.program_args), 2)
    testing.expect_value(t, b5.program_args[0], "-x")
    testing.expect(t, strings.contains(b5.opts.output_path, "seam-run-"))

    _, ok6 := parse_build_args("build", {"main.sm", "--", "x"})
    testing.expect(t, !ok6)
}
