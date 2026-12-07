package check

import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "core:testing"

import "seam:compiler/ast"
import "seam:compiler/diag"
import "seam:compiler/parser"
import "seam:compiler/source"

@(private = "file")
check_text :: proc(text: string) -> diag.Diagnostics {
    file := source.make_file("test.sm", text, context.temp_allocator)
    diags: diag.Diagnostics
    diag.init(&diags, context.temp_allocator)
    root := parser.parse_file(file, &diags, context.temp_allocator)
    if diags.error_count == 0 {
        check_file(file, root, &diags, context.temp_allocator)
    }
    return diags
}

@(private = "file")
expect_ok :: proc(t: ^testing.T, text: string, loc := #caller_location) {
    defer free_all(context.temp_allocator)
    diags := check_text(text)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags, context.temp_allocator), loc)
    }
}

// Lines of the reported errors, in order.
@(private = "file")
expect_error_lines :: proc(t: ^testing.T, text: string, lines: ..int, loc := #caller_location) {
    defer free_all(context.temp_allocator)
    diags := check_text(text)
    if !testing.expect_value(t, len(diags.list), len(lines), loc) {
        log.error(diag.to_string(&diags, context.temp_allocator), location = loc)
        return
    }
    for d, i in diags.list {
        testing.expect_value(t, source.line_col(d.file, d.span.lo).line, lines[i], loc)
    }
}

@(test)
declaration_order :: proc(t: ^testing.T) {
    expect_ok(t, "f :: () -> s64 { return g() + N; }\ng :: () -> s64 { return f(); }\nN :: 2;")
    expect_ok(t, "Node :: struct { Next: *Node; Value: s64; }")
    expect_error_lines(t, "A :: B;\nB :: A;", 1)
    expect_error_lines(t, "S :: struct {\n S: S;\n}", 2)
    expect_error_lines(t, "x := 1;\nx := 2;", 2)
}

@(test)
constants :: proc(t: ^testing.T) {
    expect_ok(t, "X: u8 : 255;\nY: s8 : -128;\nZ :: 1 << 62;\nw: f32 : 1;")
    expect_ok(t, "K :: 3;\nA :: [K * 2] s32;\nf :: () { a: A; b: s32 = a[5]; }")
    expect_error_lines(t, "x: u8 : 300;", 1)
    expect_error_lines(t, "x: s8 : -129;", 1)
    expect_error_lines(t, "X: u8 : 200;\nY :: X + 100;", 2)
    expect_error_lines(t, "X :: 1 / 0;", 1)
    expect_error_lines(t, "x: int : 2.5;", 1)
    expect_ok(t, "x: int : 2.0;")
    expect_error_lines(t, "f :: () { a: [3] s32; b := a[3]; }", 1)
    // A cast of a constant wraps as at run time.
    expect_ok(t, "X :: cast(u8) 300;\nY :: cast(u64) -1;")
    // Array .count is constant only when the base has no side effects.
    expect_ok(t, "S :: struct { B: [4] s32; }\nf :: () { a: [3] s32; s: S; N :: a.Count; M :: s.B.Count; K :: .[1, 2].Count; X: u8 = a.Count; }")
    expect_error_lines(t, "S :: struct { B: [4] s32; }\nmk :: () -> S { s: S; return s; }\nf :: () {\n N :: mk().B.Count;\n}", 4)
    expect_error_lines(t, "S :: struct { B: [4] s32; }\nf :: (p: *S) {\n N :: p.B.Count;\n}", 3)
}

@(test)
conversions :: proc(t: ^testing.T) {
    expect_ok(t, "f :: () { a: u8; b: u32 = a; c: s16; d: s64 = c; e: f32; g: f64 = e; }")
    expect_error_lines(t, "f :: () {\n a: s32;\n b: u32 = a;\n}", 3)
    expect_error_lines(t, "f :: () {\n a: s64;\n b: s32 = a;\n}", 3)
    expect_error_lines(t, "f :: () {\n a: s32;\n b: f32 = a;\n}", 3)
    expect_ok(t, "f :: () { a: s64; b := cast(s32) a; c: u32 = xx a; }")
    // Mixed operands widen to the larger type.
    expect_ok(t, "f :: () -> u32 { a: u8; b: u32; return a + b; }")
    expect_error_lines(t, "f :: () -> s32 {\n a: u8;\n b: s32;\n return a + b;\n}", 4)
    expect_ok(t, "f :: () { p: *s32 = null; q: *u8 = cast(*u8) p; }")
    expect_error_lines(t, "f :: () {\n p := null;\n}", 2)
    expect_ok(t, "g :: (p: *void) {}\nf :: () { a: s32; p: *void = *a; g(*a); q := cast(*s32) p; }")
    expect_error_lines(t, "f :: () {\n p: *void;\n q: *s32 = p;\n}", 3)
    expect_error_lines(t, "f :: () {\n x := 1 + 2.5;\n y: int = x;\n}", 3)
}

