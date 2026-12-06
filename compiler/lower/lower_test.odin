package lower

import "core:fmt"
import "core:testing"

import "seam:compiler/check"
import "seam:compiler/diag"
import "seam:compiler/ir"
import "seam:compiler/parser"
import "seam:compiler/source"

// The IR text of the tests does not show the Memory module.
@(private = "file")
NO_MEMORY :: check.Options{no_memory_module = true}

@(private = "file")
expect_ir :: proc(t: ^testing.T, text: string, expected: string, loc := #caller_location) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags), loc)
    }
    m := lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err, loc)
    }
    testing.expect_value(t, ir.to_string(m), expected, loc)
}

// The step tests the end before the increment, so 0..=255 on u8 ends.
@(test)
range_inclusive_ends_at_type_max :: proc(t: ^testing.T) {
    expect_ir(t, `f :: (n: u8) { for i: 0..=n  g(i); }
g :: (x: u8) {}
`, `global g0 __seam_default_context: Context

proc f(r0: u8, r1: context *Context)
    slot s0: u8 ; n
    slot s1: u8 ; i
    slot s2: u8
b0:
    store u8 s0, r0
    r2 = load u8 s0
    store u8 s2, r2
    store u8 s1, 0
    br b1
b1:
    r3 = load u8 s1
    r4 = load u8 s2
    r5 = cmp le_u u8 r3, r4
    br_if r5, b2, b4
b2:
    r6 = load u8 s1
    call @g, r6, r1
    br b3
b3:
    r7 = load u8 s1
    r8 = load u8 s2
    r9 = cmp eq u8 r7, r8
    br_if r9, b4, b5
b4:
    ret
b5:
    r10 = add u8 r7, 1
    store u8 s1, r10
    br b1

proc g(r0: u8, r1: context *Context)
    slot s0: u8 ; x
b0:
    store u8 s0, r0
    ret
`)
}

@(test)
range_reverse :: proc(t: ^testing.T) {
    expect_ir(
        t,
        `f :: (a: s32, b: s32) {
    for < i: a..<b  g(i);
    for < a..=b  g(it);
}
g :: (x: s32) {}
`,
        `global g0 __seam_default_context: Context

proc f(r0: s32, r1: s32, r2: context *Context)
    slot s0: s32 ; a
    slot s1: s32 ; b
    slot s2: s32 ; i
    slot s3: s32
    slot s4: s32 ; it
    slot s5: s32
b0:
    store s32 s0, r0
    store s32 s1, r1
    r3 = load s32 s0
    r4 = load s32 s1
    store s32 s3, r3
    store s32 s2, r4
    br b1
b1:
    r5 = load s32 s2
    r6 = load s32 s3
    r7 = cmp gt_s s32 r5, r6
    br_if r7, b3, b4
b2:
    r9 = load s32 s2
    call @g, r9, r2
    br b1
b3:
    r8 = sub s32 r5, 1
    store s32 s2, r8
    br b2
b4:
    r10 = load s32 s0
    r11 = load s32 s1
    store s32 s5, r10
    store s32 s4, r11
    br b5
b5:
    r12 = load s32 s4
    r13 = load s32 s5
    r14 = cmp ge_s s32 r12, r13
    br_if r14, b6, b8
b6:
    r15 = load s32 s4
    call @g, r15, r2
    br b7
b7:
    r16 = load s32 s4
    r17 = load s32 s5
    r18 = cmp eq s32 r16, r17
    br_if r18, b8, b9
b8:
    ret
b9:
    r19 = sub s32 r16, 1
    store s32 s4, r19
    br b5

proc g(r0: s32, r1: context *Context)
    slot s0: s32 ; x
b0:
    store s32 s0, r0
    ret
`,
    )
}

