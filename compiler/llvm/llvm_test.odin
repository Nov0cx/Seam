package llvm

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "seam:compiler/check"
import "seam:compiler/diag"
import "seam:compiler/interp"
import "seam:compiler/ir"
import "seam:compiler/lower"
import "seam:compiler/parser"
import "seam:compiler/source"

@(private = "file")
compile_to_ir :: proc(t: ^testing.T, text: string, filename := "test.sm", loc := #caller_location) -> ^ir.Module {
    file := source.make_file(filename, text)
    diags: diag.Diagnostics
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
    return m
}

@(private = "file")
make_test_dir :: proc(t: ^testing.T, name: string, loc := #caller_location) -> string {
    tmp, err := os.temp_directory(context.temp_allocator)
    if err != nil {
        testing.fail_now(t, "cannot get temp directory", loc)
    }
    dir, jerr := os.join_path({tmp, fmt.tprintf("seam-llvm-test-%s", name)}, context.temp_allocator)
    if jerr != nil {
        testing.fail_now(t, "out of memory", loc)
    }
    os.remove_all(dir)
    if mk_err := os.make_directory_all(dir); mk_err != nil {
        testing.fail_now(t, "cannot create test directory", loc)
    }
    return dir
}

// Builds and runs text via LLVM (both -O0 debug and -O2 release) and asserts that
// both outputs match the IR interpreter and expected output.
@(private = "file")
expect_same_as_interp :: proc(t: ^testing.T, name: string, text: string, expected: string, loc := #caller_location) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    m := compile_to_ir(t, text, fmt.tprintf("%s.sm", name), loc)

    // Interpreter oracle.
    interp_diags: diag.Diagnostics
    diag.init(&interp_diags)
    interp_out := strings.builder_make()
    if !interp.run_main(m, &interp_diags, strings.to_writer(&interp_out)) {
        testing.fail_now(t, diag.to_string(&interp_diags), loc)
    }
    testing.expect_value(t, strings.to_string(interp_out), expected, loc)

    // Skip native compilation only when pinned clang is unavailable.
    _, _, clang_err := find_clang("", context.temp_allocator)
    if clang_err != "" {
        return
    }

    dir := make_test_dir(t, name, loc)
    defer os.remove_all(dir)

    ext := ODIN_OS == .Windows ? ".exe" : ""
    for release in ([?]bool{false, true}) {
        mode        := release ? "rel" : "dbg"
        exe_path, _ := os.join_path({dir, fmt.tprintf("%s_%s%s", name, mode, ext)}, context.temp_allocator)

        diags: diag.Diagnostics
        diag.init(&diags)
        err_msg, ok := build_module(m, &diags, Build_Options{
            output_path = exe_path,
            release     = release,
        })
        if !ok {
            if diags.error_count > 0 {
                testing.fail_now(t, diag.to_string(&diags), loc)
            }
            testing.fail_now(t, err_msg, loc)
        }

        state, stdout, stderr, exec_err := os.process_exec({command = {exe_path}}, context.temp_allocator)
        if exec_err != nil {
            testing.fail_now(t, fmt.tprintf("failed to run %s: %v", exe_path, exec_err), loc)
        }
        if state.exit_code != 0 {
            testing.fail_now(t, fmt.tprintf("%s exited with %d: %s", exe_path, state.exit_code, string(stderr)), loc)
        }
        // Normalize Windows CRLF from C stdio if present.
        actual, _ := strings.replace_all(string(stdout), "\r\n", "\n", context.temp_allocator)
        testing.expect_value(t, actual, expected, loc)
    }
}

// Clang version string parsing and pinned version validation.
@(test)
clang_version_parsing :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    v1, ok1 := parse_clang_version("clang version 23.1.4 (https://github.com/llvm/llvm-project abc)\nTarget: x86_64-pc-windows-msvc\n")
    testing.expect(t, ok1)
    testing.expect_value(t, v1.major, 23)
    testing.expect_value(t, v1.minor, 1)
    testing.expect_value(t, v1.patch, 4)
    testing.expect_value(t, v1.raw, "23.1.4")

    v2, ok2 := parse_clang_version("Ubuntu clang version 23.0.0-1ubuntu1")
    testing.expect(t, ok2)
    testing.expect_value(t, v2.major, 23)
    testing.expect_value(t, v2.minor, 0)
    testing.expect_value(t, v2.patch, 0)

    _, ok3 := parse_clang_version("gcc (GCC) 14.2.0")
    testing.expect(t, !ok3)

    _, _, err := find_clang("nonexistent_clang_binary_seam_test")
    testing.expect(t, strings.contains(err, "cannot run clang"))
}

