// The seam compiler driver.
package main

import "core:fmt"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/codegen"
import "seam:compiler-bootstrap/comptime"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/fuzz"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/lir"
import "seam:compiler-bootstrap/llvm"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/suite"
import "seam:compiler-bootstrap/workspace"

USAGE :: `usage: seam <command> [args]

commands:
    tokens <file>       print the tokens of a file
    parse <file>        print the syntax tree of a file
    check <file|dir>    parse files and report errors; a directory means all .sm and .smi files below it
    typecheck <file>    parse and type check a program
                        flags: -module-path <dir>, -library-path <dir>, -Werror, -no-warnings
    expand <file>       print a program or interface (.smi) after #insert and macros
                        flags: -module-path <dir>, -library-path <dir>, -Werror, -no-warnings
    explain-call <file> <name>
                        explain overload resolution, polymorph inference and #modify for each call of <name>
                        flags: -module-path <dir>, -library-path <dir>, -Werror, -no-warnings
    ir <file>           print the Seam IR of a program
                        flags: -module-path <dir>, -library-path <dir>, -Werror, -no-warnings
    lir <file>          print the Lowered IR of a program for the host (debug build)
                        flags: -module-path <dir>, -library-path <dir>, -Werror, -no-warnings
    run <file> [-- args]  build a program through LLVM, run it with args and return its exit code
                        flags: as build
    build <file>        compile a program through LLVM to an executable or a library
                        flags: -o <path>, -build-mode exe|dll|lib, -release (-O2), -clang <path>, -keep-ll,
                        -module-path <dir>, -library-path <dir>, -sanitize thread (Linux), -Werror, -no-warnings,
                        -trace-run, -profile-run
                        dll: shared library (.dll, .so, .dylib); lib: static library (.lib, .a)
    test-suite [dir]    run tests/run/*.sm (interpreter and LLVM) and tests/error/*.sm
                        flags: -clang <path>, -module-path <dir>, -update-golden
    fuzz                differential fuzzing: compare interpreter and LLVM builds on generated programs
                        flags: -count <N>, -seed <S>, -save <dir>, -clang <path>, -module-path <dir>,
                        -stop-on-fail, -no-traps, -v

common flags (all commands except test-suite and fuzz):
    -timings            print time per compiler phase to stderr
`

main :: proc() {
    when ODIN_DEBUG {
        tracker: mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker, context.allocator)
        context.allocator = mem.tracking_allocator(&tracker)
    } else {
        _ = size_of(mem.Tracking_Allocator)
    }

    exit_code := run(os.args)

    when ODIN_DEBUG {
        for _, entry in tracker.allocation_map {
            fmt.eprintfln("leak: %v bytes at %v", entry.size, entry.location)
        }
        for entry in tracker.bad_free_array {
            fmt.eprintfln("bad free at %v", entry.location)
        }
        mem.tracking_allocator_destroy(&tracker)
    }
    os.exit(exit_code)
}