@(test)
for_each_array_and_slice :: proc(t: ^testing.T) {
    expect_ir(
        t,
        `f :: (a: [2] s32, s: [] u8) {
    for * a  it.* = 1;
    for < x, i: s {
        if x == 0 break;
        g(i);
    }
}
g :: (i: s64) {}
`,
        `global g0 __seam_default_context: Context

proc f(r0: [2] s32, r1: [] u8, r2: context *Context)
    slot s0: [2] s32 ; a
    slot s1: [] u8 ; s
    slot s2: s64
    slot s3: s64 ; itIndex
    slot s4: *s32 ; it
    slot s5: s64
    slot s6: s64 ; i
    slot s7: u8 ; x
b0:
    store [2] s32 s0, r0
    store [] u8 s1, r1
    store s64 s2, 2
    store s64 s3, 0
    br b1
b1:
    r3 = load s64 s3
    r4 = load s64 s2
    r5 = cmp lt_s s64 r3, r4
    br_if r5, b2, b3
b2:
    r6 = index_addr s32 s0, r3
    store *s32 s4, r6
    r7 = load *s32 s4
    store s32 r7, 1
    br b4
b3:
    r10 = load [] u8 s1
    r11 = extract *u8 r10, 0
    r12 = extract s64 r10, 1
    store s64 s5, r12
    store s64 s6, r12
    br b5
b4:
    r8 = load s64 s3
    r9 = add s64 r8, 1
    store s64 s3, r9
    br b1
b5:
    r13 = load s64 s6
    r14 = cmp gt_s s64 r13, 0
    br_if r14, b6, b7
b6:
    r15 = sub s64 r13, 1
    store s64 s6, r15
    r16 = index_addr u8 r11, r15
    r17 = load u8 r16
    store u8 s7, r17
    r18 = load u8 s7
    r19 = cmp eq u8 r18, 0
    br_if r19, b8, b9
b7:
    ret
b8:
    br b7
b9:
    r20 = load s64 s6
    call @g, r20, r2
    br b5

proc g(r0: s64, r1: context *Context)
    slot s0: s64 ; i
b0:
    store s64 s0, r0
    ret
`,
    )
}

// Scope end, break and return run the deferred statements; the return value is computed first.
@(test)
defer_order :: proc(t: ^testing.T) {
    expect_ir(t, `f :: () -> s64 {
    x := 1;
    defer x = 2;
    {
        defer g(1);
        defer g(2);
    }
    for 0..<3 {
        defer g(3);
        if it == 1 break;
    }
    return x;
}
g :: (i: s64) {}
`, `global g0 __seam_default_context: Context

proc f(r0: context *Context) -> s64
    slot s0: s64 ; x
    slot s1: s64 ; it
    slot s2: s64
b0:
    store s64 s0, 1
    call @g, 2, r0
    call @g, 1, r0
    store s64 s2, 3
    store s64 s1, 0
    br b1
b1:
    r1 = load s64 s1
    r2 = load s64 s2
    r3 = cmp lt_s s64 r1, r2
    br_if r3, b2, b4
b2:
    r4 = load s64 s1
    r5 = cmp eq s64 r4, 1
    br_if r5, b5, b6
b3:
    r6 = load s64 s1
    r7 = add s64 r6, 1
    store s64 s1, r7
    br b1
b4:
    r8 = load s64 s0
    store s64 s0, 2
    ret r8
b5:
    call @g, 3, r0
    br b4
b6:
    call @g, 3, r0
    br b3

proc g(r0: s64, r1: context *Context)
    slot s0: s64 ; i
b0:
    store s64 s0, r0
    ret
`)
}

@(test)
short_circuit_and_ifx :: proc(t: ^testing.T) {
    expect_ir(
        t,
        `f :: (a: bool, b: bool, n: s64) -> s64 {
    if a && b || !a  return ifx n > 0 then n else -n;
    return 0;
}
`,
        `global g0 __seam_default_context: Context

proc f(r0: bool, r1: bool, r2: s64, r3: context *Context) -> s64
    slot s0: bool ; a
    slot s1: bool ; b
    slot s2: s64 ; n
    slot s3: bool
    slot s4: bool
    slot s5: s64
b0:
    store bool s0, r0
    store bool s1, r1
    store s64 s2, r2
    r4 = load bool s0
    store bool s4, r4
    br_if r4, b1, b2
b1:
    r5 = load bool s1
    store bool s4, r5
    br b2
b2:
    r6 = load bool s4
    store bool s3, r6
    br_if r6, b4, b3
b3:
    r7 = load bool s0
    r8 = not bool r7
    store bool s3, r8
    br b4
b4:
    r9 = load bool s3
    br_if r9, b5, b6
b5:
    r10 = load s64 s2
    r11 = cmp gt_s s64 r10, 0
    br_if r11, b7, b8
b6:
    ret 0
b7:
    r12 = load s64 s2
    store s64 s5, r12
    br b9
b8:
    r13 = load s64 s2
    r14 = neg s64 r13
    store s64 s5, r14
    br b9
b9:
    r15 = load s64 s5
    ret r15
`,
    )
}

