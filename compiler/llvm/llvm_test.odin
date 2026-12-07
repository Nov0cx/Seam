package llvm

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "seam:compiler/check"
import "seam:compiler/codegen"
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
    if mk_err := os.make_directory_all(dir); mk_err != nil && !(mk_err == .Exist && os.is_directory(dir)) {
        testing.fail_now(t, "cannot create test directory", loc)
    }
    return dir
}

// Builds and runs text via LLVM (both -O0 debug and -O2 release) and asserts that
// both outputs match the IR interpreter and expected output.
@(private = "file")
expect_same_as_interp :: proc(t: ^testing.T, name: string, text: string, expected: string, patch: proc(m: ^ir.Module) = nil, loc := #caller_location) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    m := compile_to_ir(t, text, fmt.tprintf("%s.sm", name), loc)
    if patch != nil {
        patch(m)
        if err, valid := ir.verify(m); !valid {
            testing.fail_now(t, err, loc)
        }
    }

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
    A: u8;
    B: s32;
    C: u8;
}

main :: () {
    p: Padded;
    print("hi %\n", p.B);
}
`, "pad.sm")

    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module_text(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = true, debug_format = .CodeView})
    testing.expect(t, ok)

    // Padding between A (u8) and B (s32), and after C (u8) to align 4: size 12.
    testing.expect(t, strings.contains(ll, `!DICompositeType(tag: DW_TAG_structure_type, name: "Padded", scope: !1, file: !1, line: 1, size: 96, align: 32`))
    testing.expect(t, strings.contains(ll, "private unnamed_addr constant"))
    testing.expect(t, strings.contains(ll, "alloca [12 x i8], align 4"))
    testing.expect(t, strings.contains(ll, "zeroinitializer"))
    testing.expect(t, strings.contains(ll, "define i32 @main()"))
    testing.expect(t, strings.contains(ll, "call void @seam.main(ptr swiftself %ctx)"))
    testing.expect(t, strings.contains(ll, "!DICompileUnit("))
    testing.expect(t, strings.contains(ll, "!DIFile(filename: \"pad.sm\""))
    testing.expect(t, strings.contains(ll, "!DISubprogram(name: \"main\""))
    testing.expect(t, strings.contains(ll, "!DILocation("))
    testing.expect(t, strings.contains(ll, "!\"CodeView\", i32 1"))

    ll_dwarf, ok_d := emit_module_text(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = true, debug_format = .DWARF})
    testing.expect(t, ok_d)
    testing.expect(t, strings.contains(ll_dwarf, "!\"Dwarf Version\", i32 5"))
}

// Seam procedures pass values of up to 16 bytes as 8-byte parts and return at most two INTEGER and two
// SSE parts; the other results go through hidden pointers.
@(test)
seam_abi_signatures :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    m := compile_to_ir(t, `V3 :: struct { X: f32; Y: f32; Z: f32; }
V4 :: struct { X: f32; Y: f32; Z: f32; W: f32; }
ByteDouble :: struct { A: u8; B: f64; }
addV3 :: (a: V3, b: V3) -> V3 { return a; }
scaleV4 :: (v: V4) -> V4 { return v; }
threeInts :: () -> s64, s64, s64 { return 1, 2, 3; }
threeFloats :: () -> f32, f32, f32 { return 1, 2, 3; }
mixed :: (s: string) -> ByteDouble, bool, f64 { return .{}, true, 1; }
main :: () {
    _ = addV3(.{}, .{});
    _ = scaleV4(.{});
    _, _, _ = threeInts();
    _, _, _ = threeFloats();
    _, _, _ = mixed("");
}
`)
    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module_text(m, &diags, Emit_Options{emit_entry_point = true})
    testing.expect(t, ok)
    expect :: proc(t: ^testing.T, ll, s: string, loc := #caller_location) {
        testing.expectf(t, strings.contains(ll, s), "missing %q", s, loc = loc)
    }
    expect(t, ll, "define internal { double, float } @seam.addV3(double %abi.p0.0, float %abi.p0.1, double %abi.p1.0, float %abi.p1.1, ptr swiftself %r2)")
    expect(t, ll, "define internal { double, double } @seam.scaleV4(double %abi.p0.0, double %abi.p0.1, ptr swiftself %r1)")
    expect(t, ll, "define internal { i64, i64 } @seam.threeInts(ptr noalias %r1, ptr swiftself %r0)")
    expect(t, ll, "define internal { float, float } @seam.threeFloats(ptr noalias %r1, ptr swiftself %r0)")
    // ByteDouble takes one INTEGER and one SSE part, bool the second INTEGER part, f64 the second SSE part.
    expect(t, ll, "define internal { i8, double, i8, double } @seam.mixed(i64 %abi.p0.0, i64 %abi.p0.1, ptr swiftself %r1)")
}

// A #cold procedure uses coldcc for direct calls; as a value it is a wrapper with the default convention.
@(test)
cold_procedures_use_coldcc :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    m := compile_to_ir(t, `fail :: (code: s64) -> s64 #cold { return code; }
main :: () {
    _ = fail(1);
    f := fail;
    _ = f(2);
}
`)
    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module_text(m, &diags, Emit_Options{emit_entry_point = true})
    testing.expect(t, ok)
    expect :: proc(t: ^testing.T, ll, s: string, loc := #caller_location) {
        testing.expectf(t, strings.contains(ll, s), "missing %q", s, loc = loc)
    }
    expect(t, ll, "define internal coldcc i64 @seam.fail(i64 %r0, ptr swiftself %r1)")
    expect(t, ll, "call coldcc i64 @seam.fail(i64 1, ptr swiftself %r0)")
    expect(t, ll, "store ptr @seam.fail.value, ptr")
    expect(t, ll, "define internal i64 @seam.fail.value(i64 %r0, ptr swiftself %r1)")
    expect(t, ll, "= tail call coldcc i64 @seam.fail(i64 %r0, ptr swiftself %r1)")
}

// Missing or invalid main procedure reports diagnostics.
@(test)
invalid_main_reports_error :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    m1 := compile_to_ir(t, "helper :: () {}\n")
    d1: diag.Diagnostics
    diag.init(&d1)
    _, ok1 := emit_module_text(m1, &d1)
    testing.expect(t, !ok1)
    testing.expect(t, d1.error_count == 1)
    testing.expect(t, strings.contains(d1.list[0].message, "no 'main' procedure"))

    m2 := compile_to_ir(t, "main :: (x: s64) { print(\"%\", x); }\n")
    d2: diag.Diagnostics
    diag.init(&d2)
    _, ok2 := emit_module_text(m2, &d2)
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
        `addS8  :: (a: s8, b: s8) -> s8   { return a + b; }
subS8  :: (a: s8, b: s8) -> s8   { return a - b; }
negS8  :: (a: s8) -> s8          { return -a; }
addU8  :: (a: u8, b: u8) -> u8   { return a + b; }
subU8  :: (a: u8, b: u8) -> u8   { return a - b; }
mulU16 :: (a: u16, b: u16) -> u16 { return a * b; }
divS8  :: (a: s8, b: s8) -> s8, s8 { return a / b, a % b; }
divU8  :: (a: u8, b: u8) -> u8, u8 { return a / b, a % b; }

main :: () {
    print("% % %\n", addS8(127, 1), subS8(-128, 1), negS8(-128));
    print("% % %\n", addU8(255, 1), subU8(0, 1), mulU16(256, 256));

    q1, r1 := divS8(-7, 2);
    q2, r2 := divU8(250, 7);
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

    s8Val: s8 = -5;
    u8Val: u8 = 200;
    wS: s64 = s8Val;
    wU: u64 = u8Val;
    trU: u8 = cast(u8) (wS + 261);
    trS: s8 = cast(s8) u8Val;
    print("% % % %\n", wS, wU, trU, trS);

    fs: f64 = cast(f64) s8Val;
    fu: f32 = cast(f32) u8Val;
    is: s32 = cast(s32) (-12.75);
    iu: u16 = cast(u16) 42.9;
    print("% % % %\n", fs, fu, is, iu);

    // Extreme integer print values (min s64, max u64).
    min64: s64 = -9223372036854775807 - 1;
    maxU64: u64 = 18446744073709551615;
    print("% %\n", min64, maxU64);

    // Signed/unsigned compares and NaN compares.
    sNeg: s8 = -1;
    sPos: s8 = 1;
    uHi: u8 = 255;
    uLo: u8 = 1;
    z32: f32 = 0.0;
    nan32 := z32 / z32;
    z64: f64 = 0.0;
    nan64 := z64 / z64;
    print("% % % % %\n", sNeg < sPos, uHi < uLo, !false, nan32 == nan32, nan32 != nan32);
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
    A: u8;
    B: s32;
    C: u8;
    D: s64;
}

TailPad :: struct {
    X: s64;
    Y: u8;
}

Empty :: struct {}

WithEmpty :: struct {
    E: Empty;
    V: s32;
}

Node :: struct {
    Next: *Node;
    Val: s64;
}

inc :: (p: *s32) { p.* += 1; }

main :: () {
    p: Padded = .{A = 0x11, B = 0x04030201, C = 0x22, D = 123456789};
    base := cast(u64) *p;
    print("% % % %\n", (cast(u64) *p.A) - base, (cast(u64) *p.B) - base, (cast(u64) *p.C) - base, (cast(u64) *p.D) - base);

    // Array of structs with trailing padding: stride must be 16.
    arr: [2] TailPad;
    arr[0].X = 11;
    arr[0].Y = 1;
    arr[1].X = 22;
    arr[1].Y = 2;
    stride := (cast(u64) *arr[1]) - (cast(u64) *arr[0]);
    print("% % %\n", stride, arr[0].X + arr[1].X, arr[1].Y);

    // Inspect raw little-endian bytes via *void -> *u8 cast.
    vp: *void = *p.B;
    bp := cast(*u8) vp;
    print("% % % %\n", bp.*, (bp + 1).*, (bp + 2).*, (bp + 3).*);

    // PtrToInt -> IntToPtr round-trip mutates the stack slot.
    addr := cast(u64) *p.B;
    pb := cast(*s32) addr;
    pb.* = 41;
    inc(pb);
    print("%\n", p.B);

    // Aggregate value copy is independent.
    copy := p;
    copy.D = 999;
    print("% %\n", p.D, copy.D);

    // Zero-size slots get distinct non-null addresses; zero-size field adds no offset.
    e1: Empty;
    e2: Empty;
    pe1 := *e1;
    pe2 := *e2;
    e1 = e2;
    we: WithEmpty = .{V = 77};
    weOff := (cast(u64) *we.V) - (cast(u64) *we);
    print("% % % % %\n", pe1 != null, pe2 != null, pe1 != pe2, weOff, we.V);

    // Self-referential pointer struct.
    n2: Node = .{Next = null, Val = 20};
    n1: Node = .{Next = *n2, Val = 10};
    print("%\n", n1.Val + n1.Next.Val);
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
EmptyStr := "";
Escaped := "a\tb\"\\";
FnGlobal: (x: s64) -> s64;

doubleIt :: (x: s64) -> s64 { return x * 2; }
bump :: (n: s64) { Counter += n; }

main :: () {
    FnGlobal = doubleIt;
    bump(5);
    print("%:%:%:%:%:%\n", Greeting, Greeting.Count, Greeting[0], EmptyStr.Count, Counter, FnGlobal(7));
    print("%|%\n", Escaped, ("xyz")[1]);

    // Rebind string via slice.
    ms := "hello";
    ms = ms[1..<ms.Count];
    print("% %\n", ms, ms.Count);

    arr: [4] s32 = .[10, 20, 30, 40];
    for * arr  it.* += 1;

    s: [] s32;
    s.Data = arr.Data + 1;
    s.Count = 2;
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
    revExcl: s64 = 0;
    for < i: 1..<4 {
        revExcl = revExcl * 10 + i;
    }
    print("% % %\n", count, sum, revExcl);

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
    Label: string;
    Value: s64;
}

Big :: struct {
    Data: [64] s64;
}

Holder :: struct {
    Fn: (x: s64) -> s64;
}

Color :: enum u8 { Red; Green :: 5; Blue; }
Sign  :: enum s16 { Neg :: -10; Zero :: 0; Pos :: 10; }

add :: (a: s64, b: s64 = 10) -> s64 { return a + b; }
mul :: (a: s64, b: s64) -> s64      { return a * b; }

apply :: (fn: (a: s64, b: s64) -> s64, x: s64, y: s64) -> s64 {
    return fn(x, y);
}

makePair :: (x: s64) -> Pair, bool {
    return .{Label = "sum", Value = x}, x > 0;
}

makeBig :: (v: s64) -> Big {
    b: Big;
    b.Data[0] = v;
    b.Data[63] = v * 2;
    return b;
}

fib :: (n: s64) -> s64 {
    if n <= 1  return n;
    return fib(n - 1) + fib(n - 2);
}

deferReturn :: () -> s64 {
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
    h: Holder = .{Fn = inc};
    fn: (a: s64, b: s64) -> s64 = add;
    nullFn: (a: s64, b: s64) -> s64 = null;
    print("% % % % %\n", h.Fn(41), add(5), apply(fn, 3, 4), apply(mul, 3, 4), fn != nullFn && fn == add);

    p, ok := makePair(fib(7));
    b := makeBig(10);
    print("%=%(%) %\n", p.Label, p.Value, ok, b.Data[0] + b.Data[63]);

    a, bv := 1, 2;
    a, bv = bv, a;
    m := ifx a > bv then a else bv;
    print("% % %\n", a, bv, m);

    z := 0;
    c1 := false && (10 / z == 1);
    c2 := true || (10 / z == 1);
    print("% %\n", c1, c2);

    res := deferReturn();
    print(" %\n", res);

    np: *s32 = null;
    print("% % % % % 100\%\n", Color.Green, cast(Color) 99, Sign.Neg, cast(Sign) -42, np);
    FMT :: "%% %\% \\% \\\% \%a\%0 %\n";
    print(FMT, 1, 2, 50, 7, "100%");
    ep := "a\%b";
    print("% %\n", ep.Count, ep[1]);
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
div64Const :: (a: s64) -> s64, s64   { return a / -1, a % -1; }

main :: () {
    q8, r8   := div8(-128, -1);
    q16, r16 := div16(-32768, -1);
    min32: s32 = -2147483647 - 1;
    q32, r32 := div32(min32, -1);
    min64: s64 = -9223372036854775807 - 1;
    q64, r64 := div64(min64, -1);
    qc, rc   := div64Const(min64);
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
    expect_same_as_interp(t, "no_bounds_check_dir", `readProc :: (s: [] s32, i: s64) -> s32 #no_bounds_check {
    return s[i];
}
main :: () {
    a: [4] s32 = .[10, 20, 30, 40];
    s: [] s32;
    s.Data = a.Data;
    s.Count = 1;
    v1 := readProc(s, 2);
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
    ll_dbg, ok_dbg := emit_module_text(m, &d, Emit_Options{emit_entry_point = true, emit_debug = true, release = false})
    testing.expect(t, ok_dbg)
    testing.expect(t, strings.contains(ll_dbg, "call void @__seam_trap_bounds("))
    ll_rel, ok_rel := emit_module_text(m, &d, Emit_Options{emit_entry_point = true, emit_debug = false, release = true})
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

    mod_path, _  := os.join_path({mod_dir, "Mod.sm"}, context.temp_allocator)
    main_path, _ := os.join_path({dir, "main.sm"}, context.temp_allocator)
    if werr := os.write_entire_file(mod_path, transmute([]byte)string("div :: (a: s32, b: s32) -> s32 {\n    return a / b;\n}\n")); werr != nil {
        testing.fail_now(t, "cannot write Mod.sm")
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

    ll, ok := emit_module_text(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = true, release = false})
    testing.expect(t, ok)
    testing.expect(t, strings.contains(ll, "!DIFile(filename: \"main.sm\""))
    testing.expect(t, strings.contains(ll, "!DIFile(filename: \"Mod.sm\""))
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
    testing.expect(t, bt.codegen > 0)
    testing.expect(t, bt.link > 0)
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

fastAdd :: (a: s64, b: s64) -> s64 #force_inline {
    return a + b;
}

work :: (a: [] s64, i: s64, d: s64, sh: s64, ok: bool) -> s64 {
    if #likely ok {
        x := fastAdd(a[i], 1);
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
        ll, ok := emit_module_text(m, &diags, Emit_Options{
            emit_entry_point = true,
            emit_debug       = debug_mode,
            release          = !debug_mode,
        })
        testing.expect(t, ok)

        // Cold attribute on #cold proc and trap declarations.
        testing.expect(t, strings.contains(ll, "define internal coldcc void @seam.fail(i64 %r0, ptr swiftself %r1) #0"))
        testing.expect(t, strings.contains(ll, "attributes #0 = { cold uwtable }"))
        testing.expect(t, strings.contains(ll, "declare void @__seam_trap_div_zero(ptr, i64, i64) #2"))
        // Release builds have no bounds and shift checks, so they do not declare these traps.
        testing.expect(t, strings.contains(ll, "declare void @__seam_trap_bounds(ptr, i64, i64, i64, i64) #2") == debug_mode)
        testing.expect(t, strings.contains(ll, "declare void @__seam_trap_shift_s64(ptr, i64, i64, i64, i64) #2") == debug_mode)
        testing.expect(t, strings.contains(ll, "declare void @__seam_trap_assert(ptr, i64, i64, ptr, i64) #2"))
        testing.expect(t, strings.contains(ll, "attributes #2 = { cold noreturn }"))

        // Branch weights metadata emitted in both debug and release builds.
        testing.expect(t, strings.contains(ll, "!{!\"branch_weights\", i32 2000, i32 1}"))
        testing.expect(t, strings.contains(ll, "!{!\"branch_weights\", i32 1, i32 2000}"))
        testing.expect(t, strings.contains(ll, ", !prof !"))

        // #force_inline fast_add has no call instruction in @seam.work.
        testing.expect(t, !strings.contains(ll, "call i64 @seam.fastAdd"))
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

    src := `TypedBuffer :: struct ($T: Type) {
    Data:  *T;
    Count: s64;
}

id :: (x: $T) -> T {
    return x;
}

bufCount :: (b: *TypedBuffer($T)) -> s64 {
    return b.Count;
}

main :: () {
    v: s32 = 12;
    b := TypedBuffer(s32).{ Data = *v, Count = 3 };
    print("% %\n", id(cast(s64) 7), bufCount(*b));
}
`
    m   := compile_to_ir(t, src, "generics_dbg.sm")
    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module_text(m, &diags, Emit_Options{
        emit_entry_point = true,
        emit_debug       = true,
    })
    testing.expect(t, ok)

    testing.expect(t, strings.contains(ll, `identifier: "struct.TypedBuffer$s32"`))
    testing.expect(t, strings.contains(ll, `define internal i64 @"seam.id$s64"(i64 %r0, ptr swiftself %r1)`))
    testing.expect(t, strings.contains(ll, `define internal i64 @"seam.bufCount$s32"(ptr %r0, ptr swiftself %r1)`))
    testing.expect(t, strings.contains(ll, `!DISubprogram(name: "id(s64)", linkageName: "seam.id$s64"`))
    testing.expect(t, strings.contains(ll, `!DISubprogram(name: "bufCount(s32)", linkageName: "seam.bufCount$s32"`))

    expect_same_as_interp(t, "generics_dbg", src, "7 3\n")
}

@(private = "file")
C_ABI_SOURCE :: `
LIB :: #system_library "c";
S3  :: struct { A: u8; B: u8; C: u8; }
F3  :: struct { X: f32; Y: f32; Z: f32; }
DI  :: struct { D: f64; I: s32; }
FD  :: struct { A: f32; B: f32; C: f64; }
I16 :: struct { A: s64; B: s64; }
D2  :: struct { X: f64; Y: f64; }
I24 :: struct { A: s64; B: s64; C: s64; }
U4  :: union { I: s32; F: f32; }
E   :: struct { }

make_S3  :: (seed: s32) -> S3 #foreign LIB;
check_S3 :: (v: S3, seed: s32) -> s32 #foreign LIB;
make_F3  :: (seed: s32) -> F3 #foreign LIB;
check_F3 :: (v: F3, seed: s32) -> s32 #foreign LIB;
make_DI  :: (seed: s32) -> DI #foreign LIB;
check_DI :: (v: DI, seed: s32) -> s32 #foreign LIB;
make_FD  :: (seed: s32) -> FD #foreign LIB;
check_FD :: (v: FD, seed: s32) -> s32 #foreign LIB;
make_I24 :: (seed: s32) -> I24 #foreign LIB;
check_I24 :: (v: I24, seed: s32) -> s32 #foreign LIB;
check_U4 :: (v: U4) -> s32 #foreign LIB;
empty    :: (e: E, x: s32) #foreign LIB;
small    :: (a: u8, b: s16, c: bool) -> s8 #foreign LIB;
many     :: (a: I16, b: I16, c: I16, d: I16, e: D2, f: s64, g: f64, h: I16) -> s64 #foreign LIB;
`

// System V x86-64 classification. The expected signatures are clang's for the same C declarations
// (clang --target=x86_64-linux-gnu -S -emit-llvm), except that clang writes ptr for a pointer eightbyte.
@(test)
c_abi_sys_v_signatures :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    m := compile_to_ir(t, C_ABI_SOURCE)
    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module_text(m, &diags, Emit_Options{c_target = .Sys_V})
    testing.expect(t, ok)
    expected := []string{
        `declare i24 @make_S3(i32)`,
        `declare i32 @check_S3(i24, i32)`,
        `declare { <2 x float>, float } @make_F3(i32)`,
        `declare i32 @check_F3(<2 x float>, float, i32)`,
        `declare { double, i32 } @make_DI(i32)`,
        `declare i32 @check_DI(double, i32, i32)`,
        `declare { <2 x float>, double } @make_FD(i32)`,
        `declare i32 @check_FD(<2 x float>, double, i32)`,
        `declare void @make_I24(ptr sret([24 x i8]) align 8, i32)`,
        `declare i32 @check_I24(ptr byval([24 x i8]) align 8, i32)`,
        `declare i32 @check_U4(i32)`,
        `declare void @empty(i32)`,
        `declare signext i8 @small(i8 zeroext, i16 signext, i8 zeroext)`,
        `declare i64 @many(i64, i64, i64, i64, i64, i64, ptr byval([16 x i8]) align 8, double, double, i64, double, ptr byval([16 x i8]) align 8)`,
    }
    for line in expected {
        testing.expectf(t, strings.contains(ll, line), "missing: %s", line)
    }
}

// The bool of __seam_print_bool is a C uint8_t: the caller extends it, else a bool next to it in
// memory can be in the upper bits of the register.
@(test)
runtime_bool_param_zeroext :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    m := compile_to_ir(t, "main :: () { b := true; print(\"%\", b); }\n")
    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module_text(m, &diags, Emit_Options{c_target = .Sys_V})
    testing.expect(t, ok)
    testing.expect(t, strings.contains(ll, "declare void @__seam_print_bool(i8 zeroext)"))
}

// Windows x64: aggregates of 1, 2, 4 or 8 bytes in an integer, all others by pointer; no extension attributes.
@(test)
c_abi_win64_signatures :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    m := compile_to_ir(t, C_ABI_SOURCE)
    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module_text(m, &diags, Emit_Options{c_target = .Win64})
    testing.expect(t, ok)
    expected := []string{
        `declare void @make_S3(ptr sret([3 x i8]) align 1, i32)`,
        `declare i32 @check_S3(ptr, i32)`,
        `declare void @make_F3(ptr sret([12 x i8]) align 4, i32)`,
        `declare void @make_DI(ptr sret([16 x i8]) align 8, i32)`,
        `declare i32 @check_DI(ptr, i32)`,
        `declare i32 @check_U4(i32)`,
        `declare void @empty(i32)`,
        `declare i8 @small(i8, i16, i8)`,
        `declare i64 @many(ptr, ptr, ptr, ptr, ptr, i64, double, ptr)`,
    }
    for line in expected {
        testing.expectf(t, strings.contains(ll, line), "missing: %s", line)
    }
}

// The C calling convention code of both targets is valid LLVM IR: exports, calls with every
// kind of argument and result, and a call through a #c_call procedure value.
@(test)
c_abi_ir_compiles :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    clang, _, clang_err := find_clang("", context.temp_allocator)
    if clang_err != "" {
        return
    }
    src := strings.concatenate({
        C_ABI_SOURCE,
        `
exportF3 :: (v: F3, d: DI, big: I24, e: E, u: U4) -> FD #export #c_call {
    r: FD;
    r.C = d.D + cast(f64) big.A + v.X + u.F;
    return r;
}
exportI24 :: (seed: s32, b: u8) -> I24 #export #c_call {
    r: I24;
    r.A = seed + cast(s32) b;
    return r;
}
exportSmall :: (a: u8, b: s16) -> s8 #export #c_call { return cast(s8) (cast(s16) a + b); }

main :: () {
    f3 := make_F3(1);
    di := make_DI(2);
    big := make_I24(3);
    e: E;
    u: U4;
    fd := exportF3(f3, di, big, e, u);
    p := exportI24;
    big = p(4, 5);
    x: I16;
    y: D2;
    print("% % % %\n", fd.C, check_I24(big, 1), many(x, x, x, x, y, 7, 0.5, x), small(1, 2, true));
}
`,
    })
    m   := compile_to_ir(t, src)
    dir := make_test_dir(t, "c_abi_ir")
    defer os.remove_all(dir)
    for target in ([?]codegen.Target{.Win64, .Sys_V}) {
        diags: diag.Diagnostics
        diag.init(&diags)
        ll, ok := emit_module_text(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = true, c_target = target})
        testing.expect(t, ok)
        ll_path, _ := os.join_path({dir, fmt.tprintf("abi_%v.ll", target)}, context.temp_allocator)
        obj_path   := strings.concatenate({ll_path, ".o"})
        testing.expect(t, os.write_entire_file(ll_path, transmute([]byte)ll) == nil)
        triple                := target == .Win64 ? "--target=x86_64-pc-windows-msvc" : "--target=x86_64-unknown-linux-gnu"
        state, _, stderr, err := os.process_exec({command = {clang, "-c", "-Wno-override-module", triple, ll_path, "-o", obj_path}}, context.temp_allocator)
        testing.expectf(t, err == nil && state.exit_code == 0, "clang rejects the %v IR:\n%s", target, string(stderr))
    }
}

// Data globals: bytes with a pointer into another global and a procedure value, in the interpreter and LLVM.
@(test)
data_globals_with_relocations :: proc(t: ^testing.T) {
    patch :: proc(m: ^ir.Module) {
        target, d := -1, -1
        for g, i in m.globals {
            switch g.name {
            case "target":
                target = i
            case "d":
                d = i
            }
        }
        seven := -1
        for p, i in m.procs {
            if p.name == "seven" {
                seven = i
            }
        }
        assert(target >= 0 && d >= 0 && seven >= 0)
        bytes := make([]byte, m.globals[d].type.size)
        bytes[8] = 3
        data := new(ir.Const_Data)
        data.bytes = bytes
        data.relocs = make([]ir.Data_Reloc, 2)
        data.relocs[0] = {offset = 0, target = ir.Global(target), addend = 8}
        data.relocs[1] = {offset = 16, target = ir.Proc_Ref(seven)}
        m.globals[d].data = data
    }

    src := `
Pair :: struct {
    P: *s64;
    N: s64;
    F: () -> s64;
}
target: [2] s64 = .[5, 7];
d: Pair;
seven :: () -> s64 { return 7; }
main :: () {
    print("% % %\n", d.P.*, d.N, d.F());
    target[1] = 9;
    print("%\n", d.P.*);
}
`
    expect_same_as_interp(t, "data_globals", src, "7 3 7\n9\n", patch)

    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    m := compile_to_ir(t, src)
    patch(m)
    diags: diag.Diagnostics
    diag.init(&diags)
    text, _ := emit_module_text(m, &diags)
    testing.expect(t, strings.contains(text, `= internal global <{ ptr, [8 x i8], ptr }> <{ ptr getelementptr (i8, ptr @seam.g.`), text)
    testing.expect(t, strings.contains(text, `.target, i64 8), [8 x i8] c"\03\00\00\00\00\00\00\00", ptr @`), text)
}

// Shared and static libraries: a C program calls the #export procedures. The library has no main,
// keeps a global, calls a Seam procedure through push_context and needs the C runtime (string compare).
@(test)
shared_and_static_libraries :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    clang, _, clang_err := find_clang("", context.temp_allocator)
    if clang_err != "" {
        return
    }
    m := compile_to_ir(t, `
calls: s64;
ctx: Context;

square :: (x: s64) -> s64 { return x * x; }

libAdd :: (a: s32, b: s32) -> s32 #export #c_call {
    calls += 1;
    return a + b;
}

sumSquares :: (values: *s64, count: s64) -> s64 #export "lib_sum_squares" #c_call {
    calls += 1;
    total: s64 = 0;
    push_context ctx {
        for i: 0..<count  total += square((values + i).*);
    }
    return total;
}

libIsSeam :: (name: *u8, count: s64) -> bool #export #c_call {
    s := cast(string) name[0..<count];
    return s == "seam";
}

libCalls :: () -> s64 #export #c_call { return calls; }
`, "lib.sm")
    host :: `#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
int32_t libAdd(int32_t a, int32_t b);
int64_t lib_sum_squares(int64_t *values, int64_t count);
bool libIsSeam(const char *name, int64_t count);
int64_t libCalls(void);
int main(void) {
    int64_t v[3] = {1, 2, 3};
    int32_t sum = libAdd(2, 3);
    int64_t squares = lib_sum_squares(v, 3);
    printf("%d %lld %d %d %lld\n", sum, (long long)squares, libIsSeam("seam", 4), libIsSeam("sea", 3), (long long)libCalls());
    return 0;
}
`
    dir := make_test_dir(t, "libraries")
    defer os.remove_all(dir)
    host_c, _ := os.join_path({dir, "host.c"}, context.temp_allocator)
    testing.expect(t, os.write_entire_file(host_c, transmute([]byte)string(host)) == nil)

    for mode in ([?]Build_Mode{.Shared_Library, .Static_Library}) {
        for release in ([?]bool{false, true}) {
            sub, _ := os.join_path({dir, fmt.tprintf("%v_%v", mode, release)}, context.temp_allocator)
            testing.expect(t, os.make_directory(sub) == nil)
            name: string
            when ODIN_OS == .Windows {
                name = mode == .Shared_Library ? "lib.dll" : "lib.lib"
            } else {
                name = mode == .Shared_Library ? "liblib.so" : "liblib.a"
            }
            lib_path, _ := os.join_path({sub, name}, context.temp_allocator)
            exe_path, _ := os.join_path({sub, ODIN_OS == .Windows ? "host.exe" : "host"}, context.temp_allocator)

            diags: diag.Diagnostics
            diag.init(&diags)
            err_msg, ok := build_module(m, &diags, Build_Options{output_path = lib_path, mode = mode, release = release})
            if !ok {
                testing.fail_now(t, diags.error_count > 0 ? diag.to_string(&diags) : err_msg)
            }

            cmd := make([dynamic]string)
            append(&cmd, clang, host_c, "-o", exe_path)
            when ODIN_OS == .Windows {
                // A DLL build writes the import library lib.lib next to lib.dll.
                append(&cmd, mode == .Shared_Library ? strings.concatenate({lib_path[:len(lib_path) - len(".dll")], ".lib"}) : lib_path)
            } else {
                if mode == .Shared_Library {
                    append(&cmd, strings.concatenate({"-L", sub}), "-llib", strings.concatenate({"-Wl,-rpath,", sub}))
                } else {
                    append(&cmd, lib_path)
                }
            }
            state, _, stderr, err := os.process_exec({command = cmd[:]}, context.temp_allocator)
            if err != nil || state.exit_code != 0 {
                testing.fail_now(t, fmt.tprintf("%v: linking the C host failed:\n%s", mode, string(stderr)))
            }

            run_state, stdout, stderr2, run_err := os.process_exec({command = {exe_path}}, context.temp_allocator)
            if run_err != nil || run_state.exit_code != 0 {
                testing.fail_now(t, fmt.tprintf("%v: the C host failed:\n%s", mode, string(stderr2)))
            }
            actual, _ := strings.replace_all(string(stdout), "\r\n", "\n")
            testing.expect_value(t, actual, "5 14 1 0 2\n")
        }
    }
}

// The implicit context passes in a dedicated swiftself register (r13 on x86-64) so it does not
// occupy an argument register across direct calls, indirect calls, push_context and #c_call.
@(test)
context_dedicated_register :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    src := `
#add_context Bias: s64 = 10;

mix :: (a: s64, b: s64, c: s64, d: s64, e: s64, f: s64) -> s64 {
    context.Bias += 1;
    return a + b * 2 + c * 3 + d * 4 + e * 5 + f * 6 + context.Bias;
}

MixProc :: #type (s64, s64, s64, s64, s64, s64) -> s64;

mixPtr: MixProc = mix;

// Escape mix's address so -O2 keeps seam.mix with its real ABI for the assembly check.
getMix :: () -> MixProc #export #c_call {
    return mix;
}

viaC :: (ctx: *Context, a: s64, b: s64, c: s64, d: s64, e: s64, f: s64) -> s64 #c_call {
    push_context ctx.* {
        return mixPtr(a, b, c, d, e, f);
    }
}

main :: () {
    r1 := mix(1, 2, 3, 4, 5, 6);
    r2 := mixPtr(1, 2, 3, 4, 5, 6);
    other := Context.{ Bias = 100 };
    r3: s64;
    push_context other {
        r3 = mixPtr(1, 2, 3, 4, 5, 6);
    }
    r4 := viaC(*context, 1, 2, 3, 4, 5, 6);
    print("% % % % % %\n", r1, r2, r3, r4, context.Bias, other.Bias);
}
`
    m   := compile_to_ir(t, src, "ctx_reg.sm")
    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module_text(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = false, release = true})
    testing.expect(t, ok)

    // Seam procs and calls pass context with swiftself; #c_call procs do not.
    testing.expect(t, strings.contains(ll, "define internal i64 @seam.mix(i64 %r0, i64 %r1, i64 %r2, i64 %r3, i64 %r4, i64 %r5, ptr swiftself %r6) #"))
    testing.expect(t, strings.contains(ll, "define internal i64 @seam.viaC(ptr %r0, i64 %r1, i64 %r2, i64 %r3, i64 %r4, i64 %r5, i64 %r6) #"))
    testing.expect(t, strings.contains(ll, "call i64 @seam.mix(i64 1, i64 2, i64 3, i64 4, i64 5, i64 6, ptr swiftself %r0)"))
    testing.expect(t, strings.contains(ll, ", ptr swiftself %"))
    testing.expect(t, strings.contains(ll, "call void @seam.main(ptr swiftself %ctx)"))

    // Check generated x86-64 assembly when clang is present: seam.mix reads context via %r13.
    if clang, _, clang_err := find_clang("", context.temp_allocator); clang_err == "" {
        dir := make_test_dir(t, "ctx_reg_asm")
        defer os.remove_all(dir)
        ll_path, _ := os.join_path({dir, "ctx_reg.ll"}, context.temp_allocator)
        s_path, _  := os.join_path({dir, "ctx_reg.s"}, context.temp_allocator)
        testing.expect(t, os.write_entire_file(ll_path, transmute([]byte)ll) == nil)
        state, _, stderr, exec_err := os.process_exec({command = {clang, "-O2", "-S", "-Wno-override-module", ll_path, "-o", s_path}}, context.temp_allocator)
        if exec_err != nil || state.exit_code != 0 {
            testing.fail_now(t, fmt.tprintf("clang -S failed: %s", string(stderr)))
        }
        asm_bytes, read_err := os.read_entire_file(s_path, context.temp_allocator)
        testing.expect(t, read_err == nil)
        asm_text := string(asm_bytes)
        idx      := strings.index(asm_text, "seam.mix:")
        testing.expect(t, idx >= 0, "expected seam.mix in assembly")
        if idx >= 0 {
            rest := asm_text[idx:]
            if end := strings.index(rest, "-- End function"); end > 0 {
                rest = rest[:end]
            }
            testing.expect(t, strings.contains(rest, "%r13"), rest)
        }
    }

    expect_same_as_interp(t, "ctx_reg", src, "102 103 192 104 13 101\n")
}

// Variables, their scopes and their types in the debug metadata.
@(test)
debug_info_variables_and_types :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    src := `Color :: enum u8 { Red; Blue; }
Node :: struct { Value: s32; Next: *Node; }
Bits :: struct #c_layout { Low: u32 #bits 3; High: u32 #bits 5; }
Big :: struct { A: s64; B: s64; C: s64; }

counter: s64 = 7;

hiddenCallee :: (x: s64) -> s64 #force_inline {
    hidden := x;
    return hidden;
}

