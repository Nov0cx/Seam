// Test suite runner for tests/run/*.sm and tests/error/*.sm.
package suite

import "base:runtime"
import "core:fmt"
import "core:io"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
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
import "seam:compiler-bootstrap/workspace"

Options :: struct {
    dir:            string,   // root directory holding run/ and error/ (default "tests")
    clang_path:     string,   // empty searches PATH
    runtime_c:      string,   // empty uses default lookup
    module_paths:   []string, // extra -module-path directories
    update_golden:  bool,     // rewrite tests/error/*.golden from actual diagnostics
    require_golden: bool,     // fail if a tests/error/*.sm file has no matching .golden file
}

Failure :: struct {
    path:    string,
    kind:    string,
    message: string,
}

Summary :: struct {
    run_total:     int,
    run_passed:    int,
    build_total:   int,
    build_passed:  int,
    error_total:   int,
    error_passed:  int,
    llvm_skipped:  bool,
    llvm_skip_msg: string,
    failures:      [dynamic]Failure,
}

Expected_Error :: struct {
    line:   int,
    substr: string,
}

destroy_summary :: proc(s: ^Summary) {
    delete(s.llvm_skip_msg)
    for f in s.failures {
        delete(f.path)
        delete(f.message)
    }
    delete(s.failures)
}