// Default arguments, tuple results, a parallel assignment and return of a call.
@(test)
calls_and_multiple_results :: proc(t: ^testing.T) {
    expect_ir(
        t,
        `two :: (x: s32, k: s64 = 5) -> s32, s64 { return x, k; }
f :: () -> s64, s64 {
    a, b := two(1);
    c: s64;
    a, c = two(2, 3);
    b, c = c, b;
    return two(a);
}
`,
        `global g0 __seam_default_context: Context

proc two(r0: s32, r1: s64, r2: context *Context) -> s32, s64
    slot s0: s32 ; x
    slot s1: s64 ; k
b0:
    store s32 s0, r0
    store s64 s1, r1
    r3 = load s32 s0
    r4 = load s64 s1
    ret r3, r4

proc f(r0: context *Context) -> s64, s64
    slot s0: s32 ; a
    slot s1: s64 ; b
    slot s2: s64 ; c
b0:
    r1 = call (s32, s64) @two, 1, 5, r0
    r2 = extract s32 r1, 0
    store s32 s0, r2
    r3 = extract s64 r1, 1
    store s64 s1, r3
    store s64 s2, zero
    r4 = call (s32, s64) @two, 2, 3, r0
    r5 = extract s32 r4, 0
    r6 = extract s64 r4, 1
    store s32 s0, r5
    store s64 s2, r6
    r7 = load s64 s2
    r8 = load s64 s1
    store s64 s1, r7
    store s64 s2, r8
    r9 = load s32 s0
    r10 = call (s32, s64) @two, r9, 5, r0
    r11 = extract s32 r10, 0
    r12 = sext s64 r11
    r13 = extract s64 r10, 1
    ret r12, r13
`,
    )
}

@(test)
conversions_and_operators :: proc(t: ^testing.T) {
    expect_ir(
        t,
        `f :: (a: s8, b: u16, x: f32, p: *s32, u: u32, s: u32) {
    w: s64 = a;
    v: u32 = b;
    d: f64 = x;
    i := cast(s32) x;
    q := p + a;
    q -= 1;
    r := u / s;
    t := u >> a;
    lt := u < s;
    vp: *void = p;
}
`,
        `global g0 __seam_default_context: Context

proc f(r0: s8, r1: u16, r2: f32, r3: *s32, r4: u32, r5: u32, r6: context *Context)
    slot s0: s8 ; a
    slot s1: u16 ; b
    slot s2: f32 ; x
    slot s3: *s32 ; p
    slot s4: u32 ; u
    slot s5: u32 ; s
    slot s6: s64 ; w
    slot s7: u32 ; v
    slot s8: f64 ; d
    slot s9: s32 ; i
    slot s10: *s32 ; q
    slot s11: u32 ; r
    slot s12: u32 ; t
    slot s13: bool ; lt
    slot s14: *void ; vp
b0:
    store s8 s0, r0
    store u16 s1, r1
    store f32 s2, r2
    store *s32 s3, r3
    store u32 s4, r4
    store u32 s5, r5
    r7 = load s8 s0
    r8 = sext s64 r7
    store s64 s6, r8
    r9 = load u16 s1
    r10 = zext u32 r9
    store u32 s7, r10
    r11 = load f32 s2
    r12 = f_ext f64 r11
    store f64 s8, r12
    r13 = load f32 s2
    r14 = f_to_s s32 r13
    store s32 s9, r14
    r15 = load *s32 s3
    r16 = load s8 s0
    r17 = sext s64 r16
    r18 = index_addr s32 r15, r17
    store *s32 s10, r18
    r19 = load *s32 s10
    r20 = index_addr s32 r19, -1
    store *s32 s10, r20
    r21 = load u32 s4
    r22 = load u32 s5
    r23 = div_u u32 r21, r22
    store u32 s11, r23
    r24 = load u32 s4
    r25 = load s8 s0
    shift_check s8 r25, 32
    r26 = zext u32 r25
    r27 = shr_u u32 r24, r26
    store u32 s12, r27
    r28 = load u32 s4
    r29 = load u32 s5
    r30 = cmp lt_u u32 r28, r29
    store bool s13, r30
    r31 = load *s32 s3
    r32 = ptr_cast *void r31
    store *void s14, r32
    ret
`,
    )
}