pick :: (read: Big, written: Big, n: s64) -> s64 {
    written.A += n;
    return read.A + written.A;
}

leave :: (ok: bool) {
    defer {
        deferred := 1;
        counter += deferred;
    }
    if ok  return;
}

main :: () {
    node: Node;
    color := Color.Blue;
    bits: Bits;
    text := "a";
    fixed: [3] s32;
    view: [] s32;
    list: [..] s32;
    if counter > 0 {
        inner: s64 = 1;
        counter += inner;
    }
    if counter > 1 {
        inner: f32 = 2;
        print("%\n", inner);
    }
    leave(color == .Blue);
    print("% %\n", pick(.{1, 2, 3}, .{4, 5, 6}, hiddenCallee(8)), counter);
}
`
    m   := compile_to_ir(t, src, "debug_vars.sm")
    diags: diag.Diagnostics
    diag.init(&diags)
    ll, ok := emit_module_text(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = true, debug_format = .DWARF})
    testing.expect(t, ok)

    for part in ([?]string{
        `!DILocalVariable(name: "read", arg: 1,`,
        `!DILocalVariable(name: "written", arg: 2,`,
        `!DILocalVariable(name: "n", arg: 3,`,
        `!DILocalVariable(name: "context",`,
        // The by-reference parameter without a slot and 'context' are declared through address copies.
        `#dbg_declare(ptr %ref0.addr, `,
        `#dbg_declare(ptr %ctx.addr, `,
        `!DIExpression(DW_OP_deref)`,
        `!DIGlobalVariable(name: "counter",`,
        `!DICompositeType(tag: DW_TAG_structure_type, name: "Node",`,
        `!DICompositeType(tag: DW_TAG_enumeration_type, name: "Color",`,
        `!DICompositeType(tag: DW_TAG_structure_type, name: "[] s32",`,
        `!DICompositeType(tag: DW_TAG_structure_type, name: "[..] s32",`,
        `!DICompositeType(tag: DW_TAG_array_type,`,
        `flags: DIFlagBitField`,
        `!DILexicalBlock(`,
        `inlinedAt: `,
    }) {
        testing.expectf(t, strings.contains(ll, part), "missing %s", part)
    }
    // Check declaration file and line on types.
    expect_di_entry(t, ll, `!DICompositeType(tag: DW_TAG_enumeration_type, name: "Color",`, "debug_vars.sm", 1)
    expect_di_entry(t, ll, `!DICompositeType(tag: DW_TAG_structure_type, name: "Node",`, "debug_vars.sm", 2)
    expect_di_entry(t, ll, `!DICompositeType(tag: DW_TAG_structure_type, name: "Bits",`, "debug_vars.sm", 3)
    expect_di_entry(t, ll, `!DICompositeType(tag: DW_TAG_structure_type, name: "Big",`, "debug_vars.sm", 4)
    // Sibling blocks each declare their variable; a deferred statement with two exits declares it once.
    testing.expect_value(t, strings.count(ll, `!DILocalVariable(name: "inner",`), 2)
    testing.expect_value(t, strings.count(ll, `!DILocalVariable(name: "deferred",`), 1)
    // LLVM uniques !DILocalVariable for 'hidden', while both hiddenCallee and its inlined copy in main emit #dbg_declare.
    testing.expect_value(t, strings.count(ll, `!DILocalVariable(name: "hidden",`), 1)
    // Verify main contains an inlined #dbg_declare for hiddenCallee's variables.
    if main_idx := strings.index(ll, "define internal void @seam.main("); main_idx >= 0 {
        main_body := ll[main_idx:]
        if end_idx := strings.index(main_body, "\n}\n"); end_idx >= 0 {
            main_body = main_body[:end_idx]
        }
        testing.expect(t, strings.contains(main_body, "#dbg_declare(ptr %s"))
    } else {
        testing.fail(t)
    }

    expect_same_as_interp(t, "debug_vars", src, "2\n13 9\n")
}

// Finds the !N metadata ID of !DIFile(filename: "<filename>", ...) in LLVM IR text.
@(private = "file")
find_di_file_id :: proc(ll, filename: string) -> (string, bool) {
    needle := fmt.tprintf(`!DIFile(filename: "%s"`, filename)
    rest   := ll
    for line in strings.split_lines_iterator(&rest) {
        if strings.contains(line, needle) {
            if eq := strings.index(line, " = "); eq > 0 {
                return line[:eq], true
            }
        }
    }
    return "", false
}

// Checks that the metadata line containing needle references the !DIFile of filename and line_no.
@(private = "file")
expect_di_entry :: proc(t: ^testing.T, ll, needle, filename: string, line_no: int, loc := #caller_location) {
    file_id, found_file := find_di_file_id(ll, filename)
    testing.expectf(t, found_file, "missing !DIFile for %s", filename, loc = loc)
    if !found_file {
        return
    }
    want_file := fmt.tprintf("file: %s, line: %d,", file_id, line_no)
    rest      := ll
    for line in strings.split_lines_iterator(&rest) {
        if strings.contains(line, needle) {
            testing.expectf(t, strings.contains(line, want_file), "expected %q in %s", want_file, line, loc = loc)
            return
        }
    }
    testing.expectf(t, false, "missing metadata line %q", needle, loc = loc)
}

// Debug info for context (including push_context and #c_call), using parameter members,
// #force_inline variables and inline records (nested, repeated, deferred, cross-file),
// and declaration file and line of types (struct, union, enum, distinct, poly struct, imported type-only module).
@(test)
debug_info_context_using_inline_and_type_locations :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    dir := make_test_dir(t, "debug_full")
    defer os.remove_all(dir)

    types_mod_dir, _  := os.join_path({dir, "TypesMod"}, context.temp_allocator)
    helper_mod_dir, _ := os.join_path({dir, "HelperMod"}, context.temp_allocator)
    testing.expect(t, os.make_directory_all(types_mod_dir) == nil)
    testing.expect(t, os.make_directory_all(helper_mod_dir) == nil)

    types_mod_path, _  := os.join_path({types_mod_dir, "TypesMod.sm"}, context.temp_allocator)
    helper_mod_path, _ := os.join_path({helper_mod_dir, "HelperMod.sm"}, context.temp_allocator)
    main_path, _       := os.join_path({dir, "main.sm"}, context.temp_allocator)

    // Type-only module: no procedures or globals lowered, only a struct type used by main.
    types_mod_src  := "// line 1\n// line 2\nExported :: struct {\n    Val: s64;\n}\n"
    helper_mod_src := "addOffset :: (x: s64) -> s64 #force_inline {\n    step := x + 10;\n    return step;\n}\n"
    main_src       := `#import "TypesMod";
#import "HelperMod";

#add_context Bias: s64 = 3;

Meter :: #type,distinct s64;
Choice :: union { I: s64; F: f64; }
Box :: struct ($T: Type) { Item: T; }
Vec :: struct { X: s32; Y: s32; }
PtrOuter :: struct { Tag: u8; using InPtr: *Vec; }
Big :: struct { A: s64; B: s64; C: s64; }

GlobalCtx: Context = .{ Bias = 50 };

useVal :: (using v: Vec) -> s32 { return X + Y; }
usePtr :: (using p: *Vec) -> s32 { return X + Y; }
useNested :: (using po: PtrOuter) -> s32 { return X + Y + cast(s32) Tag; }
useBigRef :: (using b: Big) -> s64 { return A + C; }

innerInl :: (a: s64) -> s64 #force_inline {
    if a > 0 {
        bump := a + 1;
        return bump;
    }
    return 0;
}

outerInl :: (using v: Vec) -> s64 #force_inline {
    first := innerInl(cast(s64) X);
    second := innerInl(cast(s64) Y);
    return first + second + context.Bias;
}

cHelper :: (cp: *Context) -> s64 #c_call {
    res: s64;
    push_context cp.* {
        res = context.Bias;
    }
    return res;
}

main :: () {
    ex := Exported.{ Val = 7 };
    m: Meter = 4;
    ch := Choice.{ I = 9 };
    bx := Box(s32).{ Item = 2 };
    v := Vec.{ X = 1, Y = 2 };
    po := PtrOuter.{ Tag = 5, InPtr = *v };
    big := Big.{ A = 10, B = 20, C = 30 };

    s1 := useVal(v) + usePtr(*v) + useNested(po);
    s2 := useBigRef(big) + outerInl(v) + addOffset(ex.Val);

    localCtx := Context.{ Bias = 11 };
    c1, c2, c3: s64;
    push_context localCtx {
        c1 = context.Bias;
    }
    push_context GlobalCtx {
        c2 = context.Bias;
    }
    push_context Context.{ Bias = 22 } {
        c3 = context.Bias;
    }
    c4 := cHelper(*localCtx);

    print("% % % % % % % % %\n", s1, s2, c1, c2, c3, c4, cast(s64) m, ch.I, bx.Item);
}
`
    testing.expect(t, os.write_entire_file(types_mod_path, transmute([]byte)types_mod_src) == nil)
    testing.expect(t, os.write_entire_file(helper_mod_path, transmute([]byte)helper_mod_src) == nil)
    testing.expect(t, os.write_entire_file(main_path, transmute([]byte)main_src) == nil)

    file := source.make_file(main_path, main_src)
    diags: diag.Diagnostics
    diag.init(&diags)
    root := parser.parse_file(file, &diags)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    checked := check.check_file(file, root, &diags, opts = {module_paths = {dir}})
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    m := lower.lower_file(file, checked)
    if err, valid := ir.verify(m); !valid {
        testing.fail_now(t, err)
    }

    // Check DWARF metadata.
    ll, ok := emit_module_text(m, &diags, Emit_Options{emit_entry_point = true, emit_debug = true, debug_format = .DWARF})
    testing.expect(t, ok)

    for part in ([?]string{
        // Declaration files and lines for types and fields.
        `!DIFile(filename: "TypesMod.sm",`,
        `!DIFile(filename: "HelperMod.sm",`,
        `!DICompositeType(tag: DW_TAG_structure_type, name: "Exported",`,
        `line: 3,`,
        `!DIDerivedType(tag: DW_TAG_member, name: "Val",`,
        `!DIDerivedType(tag: DW_TAG_typedef, name: "Meter",`,
        `!DICompositeType(tag: DW_TAG_union_type, name: "Choice",`,
        `!DICompositeType(tag: DW_TAG_structure_type, name: "Box(s32)",`,
        `!DIDerivedType(tag: DW_TAG_member, name: "Bias",`,
        // Using parameter members with offset and deref expressions.
        `!DILocalVariable(name: "X",`,
        `!DILocalVariable(name: "Y",`,
        `!DILocalVariable(name: "A",`,
        `!DILocalVariable(name: "C",`,
        `!DIExpression(DW_OP_plus_uconst, 4)`,
        `!DIExpression(DW_OP_deref, DW_OP_plus_uconst, 4)`,
        `!DIExpression(DW_OP_plus_uconst, 8, DW_OP_deref, DW_OP_plus_uconst, 4)`,
        `!DIExpression(DW_OP_deref, DW_OP_plus_uconst, 16)`,
        // Context variables (entry, push_context copy/local/global/ptr).
        `!DILocalVariable(name: "context",`,
        `#dbg_declare(ptr %ctx.addr,`,
        `#dbg_declare(ptr %dbg.g`,
        // Inlined variables and inline records (nested + cross-file).
        `!DILocalVariable(name: "bump",`,
        `!DILocalVariable(name: "first",`,
        `!DILocalVariable(name: "second",`,
        `!DILocalVariable(name: "step",`,
        `inlinedAt: `,
    }) {
        testing.expectf(t, strings.contains(ll, part), "missing %s", part)
    }

    // Verify exact declaration file and line on every type and field (including type-only imported module and #add_context).
    expect_di_entry(t, ll, `!DICompositeType(tag: DW_TAG_structure_type, name: "Exported",`, "TypesMod.sm", 3)
    expect_di_entry(t, ll, `!DIDerivedType(tag: DW_TAG_member, name: "Val",`, "TypesMod.sm", 4)
    expect_di_entry(t, ll, `!DIDerivedType(tag: DW_TAG_member, name: "Bias",`, "main.sm", 4)
    expect_di_entry(t, ll, `!DIDerivedType(tag: DW_TAG_typedef, name: "Meter",`, "main.sm", 6)
    expect_di_entry(t, ll, `!DICompositeType(tag: DW_TAG_union_type, name: "Choice",`, "main.sm", 7)
    expect_di_entry(t, ll, `!DICompositeType(tag: DW_TAG_structure_type, name: "Box(s32)",`, "main.sm", 8)
    expect_di_entry(t, ll, `!DILocalVariable(name: "step",`, "HelperMod.sm", 2)

    // Interpreter oracle.
    expected := "14 65 11 50 22 11 4 9 2\n"
    interp_diags: diag.Diagnostics
    diag.init(&interp_diags)
    interp_out := strings.builder_make()
    if !interp.run_main(m, &interp_diags, strings.to_writer(&interp_out)) {
        testing.fail_now(t, diag.to_string(&interp_diags))
    }
    testing.expect_value(t, strings.to_string(interp_out), expected)

    // Native build and run (CodeView on Windows, DWARF on Linux) in debug and release modes.
    if _, _, clang_err := find_clang("", context.temp_allocator); clang_err == "" {
        ext := ODIN_OS == .Windows ? ".exe" : ""
        for release in ([?]bool{false, true}) {
            mode        := release ? "rel" : "dbg"
            exe_path, _ := os.join_path({dir, fmt.tprintf("debug_full_%s%s", mode, ext)}, context.temp_allocator)
            bdiags: diag.Diagnostics
            diag.init(&bdiags)
            err_msg, bok := build_module(m, &bdiags, Build_Options{output_path = exe_path, release = release})
            if !bok {
                testing.fail_now(t, bdiags.error_count > 0 ? diag.to_string(&bdiags) : err_msg)
            }
            state, stdout, stderr, exec_err := os.process_exec({command = {exe_path}}, context.temp_allocator)
            if exec_err != nil || state.exit_code != 0 {
                testing.fail_now(t, fmt.tprintf("run failed (%d): %s", state.exit_code, string(stderr)))
            }
            actual, _ := strings.replace_all(string(stdout), "\r\n", "\n", context.temp_allocator)
            testing.expect_value(t, actual, expected)
        }
    }
}
