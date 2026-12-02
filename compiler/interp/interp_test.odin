package interp

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "seam:compiler/check"
import "seam:compiler/diag"
import "seam:compiler/ir"
import "seam:compiler/lower"
import "seam:compiler/parser"
import "seam:compiler/source"
import "seam:compiler/types"

@(private = "file")
run_source :: proc(t: ^testing.T, text: string, opts := Options{}, loc := #caller_location) -> (output: string, diags: diag.Diagnostics, ok: bool) {
    file := source.make_file("test.sm", text)
    diag.init(&diags)
    root := parser.parse_file(file, &diags)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags), loc)
    }
    checked := check.check_file(file, root, &diags)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags), loc)
    }
    m := lower.lower_file(file, checked)
    if err, valid := ir.verify(m); !valid {
        testing.fail_now(t, err, loc)
    }
    b := strings.builder_make()
    ok = run_main(m, &diags, strings.to_writer(&b), opts)
    return strings.to_string(b), diags, ok
}

@(private = "file")
expect_output :: proc(t: ^testing.T, text: string, expected: string, opts := Options{}, loc := #caller_location) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    output, diags, ok := run_source(t, text, opts, loc)
    if !ok {
        testing.fail_now(t, diag.to_string(&diags), loc)
    }
    testing.expect_value(t, output, expected, loc)
}

@(private = "file")
expect_runtime_error :: proc(t: ^testing.T, text: string, expected_line: int, substr: string, opts := Options{}, loc := #caller_location) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    _, diags, ok := run_source(t, text, opts, loc)
    if ok {
        testing.fail_now(t, "expected a runtime error, but execution succeeded", loc)
    }
    if len(diags.list) == 0 {
        testing.fail_now(t, "expected a diagnostic for the runtime error", loc)
    }
    d  := diags.list[0]
    lc := source.line_col(d.file, d.span.lo)
    testing.expect_value(t, lc.line, expected_line, loc)
    if !strings.contains(d.message, substr) {
        testing.expectf(t, false, "expected error containing %q, got %q", substr, d.message, loc = loc)
    }
}

// Arithmetic wrapping at 8/16/32/64-bit widths, signed/unsigned div/rem including min / -1,
// bitwise ops and shifts.
@(test)
integer_arithmetic_and_wrapping :: proc(t: ^testing.T) {
    expect_output(
        t,
        `add_s8  :: (a: s8, b: s8) -> s8   { return a + b; }
sub_s8  :: (a: s8, b: s8) -> s8   { return a - b; }
neg_s8  :: (a: s8) -> s8          { return -a; }
add_u8  :: (a: u8, b: u8) -> u8   { return a + b; }
sub_u8  :: (a: u8, b: u8) -> u8   { return a - b; }
mul_u16 :: (a: u16, b: u16) -> u16 { return a * b; }
div_s8  :: (a: s8, b: s8) -> s8, s8 { return a / b, a % b; }
div_s64 :: (a: s64, b: s64) -> s64, s64 { return a / b, a % b; }
div_u8  :: (a: u8, b: u8) -> u8, u8 { return a / b, a % b; }

main :: () {
    print("% % %\n", add_s8(127, 1), sub_s8(-128, 1), neg_s8(-128));
    print("% % %\n", add_u8(255, 1), sub_u8(0, 1), mul_u16(256, 256));

    q1, r1 := div_s8(-7, 2);
    q2, r2 := div_s8(-128, -1);
    min64: s64 = -9223372036854775807 - 1;
    q3, r3 := div_s64(min64, -1);
    q4, r4 := div_u8(250, 7);
    print("%,% %,% %,% %,%\n", q1, r1, q2, r2, q3 == min64, r3, q4, r4);

    a: u8 = 0xF0;
    b: u8 = 0x3C;
    c: u8 = 0;
    s: s8 = -16;
    sh: u8 = 2;
    print("% % % %\n", a & b, a | b, a ^ b, ~c);
    print("% % %\n", a << sh, a >> sh, s >> sh);
}
`,
        `-128 127 -128
0 255 0
-3,-1 -128,0 true,0 35,5
48 252 204 255
192 60 -4
`,
    )
}

