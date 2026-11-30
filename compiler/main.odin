// The seam compiler driver.
package main

import "core:fmt"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"

import "seam:compiler/diag"
import "seam:compiler/lexer"
import "seam:compiler/source"

USAGE :: `usage: seam <command> <path>

commands:
    tokens <file>       print the tokens of a file
    parse <file>        print the syntax tree of a file
    check <file|dir>    parse files and report errors; a directory means all .sm and .smi files below it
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
    case:
        fmt.eprintf("error: unknown command '%s'\n\n%s", command, USAGE)
        return 2
    }

    diag.write_all(os.to_stream(os.stderr), &diags)
    return diags.error_count > 0 ? 1 : 0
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