// A call result is copied to a slot at the root of a field and index chain.
@(test)
strings_structs_and_names :: proc(t: ^testing.T) {
    expect_ir(
        t,
        `S :: struct { A: u8; B: [3] s16; }
E :: enum u8 { A; B; }
G: S;
H := "hi";
f :: (s: string, e: E) -> u8 {
    g :: () -> s64 { return 1; }
    n := s.Count + H.Count + mk().B.Count;
    arr: [2] s16 = .[1, 2];
    k := mk().B[1];
    G.B[2] = arr[1];
    print("% %!", e, e < .B);
    return s[n];
}
mk :: () -> S { g :: () {} return .{A = 1}; }
`,
        `global g0 G: S
global g1 H: string = str0
global g2 __seam_default_context: Context
string str0 = "hi"
string str1 = " "
string str2 = "!"

proc f(r0: string, r1: E, r2: context *Context) -> u8
    slot s0: string ; s
    slot s1: E ; e
    slot s2: s64 ; n
    slot s3: S
    slot s4: [2] s16 ; arr
    slot s5: s16 ; k
    slot s6: S
b0:
    store string s0, r0
    store E s1, r1
    r3 = load string s0
    r4 = extract s64 r3, 1
    r5 = load string g1
    r6 = extract s64 r5, 1
    r7 = add s64 r4, r6
    r8 = call S @mk, r2
    store S s3, r8
    r9 = field_addr [3] s16 s3, 1
    r10 = load [3] s16 r9
    r11 = add s64 r7, 3
    store s64 s2, r11
    store [2] s16 s4, zero
    r12 = index_addr s16 s4, 0
    store s16 r12, 1
    r13 = index_addr s16 s4, 1
    store s16 r13, 2
    r14 = call S @mk, r2
    store S s6, r14
    r15 = field_addr [3] s16 s6, 1
    r16 = index_addr s16 r15, 1
    r17 = load s16 r16
    store s16 s5, r17
    r18 = index_addr s16 s4, 1
    r19 = load s16 r18
    r20 = field_addr [3] s16 g0, 1
    r21 = index_addr s16 r20, 2
    store s16 r21, r19
    r22 = load E s1
    r23 = load E s1
    r24 = cmp lt_u E r23, 1
    print E r22
    print string str1
    print bool r24
    print string str2
    r25 = load s64 s2
    r26 = load string s0
    r27 = extract *u8 r26, 0
    r28 = extract s64 r26, 1
    bounds_check s64 r25, r28
    r29 = index_addr u8 r27, r25
    r30 = load u8 r29
    ret r30

proc mk(r0: context *Context) -> S
    slot s0: S
b0:
    store S s0, zero
    r1 = field_addr u8 s0, 0
    store u8 r1, 1
    r2 = load S s0
    ret r2

proc g(r0: context *Context) -> s64
b0:
    ret 1

proc g.1(r0: context *Context)
b0:
    ret
`,
    )
}

// Lowered edge cases checked by the IR verifier: unreachable merge block,
// array .data decay, same-size int cast and shift, procedure values.
@(test)
verifier_edge_cases :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    text := `f :: (c: bool, x: s32, p: *[2] s32) -> s32 {
    a: [2] s32 = .[1, 2];
    q: *s32 = a.Data;
    r: *s32 = p.*.Data;
    u: u32 = cast(u32) x;
    u >>= x;
    fn := id;
    if fn != null {
        if c {
            return fn(q.* + r.*);
        } else {
            return cast(s32) u;
        }
    }
    return 0;
}
id :: (v: s32) -> s32 { return v; }
`
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    m := lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err)
    }
}

@(test)
print_escaped_percent :: proc(t: ^testing.T) {
    expect_ir(t, `f :: (a: s64, b: s64) {
    print("100\% %% \\%", a, b, 3);
}
`, `global g0 __seam_default_context: Context
string str0 = "100% "
string str1 = " \\"

proc f(r0: s64, r1: s64, r2: context *Context)
    slot s0: s64 ; a
    slot s1: s64 ; b
b0:
    store s64 s0, r0
    store s64 s1, r1
    r3 = load s64 s0
    r4 = load s64 s1
    print string str0
    print s64 r3
    print s64 r4
    print string str1
    print s64 3
    ret
`)
}