@(test)
conditions :: proc(t: ^testing.T) {
    expect_error_lines(t, "f :: () {\n if 1 {}\n}", 2)
    expect_ok(t, "f :: (p: *s32) { for p != null { p = null; } }")
    expect_error_lines(t, "f :: (p: *s32) {\n for p {}\n}", 2)
    expect_error_lines(t, "f :: () {\n x := 1 && true;\n}", 2)
    expect_ok(t, "f :: (a: s32) -> s32 { return ifx a > 0 then a else -a; }")
}

@(test)
calls_and_returns :: proc(t: ^testing.T) {
    expect_ok(t, "f :: (a: s32, b := 2) -> s32 { return a + xx b; }\ng :: () { f(1); f(1, 3); }")
    expect_error_lines(t, "f :: (a: s32) {}\ng :: () {\n f();\n f(1, 2);\n}", 3, 4)
    expect_error_lines(t, "f :: (a: s32) {}\ng :: () {\n f(\"x\");\n}", 3)
    expect_error_lines(t, "f :: () -> s32 {\n return;\n}", 2)
    expect_error_lines(t, "f :: () -> s32 {\n return \"x\";\n}", 2)
    expect_error_lines(t, "f :: (a: bool) -> s32 {\n if a { return 1; }\n}", 3)
    expect_ok(t, "f :: (a: bool) -> s32 { if a { return 1; } else { return 2; } }")
    expect_ok(t, "two :: () -> s32, bool { return 1, true; }\nf :: () -> s32, bool { a, b := two(); a, b = two(); return two(); }")
    expect_error_lines(t, "two :: () -> s32, bool { return 1, true; }\nf :: () {\n a := two();\n}", 3)
    expect_error_lines(t, "f :: () {}\ng :: () {\n x := f();\n}", 3)
}

@(test)
assignments :: proc(t: ^testing.T) {
    expect_error_lines(t, "K :: 3;\nf :: () {\n K = 4;\n}", 3)
    expect_error_lines(t, "f :: () -> s32 { return 1; }\ng :: () {\n f() = 2;\n}", 3)
    expect_error_lines(t, "f :: () -> s32 { return 1; }\ng :: () {\n p := *f();\n}", 3)
    expect_ok(t, "f :: () { x: u32; x += 1; x <<= 2; y: u8; x |= y; p: *s32; p += 1; }")
    expect_error_lines(t, "f :: () {\n x: u8;\n x <<= 8;\n x >>= -1;\n}", 3, 4)
    expect_error_lines(t, "f :: () {\n x: f32;\n x %= 2;\n}", 3)
    expect_ok(t, "f :: () -> s32 { return 1; }\ng :: () { _ = f(); }")
    // The right side sees the outer name.
    expect_ok(t, "x: s32 : 1;\nf :: () { x := x + 1; }")
}

@(test)
loops :: proc(t: ^testing.T) {
    expect_error_lines(t, "f :: () {\n break;\n}", 2)
    expect_error_lines(t, "f :: () {\n for 0..<3 { defer { break; } }\n}", 2)
    expect_error_lines(t, "f :: () -> s32 {\n defer { return 1; }\n return 0;\n}", 2)
    expect_ok(t, "f :: (n: u8) { for i: 0..<n { x: u8 = i; } for 1..=n { y: u8 = it; } }")
    expect_ok(t, "f :: (a: [] s32) { for x, i: a { y: s32 = x; j: s64 = i; } for < a { b: s32 = it; } }")
    expect_ok(t, "f :: () { a: [4] s32; for * a { it.* = 1; p: *s32 = it; } }")
    expect_error_lines(t, "f :: () {\n a: [4] s32;\n for a { p: *s32 = it; }\n}", 3)
    expect_error_lines(t, "f :: () {\n for 0..<2.5 {}\n}", 2)
    expect_error_lines(t, "f :: (s: string) {\n for s {}\n}", 2)
}