// Float arithmetic, conversions across int/float/pointer widths, and all comparison kinds.
@(test)
floats_conversions_and_compares :: proc(t: ^testing.T) {
    expect_output(t, `main :: () {
    a: f32 = 1.5;
    b: f32 = 2.0;
    d: f64 = a;
    d = (d + 0.5) * 3.0 / 2.0;
    back: f32 = cast(f32) d;
    print("% % % %\n", a + b, -a, d, back);

    s8_val: s8 = -5;
    u8_val: u8 = 200;
    w_s: s64 = s8_val;
    w_u: u64 = u8_val;
    tr_u: u8 = cast(u8) (w_s + 261); // 256 -> 0
    tr_s: s8 = cast(s8) u8_val;      // 200 -> -56
    print("% % % %\n", w_s, w_u, tr_u, tr_s);

    fs: f64 = cast(f64) s8_val;
    fu: f32 = cast(f32) u8_val;
    is: s32 = cast(s32) (-12.75);
    iu: u16 = cast(u16) 42.9;
    print("% % % %\n", fs, fu, is, iu);

    // Signed vs unsigned compares on identical bit patterns.
    s_neg: s8 = -1;
    s_pos: s8 = 1;
    u_hi:  u8 = 255;
    u_lo:  u8 = 1;
    print("% % % % %\n", s_neg < s_pos, u_hi < u_lo, a < b, d >= 3.0, !false);
}
`, `3.5 -1.5 3 3
-5 200 0 -56
-5 200 -12 42
true false true true true
`)
}

// Host memory layout: C struct padding, real host pointers, ptr <-> int casts,
// byte-level inspection, aggregate value copies, and zero-size types.
@(test)
memory_layout_and_pointers :: proc(t: ^testing.T) {
    expect_output(
        t,
        `Padded :: struct {
    a: u8;
    b: s32;
    c: u8;
    d: s64;
}

Empty :: struct {}

inc :: (p: *s32) { p.* += 1; }

main :: () {
    // Verify C struct field offsets in real host memory.
    p: Padded = .{a = 0x11, b = 0x04030201, c = 0x22, d = 123456789};
    base := cast(u64) *p;
    off_a := (cast(u64) *p.a) - base;
    off_b := (cast(u64) *p.b) - base;
    off_c := (cast(u64) *p.c) - base;
    off_d := (cast(u64) *p.d) - base;
    print("% % % %\n", off_a, off_b, off_c, off_d);

    // Inspect raw little-endian bytes of p.b through a *void -> *u8 cast.
    vp: *void = *p.b;
    bp := cast(*u8) vp;
    print("% % % %\n", bp.*, (bp + 1).*, (bp + 2).*, (bp + 3).*);

    // Ptr_To_Int -> Int_To_Ptr round-trip mutates the real stack slot.
    addr := cast(u64) *p.b;
    pb := cast(*s32) addr;
    pb.* = 41;
    inc(pb);
    print("%\n", p.b);

    // Aggregate copy by value is independent of the source.
    copy := p;
    copy.d = 999;
    print("% %\n", p.d, copy.d);

    // Zero-size slots get distinct non-null host addresses.
    e1: Empty;
    e2: Empty;
    pe1 := *e1;
    pe2 := *e2;
    e1 = e2;
    print("% % %\n", pe1 != null, pe2 != null, pe1 != pe2);
}
`,
        `0 4 8 16
1 2 3 4
42
123456789 999
true true true
`,
    )
}

