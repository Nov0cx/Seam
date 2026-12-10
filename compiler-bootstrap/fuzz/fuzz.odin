// Differential fuzzer: generates valid Seam programs and compares the IR interpreter
// against LLVM debug (-O0) and release (-O2) builds.
package fuzz

import "base:runtime"
import "core:fmt"
import "core:io"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:time"

import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/comptime"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/interp"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/llvm"
import "seam:compiler-bootstrap/lower"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"

DEFAULT_MAX_STEPS :: 2_000_000

Options :: struct {
    count:        int,         // number of programs to run (default 20)
    seed:         u64,         // starting seed (default 1)
    save_dir:     string,      // optional directory to write failing programs
    clang_path:   string,      // empty searches PATH
    runtime_c:    string,      // empty uses default lookup
    module_paths: []string,    // extra -module-path directories
    max_steps:    i64,         // interpreter step limit (0 uses DEFAULT_MAX_STEPS)
    gen:          Gen_Options, // generator options
    stop_on_fail: bool,
    verbose:      bool,
}

Failure :: struct {
    seed:    u64,
    kind:    string,
    message: string,
    source:  string,
}

Summary :: struct {
    total:         int,
    passed:        int,
    completed:     int, // programs that finished without trapping
    trapped:       int, // programs that hit a defined runtime trap
    llvm_skipped:  bool,
    llvm_skip_msg: string,
    failures:      [dynamic]Failure,
}

destroy_summary :: proc(s: ^Summary) {
    delete(s.llvm_skip_msg)
    for f in s.failures {
        delete(f.message)
        delete(f.source)
    }
    delete(s.failures)
}

// Runs opts.count generated programs starting at opts.seed, comparing interpreter and LLVM builds.
run_fuzz :: proc(opts: Options, out: io.Writer, allocator := context.allocator) -> Summary {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)

    count      := opts.count > 0 ? opts.count : 20
    start_seed := opts.seed != 0 ? opts.seed : 1
    max_steps  := opts.max_steps > 0 ? opts.max_steps : DEFAULT_MAX_STEPS

    s := Summary{
        failures = make([dynamic]Failure, allocator),
    }

    clang_exe, _, clang_err := llvm.find_clang(opts.clang_path, context.temp_allocator)
    have_clang              := clang_err == ""
    if !have_clang {
        s.llvm_skipped = true
        s.llvm_skip_msg = strings.clone(clang_err, allocator)
        fmt.wprintfln(out, "note: skipping LLVM differential checks (%s)", clang_err)
    }

    tmp_dir: string
    if have_clang {
        if tmp, err := os.temp_directory(context.temp_allocator); err == nil {
            if dir, jerr := os.join_path({tmp, fmt.tprintf("seam-fuzz-%d-%d", os.get_pid(), time.now()._nsec)}, context.temp_allocator); jerr == nil {
                mk_err := os.make_directory_all(dir)
                if mk_err == nil || (mk_err == .Exist && os.is_directory(dir)) {
                    tmp_dir = dir
                }
            }
        }
    }
    defer if tmp_dir != "" {
        os.remove_all(tmp_dir)
    }

    if opts.save_dir != "" {
        os.make_directory_all(opts.save_dir)
    }

    for i in 0 ..< count {
        prog_seed := start_seed + u64(i)
        s.total += 1
        ok, trapped := run_one(&s, prog_seed, i, have_clang, clang_exe, tmp_dir, max_steps, opts, allocator)
        if ok {
            s.passed += 1
            if trapped {
                s.trapped += 1
            } else {
                s.completed += 1
            }
            if opts.verbose {
                fmt.wprintfln(out, "ok   seed=%d (%s)", prog_seed, trapped ? "trap" : "run")
            }
        } else {
            f := s.failures[len(s.failures) - 1]
            fmt.wprintfln(out, "FAIL seed=%d [%s]: %s", f.seed, f.kind, f.message)
            if opts.save_dir != "" {
                save_failure(opts.save_dir, f.seed, f.source)
            }
            if opts.stop_on_fail {
                break
            }
        }
    }

    fmt.wprintfln(out, "fuzz: %d/%d passed (%d completed, %d trapped)", s.passed, s.total, s.completed, s.trapped)
    return s
}