@(test)
force_inline_and_recursion :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    text := `add :: (a: s64, b: s64) -> s64 #force_inline { return a + b; }
mul :: (a: s64, b: s64) -> s64 { return a * b; }
fact :: (n: s64) -> s64 #force_inline {
    if n <= 1  return 1;
    return n * fact(n - 1);
}
useInline :: (x: s64) -> s64 {
    return add(x, 1) + #force_inline mul(x, 2);
}
useNormal :: (x: s64) -> s64 {
    fn := add;
    return fn(x, 1) + mul(x, 2);
}
useRec :: (n: s64) -> s64 {
    return fact(n);
}
`
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    m := lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err)
    }

    find_proc   :: proc(m: ^ir.Module, name: string) -> ^ir.Proc {
        for p in m.procs {
            if p.name == name {
                return p
            }
        }
        return nil
    }
    count_calls :: proc(p: ^ir.Proc) -> int {
        n := 0
        for b in p.blocks {
            for instr in b.instrs {
                if instr.op == .Call {
                    n += 1
                }
            }
        }
        return n
    }

    // Both add (#force_inline proc) and #force_inline mul(...) inline cleanly: 0 calls.
    testing.expect_value(t, count_calls(find_proc(m, "useInline")), 0)
    // Indirect call through proc pointer + non-inlined mul: 2 calls.
    testing.expect_value(t, count_calls(find_proc(m, "useNormal")), 2)
    // Recursive fact inlines once into use_rec, and the recursive step stays a normal call: 1 call.
    testing.expect_value(t, count_calls(find_proc(m, "useRec")), 1)
    testing.expect_value(t, count_calls(find_proc(m, "fact")), 1)
}

@(test)
branch_weights_and_cold_propagation :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    text := `reportFatal :: (code: s64) #cold {
    print("fatal %\n", code);
}

testHints :: (ok: bool, err: bool, x: s64) -> s64 {
    if #likely ok {
        x += 1;
    }
    if #unlikely err {
        x += 2;
    }
    if err {
        reportFatal(1);
    }
    if ok {
        x += 3;
    } else {
        reportFatal(2);
    }
    // Early return before cold call: branch does not always call cold.
    if err {
        if ok  return x;
        reportFatal(3);
    }
    if x == {
        case #likely 1;   return 10;
        case #unlikely 2; return 20;
        case 3;           reportFatal(4); return 30;
        case;             return 0;
    }
}
`
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    m := lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err)
    }

    var_weights := make([dynamic]ir.Branch_Weight, context.temp_allocator)
    found_cold  := false
    for p in m.procs {
        if p.name == "reportFatal" {
            found_cold = p.cold
        }
        if p.name == "testHints" {
            testing.expect(t, !p.cold)
            for b in p.blocks {
                for instr in b.instrs {
                    if instr.op == .Br_If {
                        append(&var_weights, instr.weight)
                    }
                }
            }
        }
    }
    testing.expect(t, found_cold)
    // Order of br_if in test_hints:
    // 0: if #likely ok         -> .Likely
    // 1: if #unlikely err      -> .Unlikely
    // 2: if err report_fatal   -> .Unlikely (cold call propagation)
    // 3: if ok ... else fatal  -> .Likely   (cold call in else)
    // 4: if err { if ok ret; fatal } -> .None (early return before cold call)
    // 5: inner if ok return x  -> .None
    // 6: case #likely 1        -> .Likely
    // 7: case #unlikely 2      -> .Unlikely
    // 8: case 3; report_fatal  -> .Unlikely (cold call propagation)
    expected := [?]ir.Branch_Weight{.Likely, .Unlikely, .Unlikely, .Likely, .None, .None, .Likely, .Unlikely, .Unlikely}
    testing.expect_value(t, len(var_weights), len(expected))
    if len(var_weights) == len(expected) {
        for w, i in expected {
            testing.expect_value(t, var_weights[i], w)
        }
    }
}

// Polymorphic instance caching and stable IR names (independent of call order or named arg order).
@(test)
generics_instance_cache_and_stable_names :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    text := `Pair :: struct ($A: Type, $B: Type) {
    A: A;
    B: B;
}

id :: (x: $T) -> T {
    return x;
}

makePair :: (a: $A, b: $B) -> Pair(A, B) {
    return Pair(A, B).{ A = a, B = b };
}

first :: (xs: [] $T) -> T {
    return xs[0];
}

zeroOf :: ($T: Type) -> T {
    v: T;
    return v;
}

main :: () {
    _ = id(1);
    _ = id(cast(int) 2);
    _ = id(cast(s64) 3);
    _ = id(cast(s32) 4);
    p1 := makePair(10, 2.5);
    p2 := makePair(b = 3.5, a = 20);
    _ = p1;
    _ = p2;
    arr: [2] s32 = .[1, 2];
    _ = first(arr[0..<2]);
    _ = zeroOf(s32);
    _ = zeroOf(s32);
}
`
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    m := lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err)
    }

    // Exactly 1 instance per distinct type argument tuple, with stable IR and debug names.
    expected_names := [?]struct {
        ir_name:  string,
        dbg_name: string,
        n_params: int,
    }{
        {"main", "", 0},
        {"id$s64", "id(s64)", 1},
        {"id$s32", "id(s32)", 1},
        {"makePair$s64$f32", "makePair(s64, f32)", 2},
        {"first$s32", "first(s32)", 1},
        {"zeroOf$s32", "zeroOf(s32)", 0},
    }
    testing.expect_value(t, len(m.procs), len(expected_names))
    if len(m.procs) == len(expected_names) {
        for exp, i in expected_names {
            testing.expect_value(t, m.procs[i].name, exp.ir_name)
            testing.expect_value(t, m.procs[i].debug_name, exp.dbg_name)
            testing.expect_value(t, len(m.procs[i].type.params), exp.n_params)
        }
    }
}