// Globals, strings, slices constructed via .data/.count, pointer arithmetic,
// and all for-loop forms including inclusive u8 max and reverse ranges.
@(test)
globals_slices_strings_and_loops :: proc(t: ^testing.T) {
    expect_output(
        t,
        `Counter: s64 = 10;
Greeting := "Seam";
Empty_Str := "";

bump :: (n: s64) { Counter += n; }

main :: () {
    bump(5);
    print("%:%:%:%:%\n", Greeting, Greeting.count, Greeting[0], Empty_Str.count, Counter);

    arr: [4] s32 = .[10, 20, 30, 40];
    // Mutate elements through for *
    for * arr  it.* += 1;

    // Build a slice pointing into arr and mutate through it.
    s: [] s32;
    s.data = arr.data + 1;
    s.count = 2;
    s[0] += 100;

    for x, i: s  print("%=% ", i, x);
    print("| ");
    for < x, i: s  print("%=% ", i, x);
    print("| %\n", arr[1]);

    // Inclusive u8 loop ending at type max (255) and reverse inclusive ending at 0.
    count: s64 = 0;
    for i: cast(u8) 253 ..= cast(u8) 255 {
        count += 1;
    }
    sum: s64 = 0;
    for < i: cast(u8) 0 ..= cast(u8) 3 {
        sum = sum * 10 + cast(s64) i;
    }
    rev_excl: s64 = 0;
    for < i: 1..<4 {
        rev_excl = rev_excl * 10 + i;
    }
    print("% % %\n", count, sum, rev_excl);

    // Condition loop with break and continue.
    n := 0;
    total := 0;
    for n < 6 {
        n += 1;
        if n == 3  continue;
        if n == 5  break;
        total += n;
    }
    print("%\n", total);
}
`,
        `Seam:4:83:0:15
0=121 1=31 | 1=31 0=121 | 121
3 3210 321
7
`,
    )
}

// Direct calls with defaults, indirect calls through procedure values,
// multi-return tuples with aggregates, recursion, short-circuiting, ifx, defer.
@(test)
calls_tuples_proc_values_and_defers :: proc(t: ^testing.T) {
    expect_output(
        t,
        `Pair :: struct {
    label: string;
    value: s64;
}

Color :: enum u8 { Red; Green :: 5; Blue; }

add :: (a: s64, b: s64 = 10) -> s64 { return a + b; }
mul :: (a: s64, b: s64) -> s64      { return a * b; }

apply :: (fn: (a: s64, b: s64) -> s64, x: s64, y: s64) -> s64 {
    return fn(x, y);
}

make_pair :: (x: s64) -> Pair, bool {
    return .{label = "sum", value = x}, x > 0;
}

fib :: (n: s64) -> s64 {
    if n <= 1  return n;
    return fib(n - 1) + fib(n - 2);
}

rec_pair :: (n: s64) -> Pair {
    if n <= 0  return .{label = "rec", value = 0};
    prev := rec_pair(n - 1);
    return .{label = prev.label, value = prev.value + n};
}

defer_return :: () -> s64 {
    x := 10;
    defer {
        x = 99;
        print("D");
    }
    {
        defer print("A");
        defer print("B");
    }
    for 0..<3 {
        defer print("L");
        if it == 1  break;
    }
    return x;
}

main :: () {
    // Direct call with default argument and indirect calls via proc values.
    fn: (a: s64, b: s64) -> s64 = add;
    null_fn: (a: s64, b: s64) -> s64 = null;
    print("% % % %\n", add(5), apply(fn, 3, 4), apply(mul, 3, 4), fn != null_fn && fn == add);

    // Multi-return tuple containing an aggregate struct with a string.
    p, ok := make_pair(fib(7));
    rp := rec_pair(5);
    print("%=%(%) %=%\n", p.label, p.value, ok, rp.label, rp.value);

    // Parallel swap and ifx.
    a, b := 1, 2;
    a, b = b, a;
    m := ifx a > b then a else b;
    print("% % %\n", a, b, m);

    // Short-circuit && and || must not evaluate a dividing-by-zero right side.
    z := 0;
    c1 := false && (10 / z == 1);
    c2 := true || (10 / z == 1);
    print("% %\n", c1, c2);

    // Defer order and return value computed before defer runs.
    res := defer_return();
    print(" %\n", res);

    // Enum printing (declared member and cast value), null pointer, \%, %%, \\%, and 0x10 byte.
    np: *s32 = null;
    print("% % % 100\%\n", Color.Green, cast(Color) 99, np);
    FMT :: "%% %\% \\% \\\% \%a\%0 %\n";
    print(FMT, 1, 2, 50, 7, "100%");
    ep := "a\%b";
    print("% %\n", ep.count, ep[1]);
}
`,
        `15 7 12 true
sum=13(true) rec=15
2 1 2
false true
BALLD 10
Green 99 null 100%
12 50% \7 \% %a%0 100%
3 16
`,
    )
}