@(private = "file")
add_failure :: proc(s: ^Summary, seed: u64, kind, message, src: string, allocator: runtime.Allocator) {
    append(&s.failures, Failure{
        seed    = seed,
        kind    = kind,
        message = strings.clone(message, allocator),
        source  = strings.clone(src, allocator),
    })
}

@(private = "file")
save_failure :: proc(dir: string, seed: u64, src: string) {
    path, err := os.join_path({dir, fmt.tprintf("fuzz_%d.sm", seed)}, context.temp_allocator)
    if err != nil {
        return
    }
    _ = os.write_entire_file(path, transmute([]byte)src)
}

@(private = "file")
run_one :: proc(s: ^Summary, seed: u64, idx: int, have_clang: bool, clang_exe, tmp_dir: string, max_steps: i64, opts: Options, out_alloc: runtime.Allocator) -> (ok: bool, trapped: bool) {
    arena: vmem.Arena
    if vmem.arena_init_growing(&arena) != nil {
        add_failure(s, seed, "io", "out of memory", "", out_alloc)
        return false, false
    }
    defer vmem.arena_destroy(&arena)
    alloc := vmem.arena_allocator(&arena)

    src   := generate_program(seed, opts.gen, alloc)
    vpath := fmt.aprintf("fuzz_%d.sm", seed, allocator = alloc)
    file  := source.make_file(vpath, src, alloc)

    diags: diag.Diagnostics
    diag.init(&diags, alloc)

    root := parser.parse_file(file, &diags, alloc)
    if diags.error_count > 0 {
        add_failure(s, seed, "parse", strings.trim_space(diag.to_string(&diags, alloc)), src, out_alloc)
        return false, false
    }

    check_opts := check.Options{
        module_paths     = opts.module_paths,
        source_allocator = alloc,
        parse_allocator  = alloc,
    }
    run_out    := strings.builder_make(alloc)
    run_state  := comptime.State{out = strings.to_writer(&run_out)}
    comptime.install(&check_opts, &run_state)
    defer comptime.destroy(&run_state)

    checked := check.check_file(file, root, &diags, alloc, check_opts)
    if diags.error_count > 0 {
        add_failure(s, seed, "check", strings.trim_space(diag.to_string(&diags, alloc)), src, out_alloc)
        return false, false
    }

    m := lower.lower_file(file, checked, alloc)
    if verify_err, valid := ir.verify(m, alloc); !valid {
        add_failure(s, seed, "ir", strings.trim_space(verify_err), src, out_alloc)
        return false, false
    }

    // 1. Run in the IR interpreter.
    interp_diags: diag.Diagnostics
    diag.init(&interp_diags, alloc)
    interp_buf    := strings.builder_make(alloc)
    interp_ok     := interp.run_main(m, &interp_diags, strings.to_writer(&interp_buf), interp.Options{max_steps = max_steps})
    interp_out, _ := strings.replace_all(strings.to_string(interp_buf), "\r\n", "\n", alloc)

    trap_line := 0
    trap_col  := 0
    trap_file := ""
    trap_msg  := ""
    if !interp_ok {
        if len(interp_diags.list) == 0 {
            add_failure(s, seed, "interp", "interpreter failed without diagnostic", src, out_alloc)
            return false, true
        }
        d := interp_diags.list[0]
        trap_msg = d.message
        if d.file != nil {
            lc := source.line_col(d.file, d.span.lo)
            trap_file = d.file.path
            trap_line = lc.line
            trap_col = lc.col
        }
        // Step limit means the generated program looped too long; treat as a generator bug.
        if strings.has_prefix(trap_msg, "step limit") {
            add_failure(s, seed, "interp-limit", trap_msg, src, out_alloc)
            return false, true
        }
    }

    if !have_clang {
        return true, !interp_ok
    }

    ext := ODIN_OS == .Windows ? ".exe" : ""

    // 2. Build and run LLVM debug (-O0): must match interpreter on both normal output and traps.
    if !check_llvm_build(s, seed, idx, false, ext, clang_exe, tmp_dir, opts.runtime_c, m, src, interp_ok, interp_out, trap_file, trap_line, trap_col, trap_msg, alloc, out_alloc) {
        return false, !interp_ok
    }

    // 3. Build and run LLVM release (-O2) when the program did not trap on a debug-only check
    // (bounds/slice/shift checks are omitted in release; division by zero traps in both).
    if interp_ok || trap_msg == "division by zero" {
        if !check_llvm_build(s, seed, idx, true, ext, clang_exe, tmp_dir, opts.runtime_c, m, src, interp_ok, interp_out, trap_file, trap_line, trap_col, trap_msg, alloc, out_alloc) {
            return false, !interp_ok
        }
    }

    return true, !interp_ok
}