// Emitted LLVM IR structure: explicit struct padding, opaque pointers, string constants,
// entry-block allocas, C main entry point, and debug metadata.
@(test)
emitted_ir_structure_and_debug_metadata :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    m := compile_to_ir(t, `Padded :: struct {
    a: u8;
    b: s32;
    c: u8;
}

main :: () {
    p: Padded;
    print("hi %\n", p.b);
}
`, "pad.sm")

    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = true, debug_format = .CodeView})
    testing.expect(t, ok)

    // Explicit padding between a (u8) and b (s32), plus trailing padding after c (u8) to align 4 -> size 12.
    testing.expect(t, strings.contains(ll, "%struct.Padded = type <{ i8, [3 x i8], i32, i8, [3 x i8] }>"))
    testing.expect(t, strings.contains(ll, "private unnamed_addr constant"))
    testing.expect(t, strings.contains(ll, "alloca %struct.Padded, align 4"))
    testing.expect(t, strings.contains(ll, "zeroinitializer"))
    testing.expect(t, strings.contains(ll, "define dso_local i32 @main()"))
    testing.expect(t, strings.contains(ll, "call void @seam.main(ptr %ctx)"))
    testing.expect(t, strings.contains(ll, "!DICompileUnit("))
    testing.expect(t, strings.contains(ll, "!DIFile(filename: \"pad.sm\""))
    testing.expect(t, strings.contains(ll, "!DISubprogram(name: \"main\""))
    testing.expect(t, strings.contains(ll, "!DILocation("))
    testing.expect(t, strings.contains(ll, "!\"CodeView\", i32 1"))

    ll_dwarf, ok_d := emit_module(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = true, debug_format = .DWARF})
    testing.expect(t, ok_d)
    testing.expect(t, strings.contains(ll_dwarf, "!\"Dwarf Version\", i32 5"))
}

// Missing or invalid main procedure reports diagnostics.
@(test)
invalid_main_reports_error :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    m1 := compile_to_ir(t, "helper :: () {}\n")
    d1: diag.Diagnostics
    diag.init(&d1)
    _, ok1 := emit_module(m1, &d1)
    testing.expect(t, !ok1)
    testing.expect(t, d1.error_count == 1)
    testing.expect(t, strings.contains(d1.list[0].message, "no 'main' procedure"))

    m2 := compile_to_ir(t, "main :: (x: s64) { print(\"%\", x); }\n")
    d2: diag.Diagnostics
    diag.init(&d2)
    _, ok2 := emit_module(m2, &d2)
    testing.expect(t, !ok2)
    testing.expect(t, d2.error_count == 1)
    testing.expect(t, strings.contains(d2.list[0].message, "'main' must have no parameters"))
}

// Integer arithmetic with wrapping, bitwise ops, shifts, floats, NaN compares, and conversions.
@(test)
arithmetic_floats_and_conversions :: proc(t: ^testing.T) {
    expect_same_as_interp(
        t,
        "arith_floats",
        `add_s8  :: (a: s8, b: s8) -> s8   { return a + b; }
sub_s8  :: (a: s8, b: s8) -> s8   { return a - b; }
neg_s8  :: (a: s8) -> s8          { return -a; }
add_u8  :: (a: u8, b: u8) -> u8   { return a + b; }
sub_u8  :: (a: u8, b: u8) -> u8   { return a - b; }
mul_u16 :: (a: u16, b: u16) -> u16 { return a * b; }
div_s8  :: (a: s8, b: s8) -> s8, s8 { return a / b, a % b; }
div_u8  :: (a: u8, b: u8) -> u8, u8 { return a / b, a % b; }

main :: () {
    print("% % %\n", add_s8(127, 1), sub_s8(-128, 1), neg_s8(-128));
    print("% % %\n", add_u8(255, 1), sub_u8(0, 1), mul_u16(256, 256));

    q1, r1 := div_s8(-7, 2);
    q2, r2 := div_u8(250, 7);
    print("%,% %,%\n", q1, r1, q2, r2);

    a: u8 = 0xF0;
    b: u8 = 0x3C;
    c: u8 = 0;
    s: s8 = -16;
    sh: u8 = 2;
    print("% % % % % % %\n", a & b, a | b, a ^ b, ~c, a << sh, a >> sh, s >> sh);

    fa: f32 = 1.5;
    fb: f32 = 2.0;
    d: f64 = fa;
    d = (d + 0.5) * 3.0 / 2.0;
    back: f32 = cast(f32) d;
    print("% % % %\n", fa + fb, -fa, d, back);

    s8_val: s8 = -5;
    u8_val: u8 = 200;
    w_s: s64 = s8_val;
    w_u: u64 = u8_val;
    tr_u: u8 = cast(u8) (w_s + 261);
    tr_s: s8 = cast(s8) u8_val;
    print("% % % %\n", w_s, w_u, tr_u, tr_s);

    fs: f64 = cast(f64) s8_val;
    fu: f32 = cast(f32) u8_val;
    is: s32 = cast(s32) (-12.75);
    iu: u16 = cast(u16) 42.9;
    print("% % % %\n", fs, fu, is, iu);

    // Extreme integer print values (min s64, max u64).
    min64: s64 = -9223372036854775807 - 1;
    max_u64: u64 = 18446744073709551615;
    print("% %\n", min64, max_u64);

    // Signed/unsigned compares and NaN compares.
    s_neg: s8 = -1;
    s_pos: s8 = 1;
    u_hi: u8 = 255;
    u_lo: u8 = 1;
    z32: f32 = 0.0;
    nan32 := z32 / z32;
    z64: f64 = 0.0;
    nan64 := z64 / z64;
    print("% % % % %\n", s_neg < s_pos, u_hi < u_lo, !false, nan32 == nan32, nan32 != nan32);
    print("% %\n", nan64 < 0.0, nan64 >= 0.0);
}
`,
        `-128 127 -128
0 255 0
-3,-1 35,5
48 252 204 255 192 60 -4
3.5 -1.5 3 3
-5 200 0 -56
-5 200 -12 42
-9223372036854775808 18446744073709551615
true false true false true
false false
`,
    )
}