// Many calls returning large aggregates rewind the stack arena without growing memory;
// string/slice field mutation, nested procedures, proc values in structs, and float NaN compares.
@(test)
stack_rewind_nested_procs_and_edge_cases :: proc(t: ^testing.T) {
    expect_output(
        t,
        `Big :: struct {
    data: [64] s64;
}

Holder :: struct {
    fn: (x: s64) -> s64;
}

make_big :: (v: s64) -> Big {
    b: Big;
    b.data[0] = v;
    b.data[63] = v * 2;
    return b;
}

main :: () {
    // Nested procedure and procedure value stored in a struct field.
    inc :: (x: s64) -> s64 { return x + 1; }
    h: Holder = .{fn = inc};
    print("%\n", h.fn(41));

    // Repeated calls returning a 512-byte struct exercise stack frame reuse.
    acc: s64 = 0;
    for i: 0..<500 {
        b := make_big(i);
        acc += b.data[0] + b.data[63];
    }
    print("%\n", acc);

    // Mutate string fields in place via Field_Addr (advance past first byte).
    s := "hello";
    s.data += 1;
    s.count -= 1;
    print("% %\n", s, s.count);

    // Float NaN comparisons (f32 and f64).
    z32: f32 = 0.0;
    nan32 := z32 / z32;
    z64: f64 = 0.0;
    nan64 := z64 / z64;
    print("% % % %\n", nan32 == nan32, nan32 != nan32, nan64 < 0.0, nan64 >= 0.0);
}
`,
        `42
374250
ello 4
false true false false
`,
    )
}

// A #foreign call is a runtime error, also through a #c_call procedure value. A program that only
// declares foreign procedures runs.
@(test)
error_foreign_call :: proc(t: ^testing.T) {
    expect_runtime_error(t, `libc :: #system_library "libc";
abs :: (x: s32) -> s32 #foreign libc;
main :: () {
    print("before\n");
    print("%\n", abs(-1));
}
`, 5, "cannot call the #foreign procedure 'abs'")
    expect_runtime_error(t, `libc :: #system_library "libc";
c_abs :: (x: s32) -> s32 #foreign libc "abs";
main :: () {
    f := c_abs;
    print("%\n", f(-1));
}
`, 5, "cannot call the #foreign procedure 'abs'")
    expect_output(t, `libc :: #system_library "libc";
abs :: (x: s32) -> s32 #foreign libc;
main :: () { print("ok\n"); }
`, "ok\n")
}

// Runtime error: signed division by zero points at the dividing line.
@(test)
error_div_by_zero_signed :: proc(t: ^testing.T) {
    expect_runtime_error(t, `main :: () {
    a := 10;
    b := 0;
    c := a / b;
    print("%\n", c);
}
`, 4, "division by zero")
}

// Runtime error: unsigned division and signed/unsigned remainder by zero.
@(test)
error_div_and_rem_by_zero :: proc(t: ^testing.T) {
    expect_runtime_error(t, `main :: () {
    a: u32 = 10;
    b: u32 = 0;
    c := a / b;
    print("%\n", c);
}
`, 4, "division by zero")

    expect_runtime_error(t, `main :: () {
    a: s32 = 10;
    b: s32 = 0;
    c := a % b;
    print("%\n", c);
}
`, 4, "division by zero")

    expect_runtime_error(t, `main :: () {
    a: u64 = 10;
    b: u64 = 0;
    c := a % b;
    print("%\n", c);
}
`, 4, "division by zero")
}

