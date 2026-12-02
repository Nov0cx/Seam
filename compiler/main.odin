// The seam compiler driver.
package main

import "core:fmt"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "seam:compiler/ast"
import "seam:compiler/check"
import "seam:compiler/diag"
import "seam:compiler/interp"
import "seam:compiler/ir"
import "seam:compiler/lexer"
import "seam:compiler/llvm"
import "seam:compiler/source"
import "seam:compiler/suite"

USAGE :: `usage: seam <command> [args]

commands:
    tokens <file>       print the tokens of a file
    parse <file>        print the syntax tree of a file
    check <file|dir>    parse files and report errors; a directory means all .sm and .smi files below it
    typecheck <file>    parse and type check a program
                        flags: -module-path <dir>, -library-path <dir>
    ir <file>           print the Seam IR of a program
                        flags: -module-path <dir>, -library-path <dir>
    run <file>          run the main procedure in the interpreter
                        flags: -module-path <dir>, -library-path <dir>
    build <file>        compile a program through LLVM to an executable
                        flags: -o <exe>, -release (-O2), -clang <path>, -keep-ll, -module-path <dir>,
                        -library-path <dir>
    test-suite [dir]    run tests/run/*.sm (interpreter and LLVM) and tests/error/*.sm
                        flags: -clang <path>, -module-path <dir>, -update-golden

common flags (all commands except test-suite):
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

    if command == "build" {
        path, opts, paths, show_timings, ok := parse_build_args(args[2:])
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
        built := build_file(file, &diags, opts, paths, &timings)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
        diag.write_all(os.to_stream(os.stderr), &diags)
        if timings.enabled {
            write_timings(os.to_stream(os.stderr), &timings)
        }
        return (!built || diags.error_count > 0) ? 1 : 0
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
        path, paths, show_timings, ok := parse_program_args(command, args[2:])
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
        if diags.error_count == 0 {
            check_timed(file, root, &diags, &timings, context.allocator, check.Options{module_paths = paths.modules, library_paths = paths.libraries})
        }
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
    case "ir":
        path, paths, show_timings, ok := parse_program_args(command, args[2:])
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
        m: ^ir.Module
        if diags.error_count == 0 {
            checked := check_timed(file, root, &diags, &timings, context.allocator, check.Options{module_paths = paths.modules, library_paths = paths.libraries})
            if diags.error_count == 0 {
                m = lower_timed(file, checked, &timings)
            }
        }
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
        if m != nil {
            fmt.print(ir.to_string(m))
        }
    case "run":
        path, paths, show_timings, ok := parse_program_args(command, args[2:])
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
        ran := run_file(file, &diags, paths, &timings)
        if timings.enabled {
            timings.total = time.tick_since(total_start)
        }
        if !ran {
            return 1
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

// Parses, checks, lowers and interprets 'main' with one arena per phase.
run_file :: proc(file: ^source.Source_File, diags: ^diag.Diagnostics, paths: Search_Paths, timings: ^Timings) -> bool {
    source_alloc := context.allocator

    parse_arena: vmem.Arena
    if vmem.arena_init_growing(&parse_arena) != nil {
        fmt.eprintln("error: out of memory")
        return false
    }
    parse_alive := true
    defer if parse_alive {
        vmem.arena_destroy(&parse_arena)
    }

    parse_alloc := vmem.arena_allocator(&parse_arena)
    root        := parse_timed(file, diags, timings, parse_alloc)
    if diags.error_count > 0 {
        return true
    }

    check_arena: vmem.Arena
    if vmem.arena_init_growing(&check_arena) != nil {
        fmt.eprintln("error: out of memory")
        return false
    }
    defer vmem.arena_destroy(&check_arena)

    checked := check_timed(file, root, diags, timings, vmem.arena_allocator(&check_arena), check.Options{
        module_paths     = paths.modules,
        library_paths    = paths.libraries,
        source_allocator = source_alloc,
        parse_allocator  = parse_alloc,
    })
    if diags.error_count > 0 {
        return true
    }

    ir_arena: vmem.Arena
    if vmem.arena_init_growing(&ir_arena) != nil {
        fmt.eprintln("error: out of memory")
        return false
    }
    defer vmem.arena_destroy(&ir_arena)

    m := lower_timed(file, checked, timings, vmem.arena_allocator(&ir_arena))

    // The syntax tree is no longer needed once the IR is built.
    vmem.arena_destroy(&parse_arena)
    parse_alive = false

    // Warnings come before the output of the program.
    diag.write_all(os.to_stream(os.stderr), diags)
    diag.truncate(diags, 0, 0)

    if timings != nil && timings.enabled {
        t0 := time.tick_now()
        interp.run_main(m, diags, os.to_stream(os.stdout))
        add_phase(&timings.interp, time.tick_since(t0))
    } else {
        interp.run_main(m, diags, os.to_stream(os.stdout))
    }
    return true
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

parse_program_args :: proc(command: string, args: []string) -> (path: string, paths: Search_Paths, show_timings: bool, ok: bool) {
    mod_paths := make([dynamic]string)
    lib_paths := make([dynamic]string)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        switch a {
        case "-module-path":
            if !parse_search_path(args, &i, &mod_paths) {
                return "", {}, false, false
            }
        case "-library-path":
            if !parse_search_path(args, &i, &lib_paths) {
                return "", {}, false, false
            }
        case "-timings":
            show_timings = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.eprintfln("error: unknown %s flag '%s'", command, a)
                return "", {}, false, false
            }
            if path != "" {
                fmt.eprintln("error: expected only one input file")
                return "", {}, false, false
            }
            path = a
        }
    }
    if path == "" {
        fmt.eprintfln("error: %s requires an input file", command)
        return "", {}, false, false
    }
    return path, {mod_paths[:], lib_paths[:]}, show_timings, true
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

parse_build_args :: proc(args: []string) -> (path: string, opts: llvm.Build_Options, paths: Search_Paths, show_timings: bool, ok: bool) {
    mod_paths := make([dynamic]string)
    lib_paths := make([dynamic]string)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        switch a {
        case "-o":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -o requires an output path")
                return "", {}, {}, false, false
            }
            i += 1
            opts.output_path = args[i]
        case "-clang":
            if i + 1 >= len(args) {
                fmt.eprintln("error: -clang requires a path")
                return "", {}, {}, false, false
            }
            i += 1
            opts.clang_path = args[i]
        case "-module-path":
            if !parse_search_path(args, &i, &mod_paths) {
                return "", {}, {}, false, false
            }
        case "-library-path":
            if !parse_search_path(args, &i, &lib_paths) {
                return "", {}, {}, false, false
            }
        case "-release", "-O2":
            opts.release = true
        case "-O0":
            opts.release = false
        case "-keep-ll":
            opts.keep_ll = true
        case "-timings":
            show_timings = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.eprintfln("error: unknown build flag '%s'", a)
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
        fmt.eprintln("error: build requires an input file")
        return "", {}, {}, false, false
    }
    if opts.output_path == "" {
        base := os.base(path)
        ext  := os.ext(base)
        stem := ext != "" ? base[:len(base) - len(ext)] : base
        when ODIN_OS == .Windows {
            opts.output_path = fmt.aprintf("%s.exe", stem)
        } else {
            opts.output_path = stem
        }
    }
    return path, opts, {mod_paths[:], lib_paths[:]}, show_timings, true
}

// Parses, checks, lowers and builds an executable with one arena per phase.
build_file :: proc(file: ^source.Source_File, diags: ^diag.Diagnostics, opts: llvm.Build_Options, paths: Search_Paths, timings: ^Timings) -> bool {
    source_alloc := context.allocator

    parse_arena: vmem.Arena
    if vmem.arena_init_growing(&parse_arena) != nil {
        fmt.eprintln("error: out of memory")
        return false
    }
    parse_alive := true
    defer if parse_alive {
        vmem.arena_destroy(&parse_arena)
    }

    parse_alloc := vmem.arena_allocator(&parse_arena)
    root        := parse_timed(file, diags, timings, parse_alloc)
    if diags.error_count > 0 {
        return true
    }

    check_arena: vmem.Arena
    if vmem.arena_init_growing(&check_arena) != nil {
        fmt.eprintln("error: out of memory")
        return false
    }
    defer vmem.arena_destroy(&check_arena)

    checked := check_timed(file, root, diags, timings, vmem.arena_allocator(&check_arena), check.Options{
        module_paths     = paths.modules,
        library_paths    = paths.libraries,
        source_allocator = source_alloc,
        parse_allocator  = parse_alloc,
    })
    if diags.error_count > 0 {
        return true
    }

    ir_arena: vmem.Arena
    if vmem.arena_init_growing(&ir_arena) != nil {
        fmt.eprintln("error: out of memory")
        return false
    }
    defer vmem.arena_destroy(&ir_arena)

    m := lower_timed(file, checked, timings, vmem.arena_allocator(&ir_arena))

    // The syntax tree is no longer needed once the IR is built.
    vmem.arena_destroy(&parse_arena)
    parse_alive = false

    build_opts := opts
    t0: time.Tick
    if timings != nil && timings.enabled {
        build_opts.timings = &timings.llvm_timings
        t0 = time.tick_now()
    }
    err_msg, ok := llvm.build_module(m, diags, build_opts)
    if timings != nil && timings.enabled {
        add_phase(&timings.backend, time.tick_since(t0))
    }
    if !ok {
        if err_msg != "" {
            fmt.eprintfln("error: %s", err_msg)
        }
        return false
    }
    return true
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
