// Compiler diagnostics.
package diag

import "core:fmt"
import "core:io"
import "core:mem"
import "core:strings"

import "seam:compiler-bootstrap/source"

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
    tag:      string, // optional warning name printed as "[tag]"
}

Diagnostics :: struct {
    list:          [dynamic]Diagnostic,
    error_count:   int,
    warning_count: int,
    allocator:     mem.Allocator,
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
        if d.list[i].severity == .Warning {
            d.warning_count -= 1
        }
        delete(d.list[i].message, d.allocator)
    }
    resize(&d.list, count)
    d.error_count = error_count
}

add :: proc(d: ^Diagnostics, severity: Severity, file: ^source.Source_File, span: source.Span, format: string, args: ..any) {
    add_tagged(d, severity, file, span, "", format, ..args)
}

add_tagged :: proc(d: ^Diagnostics, severity: Severity, file: ^source.Source_File, span: source.Span, tag: string, format: string, args: ..any) {
    message := fmt.aprintf(format, ..args, allocator = d.allocator)
    append(&d.list, Diagnostic{severity, file, span, message, tag})
    if severity == .Error {
        d.error_count += 1
    } else if severity == .Warning {
        d.warning_count += 1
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
        if diag.tag != "" {
            fmt.wprintf(w, "%s: %s [%s]\n", label, diag.message, diag.tag)
        } else {
            fmt.wprintf(w, "%s: %s\n", label, diag.message)
        }
        return
    }
    lc := source.line_col(diag.file, diag.span.lo)
    if diag.tag != "" {
        fmt.wprintf(w, "%s:%d:%d: %s: %s [%s]\n", diag.file.path, lc.line, lc.col, label, diag.message, diag.tag)
    } else {
        fmt.wprintf(w, "%s:%d:%d: %s: %s\n", diag.file.path, lc.line, lc.col, label, diag.message)
    }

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
    for diag in sorted(d, context.temp_allocator) {
        write(w, diag)
    }
}

// The diagnostics in the order of file and position, so the order does not depend on the order of
// checking. A note stays after the diagnostic before it. Diagnostics without a file come last.
sorted :: proc(d: ^Diagnostics, allocator := context.allocator) -> []Diagnostic {
    Group :: struct {
        first, end: int,
    }
    groups := make([dynamic]Group, 0, len(d.list), context.temp_allocator)
    for diag, i in d.list {
        if diag.severity == .Note && len(groups) > 0 {
            groups[len(groups) - 1].end = i + 1
        } else {
            append(&groups, Group{i, i + 1})
        }
    }
    less :: proc(list: []Diagnostic, a, b: Group) -> bool {
        x, y := list[a.first], list[b.first]
        if (x.file == nil) != (y.file == nil) {
            return y.file == nil
        }
        if x.file == nil || x.file.path != y.file.path {
            return x.file != nil && x.file.path < y.file.path
        }
        return x.span.lo < y.span.lo
    }
    // Insertion sort: stable, and the lists are short.
    for i in 1 ..< len(groups) {
        g := groups[i]
        j := i
        for j > 0 && less(d.list[:], g, groups[j - 1]) {
            groups[j] = groups[j - 1]
            j -= 1
        }
        groups[j] = g
    }
    out := make([dynamic]Diagnostic, 0, len(d.list), allocator)
    for g in groups {
        append(&out, ..d.list[g.first:g.end])
    }
    return out[:]
}

to_string :: proc(d: ^Diagnostics, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    write_all(strings.to_writer(&b), d)
    return strings.to_string(b)
}
