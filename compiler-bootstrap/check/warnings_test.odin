package check

import "core:testing"

import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"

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
    d1       := check_with_opts(src_used, {})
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
    d2      := check_with_opts(src_dup, {})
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
    d   := check_with_opts(src, {})
    testing.expect_value(t, d.error_count, 0)
    testing.expect_value(t, d.warning_count, 0)
}

@(test)
case_collision_warning :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    context.allocator = context.temp_allocator

    // Local scope: 'print' and 'Print'.
    d1 := check_with_opts("main :: () { print := 1; Print := 2; _ = print; _ = Print; }", {})
    testing.expect_value(t, d1.error_count, 0)
    testing.expect_value(t, d1.warning_count, 1)

    // File scope: procedure 'print' and struct 'Print'.
    d2 := check_with_opts("print :: () {} Print :: struct { X: s32; } main :: () { print(); p: Print; _ = p; }", {})
    testing.expect_value(t, d2.error_count, 0)
    testing.expect_value(t, d2.warning_count, 1)

    // File scope: #scope_file and #scope_export in the same file.
    d3 := check_with_opts("#scope_file\nhelper :: () {}\n#scope_export\nHelper :: struct { X: s32; }\nmain :: () { helper(); h: Helper; _ = h; }", {})
    testing.expect_value(t, d3.error_count, 0)
    testing.expect_value(t, d3.warning_count, 1)

    // Parameters differing only in casing.
    d4 := check_with_opts("f :: (x: s32, X: s32) -> s32 { return x + X; } main :: () { _ = f(1, 2); }", {})
    testing.expect_value(t, d4.error_count, 0)
    testing.expect_value(t, d4.warning_count, 1)

    // Different scopes do not warn (type 'Foo' at file scope, local 'foo' in procedure).
    d5 := check_with_opts("Foo :: struct { X: s32; } main :: () { foo: Foo; { FOO := 1; _ = FOO; } _ = foo; }", {})
    testing.expect_value(t, d5.error_count, 0)
    testing.expect_value(t, d5.warning_count, 0)

    // Overloads with identical casing do not warn; multiple overloads of a colliding name warn once.
    d6 := check_with_opts("print :: (a: s32) { _ = a; } print :: (a: f64) { _ = a; } Print :: (a: s32) { _ = a; } Print :: (a: f64) { _ = a; } main :: () { print(1); Print(1); }", {})
    testing.expect_value(t, d6.error_count, 0)
    testing.expect_value(t, d6.warning_count, 1)

    // Suppressed by #no_warnings("case_collision").
    d7 := check_with_opts("main :: () { print := 1; #no_warnings(\"case_collision\") Print := 2; _ = print; _ = Print; }", {})
    testing.expect_value(t, d7.error_count, 0)
    testing.expect_value(t, d7.warning_count, 0)
}