@(test)
structs_and_enums :: proc(t: ^testing.T) {
    expect_ok(t, "V :: struct { X: f32; Y: f32; }\nf :: (p: *V) -> f32 { v := V.{1, 2}; w := V.{Y = 3}; p.X = v.X; return p.Y + w.X; }")
    expect_error_lines(t, "V :: struct { X: f32; }\nf :: (v: V) {\n a := v.Z;\n}", 3)
    expect_error_lines(t, "V :: struct { X: f32; }\nf :: () {\n v := V.{X = 1, X = 2};\n}", 3)
    expect_error_lines(t, "V :: struct { X: f32; }\nf :: () {\n v := V.{1, 2};\n}", 3)
    expect_ok(t, "E :: enum u8 { A; B :: 5; C; }\nf :: (e: E) -> bool { x: E = .C; return e == .B || x == E.A; }")
    expect_error_lines(t, "E :: enum u8 {\n A :: 255;\n B;\n}", 3)
    expect_error_lines(t, "E :: enum { A; }\nf :: () {\n x: s64 = E.A;\n}", 3)
    expect_ok(t, "E :: enum { A; }\nf :: () { x := cast(s64) E.A; }")
    expect_ok(t, "Empty :: struct {}\nS :: struct { A: u8; E: Empty; B: u8; }\nf :: () { e: Empty; s := S.{1, e, 2}; }")
}

@(test)
scopes :: proc(t: ^testing.T) {
    expect_error_lines(t, "f :: () {\n print(\"%\", y);\n}", 2)
    expect_error_lines(t, "f :: () {\n { y := 1; }\n print(\"%\", y);\n}", 3)
    expect_error_lines(t, "f :: () {\n a := 1;\n g :: () { print(\"%\", a); };\n}", 3)
    expect_ok(t, "f :: () { K :: 2; g :: () -> s64 { return K; }; print(\"%\", g()); }")
    expect_ok(t, "f :: (n: s64) -> s64 { if n <= 1 { return 1; } return n * f(n - 1); }")
    expect_ok(t, "f :: (a: [] s32, i: s64) -> s32 #no_bounds_check { return a[i]; }\ng :: (a: [] s32, i: s64) -> s32 { #no_bounds_check return a[i]; }\nh :: (a: [] s32, i: s64) -> s32 { #no_bounds_check x := a[i]; return x; }")
    expect_error_lines(t, "f :: () {\n fn: () #no_bounds_check;\n}", 2)
}

@(test)
print_format :: proc(t: ^testing.T) {
    expect_ok(t, "E :: enum { A; }\nf :: (p: *s32) { print(\"% and %, 100\\%, % % %\\n\", 1, 2.5, E.A, p, \"x\"); print(\"done\\n\"); }")
    expect_ok(t, "FMT :: \"a=% b=\\%\";\nf :: () { print(\"%%\", 1, 2); print(\"\\%\\\\%\", 1); print(\"100\\%a\\%0\"); print(FMT, 1); }")
    expect_error_lines(t, "f :: () {\n print(\"% %\", 1);\n}", 2)
    expect_error_lines(t, "f :: () {\n print(\"%%\", 1);\n}", 2)
    expect_error_lines(t, "f :: () {\n print(\"100%\");\n}", 2)
    expect_error_lines(t, "f :: () {\n print(\"\\%\", 1);\n}", 2)
    expect_error_lines(t, "f :: () {\n print(\"\\%\\q\");\n}", 2)
    expect_error_lines(t, "f :: () {\n s := \"%\";\n print(s, 1);\n}", 3)
    expect_error_lines(t, "S :: struct {}\nf :: (s: S) {\n print(\"%\", s);\n}", 3)
    expect_error_lines(t, "f :: () {\n print();\n}", 2)
}

