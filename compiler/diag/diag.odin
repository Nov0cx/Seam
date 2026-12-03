// Compiler diagnostics.
package diag

import "core:fmt"
import "core:io"
import "core:mem"
import "core:strings"

import "seam:compiler/source"

Severity :: enum u8 {
    Error,
    Warning,
    Note,
}

Diagnostic :: struct {
    severity: Severity,
    file:     ^source.Source_File,
    span:     source.Span,
    message:  string,
}

Diagnostics :: struct {
    list:        [dynamic]Diagnostic,
    error_count: int,
    allocator:   mem.Allocator,
}

init :: proc(d: ^Diagnostics, allocator := context.allocator) {
    d.list = make([dynamic]Diagnostic, allocator)
    d.allocator = allocator
}

destroy :: proc(d: ^Diagnostics) {
    for diag in d.list {
        delete(diag.message, d.allocator)
    }
    delete(d.list)
    d^ = {}
}

// Removes diagnostics appended after count, used when a paused checker task rolls back.
truncate :: proc(d: ^Diagnostics, count: int, error_count: int) {
    for i in count ..< len(d.list) {
        delete(d.list[i].message, d.allocator)
    }
    resize(&d.list, count)
    d.error_count = error_count
}

add :: proc(d: ^Diagnostics, severity: Severity, file: ^source.Source_File, span: source.Span, format: string, args: ..any) {
    message := fmt.aprintf(format, ..args, allocator = d.allocator)
    append(&d.list, Diagnostic{severity, file, span, message})
    if severity == .Error {
        d.error_count += 1
    }
}

error :: proc(d: ^Diagnostics, file: ^source.Source_File, span: source.Span, format: string, args: ..any) {
    add(d, .Error, file, span, format, ..args)
}

// Writes "path:line:col: error: message", the source line and a caret line. A diagnostic without
// a file (a failed backend build) is "error: message".
write :: proc(w: io.Writer, diag: Diagnostic) {
    label: string
    switch diag.severity {
    case .Error:
        label = "error"
    case .Warning:
        label = "warning"
    case .Note:
        label = "note"
    }
    if diag.file == nil {
        fmt.wprintf(w, "%s: %s\n", label, diag.message)
        return
    }
    lc := source.line_col(diag.file, diag.span.lo)
    fmt.wprintf(w, "%s:%d:%d: %s: %s\n", diag.file.path, lc.line, lc.col, label, diag.message)

    line := source.line_text(diag.file, diag.span.lo)
    fmt.wprintf(w, "    %s\n    ", line)
    for i in 0 ..< lc.col - 1 {
        io.write_byte(w, line[i] == '\t' ? '\t' : ' ')
    }
    // The caret line stops at the end of the source line.
    width := max(1, min(int(diag.span.hi - diag.span.lo), len(line) - (lc.col - 1)))
    io.write_byte(w, '^')
    for _ in 1 ..< width {
        io.write_byte(w, '~')
    }
    io.write_byte(w, '\n')
}

write_all :: proc(w: io.Writer, d: ^Diagnostics) {
    for diag in d.list {
        write(w, diag)
    }
}

to_string :: proc(d: ^Diagnostics, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    write_all(strings.to_writer(&b), d)
    return strings.to_string(b)
}