// Runs all tests in <dir>/run/*.sm (interpreter and LLVM) and <dir>/error/*.sm (checker).
// When clang is unavailable, the LLVM half is skipped with a message instead of failing.
run_suite :: proc(opts: Options, out: io.Writer, allocator := context.allocator) -> Summary {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
    root_dir := opts.dir != "" ? opts.dir : "tests"

    s := Summary{
        failures = make([dynamic]Failure, allocator),
    }

    // Check clang once up front so missing clang skips the LLVM half with one clear message.
    clang_exe, _, clang_err := llvm.find_clang(opts.clang_path, context.temp_allocator)
    have_clang              := clang_err == ""
    if !have_clang {
        s.llvm_skipped = true
        s.llvm_skip_msg = strings.clone(clang_err, allocator)
        fmt.wprintfln(out, "note: skipping LLVM run tests (%s)", clang_err)
    }

    run_dir, _ := os.join_path({root_dir, "run"}, context.temp_allocator)
    if os.is_directory(run_dir) {
        run_files := collect_sm_files(run_dir, context.temp_allocator)

        tmp_dir: string
        if have_clang && len(run_files) > 0 {
            if tmp, err := os.temp_directory(context.temp_allocator); err == nil {
                if dir, jerr := os.join_path({tmp, fmt.tprintf("seam-suite-%d-%d", os.get_pid(), time.now()._nsec)}, context.temp_allocator); jerr == nil {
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

        for path, idx in run_files {
            s.run_total += 1
            if run_one_program(&s, path, idx, have_clang, clang_exe, opts.runtime_c, tmp_dir, opts.module_paths, allocator) {
                s.run_passed += 1
            }
        }
    }

    build_dir, _ := os.join_path({root_dir, "build"}, context.temp_allocator)
    if os.is_directory(build_dir) {
        for path, idx in collect_sm_files(build_dir, context.temp_allocator) {
            s.build_total += 1
            if run_one_build(&s, path, idx, have_clang, clang_exe, opts, allocator) {
                s.build_passed += 1
            }
        }
    }

    err_dir, _ := os.join_path({root_dir, "error"}, context.temp_allocator)
    if os.is_directory(err_dir) {
        err_files := collect_sm_files(err_dir, context.temp_allocator)
        for path in err_files {
            s.error_total += 1
            if run_one_error_test(&s, err_dir, path, opts, allocator) {
                s.error_passed += 1
            }
        }
    }

    for f in s.failures {
        fmt.wprintfln(out, "FAIL [%s] %s: %s", f.kind, f.path, f.message)
    }
    fmt.wprintfln(out, "suite: %d/%d run, %d/%d build, %d/%d error passed", s.run_passed, s.run_total, s.build_passed, s.build_total, s.error_passed, s.error_total)
    return s
}

@(private = "file")
add_failure :: proc(s: ^Summary, path, kind, message: string, allocator: runtime.Allocator) {
    append(&s.failures, Failure{
        path    = strings.clone(path, allocator),
        kind    = kind,
        message = strings.clone(message, allocator),
    })
}

// Collects top-level .sm files directly inside dir (subdirectories hold modules and loaded helpers).
@(private = "file")
collect_sm_files :: proc(dir: string, allocator := context.allocator) -> []string {
    paths        := make([dynamic]string, allocator)
    entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
    if err != nil {
        return paths[:]
    }
    for info in entries {
        if info.type != .Directory && strings.has_suffix(info.name, ".sm") {
            append(&paths, strings.clone(info.fullpath, allocator))
        }
    }
    slice.sort(paths[:])
    return paths[:]
}

// Extracts expected output from a trailing /* expected ... */ comment block.
extract_expected_output :: proc(text: string, allocator := context.allocator) -> (expected: string, err_msg: string) {
    trimmed := strings.trim_right_space(text)
    if !strings.has_suffix(trimmed, "*/") {
        return "", "missing /* expected ... */ comment block at the end of the file"
    }
    open_idx := strings.last_index(trimmed, "/*")
    if open_idx < 0 {
        return "", "missing /* expected ... */ comment block at the end of the file"
    }
    inner := trimmed[open_idx + 2:len(trimmed) - 2]
    rest  := strings.trim_left(inner, " \t")
    if !strings.has_prefix(rest, "expected") {
        return "", "trailing comment block must start with '/* expected'"
    }
    rest = rest[len("expected"):]
    rest = strings.trim_left(rest, " \t")
    if strings.has_prefix(rest, "\r\n") {
        rest = rest[2:]
    } else if strings.has_prefix(rest, "\n") {
        rest = rest[1:]
    } else if len(rest) > 0 {
        return "", "expected newline after '/* expected'"
    }
    normalized, _ := strings.replace_all(rest, "\r\n", "\n", allocator)
    return normalized, ""
}

// Parses '// error: line N' and '// error: line N: substring' annotations from text.
parse_expected_errors :: proc(text: string, allocator := context.allocator) -> (list: []Expected_Error, err_msg: string) {
    return parse_expected_diags(text, "// error:", allocator)
}

// Parses '// warning: line N' and '// warning: line N: substring' annotations from text.
parse_expected_warnings :: proc(text: string, allocator := context.allocator) -> (list: []Expected_Error, err_msg: string) {
    return parse_expected_diags(text, "// warning:", allocator)
}

@(private = "file")
parse_expected_diags :: proc(text, marker: string, allocator := context.allocator) -> (list: []Expected_Error, err_msg: string) {
    res   := make([dynamic]Expected_Error, allocator)
    lines := strings.split_lines(text, context.temp_allocator)
    for line, i in lines {
        idx := strings.index(line, marker)
        if idx < 0 {
            continue
        }
        rest := strings.trim_space(line[idx + len(marker):])
        if !strings.has_prefix(rest, "line") {
            delete(res)
            return nil, fmt.tprintf("line %d: expected '%s line N'", i + 1, marker)
        }
        rest = strings.trim_space(rest[len("line"):])
        end := 0
        for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' {
            end += 1
        }
        if end == 0 {
            delete(res)
            return nil, fmt.tprintf("line %d: expected line number after '%s line'", i + 1, marker)
        }
        line_num, ok := strconv.parse_int(rest[:end])
        if !ok || line_num <= 0 {
            delete(res)
            return nil, fmt.tprintf("line %d: invalid line number in '%s line'", i + 1, marker)
        }
        substr := ""
        after  := strings.trim_space(rest[end:])
        if strings.has_prefix(after, ":") {
            substr = strings.clone(strings.trim_space(after[1:]), allocator)
        } else if len(after) > 0 {
            delete(res)
            return nil, fmt.tprintf("line %d: unexpected text %q after line number", i + 1, after)
        }
        append(&res, Expected_Error{line = line_num, substr = substr})
    }
    if len(res) == 0 {
        delete(res)
        return nil, fmt.tprintf("no '%s line N' annotation found", marker)
    }
    return res[:], ""
}

@(private = "file")
run_one_program :: proc(s: ^Summary, path: string, idx: int, have_clang: bool, clang_exe, runtime_c, tmp_dir: string, module_paths: []string, out_alloc: runtime.Allocator) -> bool {
    arena: vmem.Arena
    if vmem.arena_init_growing(&arena) != nil {
        add_failure(s, path, "io", "out of memory", out_alloc)
        return false
    }
    defer vmem.arena_destroy(&arena)
    alloc := vmem.arena_allocator(&arena)

    file, load_err := source.load_file(path, alloc)
    if load_err != nil {
        add_failure(s, path, "io", fmt.tprintf("cannot read file: %v", load_err), out_alloc)
        return false
    }

    expected, fmt_err := extract_expected_output(file.text, alloc)
    if fmt_err != "" {
        add_failure(s, path, "format", fmt_err, out_alloc)
        return false
    }

    diags: diag.Diagnostics
    diag.init(&diags, alloc)

    root := parser.parse_file(file, &diags, alloc)
    if diags.error_count > 0 {
        add_failure(s, path, "parse", strings.trim_space(diag.to_string(&diags, alloc)), out_alloc)
        return false
    }

    llvm_only := is_llvm_only(file.text)
    if llvm_only && !have_clang {
        return true
    }
    // '// suite: linux': a program for Linux hosts, for example with system calls.
    if ODIN_OS != .Linux && has_suite_marker(file.text, "linux") {
        return true
    }

    // A C file next to the program becomes a static library that '#library' finds, and with
    // '// suite: dynamic-library' also a dynamic library for #foreign calls in #run.
    library_paths: []string
    c_path := strings.concatenate({strings.trim_suffix(path, ".sm"), ".c"}, alloc)
    if have_clang && os.exists(c_path) {
        if lib_err := build_c_library(clang_exe, c_path, tmp_dir, has_suite_marker(file.text, "dynamic-library"), alloc); lib_err != "" {
            add_failure(s, path, "c-library", lib_err, out_alloc)
            return false
        }
        library_paths = {tmp_dir}
    }

    check_opts := check.Options{
        module_paths     = module_paths,
        library_paths    = library_paths,
        source_allocator = alloc,
        parse_allocator  = alloc,
    }
    // Output of print in #run code is not compared.
    run_out    := strings.builder_make(alloc)
    run_state  := comptime.State{out = strings.to_writer(&run_out)}
    comptime.install(&check_opts, &run_state)
    defer comptime.destroy(&run_state)
    checked := check.check_file(file, root, &diags, alloc, check_opts)
    if diags.error_count > 0 {
        add_failure(s, path, "check", strings.trim_space(diag.to_string(&diags, alloc)), out_alloc)
        return false
    }

    m := lower.lower_file(file, checked, alloc)
    if verify_err, valid := ir.verify(m, alloc); !valid {
        add_failure(s, path, "ir", strings.trim_space(verify_err), out_alloc)
        return false
    }

    // 1. Interpreter run, unless the program calls C ('// suite: llvm-only').
    if !llvm_only {
        interp_diags: diag.Diagnostics
        diag.init(&interp_diags, alloc)
        interp_out := strings.builder_make(alloc)
        if !interp.run_main(m, &interp_diags, strings.to_writer(&interp_out), interp.Options{resolver = run_state.opts.resolver}) {
            add_failure(s, path, "interp", strings.trim_space(diag.to_string(&interp_diags, alloc)), out_alloc)
            return false
        }
        if actual := strings.to_string(interp_out); actual != expected {
            add_failure(s, path, "interp", fmt.tprintf("output mismatch\nexpected:\n%s\ngot:\n%s", expected, actual), out_alloc)
            return false
        }
    }

    if !have_clang {
        return true
    }

    // 2. LLVM debug (-O0) and release (-O2) builds.
    ext := ODIN_OS == .Windows ? ".exe" : ""
    for release in ([?]bool{false, true}) {
        kind        := release ? "llvm-release" : "llvm-debug"
        exe_name    := fmt.tprintf("run_%d_%s%s", idx, release ? "rel" : "dbg", ext)
        exe_path, _ := os.join_path({tmp_dir, exe_name}, alloc)

        build_diags: diag.Diagnostics
        diag.init(&build_diags, alloc)
        err_msg, ok := llvm.build_module(m, &build_diags, llvm.Build_Options{
            output_path = exe_path,
            clang_path  = clang_exe,
            runtime_c   = runtime_c,
            release     = release,
        }, alloc)
        if !ok {
            msg := build_diags.error_count > 0 ? strings.trim_space(diag.to_string(&build_diags, alloc)) : err_msg
            add_failure(s, path, kind, msg, out_alloc)
            return false
        }

        state, stdout, stderr, exec_err := os.process_exec({command = {exe_path}}, alloc)
        if exec_err != nil {
            add_failure(s, path, kind, fmt.tprintf("failed to run executable: %v", exec_err), out_alloc)
            return false
        }
        if state.exit_code != 0 {
            add_failure(s, path, kind, fmt.tprintf("exited with %d: %s", state.exit_code, strings.trim_space(string(stderr))), out_alloc)
            return false
        }
        actual, _ := strings.replace_all(string(stdout), "\r\n", "\n", alloc)
        if actual != expected {
            add_failure(s, path, kind, fmt.tprintf("output mismatch\nexpected:\n%s\ngot:\n%s", expected, actual), out_alloc)
            return false
        }
    }

    // 3. Thread sanitizer build (Linux only; clang has no thread sanitizer on Windows).
    // '// suite: tsan': no report and the expected output. '// suite: tsan-race': a data race report.
    when ODIN_OS == .Linux {
        tsan      := has_suite_marker(file.text, "tsan")
        tsan_race := has_suite_marker(file.text, "tsan-race")
        if tsan || tsan_race {
            exe_path, _ := os.join_path({tmp_dir, fmt.tprintf("run_%d_tsan", idx)}, alloc)
            build_diags: diag.Diagnostics
            diag.init(&build_diags, alloc)
            err_msg, ok := llvm.build_module(m, &build_diags, llvm.Build_Options{
                output_path = exe_path,
                clang_path  = clang_exe,
                runtime_c   = runtime_c,
                sanitize    = .Thread,
            }, alloc)
            if !ok {
                msg := build_diags.error_count > 0 ? strings.trim_space(diag.to_string(&build_diags, alloc)) : err_msg
                add_failure(s, path, "tsan", msg, out_alloc)
                return false
            }
            state, stdout, stderr, exec_err := os.process_exec({command = {exe_path}}, alloc)
            if exec_err != nil {
                add_failure(s, path, "tsan", fmt.tprintf("failed to run executable: %v", exec_err), out_alloc)
                return false
            }
            reported := strings.contains(string(stderr), "WARNING: ThreadSanitizer")
            if tsan_race {
                if !strings.contains(string(stderr), "WARNING: ThreadSanitizer: data race") {
                    add_failure(s, path, "tsan", fmt.tprintf("expected a data race report, got exit %d: %s", state.exit_code, strings.trim_space(string(stderr))), out_alloc)
                    return false
                }
            } else if reported || state.exit_code != 0 {
                add_failure(s, path, "tsan", fmt.tprintf("exited with %d: %s", state.exit_code, strings.trim_space(string(stderr))), out_alloc)
                return false
            } else if string(stdout) != expected {
                add_failure(s, path, "tsan", fmt.tprintf("output mismatch\nexpected:\n%s\ngot:\n%s", expected, string(stdout)), out_alloc)
                return false
            }
        }
    }

    return true
}

// Builds a metaprogram in tests/build. The compared output is the print output of its #run code,
// then '== <file name without .exe>' and the output of each executable that a workspace wrote, then '== errors' and
// the diagnostics. '// build-args: a b' gives CompileTimeCommandLine. Needs clang.
@(private = "file")
run_one_build :: proc(s: ^Summary, path: string, idx: int, have_clang: bool, clang_exe: string, opts: Options, out_alloc: runtime.Allocator) -> bool {
    if !have_clang {
        return true
    }
    arena: vmem.Arena
    if vmem.arena_init_growing(&arena) != nil {
        add_failure(s, path, "io", "out of memory", out_alloc)
        return false
    }
    defer vmem.arena_destroy(&arena)
    alloc := vmem.arena_allocator(&arena)
    context.allocator = alloc

    file, load_err := source.load_file(path, alloc)
    if load_err != nil {
        add_failure(s, path, "io", fmt.tprintf("cannot read file: %v", load_err), out_alloc)
        return false
    }
    expected, fmt_err := extract_expected_output(file.text, alloc)
    if fmt_err != "" {
        add_failure(s, path, "format", fmt_err, out_alloc)
        return false
    }

    cli_args: []string
    rest := file.text
    for line in strings.split_lines_iterator(&rest) {
        l := strings.trim_space(line)
        if strings.has_prefix(l, "// build-args:") {
            cli_args = strings.fields(l[len("// build-args:"):])
        }
    }

    tmp, tmp_err := os.temp_directory(alloc)
    if tmp_err != nil {
        add_failure(s, path, "io", fmt.tprintf("cannot find the temporary directory: %v", tmp_err), out_alloc)
        return false
    }
    out_dir, _ := os.join_path({tmp, fmt.tprintf("seam-build-%d-%d-%d", os.get_pid(), time.now()._nsec, idx)}, alloc)
    if err := os.make_directory_all(out_dir); err != nil {
        add_failure(s, path, "io", fmt.tprintf("cannot make '%s': %v", out_dir, err), out_alloc)
        return false
    }
    defer os.remove_all(out_dir)
    default_exe, _ := os.join_path({out_dir, workspace.output_file_name("default", .Executable)}, alloc)

    out := strings.builder_make(alloc)
    h: workspace.Host
    workspace.init(&h, {
        build        = {output_path = default_exe, clang_path = clang_exe, runtime_c = opts.runtime_c},
        module_paths = opts.module_paths,
        cli_args     = cli_args,
        out_dir      = out_dir,
        write        = true,
        out          = &out,
    }, alloc)
    defer workspace.destroy(&h)

    diags: diag.Diagnostics
    diag.init(&diags, alloc)
    def := workspace.add_default(&h, file)
    workspace.run_until(&h, def, .Checked)
    workspace.complete_all(&h)
    workspace.write_diagnostics(&h, &diags)

    for ws in h.workspaces {
        if !ws.written || ws.output_type != .Executable {
            continue
        }
        fmt.sbprintfln(&out, "== %s", strings.trim_suffix(os.base(ws.exe_path), ".exe"))
        state, stdout, stderr, exec_err := os.process_exec({command = {ws.exe_path}}, alloc)
        if exec_err != nil {
            add_failure(s, path, "build", fmt.tprintf("cannot run '%s': %v", ws.exe_path, exec_err), out_alloc)
            return false
        }
        text, _ := strings.replace_all(string(stdout), "\r\n", "\n", alloc)
        strings.write_string(&out, text)
        if state.exit_code != 0 {
            fmt.sbprintfln(&out, "exit %d: %s", state.exit_code, strings.trim_space(string(stderr)))
        }
    }
    if len(diags.list) > 0 {
        dir, _ := os.split_path(path)
        strings.write_string(&out, "== errors\n")
        strings.write_string(&out, format_golden_diagnostics(&diags, dir, alloc))
    }

    if actual := strings.to_string(out); actual != expected {
        add_failure(s, path, "build", fmt.tprintf("output mismatch\nexpected:\n%s\ngot:\n%s", expected, actual), out_alloc)
        return false
    }
    return true
}

// Compiles c_path with clang into a static library in out_dir: <name>.lib made by llvm-lib on Windows,
// <name>.a made by llvm-ar on other systems. The archive tool is next to clang.
@(private = "file")
build_c_library :: proc(clang_exe, c_path, out_dir: string, shared: bool, alloc: runtime.Allocator) -> (err_msg: string) {
    _, file_name := os.split_path(c_path)
    stem         := strings.trim_suffix(file_name, ".c")
    obj_ext      := ODIN_OS == .Windows ? ".obj" : ".o"
    lib_ext      := ODIN_OS == .Windows ? ".lib" : ".a"
    obj, _       := os.join_path({out_dir, strings.concatenate({stem, obj_ext}, alloc)}, alloc)
    lib, _       := os.join_path({out_dir, strings.concatenate({stem, lib_ext}, alloc)}, alloc)

    run :: proc(cmd: []string, alloc: runtime.Allocator) -> string {
        state, _, stderr, exec_err := os.process_exec({command = cmd}, alloc)
        if exec_err != nil {
            return fmt.tprintf("cannot run '%s': %v", cmd[0], exec_err)
        }
        if state.exit_code != 0 {
            return fmt.tprintf("'%s' failed (exit %d):\n%s", cmd[0], state.exit_code, strings.trim_space(string(stderr)))
        }
        return ""
    }
    if msg := run({clang_exe, "-c", "-O1", "-Wall", "-Werror", c_path, "-o", obj}, alloc); msg != "" {
        return msg
    }
    msg := llvm.make_static_library(clang_exe, lib, {obj}, alloc)
    if msg != "" || !shared {
        return msg
    }
    base, _ := os.join_path({out_dir, stem}, alloc)
    when ODIN_OS == .Windows {
        // The import library gets another name, so it does not replace the static library.
        implib := strings.concatenate({"-Wl,/implib:", base, "_dll.lib"}, alloc)
        return run({clang_exe, "-shared", "-O1", "-Wall", "-Werror", c_path, "-o", strings.concatenate({base, ".dll"}, alloc), implib}, alloc)
    } else {
        return run({clang_exe, "-shared", "-fPIC", "-O1", "-Wall", "-Werror", c_path, "-o", strings.concatenate({base, ".so"}, alloc)}, alloc)
    }
}

// True when a line of text is '// suite: llvm-only'. Such a program calls C and runs only as an LLVM build.
is_llvm_only :: proc(text: string) -> bool {
    return has_suite_marker(text, "llvm-only")
}

// True when a line of text is '// suite: <marker>'.
has_suite_marker :: proc(text, marker: string) -> bool {
    rest := text
    for line in strings.split_lines_iterator(&rest) {
        l := strings.trim_space(line)
        if strings.has_prefix(l, "// suite: ") && l[len("// suite: "):] == marker {
            return true
        }
    }
    return false
}

// Returns the .golden file path corresponding to a .sm test file.
golden_path_for :: proc(sm_path: string, allocator := context.allocator) -> string {
    if strings.has_suffix(sm_path, ".sm") {
        return fmt.aprintf("%s.golden", sm_path[:len(sm_path) - 3], allocator = allocator)
    }
    return fmt.aprintf("%s.golden", sm_path, allocator = allocator)
}

// Formats all diagnostics with paths normalized relative to base_dir using forward slashes,
// so golden files are identical across operating systems and working directories.
format_golden_diagnostics :: proc(diags: ^diag.Diagnostics, base_dir: string, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    w := strings.to_writer(&b)
    for d in diag.sorted(diags, context.temp_allocator) {
        if d.file == nil {
            diag.write(w, d)
            continue
        }
        rel      := normalize_diag_path(d.file.path, base_dir, context.temp_allocator)
        tmp_file := d.file^
        tmp_file.path = rel
        diag.write(w, diag.Diagnostic{
            severity = d.severity,
            file     = &tmp_file,
            span     = d.span,
            message  = d.message,
            tag      = d.tag,
        })
    }
    raw := strings.to_string(b)
    if strings.contains(raw, "\r\n") {
        norm, _ := strings.replace_all(raw, "\r\n", "\n", allocator)
        return norm
    }
    return raw
}

@(private = "file")
strip_dir_prefix :: proc(norm_file, dir: string) -> (rel: string, ok: bool) {
    norm_base := strings.trim_right(to_slash_abs(dir, context.temp_allocator), "/")
    prefix    := fmt.tprintf("%s/", norm_base)
    when ODIN_OS == .Windows {
        matched := strings.has_prefix(strings.to_lower(norm_file, context.temp_allocator), strings.to_lower(prefix, context.temp_allocator))
    } else {
        matched := strings.has_prefix(norm_file, prefix)
    }
    if matched {
        return norm_file[len(prefix):], true
    }
    return "", false
}

@(private = "file")
normalize_diag_path :: proc(file_path, base_dir: string, allocator := context.allocator) -> string {
    norm_file := to_slash_abs(file_path, context.temp_allocator)
    if rel, ok := strip_dir_prefix(norm_file, base_dir); ok {
        return strings.clone(rel, allocator)
    }
    if cwd, err := os.get_working_directory(context.temp_allocator); err == nil {
        if rel, ok := strip_dir_prefix(norm_file, cwd); ok {
            return strings.clone(rel, allocator)
        }
    }
    return strings.clone(norm_file, allocator)
}

@(private = "file")
to_slash_abs :: proc(path: string, allocator := context.allocator) -> string {
    abs := path
    if a, err := os.get_absolute_path(path, context.temp_allocator); err == nil {
        abs = a
    }
    norm, _ := strings.replace_all(abs, "\\", "/", allocator)
    return norm
}

@(private = "file")
run_one_error_test :: proc(s: ^Summary, err_dir, path: string, opts: Options, out_alloc: runtime.Allocator) -> bool {
    arena: vmem.Arena
    if vmem.arena_init_growing(&arena) != nil {
        add_failure(s, path, "io", "out of memory", out_alloc)
        return false
    }
    defer vmem.arena_destroy(&arena)
    alloc := vmem.arena_allocator(&arena)

    file, load_err := source.load_file(path, alloc)
    if load_err != nil {
        add_failure(s, path, "io", fmt.tprintf("cannot read file: %v", load_err), out_alloc)
        return false
    }

    gpath        := golden_path_for(path, alloc)
    has_golden   := os.exists(gpath)
    has_err_tag  := strings.contains(file.text, "// error:")
    has_warn_tag := strings.contains(file.text, "// warning:")

    expected: []Expected_Error
    if has_err_tag {
        parse_err: string
        expected, parse_err = parse_expected_errors(file.text, alloc)
        if parse_err != "" {
            add_failure(s, path, "format", parse_err, out_alloc)
            return false
        }
    }
    expected_warns: []Expected_Error
    if has_warn_tag {
        parse_err: string
        expected_warns, parse_err = parse_expected_warnings(file.text, alloc)
        if parse_err != "" {
            add_failure(s, path, "format", parse_err, out_alloc)
            return false
        }
    }
    if !has_err_tag && !has_warn_tag && !has_golden && !opts.update_golden {
        add_failure(s, path, "format", "no '// error: line N', '// warning: line N' annotation or .golden file found", out_alloc)
        return false
    }

    diags: diag.Diagnostics
    diag.init(&diags, alloc)

    root := parser.parse_file(file, &diags, alloc)
    if diags.error_count == 0 {
        check_opts := check.Options{
            module_paths     = opts.module_paths,
            source_allocator = alloc,
            parse_allocator  = alloc,
        }
        run_out    := strings.builder_make(alloc)
        run_state  := comptime.State{out = strings.to_writer(&run_out)}
        comptime.install(&check_opts, &run_state)
        defer comptime.destroy(&run_state)
        check.check_file(file, root, &diags, alloc, check_opts)
    }

    ok  := true
    msg := strings.builder_make(alloc)

    check_diags :: proc(diags: ^diag.Diagnostics, sev: diag.Severity, label: string, expected: []Expected_Error, ok: ^bool, msg: ^strings.Builder, alloc: runtime.Allocator) {
        Actual :: struct {
            line:    int,
            message: string,
            matched: bool,
        }
        actuals := make([dynamic]Actual, alloc)
        for d in diags.list {
            if d.severity != sev {
                continue
            }
            lc   := source.line_col(d.file, d.span.lo)
            text := d.tag != "" ? fmt.tprintf("%s [%s]", d.message, d.tag) : d.message
            append(&actuals, Actual{line = lc.line, message = text})
        }
        for exp in expected {
            found := false
            for &act in actuals {
                if act.matched || act.line != exp.line {
                    continue
                }
                if exp.substr != "" && !strings.contains(act.message, exp.substr) {
                    continue
                }
                act.matched = true
                found = true
                break
            }
            if !found {
                ok^ = false
                if exp.substr != "" {
                    fmt.sbprintf(msg, "\n  missing expected %s on line %d containing %q", label, exp.line, exp.substr)
                } else {
                    fmt.sbprintf(msg, "\n  missing expected %s on line %d", label, exp.line)
                }
            }
        }
        for act in actuals {
            if !act.matched {
                ok^ = false
                fmt.sbprintf(msg, "\n  unexpected %s on line %d: %s", label, act.line, act.message)
            }
        }
    }

    if has_err_tag {
        check_diags(&diags, .Error, "error", expected, &ok, &msg, alloc)
    } else if has_warn_tag && diags.error_count > 0 {
        check_diags(&diags, .Error, "error", nil, &ok, &msg, alloc)
    }
    if has_warn_tag {
        check_diags(&diags, .Warning, "warning", expected_warns, &ok, &msg, alloc)
    }

    actual_golden := format_golden_diagnostics(&diags, err_dir, alloc)
    if opts.update_golden {
        if werr := os.write_entire_file(gpath, transmute([]byte)actual_golden); werr != nil {
            add_failure(s, path, "golden", fmt.tprintf("cannot write golden file '%s': %v", gpath, werr), out_alloc)
            return false
        }
    } else if has_golden {
        raw_bytes, rerr := os.read_entire_file_from_path(gpath, alloc)
        if rerr != nil {
            add_failure(s, path, "golden", fmt.tprintf("cannot read golden file '%s': %v", gpath, rerr), out_alloc)
            return false
        }
        expected_golden, _ := strings.replace_all(string(raw_bytes), "\r\n", "\n", alloc)
        if actual_golden != expected_golden {
            ok = false
            fmt.sbprintf(&msg, "\n  diagnostic output does not match golden file '%s' (run 'seam test-suite -update-golden' to update)\nexpected:\n%s\ngot:\n%s", gpath, expected_golden, actual_golden)
        }
    } else if opts.require_golden {
        ok = false
        fmt.sbprintf(&msg, "\n  missing golden file '%s' (run 'seam test-suite -update-golden' to create it)", gpath)
    }

    if !ok {
        add_failure(s, path, "error", strings.to_string(msg), out_alloc)
    }
    return ok
}