run :: proc(args: []string) -> int {
    if len(args) < 2 {
        fmt.eprint(USAGE)
        return 2
    }
    command := args[1]

    if command == "test-suite" {
        opts, ok := parse_suite_args(args[2:])
        if !ok {
            return 2
        }
        defer delete(opts.module_paths)
        summary := suite.run_suite(opts, os.to_stream(os.stdout))
        defer suite.destroy_summary(&summary)
        return len(summary.failures) > 0 ? 1 : 0
    }

    if command == "fuzz" {
        opts, ok := parse_fuzz_args(args[2:])
        if !ok {
            return 2
        }
        defer delete(opts.module_paths)
        summary := fuzz.run_fuzz(opts, os.to_stream(os.stdout))
        defer fuzz.destroy_summary(&summary)
        return len(summary.failures) > 0 ? 1 : 0
    }

    if len(args) < 3 {
        fmt.eprint(USAGE)
        return 2
    }

    // Source text and diagnostics live until the end of the run.
    arena: vmem.Arena
    if vmem.arena_init_growing(&arena) != nil {
        fmt.eprintln("error: out of memory")
        return 1
    }
    defer vmem.arena_destroy(&arena)
    context.allocator = vmem.arena_allocator(&arena)

    diags: diag.Diagnostics
    diag.init(&diags)

    timings: Timings
    total_start: time.Tick

    if command == "build" || command == "run" {
        b, ok := parse_build_args(command, args[2:])
        if !ok {
            return 2
        }
        timings.enabled = b.show_timings
        if timings.enabled {
            total_start = time.tick_now()
        }
        file, loaded := load_timed(b.path, &timings)
        if !loaded {
            return 1
        }
        if b.temp_dir != "" {
            if err := os.make_directory_all(b.temp_dir); err != nil {
                fmt.eprintfln("error: cannot make '%s': %v", b.temp_dir, err)
                return 1
            }
        }
        defer if b.temp_dir != "" {
            os.remove_all(b.temp_dir)
        }
        h: workspace.Host
        workspace.init(&h, {
            build              = b.opts,
            module_paths       = b.paths.modules,
            library_paths      = b.paths.libraries,
            cli_args           = b.compile_time_args,
            out_dir            = b.temp_dir == "" ? os.dir(b.opts.output_path) : "",
            write              = true,
            timed              = timings.enabled,
            no_warnings        = b.warnings.no_warnings,
            warnings_as_errors = b.warnings.warnings_as_errors,
        })
        defer workspace.destroy(&h)
        def := workspace.add_default(&h, file)
        workspace.run_until(&h, def, .Checked)
        workspace.complete_all(&h)
        workspace.write_diagnostics(&h, &diags)
        add_host_timings(&timings, &h)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
        diag.write_all(os.to_stream(os.stderr), &diags)
        if b.trace_run {
            comptime.write_trace_run(os.to_stream(os.stderr), h.state.records[:])
        }
        if b.profile_run {
            comptime.write_profile_run(os.to_stream(os.stderr), h.state.records[:])
        }
        if timings.enabled {
            write_timings(os.to_stream(os.stderr), &timings)
        }
        if diags.error_count > 0 {
            return 1
        }
        if command == "run" {
            if !def.do_output {
                fmt.eprintln("error: the program writes no executable to run (setBuildOptionsDc)")
                return 1
            }
            return run_executable(b.opts.output_path, b.program_args)
        }
        return 0
    }

    switch command {
    case "tokens":
        path, show_timings, ok := parse_path_args(command, args[2:])
        if !ok {
            return 2
        }
        timings.enabled = show_timings
        if timings.enabled {
            total_start = time.tick_now()
        }
        file, loaded := load_timed(path, &timings)
        if !loaded {
            return 1
        }
        tokens := lex_timed(file, &diags, &timings)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
        print_tokens(file, tokens)
    case "parse":
        path, show_timings, ok := parse_path_args(command, args[2:])
        if !ok {
            return 2
        }
        timings.enabled = show_timings
        if timings.enabled {
            total_start = time.tick_now()
        }
        file, loaded := load_timed(path, &timings)
        if !loaded {
            return 1
        }
        root := parse_timed(file, &diags, &timings)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
        fmt.print(ast.to_string(root))
    case "typecheck":
        path, paths, warns, show_timings, ok := parse_program_args(command, args[2:])
        if !ok {
            return 2
        }
        timings.enabled = show_timings
        if timings.enabled {
            total_start = time.tick_now()
        }
        file, loaded := load_timed(path, &timings)
        if !loaded {
            return 1
        }
        h: workspace.Host
        check_program(&h, file, paths, warns, &timings)
        defer workspace.destroy(&h)
        workspace.complete_all(&h)
        workspace.write_diagnostics(&h, &diags)
        add_host_timings(&timings, &h)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
    case "expand":
        path, paths, warns, show_timings, ok := parse_program_args(command, args[2:])
        if !ok {
            return 2
        }
        timings.enabled = show_timings
        if timings.enabled {
            total_start = time.tick_now()
        }
        file, loaded := load_timed(path, &timings)
        if !loaded {
            return 1
        }
        h: workspace.Host
        def := check_program(&h, file, paths, warns, &timings, expand_smi = strings.has_suffix(path, ".smi"))
        defer workspace.destroy(&h)
        expanded: string
        if workspace.error_count(&h) == 0 && def.checked != nil {
            expanded = check.expand_to_string(def.checked.root, def.checked)
        }
        workspace.complete_all(&h)
        workspace.write_diagnostics(&h, &diags)
        add_host_timings(&timings, &h)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
        if expanded != "" {
            fmt.print(expanded)
        }
    case "explain-call":
        path, name, paths, warns, show_timings, ok := parse_explain_call_args(args[2:])
        if !ok {
            return 2
        }
        timings.enabled = show_timings
        if timings.enabled {
            total_start = time.tick_now()
        }
        file, loaded := load_timed(path, &timings)
        if !loaded {
            return 1
        }
        h: workspace.Host
        def := check_program(&h, file, paths, warns, &timings, explain_call = name)
        defer workspace.destroy(&h)
        if def.checked != nil {
            check.write_explanations(os.to_stream(os.stdout), def.checked.explanations[:], name)
        }
        workspace.complete_all(&h)
        workspace.write_diagnostics(&h, &diags)
        add_host_timings(&timings, &h)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
    case "ir", "lir":
        path, paths, warns, show_timings, ok := parse_program_args(command, args[2:])
        if !ok {
            return 2
        }
        timings.enabled = show_timings
        if timings.enabled {
            total_start = time.tick_now()
        }
        file, loaded := load_timed(path, &timings)
        if !loaded {
            return 1
        }
        h: workspace.Host
        def := check_program(&h, file, paths, warns, &timings)
        defer workspace.destroy(&h)
        m: ^ir.Module
        if workspace.error_count(&h) == 0 {
            m = lower_timed(file, def.checked, &timings)
        }
        workspace.complete_all(&h)
        workspace.write_diagnostics(&h, &diags)
        add_host_timings(&timings, &h)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
        if m != nil && command == "ir" {
            fmt.print(ir.to_string(m))
        }
        if m != nil && command == "lir" {
            lm, lowered := codegen.lower_module(m, &diags, {checks = true, debug = true, entry_point = true})
            if lowered {
                fmt.print(lir.to_string(lm))
                if err, valid := lir.verify(lm); !valid {
                    fmt.eprint(err)
                    return 1
                }
            }
        }
    case "check":
        path, show_timings, ok := parse_path_args(command, args[2:])
        if !ok {
            return 2
        }
        timings.enabled = show_timings
        if timings.enabled {
            total_start = time.tick_now()
        }
        checked := check_files(path, &diags, &timings)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
        if !checked {
            return 1
        }
    case:
        fmt.eprintf("error: unknown command '%s'\n\n%s", command, USAGE)
        return 2
    }

    diag.write_all(os.to_stream(os.stderr), &diags)
    if timings.enabled {
        write_timings(os.to_stream(os.stderr), &timings)
    }
    return diags.error_count > 0 ? 1 : 0
}

