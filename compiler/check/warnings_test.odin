package check

import "core:testing"

import "seam:compiler/diag"
import "seam:compiler/parser"
import "seam:compiler/source"

@(private = "file")
check_with_opts :: proc(text: string, opts: Options) -> diag.Diagnostics {
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root := parser.parse_file(file, &diags)
    if diags.error_count == 0 {
        check_file(file, root, &diags, opts = opts)
    }
    return diags
}

@(test)
warnings_as_errors_flag :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    context.allocator = context.temp_allocator

    // -Werror turns warnings into errors.
    d1 := check_with_opts("main :: () { a := 1; a = a; _ = a; }", {warnings_as_errors = true})
    testing.expect_value(t, d1.error_count, 1)
    testing.expect_value(t, d1.warning_count, 0)

    // -Werror does not fail when the warning is suppressed by #no_warnings.
    d2 := check_with_opts("main :: () { a := 1; #no_warnings(\"self_assign\") a = a; _ = a; }", {warnings_as_errors = true})
    testing.expect_value(t, d2.error_count, 0)
    testing.expect_value(t, d2.warning_count, 0)

    // -Werror does not break #compiles(expr) on expressions that would warn.
    d3 := check_with_opts("main :: () { a: s32 = 1; #if !#compiles(a == a) { x: u8 = 300; } _ = a; }", {warnings_as_errors = true})
    testing.expect_value(t, d3.error_count, 0)
    testing.expect_value(t, d3.warning_count, 0)
}

@(test)
no_warnings_flag :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    context.allocator = context.temp_allocator

    // -no-warnings suppresses all warnings.
    d1 := check_with_opts("main :: () { a := 1; a == 2; a = a; }", {no_warnings = true})
    testing.expect_value(t, d1.error_count, 0)
    testing.expect_value(t, d1.warning_count, 0)

    // -no-warnings still reports real errors.
    d2 := check_with_opts("main :: () { x: u8 = 300; }", {no_warnings = true})
    testing.expect_value(t, d2.error_count, 1)
    testing.expect_value(t, d2.warning_count, 0)
}

@(test)
poly_warning_dedup_and_conditional_use :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    context.allocator = context.temp_allocator

    // A parameter used in one instantiation via #if does not warn in another.
    src_used := `
        f :: (x: $T) {
            #if T == s32 {
                _ = x;
            }
        }
        main :: () {
            f(cast(s32) 1);
            f(cast(f64) 2.0);
        }
    `
    d1 := check_with_opts(src_used, {})
    testing.expect_value(t, d1.error_count, 0)
    testing.expect_value(t, d1.warning_count, 0)

    // A warning inside a generic procedure called with two types is reported only once.
    src_dup := `
        f :: (x: $T) {
            y := x;
            y = y;
            _ = y;
        }
        main :: () {
            f(cast(s32) 1);
            f(cast(f64) 2.0);
        }
    `
    d2 := check_with_opts(src_dup, {})
    testing.expect_value(t, d2.error_count, 0)
    testing.expect_value(t, d2.warning_count, 1)
}

@(test)
file_wide_no_warnings :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    context.allocator = context.temp_allocator

    src := `
        #no_warnings;
        #scope_file
        dead :: () {}
        #scope_export
        main :: () {
            a := 1;
            a = a;
        }
    `
    d := check_with_opts(src, {})
    testing.expect_value(t, d.error_count, 0)
    testing.expect_value(t, d.warning_count, 0)
}
