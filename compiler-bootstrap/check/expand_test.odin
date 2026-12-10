package check

import "core:strings"
import "core:testing"

import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"

@(test)
test_expand_sm_and_smi :: proc(t: ^testing.T) {
    // 1. .sm file: file-scope #insert, struct #insert, expression #insert, #expand macro.
    sm_src := `
#insert "GEN_CONST :: 42;";

Box :: struct {
    #insert "Value: s64;";
}

addOne :: (x: s64) #expand {
    y := x + 1;
    _ = y;
}

main :: () {
    b: Box;
    b.Value = #insert "GEN_CONST";
    addOne(b.Value);
}
`
    file   := source.make_file("expand_test.sm", sm_src, context.temp_allocator)
    diags: diag.Diagnostics
    diag.init(&diags, context.temp_allocator)
    root := parser.parse_file(file, &diags, context.temp_allocator)
    testing.expect_value(t, diags.error_count, 0)

    checked := check_file(file, root, &diags, context.temp_allocator, Options{no_memory_module = true})
    testing.expect_value(t, diags.error_count, 0)

    expanded := expand_to_string(root, checked, context.temp_allocator)
    testing.expect(t, strings.contains(expanded, "GEN_CONST :: 42;"), "file-scope #insert expanded")
    testing.expect(t, strings.contains(expanded, "Value: s64;"), "struct #insert expanded")
    testing.expect(t, strings.contains(expanded, "b.Value = GEN_CONST;"), "expression #insert expanded")
    testing.expect(t, strings.contains(expanded, "y := x + 1;"), "macro body expanded")
    testing.expect(t, !strings.contains(expanded, "#insert"), "no #insert directives remain")

    // 2. Standalone .smi file with #interface, #opaque, required proc and #insert.
    smi_src  := `
#interface Demo;
Handle :: struct #opaque;
#insert "ping :: (h: *Handle) -> s64;";
`
    smi_file := source.make_file("Demo.smi", smi_src, context.temp_allocator)
    smi_diags: diag.Diagnostics
    diag.init(&smi_diags, context.temp_allocator)
    smi_root := parser.parse_file(smi_file, &smi_diags, context.temp_allocator)
    testing.expect_value(t, smi_diags.error_count, 0)

    smi_checked := check_file(smi_file, smi_root, &smi_diags, context.temp_allocator, Options{
        no_memory_module = true,
        expand_smi       = true,
    })
    testing.expect_value(t, smi_diags.error_count, 0)

    smi_expanded := expand_to_string(smi_root, smi_checked, context.temp_allocator)
    testing.expect(t, strings.contains(smi_expanded, "#interface Demo;"), "keeps #interface")
    testing.expect(t, strings.contains(smi_expanded, "Handle :: struct #opaque;"), "keeps #opaque")
    testing.expect(t, strings.contains(smi_expanded, "ping :: (h: *Handle) -> s64;"), "expands .smi #insert")
    testing.expect(t, !strings.contains(smi_expanded, "#insert"), "no #insert remains in .smi")
}