// Checks the program in file and completes the workspaces that its #run code makes, without output.
// The default workspace stays checked, with its syntax tree.
check_program :: proc(h: ^workspace.Host, file: ^source.Source_File, paths: Search_Paths, warns: Warning_Flags, timings: ^Timings, expand_smi := false, explain_call := "") -> ^workspace.Workspace {
    workspace.init(h, {
        module_paths       = paths.modules,
        library_paths      = paths.libraries,
        no_warnings        = warns.no_warnings,
        warnings_as_errors = warns.warnings_as_errors,
        expand_smi         = expand_smi,
        explain_call       = explain_call,
        timed              = timings.enabled,
    })
    def := workspace.add_default(h, file)
    workspace.run_until(h, def, .Checked)
    workspace.complete_created(h)
    return def
}

// Adds the times that the workspaces collected.
add_host_timings :: proc(timings: ^Timings, h: ^workspace.Host) {
    if !timings.enabled {
        return
    }
    ct := &h.timings.check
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
    if h.timings.lower > 0 {
        add_phase(&timings.lower, h.timings.lower)
    }
    if h.timings.backend > 0 {
        add_phase(&timings.backend, h.timings.backend)
        timings.llvm_timings = h.timings.llvm
    }
}

// Runs the executable with the standard streams of the compiler and returns its exit code.
run_executable :: proc(exe_path: string, program_args: []string) -> int {
    command := make([]string, len(program_args) + 1)
    command[0] = exe_path
    copy(command[1:], program_args)

    process, err := os.process_start({command = command, stdin = os.stdin, stdout = os.stdout, stderr = os.stderr})
    if err != nil {
        fmt.eprintfln("error: cannot start '%s': %v", exe_path, err)
        return 1
    }
    state, wait_err := os.process_wait(process)
    if wait_err != nil {
        fmt.eprintfln("error: cannot wait for '%s': %v", exe_path, wait_err)
        return 1
    }
    return state.exit_code
}