@(test)
switch_static_if_and_using :: proc(t: ^testing.T) {
    // Switch: enum alias duplicate, non-expr last statement in ifx, non-const enum case without default.
    expect_error_lines(t, "E :: enum { A :: 0; A2 :: 0; }\nf :: (e: E) {\n if e == {\n  case .A;\n  case .A2;\n }\n}", 5)
    expect_error_lines(t, "f :: (n: s64) -> s64 {\n return ifx n == {\n  case 1; x := 1;\n  case; 0;\n };\n}", 3)
    expect_error_lines(t, "E :: enum { A; B; }\nf :: (e: E) -> s64 {\n return ifx e == {\n  case e; 1;\n };\n}", 3)
    expect_ok(t, "E :: enum { A; B; }\nf :: (e: E) -> s64 { if #complete e == { case .A; return 1; case .B; return 2; } }")

    // #if: cyclic file-scope #if, non-declaration in taken branch, taken branch missing return.
    expect_error_lines(t, "#if A {\n A :: true;\n}", 1)
    expect_error_lines(t, "#if true {\n x = 1;\n}", 2)
    expect_ok(t, "#if false {\n x = 1;\n}\nmain :: () {}")
    expect_error_lines(t, "f :: () -> s64 {\n #if true {\n  x := 1;\n } else {\n  return 2;\n }\n}", 7)

    // ifx a else b: type mismatch and fixed array rejection.
    expect_error_lines(t, "f :: () {\n _ = ifx 1 else \"x\";\n}", 2)
    expect_error_lines(t, "f :: () {\n a: [2] s32;\n _ = ifx a else a;\n}", 3)

    // using: direct field colliding with earlier using, local var colliding with using param,
    // closure ban on using param fields, and side-effect check on array .count through using pointer.
    expect_error_lines(t, "A :: struct { X: s32; }\nB :: struct {\n using A: A;\n X: s32;\n}", 4)
    expect_error_lines(t, "A :: struct { X: s32; }\nf :: (using a: A) {\n X := 1;\n}", 3)
    expect_error_lines(t, "A :: struct { X: s32; }\nf :: (using a: A) {\n g :: () -> s32 { return X; };\n}", 3)
    expect_error_lines(t, "Box :: struct { Items: [3] s32; }\nf :: (using b: *Box) {\n N :: Items.Count;\n}", 3)
    expect_error_lines(t, "Box :: struct { Items: [3] s32; }\nHolder :: struct { using B: *Box; }\nf :: (h: Holder) {\n N :: h.Items.Count;\n}", 4)
    expect_ok(t, "Box :: struct { Items: [3] s32; }\nHolder :: struct { using B: Box; }\nf :: (h: Holder) { N :: h.Items.Count; }")
}

@(test)
not_supported_constructs :: proc(t: ^testing.T) {
    expect_error_lines(t, "#import \"Basic\";", 1)
    expect_error_lines(t, "f :: () {\n using x: s32;\n}", 2)
    expect_error_lines(t, "S :: struct #opaque;", 1)
}