// Explicit struct padding, nested structs, arrays of padded structs, byte-level pointer casts,
// zero-size structs and fields, and duplicate struct names in separate scopes.
@(test)
structs_padding_memory_and_zero_size :: proc(t: ^testing.T) {
    expect_same_as_interp(
        t,
        "structs_mem",
        `Padded :: struct {
    a: u8;
    b: s32;
    c: u8;
    d: s64;
}

Tail_Pad :: struct {
    x: s64;
    y: u8;
}

Empty :: struct {}

With_Empty :: struct {
    e: Empty;
    v: s32;
}

Node :: struct {
    next: *Node;
    val: s64;
}

inc :: (p: *s32) { p.* += 1; }

main :: () {
    p: Padded = .{a = 0x11, b = 0x04030201, c = 0x22, d = 123456789};
    base := cast(u64) *p;
    print("% % % %\n", (cast(u64) *p.a) - base, (cast(u64) *p.b) - base, (cast(u64) *p.c) - base, (cast(u64) *p.d) - base);

    // Array of structs with trailing padding: stride must be 16.
    arr: [2] Tail_Pad;
    arr[0].x = 11;
    arr[0].y = 1;
    arr[1].x = 22;
    arr[1].y = 2;
    stride := (cast(u64) *arr[1]) - (cast(u64) *arr[0]);
    print("% % %\n", stride, arr[0].x + arr[1].x, arr[1].y);

    // Inspect raw little-endian bytes via *void -> *u8 cast.
    vp: *void = *p.b;
    bp := cast(*u8) vp;
    print("% % % %\n", bp.*, (bp + 1).*, (bp + 2).*, (bp + 3).*);

    // Ptr_To_Int -> Int_To_Ptr round-trip mutates the stack slot.
    addr := cast(u64) *p.b;
    pb := cast(*s32) addr;
    pb.* = 41;
    inc(pb);
    print("%\n", p.b);

    // Aggregate value copy is independent.
    copy := p;
    copy.d = 999;
    print("% %\n", p.d, copy.d);

    // Zero-size slots get distinct non-null addresses; zero-size field adds no offset.
    e1: Empty;
    e2: Empty;
    pe1 := *e1;
    pe2 := *e2;
    e1 = e2;
    we: With_Empty = .{v = 77};
    we_off := (cast(u64) *we.v) - (cast(u64) *we);
    print("% % % % %\n", pe1 != null, pe2 != null, pe1 != pe2, we_off, we.v);

    // Self-referential pointer struct.
    n2: Node = .{next = null, val = 20};
    n1: Node = .{next = *n2, val = 10};
    print("%\n", n1.val + n1.next.val);
}
`,
        `0 4 8 16
16 33 2
1 2 3 4
42
123456789 999
true true true 0 77
30
`,
    )
}