parse_path_args :: proc(command: string, args: []string) -> (path: string, show_timings: bool, ok: bool) {
    for a in args {
        switch a {
        case "-timings":
            show_timings = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.eprintfln("error: unknown %s flag '%s'", command, a)
                return "", false, false
            }
            if path != "" {
                fmt.eprintln("error: expected only one input path")
                return "", false, false
            }
            path = a
        }
    }
    if path == "" {
        fmt.eprintfln("error: %s requires an input path", command)
        return "", false, false
    }
    return path, show_timings, true
}

// The directories that -module-path and -library-path add to the search.
Search_Paths :: struct {
    modules:   []string,
    libraries: []string,
}

Warning_Flags :: struct {
    no_warnings:        bool,
    warnings_as_errors: bool,
}

// Takes the value of -module-path or -library-path at args[i^] and moves i past it.
parse_search_path :: proc(args: []string, i: ^int, out: ^[dynamic]string) -> bool {
    if i^ + 1 >= len(args) {
        fmt.eprintfln("error: %s requires a directory", args[i^])
        return false
    }
    i^ += 1
    append(out, args[i^])
    return true
}

parse_program_args :: proc(command: string, args: []string) -> (path: string, paths: Search_Paths, warns: Warning_Flags, show_timings: bool, ok: bool) {
    mod_paths := make([dynamic]string)
    lib_paths := make([dynamic]string)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        switch a {
        case "-module-path":
            if !parse_search_path(args, &i, &mod_paths) {
                return "", {}, {}, false, false
            }
        case "-library-path":
            if !parse_search_path(args, &i, &lib_paths) {
                return "", {}, {}, false, false
            }
        case "-Werror":
            warns.warnings_as_errors = true
        case "-no-warnings":
            warns.no_warnings = true
        case "-timings":
            show_timings = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.eprintfln("error: unknown %s flag '%s'", command, a)
                return "", {}, {}, false, false
            }
            if path != "" {
                fmt.eprintln("error: expected only one input file")
                return "", {}, {}, false, false
            }
            path = a
        }
    }
    if path == "" {
        fmt.eprintfln("error: %s requires an input file", command)
        return "", {}, {}, false, false
    }
    return path, {mod_paths[:], lib_paths[:]}, warns, show_timings, true
}

parse_explain_call_args :: proc(args: []string) -> (path: string, name: string, paths: Search_Paths, warns: Warning_Flags, show_timings: bool, ok: bool) {
    mod_paths := make([dynamic]string)
    lib_paths := make([dynamic]string)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        switch a {
        case "-module-path":
            if !parse_search_path(args, &i, &mod_paths) {
                return "", "", {}, {}, false, false
            }
        case "-library-path":
            if !parse_search_path(args, &i, &lib_paths) {
                return "", "", {}, {}, false, false
            }
        case "-Werror":
            warns.warnings_as_errors = true
        case "-no-warnings":
            warns.no_warnings = true
        case "-timings":
            show_timings = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.eprintfln("error: unknown explain-call flag '%s'", a)
                return "", "", {}, {}, false, false
            }
            if path == "" {
                path = a
            } else if name == "" {
                name = a
            } else {
                fmt.eprintln("error: explain-call takes a file and a procedure name")
                return "", "", {}, {}, false, false
            }
        }
    }
    if path == "" || name == "" {
        fmt.eprintln("error: explain-call requires <file> and <name>")
        return "", "", {}, {}, false, false
    }
    return path, name, {mod_paths[:], lib_paths[:]}, warns, show_timings, true
}

