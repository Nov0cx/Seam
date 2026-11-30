// Source files and positions.
package source

import "core:os"
import "core:slice"

// Byte range [lo, hi) in one source file.
Span :: struct {
    lo, hi: u32,
}

Line_Col :: struct {
    line, col: int, // 1-based. col counts bytes.
}

Source_File :: struct {
    path:        string,
    text:        string,
    line_starts: []u32, // offset of the first byte of each line
}

// Reads a file. The text and the line table live in allocator.
load_file :: proc(path: string, allocator := context.allocator) -> (file: ^Source_File, err: os.Error) {
    data := os.read_entire_file(path, allocator) or_return
    return make_file(path, string(data), allocator), nil
}

// Makes a file from text in memory. The text is not copied.
make_file :: proc(path: string, text: string, allocator := context.allocator) -> ^Source_File {
    starts := make([dynamic]u32, 0, len(text) / 32 + 1, allocator)
    append(&starts, 0)
    for i in 0 ..< len(text) {
        if text[i] == '\n' {
            append(&starts, u32(i + 1))
        }
    }
    file := new(Source_File, allocator)
    file^ = {
        path        = path,
        text        = text,
        line_starts = starts[:],
    }
    return file
}

line_col :: proc(file: ^Source_File, offset: u32) -> Line_Col {
    index, found := slice.binary_search(file.line_starts, offset)
    if !found {
        index -= 1
    }
    return {line = index + 1, col = int(offset - file.line_starts[index]) + 1}
}

// Text of the line that holds offset, without the line break.
line_text :: proc(file: ^Source_File, offset: u32) -> string {
    lc := line_col(file, offset)
    lo := int(file.line_starts[lc.line - 1])
    hi := lo
    for hi < len(file.text) && file.text[hi] != '\n' && file.text[hi] != '\r' {
        hi += 1
    }
    return file.text[lo:hi]
}