// Runtime error: out-of-bounds array, slice and string indexing; #no_bounds_check opt-out.
@(test)
bounds_checks_and_opt_out :: proc(t: ^testing.T) {
    expect_runtime_error(t, `main :: () {
    a: [3] s32 = .[10, 20, 30];
    i := 3;
    print("%\n", a[i]);
}
`, 4, "index 3 out of bounds 0..<3")

    expect_runtime_error(t, `main :: () {
    a: [3] s32 = .[10, 20, 30];
    i := -1;
    print("%\n", a[i]);
}
`, 4, "index -1 out of bounds 0..<3")

    expect_runtime_error(t, `main :: () {
    a: [4] s32 = .[10, 20, 30, 40];
    s: [] s32;
    s.data = a.data;
    s.count = 2;
    print("%\n", s[2]);
}
`, 6, "index 2 out of bounds 0..<2")

    expect_runtime_error(t, `main :: () {
    s := "hi";
    print("%\n", s[2]);
}
`, 3, "index 2 out of bounds 0..<2")

    expect_runtime_error(t, `main :: () {
    a: [3] s32 = .[1, 2, 3];
    i: u64 = 18446744073709551615;
    print("%\n", a[i]);
}
`, 4, "out of bounds 0..<3")

    // Nested procedure inside #no_bounds_check proc still checks its own bounds.
    expect_runtime_error(t, `outer :: () #no_bounds_check {
    inner :: (s: [] s32) -> s32 {
        return s[1];
    }
    a: [2] s32 = .[5, 6];
    s: [] s32;
    s.data = a.data;
    s.count = 1;
    print("%\n", inner(s));
}
main :: () { outer(); }
`, 3, "index 1 out of bounds 0..<1")

    // #no_bounds_check on procedure, block and statement suppresses bounds checks.
    expect_output(t, `read_proc :: (s: [] s32, i: s64) -> s32 #no_bounds_check {
    return s[i];
}

main :: () {
    a: [4] s32 = .[10, 20, 30, 40];
    s: [] s32;
    s.data = a.data;
    s.count = 1;
    v1 := read_proc(s, 2);
    v2: s32 = 0;
    #no_bounds_check {
        v2 = s[3];
    }
    #no_bounds_check v3 := s[1];
    print("% % %\n", v1, v2, v3);
}
`, "30 40 20\n")
}

// Runtime error: shift count negative or at or above bit width (including wide counts).
@(test)
error_shift_out_of_range :: proc(t: ^testing.T) {
    expect_runtime_error(t, `main :: () {
    a: u8 = 1;
    n: u8 = 8;
    print("%\n", a << n);
}
`, 4, "shift count 8 out of range 0..<8")

    expect_runtime_error(t, `main :: () {
    a: s64 = 1;
    n: s8 = -1;
    print("%\n", a >> n);
}
`, 4, "shift count -1 out of range 0..<64")

    expect_runtime_error(t, `main :: () {
    a: u8 = 1;
    n: s64 = 256;
    print("%\n", a << n);
}
`, 4, "shift count 256 out of range 0..<8")

    expect_runtime_error(t, `main :: () {
    a: u32 = 1;
    n: s32 = 32;
    a <<= n;
    print("%\n", a);
}
`, 4, "shift count 32 out of range 0..<32")
}

// Runtime error: call depth limit exceeded points at the recursive call site.
@(test)
error_call_depth_limit :: proc(t: ^testing.T) {
    expect_runtime_error(t, `recurse :: (n: s64) -> s64 {
    return recurse(n + 1);
}
main :: () {
    recurse(0);
}
`, 2, "call depth limit", Options{max_call_depth = 16})

    expect_runtime_error(t, `recurse :: (n: s64) -> s64 {
    return recurse(n + 1);
}
main :: () {
    recurse(0);
}
`, 2, "call depth limit")
}