parse_suite_args :: proc(args: []string) -> (opts: suite.Options, ok: bool) {
    mod_paths := make([dynamic]string)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        switch a {
        case "-clang":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -clang requires a path")
                delete(mod_paths)
                return {}, false
            }
            i += 1
            opts.clang_path = args[i]
        case "-module-path":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -module-path requires a directory")
                delete(mod_paths)
                return {}, false
            }
            i += 1
            append(&mod_paths, args[i])
        case "-update-golden":
            opts.update_golden = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.eprintfln("error: unknown test-suite flag '%s'", a)
                delete(mod_paths)
                return {}, false
            }
            if opts.dir != "" {
                fmt.eprintln("error: expected at most one test directory")
                delete(mod_paths)
                return {}, false
            }
            opts.dir = a
        }
    }
    opts.module_paths = mod_paths[:]
    return opts, true
}

parse_fuzz_args :: proc(args: []string) -> (opts: fuzz.Options, ok: bool) {
    opts.gen.allow_traps = true
    mod_paths := make([dynamic]string)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        switch a {
        case "-count":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -count requires a number")
                delete(mod_paths)
                return {}, false
            }
            i += 1
            n, parsed := strconv.parse_int(args[i])
            if !parsed || n <= 0 {
                fmt.eprintfln("error: invalid -count '%s'", args[i])
                delete(mod_paths)
                return {}, false
            }
            opts.count = n
        case "-seed":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -seed requires a number")
                delete(mod_paths)
                return {}, false
            }
            i += 1
            s, parsed := strconv.parse_u64(args[i])
            if !parsed {
                fmt.eprintfln("error: invalid -seed '%s'", args[i])
                delete(mod_paths)
                return {}, false
            }
            opts.seed = s
        case "-save":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -save requires a directory")
                delete(mod_paths)
                return {}, false
            }
            i += 1
            opts.save_dir = args[i]
        case "-clang":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -clang requires a path")
                delete(mod_paths)
                return {}, false
            }
            i += 1
            opts.clang_path = args[i]
        case "-module-path":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -module-path requires a directory")
                delete(mod_paths)
                return {}, false
            }
            i += 1
            append(&mod_paths, args[i])
        case "-stop-on-fail":
            opts.stop_on_fail = true
        case "-no-traps":
            opts.gen.allow_traps = false
        case "-v", "-verbose":
            opts.verbose = true
        case:
            fmt.eprintfln("error: unknown fuzz flag '%s'", a)
            delete(mod_paths)
            return {}, false
        }
    }
    opts.module_paths = mod_paths[:]
    return opts, true
}

// The arguments of 'build' and 'run'.
Build_Args :: struct {
    path:              string,
    opts:              llvm.Build_Options,
    paths:             Search_Paths,
    warnings:          Warning_Flags,
    show_timings:      bool,
    trace_run:         bool,
    profile_run:       bool,
    program_args:      []string, // run: the arguments after '--'
    temp_dir:          string,   // run without -o: the directory of the executable, deleted after the run
    compile_time_args: []string, // the arguments after '-' and before '--': CompileTimeCommandLine
}