// Overloads and operators get IR names from their parameter types, independent of the declaration order.
// A conversion from an overload trial that fails must not stay in the checked results.
@(test)
overload_names_and_trials :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    decls := [2]string{
        "f :: (x: s64) -> s64 { return x; }\nf :: (x: string) -> s64 { return 1; }\nf :: (x: $T, y: T) -> s64 { return 2; }\n",
        "f :: (x: $T, y: T) -> s64 { return 2; }\nf :: (x: string) -> s64 { return 1; }\nf :: (x: s64) -> s64 { return x; }\n",
    }
    for d in decls {
        text := fmt.tprintf(`%s
V :: struct {{ X: s64; }}
operator + :: (a: V, b: V) -> V {{ return .{{a.X + b.X}}; }}
operator - :: (a: V) -> V {{ return .{{-a.X}}; }}
A :: struct {{ X: s64; }}
B :: struct {{ X: s32; }}
g :: (p: A, q: string) -> s32 {{ return 0; }}
g :: (p: B, q: s64) -> s32 {{ return p.X; }}
main :: () {{
    _ = f(1) + f("a") + f(1, 2);
    v := V.{{1}} + -V.{{2}};
    y: s32 = 5;
    _ = g(.{{y}}, 1);
}}
`, d)
        file := source.make_file("test.sm", text)
        diags: diag.Diagnostics
        diag.init(&diags)
        root    := parser.parse_file(file, &diags)
        checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
        if diags.error_count > 0 {
            testing.fail_now(t, diag.to_string(&diags))
        }
        m := lower_file(file, checked)
        if err, ok := ir.verify(m); !ok {
            testing.fail_now(t, err)
        }
        names := make(map[string]string)
        for p in m.procs {
            names[p.name] = p.debug_name
        }
        for name in ([?]string{"f$s64", "f$string", "operatorAdd$V$V", "operatorSub$V", "g$A$string", "g$B$s64", "main"}) {
            testing.expectf(t, name in names, "missing IR procedure %s", name)
        }
        poly_name := d[9] == '$' ? "f.0$s64" : "f.2$s64"
        testing.expectf(t, poly_name in names, "missing IR procedure %s", poly_name)
        testing.expect_value(t, names["operatorAdd$V$V"], "operator +(V, V)")
    }
}

// A '#cold' operator procedure makes the branch that calls it unlikely, as a '#cold' call does.
@(test)
cold_operator_calls :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    text := `V :: struct { X: s64; }
G :: struct { X: s64; }
operator + :: (a: V, b: V) -> V #cold { return a; }
operator += :: (a: *G, b: s64) #cold { a.X += b; }
operator []= :: (g: *G, i: s64, v: s64) #cold { g.X = v; }
operator - :: (a: V, b: V) -> V { return a; }

testOps :: (ok: bool, v: V, g: *G) -> V {
    r := v;
    if ok {
        r = v + v;
    }
    if ok {
        g.* += 1;
    }
    if ok {
        g.*[0] = 1;
    }
    if ok {
        r = v - v;
    }
    return r;
}
`
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    m := lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err)
    }
    weights := make([dynamic]ir.Branch_Weight)
    for p in m.procs {
        if p.name != "testOps" {
            continue
        }
        for b in p.blocks {
            for instr in b.instrs {
                if instr.op == .Br_If {
                    append(&weights, instr.weight)
                }
            }
        }
    }
    expected := [?]ir.Branch_Weight{.Unlikely, .Unlikely, .Unlikely, .None}
    testing.expect_value(t, len(weights), len(expected))
    if len(weights) == len(expected) {
        for w, i in expected {
            testing.expect_value(t, weights[i], w)
        }
    }
}