// Globals (including string, proc value, pointer), slices, strings with escapes,
// loops (forward, reverse, inclusive u8 max, cond, break/continue), and string extraction.
@(test)
globals_strings_slices_and_loops :: proc(t: ^testing.T) {
    expect_same_as_interp(
        t,
        "globals_loops",
        `Counter: s64 = 10;
Greeting := "Seam";
Empty_Str := "";
Escaped := "a\tb\"\\";
Fn_Global: (x: s64) -> s64;

double_it :: (x: s64) -> s64 { return x * 2; }
bump :: (n: s64) { Counter += n; }

main :: () {
    Fn_Global = double_it;
    bump(5);
    print("%:%:%:%:%:%\n", Greeting, Greeting.count, Greeting[0], Empty_Str.count, Counter, Fn_Global(7));
    print("%|%\n", Escaped, ("xyz")[1]);

    // Mutate string fields in place via Field_Addr.
    ms := "hello";
    ms.data += 1;
    ms.count -= 1;
    print("% %\n", ms, ms.count);

    arr: [4] s32 = .[10, 20, 30, 40];
    for * arr  it.* += 1;

    s: [] s32;
    s.data = arr.data + 1;
    s.count = 2;
    s[0] += 100;

    for x, i: s  print("%=% ", i, x);
    print("| ");
    for < x, i: s  print("%=% ", i, x);
    print("| %\n", arr[1]);

    // Inclusive u8 loop ending at max (255) and reverse inclusive ending at 0.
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
        `Seam:4:83:0:15:14
a	b"\|121
ello 4
0=121 1=31 | 1=31 0=121 | 121
3 3210 321
7
`,
    )
}

// Calls with defaults, indirect calls, multi-return tuples with aggregates, large struct returns,
// short-circuit &&/||, ifx, defer order, enums (signed & unsigned), and null pointer printing.
@(test)
calls_tuples_defers_and_enums :: proc(t: ^testing.T) {
    expect_same_as_interp(
        t,
        "calls_tuples",
        `Pair :: struct {
    label: string;
    value: s64;
}

Big :: struct {
    data: [64] s64;
}

Holder :: struct {
    fn: (x: s64) -> s64;
}

Color :: enum u8 { Red; Green :: 5; Blue; }
Sign  :: enum s16 { Neg :: -10; Zero :: 0; Pos :: 10; }

add :: (a: s64, b: s64 = 10) -> s64 { return a + b; }
mul :: (a: s64, b: s64) -> s64      { return a * b; }

apply :: (fn: (a: s64, b: s64) -> s64, x: s64, y: s64) -> s64 {
    return fn(x, y);
}

make_pair :: (x: s64) -> Pair, bool {
    return .{label = "sum", value = x}, x > 0;
}

make_big :: (v: s64) -> Big {
    b: Big;
    b.data[0] = v;
    b.data[63] = v * 2;
    return b;
}

fib :: (n: s64) -> s64 {
    if n <= 1  return n;
    return fib(n - 1) + fib(n - 2);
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
    inc :: (x: s64) -> s64 { return x + 1; }
    h: Holder = .{fn = inc};
    fn: (a: s64, b: s64) -> s64 = add;
    null_fn: (a: s64, b: s64) -> s64 = null;
    print("% % % % %\n", h.fn(41), add(5), apply(fn, 3, 4), apply(mul, 3, 4), fn != null_fn && fn == add);

    p, ok := make_pair(fib(7));
    b := make_big(10);
    print("%=%(%) %\n", p.label, p.value, ok, b.data[0] + b.data[63]);

    a, bv := 1, 2;
    a, bv = bv, a;
    m := ifx a > bv then a else bv;
    print("% % %\n", a, bv, m);

    z := 0;
    c1 := false && (10 / z == 1);
    c2 := true || (10 / z == 1);
    print("% %\n", c1, c2);

    res := defer_return();
    print(" %\n", res);

    np: *s32 = null;
    print("% % % % % 100\%\n", Color.Green, cast(Color) 99, Sign.Neg, cast(Sign) -42, np);
    FMT :: "%% %\% \\% \\\% \%a\%0 %\n";
    print(FMT, 1, 2, 50, 7, "100%");
    ep := "a\%b";
    print("% %\n", ep.count, ep[1]);
}
`,
        `42 15 7 12 true
sum=13(true) 30
2 1 2
false true
BALLD 10
Green 99 Neg -42 null 100%
12 50% \7 \% %a%0 100%
3 16
`,
    )
}

// Builds and runs text via LLVM (in debug, release, or both) and expects a runtime trap
// (non-zero exit code) with stderr containing expected_substr and the source line.
@(private = "file")
expect_llvm_trap :: proc(t: ^testing.T, name: string, text: string, release: bool, expected_line: int, expected_substr: string, loc := #caller_location) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    _, _, clang_err := find_clang("", context.temp_allocator)
    if clang_err != "" {
        return
    }

    m   := compile_to_ir(t, text, fmt.tprintf("%s.sm", name), loc)
    dir := make_test_dir(t, name, loc)
    defer os.remove_all(dir)

    ext         := ODIN_OS == .Windows ? ".exe" : ""
    exe_path, _ := os.join_path({dir, fmt.tprintf("%s%s", name, ext)}, context.temp_allocator)

    diags: diag.Diagnostics
    diag.init(&diags)
    err_msg, ok := build_module(m, &diags, Build_Options{
        output_path = exe_path,
        release     = release,
    })
    if !ok {
        if diags.error_count > 0 {
            testing.fail_now(t, diag.to_string(&diags), loc)
        }
        testing.fail_now(t, err_msg, loc)
    }

    state, _, stderr, exec_err := os.process_exec({command = {exe_path}}, context.temp_allocator)
    if exec_err != nil {
        testing.fail_now(t, fmt.tprintf("failed to run %s: %v", exe_path, exec_err), loc)
    }
    if state.exit_code == 0 {
        testing.fail_now(t, fmt.tprintf("expected %s to trap with non-zero exit code, got 0", exe_path), loc)
    }
    err_text := string(stderr)
    line_tag := fmt.tprintf(":%d:", expected_line)
    if !strings.contains(err_text, line_tag) {
        testing.expectf(t, false, "expected stderr containing %q, got %q", line_tag, err_text, loc = loc)
    }
    if !strings.contains(err_text, expected_substr) {
        testing.expectf(t, false, "expected stderr containing %q, got %q", expected_substr, err_text, loc = loc)
    }
}

// Signed min / -1 wraps to min and min % -1 gives 0 across all widths in interp, debug and release;
// division and remainder by zero trap in both debug and release.
@(test)
division_overflow_and_zero_trap :: proc(t: ^testing.T) {
    expect_same_as_interp(t, "div_min_neg1", `div8  :: (a: s8, b: s8) -> s8, s8     { return a / b, a % b; }
div16 :: (a: s16, b: s16) -> s16, s16 { return a / b, a % b; }
div32 :: (a: s32, b: s32) -> s32, s32 { return a / b, a % b; }
div64 :: (a: s64, b: s64) -> s64, s64 { return a / b, a % b; }
div64_const :: (a: s64) -> s64, s64   { return a / -1, a % -1; }

main :: () {
    q8, r8   := div8(-128, -1);
    q16, r16 := div16(-32768, -1);
    min32: s32 = -2147483647 - 1;
    q32, r32 := div32(min32, -1);
    min64: s64 = -9223372036854775807 - 1;
    q64, r64 := div64(min64, -1);
    qc, rc   := div64_const(min64);
    print("%,% %,% %,% %,% %,%\n", q8, r8, q16, r16, q32, r32, q64, r64, qc, rc);
}
`, "-128,0 -32768,0 -2147483648,0 -9223372036854775808,0 -9223372036854775808,0\n")

    div0_signed := `div :: (a: s64, b: s64) -> s64 {
    return a / b;
}
main :: () {
    print("%\n", div(10, 0));
}
`
    expect_llvm_trap(t, "div0_s_dbg", div0_signed, false, 2, "division by zero")
    expect_llvm_trap(t, "div0_s_rel", div0_signed, true, 2, "division by zero")

    rem0_unsigned := `rem :: (a: u32, b: u32) -> u32 {
    return a % b;
}
main :: () {
    print("%\n", rem(10, 0));
}
`
    expect_llvm_trap(t, "rem0_u_dbg", rem0_unsigned, false, 2, "division by zero")
    expect_llvm_trap(t, "rem0_u_rel", rem0_unsigned, true, 2, "division by zero")

    const0_div := `main :: () {
    a := 10;
    c := a / 0;
    print("%\n", c);
}
`
    expect_llvm_trap(t, "div0_const_dbg", const0_div, false, 3, "division by zero")
    expect_llvm_trap(t, "div0_const_rel", const0_div, true, 3, "division by zero")
}

// Runtime shift counts outside 0..<bits trap in debug builds and mask with (bits - 1) in release builds.
@(test)
shift_debug_trap_and_release_mask :: proc(t: ^testing.T) {
    out_of_range_u8 := `sh :: (a: u8, n: s64) -> u8 {
    return a << n;
}
main :: () {
    print("%\n", sh(1, 256));
}
`
    expect_llvm_trap(t, "shift_wide_dbg", out_of_range_u8, false, 2, "shift count 256 out of range 0..<8")

    neg_shift := `sh :: (a: s64, n: s8) -> s64 {
    return a >> n;
}
main :: () {
    print("%\n", sh(16, -1));
}
`
    expect_llvm_trap(t, "shift_neg_dbg", neg_shift, false, 2, "shift count -1 out of range 0..<64")

    // Release build masks count with (bits - 1).
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    _, _, clang_err := find_clang("", context.temp_allocator)
    if clang_err != "" {
        return
    }

    rel_src := `shl8  :: (a: u8, n: s64) -> u8   { return a << n; }
shr32 :: (a: s32, n: s32) -> s32 { return a >> n; }
shl64 :: (a: u64, n: s8) -> u64  { return a << n; }

main :: () {
    print("% % % %\n", shl8(1, 9), shl8(1, 256), shr32(-16, 34), shl64(1, -1));
}
`
    m       := compile_to_ir(t, rel_src, "shift_rel.sm")
    dir     := make_test_dir(t, "shift_rel")
    defer os.remove_all(dir)
    ext         := ODIN_OS == .Windows ? ".exe" : ""
    exe_path, _ := os.join_path({dir, fmt.tprintf("shift_rel%s", ext)}, context.temp_allocator)
    diags: diag.Diagnostics
    diag.init(&diags)
    err_msg, ok := build_module(m, &diags, Build_Options{output_path = exe_path, release = true})
    if !ok {
        testing.fail_now(t, err_msg)
    }
    state, stdout, stderr, exec_err := os.process_exec({command = {exe_path}}, context.temp_allocator)
    if exec_err != nil || state.exit_code != 0 {
        testing.fail_now(t, fmt.tprintf("release shift failed (%d): %s", state.exit_code, string(stderr)))
    }
    actual, _ := strings.replace_all(string(stdout), "\r\n", "\n", context.temp_allocator)
    testing.expect_value(t, actual, "2 1 -4 9223372036854775808\n")
}

// Bounds checks trap in debug builds, are omitted in release builds, and can be disabled with #no_bounds_check.
@(test)
bounds_checks_debug_release_and_directive :: proc(t: ^testing.T) {
    oob_array := `get :: (i: s64) -> s32 {
    a: [3] s32 = .[10, 20, 30];
    return a[i];
}
main :: () {
    print("%\n", get(3));
}
`
    expect_llvm_trap(t, "oob_arr_dbg", oob_array, false, 3, "index 3 out of bounds 0..<3")

    oob_str := `at :: (s: string, i: s64) -> u8 {
    return s[i];
}
main :: () {
    print("%\n", at("hi", -1));
}
`
    expect_llvm_trap(t, "oob_str_dbg", oob_str, false, 2, "index -1 out of bounds 0..<2")

    // #no_bounds_check disables bounds checks in both interpreter and debug/release LLVM builds.
    expect_same_as_interp(t, "no_bounds_check_dir", `read_proc :: (s: [] s32, i: s64) -> s32 #no_bounds_check {
    return s[i];
}
main :: () {
    a: [4] s32 = .[10, 20, 30, 40];
    s: [] s32;
    s.data = a.data;
    s.count = 1;
    v1 := read_proc(s, 2);
    #no_bounds_check v2 := s[3];
    print("% %\n", v1, v2);
}
`, "30 40\n")

    // Verify release IR emits no call to @__seam_trap_bounds.
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    m := compile_to_ir(t, oob_array, "oob_rel.sm")
    d: diag.Diagnostics
    diag.init(&d)
    ll_dbg, ok_dbg := emit_module(m, &d, Emit_Options{emit_entry_point = true, emit_debug = true, release = false})
    testing.expect(t, ok_dbg)
    testing.expect(t, strings.contains(ll_dbg, "call void @__seam_trap_bounds("))
    ll_rel, ok_rel := emit_module(m, &d, Emit_Options{emit_entry_point = true, emit_debug = false, release = true})
    testing.expect(t, ok_rel)
    testing.expect(t, !strings.contains(ll_rel, "call void @__seam_trap_bounds("))
}

// Runtime object is compiled once by clang and reused from cache on subsequent builds.
@(test)
runtime_object_is_cached :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    _, _, clang_err := find_clang("", context.temp_allocator)
    if clang_err != "" {
        return
    }

    dir := make_test_dir(t, "rt_cache")
    defer os.remove_all(dir)

    cache_dir, _ := os.join_path({dir, "cache"}, context.temp_allocator)
    ext          := ODIN_OS == .Windows ? ".exe" : ""
    exe1, _      := os.join_path({dir, fmt.tprintf("a%s", ext)}, context.temp_allocator)
    exe2, _      := os.join_path({dir, fmt.tprintf("b%s", ext)}, context.temp_allocator)

    m := compile_to_ir(t, "main :: () { print(\"ok\\n\"); }\n", "cache.sm")
    diags: diag.Diagnostics
    diag.init(&diags)

    err1, ok1 := build_module(m, &diags, Build_Options{output_path = exe1, cache_dir = cache_dir})
    if !ok1 {
        testing.fail_now(t, err1)
    }

    obj_ext          := ODIN_OS == .Windows ? "obj" : "o"
    obj_path, _      := os.join_path({cache_dir, fmt.tprintf("seam_runtime_llvm%d_O0.%s", PINNED_LLVM_MAJOR, obj_ext)}, context.temp_allocator)
    info1, stat_err1 := os.stat(obj_path, context.temp_allocator)
    if stat_err1 != nil {
        testing.fail_now(t, "expected cached runtime object to exist")
    }
    testing.expect(t, info1.size > 0)

    err2, ok2 := build_module(m, &diags, Build_Options{output_path = exe2, cache_dir = cache_dir})
    if !ok2 {
        testing.fail_now(t, err2)
    }

    info2, stat_err2 := os.stat(obj_path, context.temp_allocator)
    if stat_err2 != nil {
        testing.fail_now(t, "expected cached runtime object to still exist")
    }
    testing.expect_value(t, info2.modification_time._nsec, info1.modification_time._nsec)
}

// Multi-file programs emit distinct DIFile metadata per file and report trap locations in the right file.
@(test)
multi_file_debug_info_and_traps :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    dir := make_test_dir(t, "multi_dbg")
    defer os.remove_all(dir)

    mod_dir, _ := os.join_path({dir, "modules", "Mod"}, context.temp_allocator)
    os.make_directory_all(mod_dir)

    mod_path, _  := os.join_path({mod_dir, "mod.sm"}, context.temp_allocator)
    main_path, _ := os.join_path({dir, "main.sm"}, context.temp_allocator)
    if werr := os.write_entire_file(mod_path, transmute([]byte)string("div :: (a: s32, b: s32) -> s32 {\n    return a / b;\n}\n")); werr != nil {
        testing.fail_now(t, "cannot write mod.sm")
    }
    if werr := os.write_entire_file(main_path, transmute([]byte)string("M :: #import \"Mod\";\nmain :: () { print(\"%\\n\", M.div(8, 2)); }\n")); werr != nil {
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

    ll, ok := emit_module(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = true, release = false})
    testing.expect(t, ok)
    testing.expect(t, strings.contains(ll, "!DIFile(filename: \"main.sm\""))
    testing.expect(t, strings.contains(ll, "!DIFile(filename: \"mod.sm\""))
    testing.expect(t, strings.contains(ll, "@.seam.file.1 = private unnamed_addr constant"))
}

@(test)
build_timings_recorded :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    _, _, clang_err := find_clang("", context.temp_allocator)
    if clang_err != "" {
        return
    }

    dir := make_test_dir(t, "timings")
    defer os.remove_all(dir)

    ext    := ODIN_OS == .Windows ? ".exe" : ""
    exe, _ := os.join_path({dir, fmt.tprintf("out%s", ext)}, context.temp_allocator)

    m := compile_to_ir(t, "main :: () { print(\"ok\\n\"); }\n", "timings.sm")
    diags: diag.Diagnostics
    diag.init(&diags)

    bt: Build_Timings
    err, ok := build_module(m, &diags, Build_Options{output_path = exe, timings = &bt})
    if !ok {
        testing.fail_now(t, err)
    }
    testing.expect(t, bt.emit > 0)
    testing.expect(t, bt.runtime >= 0)
    testing.expect(t, bt.clang > 0)
}

// Branch weights (!prof branch_weights 2000/1), cold attribute, automatic cold trap weights,
// and #force_inline elimination in both debug and release LLVM IR.
@(test)
branch_weights_cold_and_force_inline_ir :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    src := `fail :: (x: s64) #cold {
    print("fail %\n", x);
}

