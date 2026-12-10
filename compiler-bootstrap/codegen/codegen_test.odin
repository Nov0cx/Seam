package codegen

import "core:strings"
import "core:testing"

import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/lir"
import "seam:compiler-bootstrap/lower"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"

// The Lowered IR text of the procedure seam.<name> of a program. The module must verify.
@(private = "file")
proc_text :: proc(t: ^testing.T, text, name: string, opts := Options{checks = true}, loc := #caller_location) -> string {
    file := source.make_file("test.sm", text)
    diags: diag.Diagnostics
    diag.init(&diags)
    root    := parser.parse_file(file, &diags)
    checked := check.check_file(file, root, &diags, opts = check.Options{no_memory_module = true})
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags), loc)
    }
    m := lower.lower_file(file, checked)
    if err, ok := ir.verify(m); !ok {
        testing.fail_now(t, err, loc)
    }
    lm, ok := lower_module(m, &diags, opts)
    if !ok {
        testing.fail_now(t, diag.to_string(&diags), loc)
    }
    if err, valid := lir.verify(lm); !valid {
        testing.fail_now(t, err, loc)
    }
    all   := lir.to_string(lm)
    start := strings.index(all, strings.concatenate({"proc seam.", name, "("}))
    if start < 0 {
        testing.fail_now(t, "no such procedure", loc)
    }
    end := strings.index(all[start:], "\n\n")
    return end < 0 ? all[start:] : all[start:][:end + 1]
}

@(private = "file")
expect_proc :: proc(t: ^testing.T, text, name, expected: string, opts := Options{checks = true}, loc := #caller_location) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    testing.expect_value(t, proc_text(t, text, name, opts, loc), expected, loc)
}

// Field addresses are byte offsets: a string count at 8, a struct field after the storage unit of
// bitfields, a bitfield in its unit, and a tuple element after a smaller one. The bitfield layout is
// the same for MSVC and System V.
@(test)
field_offsets :: proc(t: ^testing.T) {
    src :: `B :: struct #c_layout { F: u32 #bits 3; G: u32 #bits 5; C: s64; }
pair :: () -> s8, s64 { return 1, 2; }
f :: (s: string, b: *B) -> s64 {
    b.G = 1;
    x, y := pair();
    return s.Count + b.C + y;
}
`
    expect_proc(
        t,
        src,
        "f",
        `proc seam.f(r0: i64, r1: i64, r2: ptr, r3: ptr context) -> i64
    slot s0: size 16 align 8 var s arg 1
    slot s1: size 8 align 8 var b arg 2
    slot s2: size 1 align 1 var x
    slot s3: size 8 align 8 var y
    slot s4: size 16 align 8 ; r0
    slot s5: size 16 align 8 ; r10
    slot s6: size 16 align 8 ; r13
b0:
    store i64 s4, r0 align 8
    r4 = ptr_add s4 + 8
    store i64 r4, r1 align 8
    br b1
b1:
    copy s0, s4, 16 align 8
    store ptr s1, r2 align 8
    r5 = load ptr s1 align 8
    r6 = load i32 r5 align 4
    r7 = and i32 r6, 4294967047
    r8 = shl i32 1, 3
    r9 = and i32 r8, 248
    r10 = or i32 r7, r9
    store i32 r5, r10 align 4
    r11, r12 = call @seam.pair(r3) (ptr context) -> i8, i64
    store i8 s5, r11 align 1
    r13 = ptr_add s5 + 8
    store i64 r13, r12 align 8
    r14 = load i8 s5 align 1
    store i8 s2, r14 align 1
    r15 = ptr_add s5 + 8
    r16 = load i64 r15 align 8
    store i64 s3, r16 align 8
    copy s6, s0, 16 align 8
    r17 = ptr_add s6 + 8
    r18 = load i64 r17 align 8
    r19 = load ptr s1 align 8
    r20 = ptr_add r19 + 8
    r21 = load i64 r20 align 8
    r22 = add i64 r18, r21
    r23 = load i64 s3 align 8
    r24 = add i64 r22, r23
    ret r24
`,
    )
}