// lower_run lowers only what the #run reaches, and reports a body that is not checked yet.
@(test)
lower_run_reachable_only :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    Record :: struct {
        calls:   int,
        missing: [dynamic]string,
        procs:   [dynamic]string,
    }
    eval :: proc(s: ^check.Session, run: ^check.Run_Info, diags: ^diag.Diagnostics, user_data: rawptr) -> check.Run_Outcome {
        rec := (^Record)(user_data)
        rec.calls += 1
        r := lower_run(run.file, check.session_output(s), run)
        if r.missing != nil {
            append(&rec.missing, "missing")
            return {missing = r.missing}
        }
        for p in r.m.procs {
            append(&rec.procs, p.name)
        }
        run.value = i128(1)
        return {ok = true}
    }

    file := source.make_file("test.sm", `
X :: #run f();
f :: () -> s64 { return g(); }
g :: () -> s64 { return 2; }
h :: () -> s64 { return 3; }
main :: () { print("% %\n", X, h()); }
`)
    diags: diag.Diagnostics
    diag.init(&diags)
    root := parser.parse_file(file, &diags)
    rec: Record
    checked := check.check_file(file, root, &diags, context.allocator, check.Options{run_eval = eval, run_user_data = &rec, no_memory_module = true})
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    _ = checked
    // The bodies of f and then g are not checked at the first two calls; the third runs.
    testing.expect_value(t, rec.calls, 3)
    testing.expect_value(t, len(rec.missing), 2)
    testing.expect_value(t, fmt.tprint(rec.procs[:]), `["__run_body", "__run", "f", "g"]`)
}

// x := f() and x := T.{...} build in the slot of x only when the address of x is not taken.
@(test)
in_place_decl_needs_local_address :: proc(t: ^testing.T) {
    expect_ir(t, `Big :: struct { A: s64; B: s64; C: s64; }
mk :: () -> Big { return .{}; }
f :: () -> *Big {
    a := mk();
    b := Big.{a.A, 1, 2};
    return *b;
}
`, `global g0 __seam_default_context: Context

proc mk(r0: context *Context, r1: result Big) -> Big
b0:
    store Big r1, zero
    ret

proc f(r0: context *Context) -> *Big
    slot s0: Big ; a
    slot s1: Big
    slot s2: Big ; b
b0:
    call void @mk, r0, s0
    store Big s1, zero
    r1 = field_addr s64 s1, 0
    r2 = field_addr s64 s0, 0
    r3 = load s64 r2
    store s64 r1, r3
    r4 = field_addr s64 s1, 1
    store s64 r4, 1
    r5 = field_addr s64 s1, 2
    store s64 r5, 2
    r6 = load Big s1
    store Big s2, r6
    ret s2
`)
}

// Debug info of variables: a deferred statement is lowered at each exit and keeps one scope, and a
// by-reference parameter that is only read moves from its slot to ref_params.
@(test)
variable_scopes_and_ref_params :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    text := `Big :: struct { A: s64; B: s64; C: s64; }
f :: (read: Big, written: Big, ok: bool) -> s64 {
    defer {
        x := read.A;
        written.A = x;
    }
    if ok  return 1;
    return 2;
}
`
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    m := lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err)
    }
    p := m.procs[0]
    testing.expect_value(t, len(p.scopes), 1)
    testing.expect_value(t, len(p.ref_params), 1)
    if len(p.ref_params) == 1 {
        testing.expect_value(t, p.ref_params[0].info.name, "read")
        testing.expect_value(t, p.ref_params[0].index, 0)
    }
    vars := make(map[string]ir.Slot_Info)
    for s in p.slots {
        if s.is_var {
            testing.expectf(t, !(s.name in vars), "two slots for %s", s.name)
            vars[s.name] = s
        }
    }
    testing.expect_value(t, len(vars), 3)
    testing.expect_value(t, vars["written"].arg, 2)
    testing.expect_value(t, vars["ok"].arg, 3)
    testing.expect_value(t, vars["x"].arg, 0)
    testing.expect_value(t, vars["x"].scope, ir.Scope_Id(1))
}