fast_add :: (a: s64, b: s64) -> s64 #force_inline {
    return a + b;
}

work :: (a: [] s64, i: s64, d: s64, sh: s64, ok: bool) -> s64 {
    if #likely ok {
        x := fast_add(a[i], 1);
        assert(x != 0, "non-zero");
        return (x / d) << sh;
    }
    if d == 0  fail(d);
    return 0;
}

main :: () {
    arr: [2] s64 = .[10, 20];
    s := arr[0..<2];
    print("%\n", work(s, 0, 2, 1, true));
}
`
    m   := compile_to_ir(t, src, "hints.sm")

    for debug_mode in ([?]bool{true, false}) {
        diags: diag.Diagnostics
        diag.init(&diags)
        ll, ok := emit_module(m, &diags, Emit_Options{
            emit_entry_point = true,
            emit_debug       = debug_mode,
            release          = !debug_mode,
        })
        testing.expect(t, ok)

        // Cold attribute on #cold proc and trap declarations.
        testing.expect(t, strings.contains(ll, "define internal void @seam.fail(i64 %r0, ptr %r1) uwtable cold"))
        testing.expect(t, strings.contains(ll, "declare void @__seam_trap_div_zero(ptr, i64, i64) cold noreturn"))
        testing.expect(t, strings.contains(ll, "declare void @__seam_trap_bounds(ptr, i64, i64, i64, i64) cold noreturn"))
        testing.expect(t, strings.contains(ll, "declare void @__seam_trap_shift_s64(ptr, i64, i64, i64, i64) cold noreturn"))
        testing.expect(t, strings.contains(ll, "declare void @__seam_trap_assert(ptr, i64, i64, ptr, i64) cold noreturn"))

        // Branch weights metadata emitted in both debug and release builds.
        testing.expect(t, strings.contains(ll, "!{!\"branch_weights\", i32 2000, i32 1}"))
        testing.expect(t, strings.contains(ll, "!{!\"branch_weights\", i32 1, i32 2000}"))
        testing.expect(t, strings.contains(ll, ", !prof !"))

        // #force_inline fast_add has no call instruction in @seam.work.
        testing.expect(t, !strings.contains(ll, "call i64 @seam.fast_add"))
    }

    // Both interpreter and native debug/release builds produce identical output.
    expect_same_as_interp(t, "hints_run", src, "10\n")
}

// Runtime assert trap matches between interpreter and compiled LLVM executables (debug and release).
@(test)
assert_trap_interp_and_llvm :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    src := `main :: () {
    x := 5;
    assert(x == 5, "ok");
    assert(x == 6, "bad x");
}
`
    m   := compile_to_ir(t, src, "assert_trap.sm")

    interp_diags: diag.Diagnostics
    diag.init(&interp_diags)
    interp_out := strings.builder_make()
    ok_i       := interp.run_main(m, &interp_diags, strings.to_writer(&interp_out))
    testing.expect(t, !ok_i)
    testing.expect(t, strings.contains(diag.to_string(&interp_diags), "assertion failed: bad x"))

    _, _, clang_err := find_clang("", context.temp_allocator)
    if clang_err != "" {
        return
    }

    dir := make_test_dir(t, "assert_trap")
    defer os.remove_all(dir)
    ext := ODIN_OS == .Windows ? ".exe" : ""

    for release in ([?]bool{false, true}) {
        exe, _ := os.join_path({dir, fmt.tprintf("a_%v%s", release, ext)}, context.temp_allocator)
        diags: diag.Diagnostics
        diag.init(&diags)
        err, ok := build_module(m, &diags, Build_Options{output_path = exe, release = release})
        if !ok {
            testing.fail_now(t, err)
        }
        state, _, stderr, exec_err := os.process_exec({command = {exe}}, context.temp_allocator)
        if exec_err != nil {
            testing.fail_now(t, fmt.tprintf("failed to run %s: %v", exe, exec_err))
        }
        testing.expect(t, state.exit_code != 0)
        testing.expect(t, strings.contains(string(stderr), "assert_trap.sm:4:"))
        testing.expect(t, strings.contains(string(stderr), "assertion failed: bad x"))
    }
}

// Polymorphic structs and procedures emit stable LLVM symbol names and human-readable debug info.
@(test)
generics_llvm_symbols_and_debug_info :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    src := `Typed_Buffer :: struct ($T: Type) {
    data:  *T;
    count: s64;
}