// Debug builds check bounds and shift counts; release builds do not. Division by zero traps in both,
// except for a constant divisor that is not 0.
@(test)
checks_debug_and_release :: proc(t: ^testing.T) {
    src :: `f :: (a: []s64, i: s64, n: s64) -> s64 {
    return a[i] + (n << i) / i + n / 2 + n / -1;
}
`
    expect_proc(
        t,
        src,
        "f",
        `proc seam.f(r0: i64, r1: i64, r2: i64, r3: i64, r4: ptr context) -> i64
    slot s0: size 16 align 8 var a arg 1
    slot s1: size 8 align 8 var i arg 2
    slot s2: size 8 align 8 var n arg 3
    slot s3: size 16 align 8 ; r0
    slot s4: size 16 align 8 ; r5
b0:
    store i64 s3, r0 align 8
    r5 = ptr_add s3 + 8
    store i64 r5, r1 align 8
    br b1
b1:
    copy s0, s3, 16 align 8
    store i64 s1, r2 align 8
    store i64 s2, r3 align 8
    r6 = load i64 s1 align 8
    copy s4, s0, 16 align 8
    r7 = load ptr s4 align 8
    r8 = ptr_add s4 + 8
    r9 = load i64 r8 align 8
    r10 = cmp lt_s i64 r6, 0
    r11 = cmp ge_s i64 r6, r9
    r12 = or i8 r10, r11
    br_if r12, b2, b3 unlikely
b2:
    call @__seam_trap_bounds(g0, 2, 12, r6, r9) (ptr, i64, i64, i64, i64) c
    unreachable
b3:
    r13 = ptr_add r7, r6 * 8
    r14 = load i64 r13 align 8
    r15 = load i64 s2 align 8
    r16 = load i64 s1 align 8
    r17 = cmp ge_u i64 r16, 64
    br_if r17, b4, b5 unlikely
b4:
    call @__seam_trap_shift_s64(g0, 2, 20, r16, 64) (ptr, i64, i64, i64, i64) c
    unreachable
b5:
    r18 = and i64 r16, 63
    r19 = shl i64 r15, r18
    r20 = load i64 s1 align 8
    r21 = cmp eq i64 r20, 0
    br_if r21, b6, b7 unlikely
b6:
    call @__seam_trap_div_zero(g0, 2, 19) (ptr, i64, i64) c
    unreachable
b7:
    r22 = cmp eq i64 r19, -9223372036854775808
    r23 = cmp eq i64 r20, -1
    r24 = and i8 r22, r23
    r25 = select i64 r24, 1, r20
    r26 = div_s i64 r19, r25
    r27 = add i64 r14, r26
    r28 = load i64 s2 align 8
    r29 = div_s i64 r28, 2
    r30 = add i64 r27, r29
    r31 = load i64 s2 align 8
    r32 = cmp eq i64 r31, -9223372036854775808
    r33 = select i64 r32, 1, -1
    r34 = div_s i64 r31, r33
    r35 = add i64 r30, r34
    ret r35
`,
    )
    expect_proc(
        t,
        src,
        "f",
        `proc seam.f(r0: i64, r1: i64, r2: i64, r3: i64, r4: ptr context) -> i64
    slot s0: size 16 align 8 var a arg 1
    slot s1: size 8 align 8 var i arg 2
    slot s2: size 8 align 8 var n arg 3
    slot s3: size 16 align 8 ; r0
    slot s4: size 16 align 8 ; r5
b0:
    store i64 s3, r0 align 8
    r5 = ptr_add s3 + 8
    store i64 r5, r1 align 8
    br b1
b1:
    copy s0, s3, 16 align 8
    store i64 s1, r2 align 8
    store i64 s2, r3 align 8
    r6 = load i64 s1 align 8
    copy s4, s0, 16 align 8
    r7 = load ptr s4 align 8
    r8 = ptr_add s4 + 8
    r9 = load i64 r8 align 8
    r10 = ptr_add r7, r6 * 8
    r11 = load i64 r10 align 8
    r12 = load i64 s2 align 8
    r13 = load i64 s1 align 8
    r14 = and i64 r13, 63
    r15 = shl i64 r12, r14
    r16 = load i64 s1 align 8
    r17 = cmp eq i64 r16, 0
    br_if r17, b2, b3 unlikely
b2:
    call @__seam_trap_div_zero(g0, 2, 19) (ptr, i64, i64) c
    unreachable
b3:
    r18 = cmp eq i64 r15, -9223372036854775808
    r19 = cmp eq i64 r16, -1
    r20 = and i8 r18, r19
    r21 = select i64 r20, 1, r16
    r22 = div_s i64 r15, r21
    r23 = add i64 r11, r22
    r24 = load i64 s2 align 8
    r25 = div_s i64 r24, 2
    r26 = add i64 r23, r25
    r27 = load i64 s2 align 8
    r28 = cmp eq i64 r27, -9223372036854775808
    r29 = select i64 r28, 1, -1
    r30 = div_s i64 r27, r29
    r31 = add i64 r26, r30
    ret r31
`,
        Options{checks = false},
    )
}

// Debug mode lowers context, push_context, using parameter members, and #force_inline scopes into LIR.
@(test)
debug_vars_and_inline_scopes :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    src :: `Vec :: struct { X: s32; Y: s32; }
PtrOuter :: struct { Tag: u8; using InPtr: *Vec; }
Big :: struct { A: s64; B: s64; C: s64; }

bump :: (a: s64) -> s64 #force_inline {
    b := a + 1;
    return b;
}

work :: (using po: PtrOuter, using big: Big, cp: *Context) -> s64 {
    res := cast(s64) Y + C + bump(A);
    push_context cp.* {
        res += cast(s64) context.ThreadIndex;
    }
    return res;
}
`
    text := proc_text(t, src, "work", Options{checks = true, debug = true})
    for part in ([?]string{
        "slot s",
        "; ctx.addr",
        "var big arg 2 deref",
        "var context = s",
        "var Y = s0 +8 deref +4",
        "var C = s",
        "deref +16",
        "var a arg 1",
        "var b",
    }) {
        testing.expectf(t, strings.contains(text, part), "missing %q in:\n%s", part, text)
    }
}