// Debug info for 'context', 'push_context', and members brought in by 'using' parameters
// (including nested pointer 'using' and read-only by-reference 'using' parameters).
@(test)
debug_vars_context_and_using :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    text := `Inner :: struct { X: s32; Y: s32; }
PtrOuter :: struct { Tag: u8; using InPtr: *Inner; }
Big :: struct { A: s64; B: s64; C: s64; }

usePtr :: (using po: PtrOuter) -> s32 {
    return X + Y;
}

useRef :: (using big: Big) -> s64 {
    return A + C;
}

cPush :: (cp: *Context) #c_call {
    push_context cp.* {
        _ = context.ThreadIndex;
    }
}
`
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    m := lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err)
    }

    find_proc :: proc(m: ^ir.Module, name: string) -> ^ir.Proc {
        for p in m.procs {
            if p.name == name {
                return p
            }
        }
        return nil
    }

    // usePtr: context, Tag, InPtr, X (offset 8 -> deref -> 0), Y (offset 8 -> deref -> 4).
    p_ptr := find_proc(m, "usePtr")
    testing.expect(t, p_ptr != nil)
    ptr_vars := make(map[string]ir.Debug_Var)
    for dv in p_ptr.debug_vars {
        ptr_vars[dv.info.name] = dv
    }
    testing.expect(t, "context" in ptr_vars)
    testing.expect(t, "Tag" in ptr_vars)
    testing.expect(t, "InPtr" in ptr_vars)
    testing.expect(t, "X" in ptr_vars)
    testing.expect(t, "Y" in ptr_vars)
    if y, ok := ptr_vars["Y"]; ok {
        testing.expect_value(t, len(y.steps), 2)
        if len(y.steps) == 2 {
            testing.expect_value(t, y.steps[0], ir.Addr_Step{offset = 8, deref = true})
            testing.expect_value(t, y.steps[1], ir.Addr_Step{offset = 4, deref = false})
        }
    }

    // useRef: read-only by-ref 'big' moves to ref_params; A, B, C base becomes Reg(0).
    p_ref := find_proc(m, "useRef")
    testing.expect(t, p_ref != nil)
    testing.expect_value(t, len(p_ref.ref_params), 1)
    ref_vars := make(map[string]ir.Debug_Var)
    for dv in p_ref.debug_vars {
        ref_vars[dv.info.name] = dv
    }
    if c_var, ok := ref_vars["C"]; ok {
        testing.expect_value(t, c_var.base, ir.Value(ir.Reg(0)))
        testing.expect_value(t, c_var.deref, false)
        testing.expect_value(t, len(c_var.steps), 1)
        if len(c_var.steps) == 1 {
            testing.expect_value(t, c_var.steps[0], ir.Addr_Step{offset = 16, deref = false})
        }
    }

    // cPush: #c_call has no context at scope 0, only inside push_context scope 1.
    p_c := find_proc(m, "cPush")
    testing.expect(t, p_c != nil)
    testing.expect_value(t, len(p_c.debug_vars), 1)
    if len(p_c.debug_vars) == 1 {
        testing.expect_value(t, p_c.debug_vars[0].info.name, "context")
        testing.expect_value(t, p_c.debug_vars[0].info.scope, ir.Scope_Id(1))
    }
}

// A #force_inline body records inline scopes and variables in the caller; a deferred #force_inline
// call lowered at two exits reuses one inline scope and one set of variables.
@(test)
debug_info_force_inline_scopes_and_vars :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    text := `cleanup :: (a: s64) -> s64 #force_inline {
    b := a + 1;
    return b;
}

leave :: (ok: bool) -> s64 {
    defer {
        _ = cleanup(1);
    }
    if ok  return cleanup(2);
    return cleanup(3);
}
`
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = NO_MEMORY)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags))
    }
    m := lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err)
    }

    var_leave: ^ir.Proc
    for p in m.procs {
        if p.name == "leave" {
            var_leave = p
            break
        }
    }
    testing.expect(t, var_leave != nil)

    inline_scopes := 0
    for s in var_leave.scopes {
        if s.inlined != nil {
            inline_scopes += 1
            testing.expect_value(t, s.inlined.name, "cleanup")
        }
    }
    // 1 for the deferred call (reused across both returns), plus 2 for cleanup(2) and cleanup(3).
    testing.expect_value(t, inline_scopes, 3)

    a_count, b_count := 0, 0
    for s in var_leave.slots {
        if !s.is_var {
            continue
        }
        if s.name == "a" {
            a_count += 1
            testing.expect_value(t, s.arg, 1)
            testing.expect(t, s.scope > 0)
        } else if s.name == "b" {
            b_count += 1
            testing.expect_value(t, s.arg, 0)
            testing.expect(t, s.scope > 0)
        }
    }
    testing.expect_value(t, a_count, 3)
    testing.expect_value(t, b_count, 3)
}