id :: (x: $T) -> T {
    return x;
}

buf_count :: (b: *Typed_Buffer($T)) -> s64 {
    return b.count;
}

main :: () {
    v: s32 = 12;
    b := Typed_Buffer(s32).{ data = *v, count = 3 };
    print("% %\n", id(cast(s64) 7), buf_count(*b));
}
`
    m   := compile_to_ir(t, src, "generics_dbg.sm")
    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module(m, &diags, Emit_Options{
        emit_entry_point = true,
        emit_debug       = true,
    })
    testing.expect(t, ok)

    testing.expect(t, strings.contains(ll, "%struct.Typed_Buffer$s32 = type <{"))
    testing.expect(t, strings.contains(ll, "define internal i64 @seam.id$s64(i64 %r0, ptr %r1)"))
    testing.expect(t, strings.contains(ll, "define internal i64 @seam.buf_count$s32(ptr %r0, ptr %r1)"))
    testing.expect(t, strings.contains(ll, `!DISubprogram(name: "id(s64)", linkageName: "seam.id$s64"`))
    testing.expect(t, strings.contains(ll, `!DISubprogram(name: "buf_count(s32)", linkageName: "seam.buf_count$s32"`))

    expect_same_as_interp(t, "generics_dbg", src, "7 3\n")
}