// Runtime error: calling a null procedure value and dereferencing a null pointer.
@(test)
error_null_call_and_deref :: proc(t: ^testing.T) {
    expect_runtime_error(t, `main :: () {
    fn: () = null;
    fn();
}
`, 3, "null procedure")

    expect_runtime_error(t, `main :: () {
    p: *s64 = null;
    x := p.*;
    print("%\n", x);
}
`, 3, "null pointer dereference")

    expect_runtime_error(t, `S :: struct { a: s64; b: s64; }
main :: () {
    p: *S = null;
    p.b = 1;
}
`, 4, "null pointer dereference")
}

// Runtime error: executing an unreachable instruction reports its source location.
@(test)
error_unreachable :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    text := "main :: () {\n    bad();\n}\n"
    file := source.make_file("test.sm", text)
    table: types.Table
    types.init(&table)
    m      := ir.Module{
        file = file,
    }
    p, ref := ir.make_proc(&m, "main", types.proc_type(&table, nil, nil))
    ir.emit(p, 0, {op = .Unreachable, span = {17, 22}})

    diags: diag.Diagnostics
    diag.init(&diags)
    b  := strings.builder_make()
    ok := run_proc(&m, ref, &diags, strings.to_writer(&b))
    testing.expect(t, !ok)
    if len(diags.list) == 0 {
        testing.fail_now(t, "expected a diagnostic for unreachable")
    }
    lc := source.line_col(diags.list[0].file, diags.list[0].span.lo)
    testing.expect_value(t, lc.line, 2)
    testing.expect(t, strings.contains(diags.list[0].message, "unreachable"))
}

// Side-effecting bases of fixed-array .count must be evaluated at runtime.
@(test)
array_count_side_effects :: proc(t: ^testing.T) {
    expect_output(t, `Box :: struct {
    b: [4] s32;
}

Calls: s64 = 0;

mk :: () -> Box {
    Calls += 1;
    box: Box;
    return box;
}

bump :: () -> s32 {
    Calls += 10;
    return 1;
}

main :: () {
    n := mk().b.count;
    m := .[bump(), 2, 3].count;
    print("% % %\n", n, m, Calls);
}
`, "4 3 11\n")

    expect_runtime_error(t, `Box :: struct { b: [4] s32; }
main :: () {
    p: *Box = null;
    n := p.b.count;
    print("%\n", n);
}
`, 4, "null pointer dereference")
}

// run_main reports missing or invalid main procedure.
@(test)
error_invalid_main :: proc(t: ^testing.T) {
    expect_runtime_error(t, `helper :: () {}
`, 1, "no 'main' procedure")

    expect_runtime_error(t, `main :: (x: s64) {
    print("%\n", x);
}
`, 1, "'main' must have no parameters")
}

// Runtime errors inside an imported module report the module's file and line.
@(test)
runtime_error_in_imported_module :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    tmp, err := os.temp_directory(context.temp_allocator)
    if err != nil {
        testing.fail_now(t, "cannot get temp directory")
    }
    dir, _ := os.join_path({tmp, fmt.tprintf("seam-interp-mod-%d", os.get_pid())}, context.temp_allocator)
    os.remove_all(dir)
    defer os.remove_all(dir)

    mod_dir, _ := os.join_path({dir, "modules", "Boom"}, context.temp_allocator)
    os.make_directory_all(mod_dir)

    boom_path, _ := os.join_path({mod_dir, "boom.sm"}, context.temp_allocator)
    main_path, _ := os.join_path({dir, "main.sm"}, context.temp_allocator)

    if werr := os.write_entire_file(boom_path, transmute([]byte)string("div :: (a: s32, b: s32) -> s32 {\n    return a / b;\n}\n")); werr != nil {
        testing.fail_now(t, "cannot write boom.sm")
    }
    if werr := os.write_entire_file(main_path, transmute([]byte)string("B :: #import \"Boom\";\nmain :: () { _ = B.div(10, 0); }\n")); werr != nil {
        testing.fail_now(t, "cannot write main.sm")
    }

    file, lerr := source.load_file(main_path)
    if lerr != nil {
        testing.fail_now(t, "cannot load main.sm")
    }
    diags: diag.Diagnostics
    diag.init(&diags)
    root := parser.parse_file(file, &diags)
    testing.expect_value(t, diags.error_count, 0)
    checked := check.check_file(file, root, &diags)
    testing.expect_value(t, diags.error_count, 0)
    m := lower.lower_file(file, checked)

    b  := strings.builder_make()
    ok := run_main(m, &diags, strings.to_writer(&b))
    testing.expect(t, !ok)
    if len(diags.list) == 0 {
        testing.fail_now(t, "expected a runtime error")
    }
    d  := diags.list[0]
    lc := source.line_col(d.file, d.span.lo)
    testing.expect(t, strings.has_suffix(d.file.path, "boom.sm"))
    testing.expect_value(t, lc.line, 2)
    testing.expect(t, strings.contains(d.message, "division by zero"))
}