@(private = "file")
check_llvm_build :: proc(s: ^Summary, seed: u64, idx: int, release: bool, ext, clang_exe, tmp_dir, runtime_c: string, m: ^ir.Module, src: string, interp_ok: bool, interp_out: string, trap_file: string, trap_line, trap_col: int, trap_msg: string, alloc: runtime.Allocator, out_alloc: runtime.Allocator) -> bool {
    kind        := release ? "llvm-release" : "llvm-debug"
    exe_name    := fmt.aprintf("fuzz_%d_%s%s", idx, release ? "rel" : "dbg", ext, allocator = alloc)
    exe_path, _ := os.join_path({tmp_dir, exe_name}, alloc)
    defer os.remove(exe_path)

    build_diags: diag.Diagnostics
    diag.init(&build_diags, alloc)
    err_msg, built := llvm.build_module(m, &build_diags, llvm.Build_Options{
        output_path = exe_path,
        clang_path  = clang_exe,
        runtime_c   = runtime_c,
        release     = release,
    }, alloc)
    if !built {
        msg := build_diags.error_count > 0 ? strings.trim_space(diag.to_string(&build_diags, alloc)) : err_msg
        add_failure(s, seed, kind, msg, src, out_alloc)
        return false
    }

    state, stdout, stderr, exec_err := os.process_exec({command = {exe_path}}, alloc)
    if exec_err != nil {
        add_failure(s, seed, kind, fmt.tprintf("failed to run executable: %v", exec_err), src, out_alloc)
        return false
    }
    actual_out, _ := strings.replace_all(string(stdout), "\r\n", "\n", alloc)
    actual_err, _ := strings.replace_all(string(stderr), "\r\n", "\n", alloc)

    if interp_ok {
        if state.exit_code != 0 {
            add_failure(s, seed, kind, fmt.tprintf("interpreter succeeded, but %s exited with %d: %s", kind, state.exit_code, strings.trim_space(actual_err)), src, out_alloc)
            return false
        }
        if actual_out != interp_out {
            add_failure(s, seed, kind, fmt.tprintf("output mismatch\n--- interp ---\n%s\n--- %s ---\n%s", interp_out, kind, actual_out), src, out_alloc)
            return false
        }
        return true
    }

    // Interpreter trapped: LLVM build must also trap with matching prior stdout and trap error.
    if state.exit_code == 0 {
        add_failure(s, seed, kind, fmt.tprintf("interpreter trapped (%s:%d:%d: %s), but %s exited 0", trap_file, trap_line, trap_col, trap_msg, kind), src, out_alloc)
        return false
    }
    if actual_out != interp_out {
        add_failure(s, seed, kind, fmt.tprintf("stdout before trap mismatch\n--- interp ---\n%s\n--- %s ---\n%s", interp_out, kind, actual_out), src, out_alloc)
        return false
    }
    expected_trap := release ? fmt.tprintf("runtime error: %s", trap_msg) : fmt.tprintf("%s:%d:%d: runtime error: %s", trap_file, trap_line, trap_col, trap_msg)
    if !strings.contains(actual_err, expected_trap) {
        add_failure(s, seed, kind, fmt.tprintf("trap mismatch\nexpected stderr containing: %s\ngot stderr: %s", expected_trap, strings.trim_space(actual_err)), src, out_alloc)
        return false
    }
    return true
}