parse_build_args :: proc(command: string, args: []string) -> (b: Build_Args, ok: bool) {
    mod_paths := make([dynamic]string)
    lib_paths := make([dynamic]string)
    loop: for i := 0; i < len(args); i += 1 {
        a := args[i]
        switch a {
        case "-":
            end := i + 1
            for end < len(args) && args[end] != "--" {
                end += 1
            }
            b.compile_time_args = args[i + 1:end]
            i = end - 1
        case "--":
            if command != "run" {
                fmt.eprintfln("error: unknown %s flag '--'", command)
                return {}, false
            }
            b.program_args = args[i + 1:]
            break loop
        case "-o":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -o requires an output path")
                return {}, false
            }
            i += 1
            b.opts.output_path = args[i]
        case "-build-mode":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -build-mode requires exe, dll or lib")
                return {}, false
            }
            i += 1
            switch args[i] {
            case "exe":
                b.opts.mode = .Executable
            case "dll", "shared":
                b.opts.mode = .Shared_Library
            case "lib", "static":
                b.opts.mode = .Static_Library
            case:
                fmt.eprintfln("error: unknown build mode '%s'; expected exe, dll or lib", args[i])
                return {}, false
            }
        case "-clang":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -clang requires a path")
                return {}, false
            }
            i += 1
            b.opts.clang_path = args[i]
        case "-module-path":
            if !parse_search_path(args, &i, &mod_paths) {
                return {}, false
            }
        case "-library-path":
            if !parse_search_path(args, &i, &lib_paths) {
                return {}, false
            }
        case "-release", "-O2":
            b.opts.release = true
        case "-O0":
            b.opts.release = false
        case "-keep-ll":
            b.opts.keep_ll = true
        case "-sanitize":
            if i + 1 >= len(args) || args[i + 1] != "thread" {
                fmt.eprintln("error: -sanitize requires 'thread'")
                return {}, false
            }
            i += 1
            when ODIN_OS == .Windows {
                fmt.eprintln("error: the thread sanitizer needs Linux; clang does not support it on Windows")
                return {}, false
            }
            b.opts.sanitize = .Thread
        case "-Werror":
            b.warnings.warnings_as_errors = true
        case "-no-warnings":
            b.warnings.no_warnings = true
        case "-timings":
            b.show_timings = true
        case "-trace-run":
            b.trace_run = true
        case "-profile-run":
            b.profile_run = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.eprintfln("error: unknown %s flag '%s'", command, a)
                return {}, false
            }
            if b.path != "" {
                fmt.eprintln("error: expected only one input file")
                return {}, false
            }
            b.path = a
        }
    }
    if b.path == "" {
        fmt.eprintfln("error: %s requires an input file", command)
        return {}, false
    }
    if command == "run" && b.opts.mode != .Executable {
        fmt.eprintln("error: run builds only executables; use build for a library")
        return {}, false
    }
    if b.opts.output_path == "" {
        base := os.base(b.path)
        ext  := os.ext(base)
        stem := ext != "" ? base[:len(base) - len(ext)] : base
        exe  := workspace.output_file_name(stem, b.opts.mode)
        b.opts.output_path = exe
        if command == "run" {
            // One directory per compiler process, so that two runs do not write the same files.
            tmp, tmp_err := os.temp_directory(context.allocator)
            if tmp_err != nil {
                fmt.eprintfln("error: cannot find the temporary directory: %v", tmp_err)
                return {}, false
            }
            b.temp_dir, _ = os.join_path({tmp, fmt.tprintf("seam-run-%d", os.get_pid())}, context.allocator)
            b.opts.output_path, _ = os.join_path({b.temp_dir, exe}, context.allocator)
        }
    }
    b.paths = {mod_paths[:], lib_paths[:]}
    return b, true
}

// Parses one file or every .sm and .smi file below a directory.
check_files :: proc(path: string, diags: ^diag.Diagnostics, timings: ^Timings) -> bool {
    paths := make([dynamic]string)
    if os.is_directory(path) {
        w := os.walker_create(path)
        defer os.walker_destroy(&w)
        for info in os.walker_walk(&w) {
            if info.type != .Directory && (strings.has_suffix(info.fullpath, ".sm") || strings.has_suffix(info.fullpath, ".smi")) {
                append(&paths, strings.clone(info.fullpath))
            }
        }
        if dir, err := os.walker_error(&w); err != nil {
            fmt.eprintfln("error: cannot read '%s': %v", dir, err)
            return false
        }
        slice.sort(paths[:])
    } else {
        append(&paths, path)
    }

    ok := true
    for file_path in paths {
        file, loaded := load_timed(file_path, timings)
        if !loaded {
            ok = false
            continue
        }
        // Tokens and the syntax tree of one file live until the next file.
        file_arena: vmem.Arena
        if vmem.arena_init_growing(&file_arena) != nil {
            fmt.eprintln("error: out of memory")
            return false
        }
        parse_timed(file, diags, timings, vmem.arena_allocator(&file_arena))
        vmem.arena_destroy(&file_arena)
    }
    return ok
}

load :: proc(path: string) -> (^source.Source_File, bool) {
    file, err := source.load_file(path)
    if err != nil {
        fmt.eprintfln("error: cannot read '%s': %v", path, err)
        return nil, false
    }
    return file, true
}

print_tokens :: proc(file: ^source.Source_File, tokens: []lexer.Token) {
    b := strings.builder_make(context.temp_allocator)
    defer free_all(context.temp_allocator)
    for tok in tokens {
        lc := source.line_col(file, tok.lo)
        fmt.sbprintf(&b, "%d:%d %s %q\n", lc.line, lc.col, lexer.token_kind_string[tok.kind], tok.text)
    }
    fmt.print(strings.to_string(b))
}
