// The seam compiler driver.
package main

import "core:fmt"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"

import "seam:compiler/ast"
import "seam:compiler/check"
import "seam:compiler/diag"
import "seam:compiler/interp"
import "seam:compiler/ir"
import "seam:compiler/lexer"
import "seam:compiler/lower"
import "seam:compiler/parser"
import "seam:compiler/source"

USAGE :: `usage: seam <command> <path>

commands:
    tokens <file>       print the tokens of a file
    parse <file>        print the syntax tree of a file
    check <file|dir>    parse files and report errors; a directory means all .sm and .smi files below it
    typecheck <file>    parse and type check one file
    ir <file>           print the Seam IR of one file
    run <file>          run the main procedure in the interpreter
`

main :: proc() {
    when ODIN_DEBUG {
        tracker: mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker, context.allocator)
        context.allocator = mem.tracking_allocator(&tracker)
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
    if len(args) != 3 {
        fmt.eprint(USAGE)
        return 2
    }
    command, path := args[1], args[2]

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

    switch command {
    case "tokens":
        file, ok := load(path)
        if !ok {
            return 1
        }
        tokens := lexer.tokenize(file, &diags)
        print_tokens(file, tokens)
    case "parse":
        file, ok := load(path)
        if !ok {
            return 1
        }
        root := parser.parse_file(file, &diags)
        fmt.print(ast.to_string(root))
    case "typecheck":
        file, ok := load(path)
        if !ok {
            return 1
        }
        root := parser.parse_file(file, &diags)
        if diags.error_count == 0 {
            check.check_file(file, root, &diags)
        }
    case "ir":
        file, ok := load(path)
        if !ok {
            return 1
        }
        root := parser.parse_file(file, &diags)
        if diags.error_count == 0 {
            checked := check.check_file(file, root, &diags)
            if diags.error_count == 0 {
                fmt.print(ir.to_string(lower.lower_file(file, checked)))
            }
        }
    case "run":
        file, ok := load(path)
        if !ok {
            return 1
        }
        if !run_file(file, &diags) {
            return 1
        }
    case "check":
        if !check_files(path, &diags) {
            return 1
        }
    case:
        fmt.eprintf("error: unknown command '%s'\n\n%s", command, USAGE)
        return 2
    }

    diag.write_all(os.to_stream(os.stderr), &diags)
    return diags.error_count > 0 ? 1 : 0
}

// Parses, checks, lowers and interprets 'main' with one arena per phase.
run_file :: proc(file: ^source.Source_File, diags: ^diag.Diagnostics) -> bool {
    parse_arena: vmem.Arena
    if vmem.arena_init_growing(&parse_arena) != nil {
        fmt.eprintln("error: out of memory")
        return false
    }
    parse_alive := true
    defer if parse_alive {
        vmem.arena_destroy(&parse_arena)
    }

    root := parser.parse_file(file, diags, vmem.arena_allocator(&parse_arena))
    if diags.error_count > 0 {
        return true
    }

    check_arena: vmem.Arena
    if vmem.arena_init_growing(&check_arena) != nil {
        fmt.eprintln("error: out of memory")
        return false
    }
    defer vmem.arena_destroy(&check_arena)

    checked := check.check_file(file, root, diags, vmem.arena_allocator(&check_arena))
    if diags.error_count > 0 {
        return true
    }

    ir_arena: vmem.Arena
    if vmem.arena_init_growing(&ir_arena) != nil {
        fmt.eprintln("error: out of memory")
        return false
    }
    defer vmem.arena_destroy(&ir_arena)

    m := lower.lower_file(file, checked, vmem.arena_allocator(&ir_arena))

    // The syntax tree is no longer needed once the IR is built.
    vmem.arena_destroy(&parse_arena)
    parse_alive = false

    interp.run_main(m, diags, os.to_stream(os.stdout))
    return true
}

// Parses one file or every .sm and .smi file below a directory.
check_files :: proc(path: string, diags: ^diag.Diagnostics) -> bool {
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
        file, loaded := load(file_path)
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
        parser.parse_file(file, diags, vmem.arena_allocator(&file_arena))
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