@(test)
out_of_order_wait_and_resume :: proc(t: ^testing.T) {
    // Chained #if declarations resolving out of order.
    expect_ok(t, `
#if USE_FAST {
    SIZE :: 64;
} else {
    SIZE :: 16;
}
arr: [SIZE] u8;
#if MODE == 1 {
    USE_FAST :: true;
} else {
    USE_FAST :: false;
}
MODE :: 1;
main :: () {
    n: s64 = arr.Count;
    _ = n;
}
`)

    // Mutually recursive struct pointers, type aliases, and out-of-order using structs.
    expect_ok(t, `
P :: *B;
A :: struct { Next: P; }
B :: struct { Prev: *A; }
Alias :: S;
S :: struct { SelfPtr: *Alias; }
Outer :: struct { using Inner: Inner; using P: *Extra; }
Inner :: struct { X: s32; }
Extra :: struct { Y: s32; }
useOuter :: (o: Outer) -> s32 { return o.X + o.Y; }
`)

    // Value containment cycles and three-way constant cycle.
    expect_error_lines(t, "A :: struct {\n B: B;\n}\nB :: struct {\n A: A;\n}", 2)
    expect_error_lines(t, "Alias :: S;\nS :: struct {\n A: Alias;\n}", 3)
    expect_error_lines(t, "A :: struct {\n using B: *B;\n}\nB :: struct {\n using A: *A;\n}", 2)
    expect_error_lines(t, "A :: B;\nB :: C;\nC :: B;", 2)

    // Declarations and procedure bodies pausing on unresolved names and resuming after dynamic injection.
    {
        defer free_all(context.temp_allocator)
        src  := `
buf: [GEN_SIZE] u8;
S :: struct { Items: [GEN_SIZE] s32; }
main :: () {
    s: S;
    x: s64 = GEN_VAL + genHelper() + s.Items.Count + buf.Count;
    _ = x;
}
`
        file := source.make_file("test.sm", src, context.temp_allocator)
        diags: diag.Diagnostics
        diag.init(&diags, context.temp_allocator)
        root := parser.parse_file(file, &diags, context.temp_allocator)
        testing.expect_value(t, diags.error_count, 0)
        s := begin(file, root, &diags, context.temp_allocator, Options{source_allocator = context.temp_allocator, parse_allocator = context.temp_allocator})
        set_intercept(s, true)
        idles := 0
        for ev := step(s); ev != .Done; ev = step(s) {
            if ev != .Idle {
                continue
            }
            idles += 1
            switch idles {
            case 1:
                add_string(s, "gen1.sm", "GEN_SIZE :: 12;\nGEN_VAL :: 40;\n")
            case 2:
                add_string(s, "gen2.sm", "genHelper :: () -> s64 { return 2; }\n")
            }
        }
        checked := finish(s)
        if diags.error_count > 0 {
            testing.fail_now(t, diag.to_string(&diags, context.temp_allocator))
        }
        // An Idle event after each added string, and one more that adds nothing.
        testing.expect_value(t, idles, 3)
        // Resumed procedure body must appear only once in checked.procs.
        own := 0
        for info in checked.procs {
            if !info.module.implicit {
                own += 1
            }
        }
        testing.expect_value(t, own, 2)
    }

    // Diagnostic rollback on yield: an error before a paused name is reported only once.
    {
        defer free_all(context.temp_allocator)
        src  := "main :: () {\n bad: s32 = \"oops\";\n ok: s64 = LATE_CONST;\n _ = bad;\n _ = ok;\n}\n"
        file := source.make_file("test.sm", src, context.temp_allocator)
        diags: diag.Diagnostics
        diag.init(&diags, context.temp_allocator)
        root := parser.parse_file(file, &diags, context.temp_allocator)
        check_with_strings(file, root, &diags, "LATE_CONST :: 7;\n")
        testing.expect_value(t, len(diags.list), 1)
        if len(diags.list) == 1 {
            testing.expect_value(t, source.line_col(diags.list[0].file, diags.list[0].span.lo).line, 2)
        }
    }
}

@(test)
session_events :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    // Every top-level declaration kind gives a Typechecked event, also a polymorphic procedure; an
    // import does not. Idle comes once when nothing waits and nothing is added.
    src  := "A :: 1;\nf :: () {}\nS :: struct { X: s32; }\nv: s32 = 2;\ng :: (x: $T) {}\n"
    file := source.make_file("events.sm", src, context.temp_allocator)
    diags: diag.Diagnostics
    diag.init(&diags, context.temp_allocator)
    root := parser.parse_file(file, &diags, context.temp_allocator)
    s    := begin(file, root, &diags, context.temp_allocator)
    set_intercept(s, true)
    names := make([dynamic]string, context.temp_allocator)
    idles := 0
    for ev := step(s); ev != .Done; ev = step(s) {
        switch ev {
        case .Typechecked:
            for e in session_typechecked(s) {
                append(&names, e.name)
            }
        case .Idle:
            idles += 1
        case .Done, .Interface_Instance:
        }
    }
    finish(s)
    testing.expect_value(t, diags.error_count, 0)
    testing.expect_value(t, idles, 1)
    slice.sort(names[:])
    testing.expect(t, slice.equal(names[:], []string{"A", "S", "f", "g", "v"}), fmt.tprint(names))

    // A missing name: Idle, nothing added, then the error.
    diags2: diag.Diagnostics
    diag.init(&diags2, context.temp_allocator)
    file2 := source.make_file("missing.sm", "main :: () { _ = MISSING; }\n", context.temp_allocator)
    check_with_strings(file2, parser.parse_file(file2, &diags2, context.temp_allocator), &diags2)
    testing.expect_value(t, diags2.error_count, 1)
}