@(private = "file")
compile_source :: proc(t: ^testing.T, text: string, loc := #caller_location) -> ^ir.Module {
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags), loc)
    }
    return lower.lower_file(file, checked)
}

// The step and memory limits stop the run with an error at the instruction that hits them.
@(test)
error_step_and_memory_limits :: proc(t: ^testing.T) {
    expect_runtime_error(t, `
main :: () {
    i := 0;
    for true {
        i += 1;
    }
}
`, 5, "step limit of 1000 instructions exceeded", Options{max_steps = 1000})

    expect_runtime_error(t, `
main :: () {
    a: [..] s64;
    for i: 0..<1_000_000 {
        array_add(*a, i);
    }
}
`, 5, "memory limit of 65536 bytes exceeded", Options{max_memory = 64 * 1024})

    // A run below the limits succeeds.
    expect_output(t, `
main :: () {
    a: [..] s64;
    for i: 0..<10 {
        array_add(*a, i);
    }
    print("%\n", a.count);
}
`, "10\n", Options{max_steps = 100_000, max_memory = 64 * 1024})
}

// machine_region tells globals, strings, machine memory and the stack apart.
@(test)
machine_regions :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    m   := compile_source(t, `
G: [4] s64;
P: *s64;
S :: "hello";
keep :: () {
    x: s64 = 1;
    P = *x;
    s := S;
    print("%\n", s);
}
`)
    out := strings.builder_make()
    diags: diag.Diagnostics
    diag.init(&diags)
    mach: Machine
    defer machine_destroy(&mach)
    testing.expect(t, machine_init(&mach, m, &diags, strings.to_writer(&out)))

    g, p, keep := -1, -1, -1
    for gi, i in m.globals {
        switch gi.name {
        case "G":
            g = i
        case "P":
            p = i
        }
    }
    for pr, i in m.procs {
        if pr.name == "keep" {
            keep = i
        }
    }
    testing.expect(t, machine_call(&mach, ir.Proc_Ref(keep), nil), diag.to_string(&diags))

    base := mach.globals[g]
    r    := machine_region(&mach, base + 8, 16)
    testing.expect_value(t, r.kind, Region_Kind.Global)
    testing.expect_value(t, r.index, g)
    testing.expect_value(t, machine_region(&mach, base + 24, 16).kind, Region_Kind.None)

    testing.expect_value(t, machine_region(&mach, mach.string_ptrs[0] + 1, 2).kind, Region_Kind.String)

    buf := machine_alloc(&mach, 32, 8)
    testing.expect_value(t, machine_region(&mach, buf, 32).kind, Region_Kind.Data)

    stack_ptr := (^uintptr)(mach.globals[p])^
    testing.expect_value(t, machine_region(&mach, stack_ptr, 8).kind, Region_Kind.Stack)

    x: i64
    testing.expect_value(t, machine_region(&mach, uintptr(&x), 8).kind, Region_Kind.None)
}