// Checks with intercept and adds each text at an Idle event, in order.
check_with_strings :: proc(file: ^source.Source_File, root: ^ast.File, diags: ^diag.Diagnostics, texts: ..string) -> ^Checked_File {
    s := begin(file, root, diags, context.temp_allocator, Options{source_allocator = context.temp_allocator, parse_allocator = context.temp_allocator})
    set_intercept(s, true)
    next := 0
    for ev := step(s); ev != .Done; ev = step(s) {
        if ev == .Idle && next < len(texts) {
            add_string(s, fmt.tprintf("gen%d.sm", next), texts[next])
            next += 1
        }
    }
    return finish(s)
}

@(test)
procedures_force_inline_and_hints :: proc(t: ^testing.T) {
    // Procedure values, unnamed proc-type params, returning procs, proc defaults, aliases, #force_inline, #cold, hints.
    expect_ok(t, `Bin :: #type (s64, s64) -> s64;
add :: (a: s64, b: s64) -> s64 #force_inline { return a + b; }
aliasAdd :: add;
pick :: (flag: bool) -> (x: s64) -> s64 {
    if #likely flag return (x: s64) -> s64 { return x + 1; };
    return (x: s64) -> s64 { return x - 1; };
}
apply :: (x: s64, y: s64, fn: Bin = aliasAdd) -> s64 { return fn(x, y); }
fatal :: (msg: string) #cold { print("%\n", msg); }
main :: () {
    r := #force_inline apply(1, 2);
    assert(r == 3, "sum");
    if r == 0  fatal("zero");
    if #unlikely r < 0 { fatal("neg"); }
    if r == {
        case #likely 3; _ = pick(true)(r);
        case #unlikely; fatal("other");
    }
}
`)

    // #force_inline + #cold in either order is an error.
    expect_error_lines(t, "f :: () #force_inline #cold {}", 1)
    expect_error_lines(t, "f :: () #cold #force_inline {}", 1)
    // #force_inline / #cold on a procedure type (not definition) is an error.
    expect_error_lines(t, "T1 :: #type () #cold;\nT2 :: #type () #force_inline;", 1, 2)
    // Unnamed parameter in a procedure definition is an error.
    expect_error_lines(t, "f :: (s64) -> s64 {\n    return 0;\n}", 1)
    // Closure attempt in anonymous procedure passed as argument.
    expect_error_lines(t, "apply :: (fn: (s64) -> s64, x: s64) -> s64 { return fn(x); }\nmain :: () {\n    k := 1;\n    _ = apply((x: s64) -> s64 { return x + k; }, 5);\n}", 4)
    // assert validation.
    expect_error_lines(t, "main :: () {\n    assert();\n    assert(1);\n    assert(true, 42);\n}", 2, 3, 4)
}

@(test)
main_c_call_and_late_add_context :: proc(t: ^testing.T) {
    // Root top-level main cannot be #c_call (directly, via #foreign, or via alias).
    expect_error_lines(t, "main :: () #c_call {}", 1)
    expect_error_lines(t, "LIBC :: #system_library \"libc\";\nmain :: () #foreign LIBC;", 2)
    expect_error_lines(t, "cb :: () #c_call {}\nmain :: cb;", 2)
    // A local procedure named main can be #c_call.
    expect_ok(t, "helper :: () { main :: () #c_call {} _ = main; }\nmain :: () { helper(); }")

    // #add_context injected by on_stall after Context is laid out is an error.
    {
        defer free_all(context.temp_allocator)
        src  := "main :: () { _ = LATE; }\n"
        file := source.make_file("stall_ctx.sm", src, context.temp_allocator)
        diags: diag.Diagnostics
        diag.init(&diags, context.temp_allocator)
        root := parser.parse_file(file, &diags, context.temp_allocator)
        check_with_strings(file, root, &diags, "#add_context LateField: s32 = 1;\nLATE :: 1;\n")
        testing.expect(t, diags.error_count > 0)
        found := false
        for d in diags.list {
            if strings.contains(d.message, "#add_context comes after the Context type is complete") {
                found = true
                break
            }
        }
        testing.expect(t, found, "expected late #add_context error from stall hook")
    }
}
