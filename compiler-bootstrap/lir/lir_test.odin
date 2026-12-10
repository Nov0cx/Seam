package lir

import "core:strings"
import "core:testing"

import "seam:compiler-bootstrap/types"

// A module with a C function and a Seam procedure that loops, calls it and returns two parts.
@(private = "file")
build_module :: proc() -> (m: ^Module, p: ^Proc, callee: Proc_Ref) {
    m = make_module(nil)
    c_sig := add_sig(m, {conv = .C, params = {{type = I8, attrs = {.Zeroext}}, {type = PTR, attrs = {.Byval}, mem_size = 24, mem_align = 8}}, results = {I32}, variadic = true})
    _, callee = add_proc(m, "puts", c_sig, .Foreign)
    seam_sig := add_sig(m, {conv = .Seam, params = {{type = PTR, attrs = {.Noalias}}, {type = I64}, {type = PTR, attrs = {.Context}}}, results = {I64, F64}})
    p, _ = add_proc(m, "seam.f", seam_sig, .Internal)
    make_body(m, p)
    s    := add_slot(p, 24, 8, "tmp")
    loop := add_block(p)
    done := add_block(p)
    emit(m, p, 0, {op = .Fill, args = {s}, size = 24, align = 8})
    emit(m, p, 0, {op = .Br, then_block = loop})
    addr := emit(m, p, loop, {op = .Ptr_Add, type = PTR, args = {s, param(1)}, scale = 8, offset = 4})
    x    := emit(m, p, loop, {op = .Load, type = I32, args = {addr}, align = 4})
    r    := emit(m, p, loop, {op = .Call, sig = c_sig, args = {callee, Const_Int{1}, s, Const_Float{0.5}}})
    c    := emit(m, p, loop, {op = .Cmp, cmp = .Lt_S, type = I32, args = {r, x}})
    emit(m, p, loop, {op = .Br_If, args = {c}, then_block = loop, else_block = done, weight = .Unlikely})
    w := emit(m, p, done, {op = .Sext, from = I32, type = I64, args = {x}})
    emit(m, p, done, {op = .Ret, args = {w, Const_Float{1}}})
    return
}

@(test)
print_module :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    m, _, _ := build_module()
    err, ok := verify(m)
    testing.expectf(t, ok, "verify: %s", err)
    expected := `foreign proc puts(r0: i8 zeroext, r1: ptr byval(24, 8), ...) -> i32 c

proc seam.f(r0: ptr noalias, r1: i64, r2: ptr context) -> i64, f64
    slot s0: size 24 align 8 ; tmp
b0:
    fill s0, 24 align 8
    br b1
b1:
    r3 = ptr_add s0, r1 * 8 + 4
    r4 = load i32 r3 align 4
    r5 = call @puts(1, s0, 0.5) (i8 zeroext, ptr byval(24, 8), ...) -> i32 c
    r6 = cmp lt_s i32 r5, r4
    br_if r6, b1, b2 unlikely
b2:
    r7 = sext i32 to i64 r4
    ret r7, 1
`
    text     := to_string(m)
    testing.expectf(t, text == expected, "got:\n%s", text)
}

@(private = "file")
expect_error :: proc(t: ^testing.T, m: ^Module, substr: string, loc := #caller_location) {
    err, ok := verify(m)
    testing.expectf(t, !ok, "verify passes, expected %q", substr, loc = loc)
    testing.expectf(t, strings.contains(err, substr), "expected %q in:\n%s", substr, err, loc = loc)
}

// The last instruction of block b.
@(private = "file")
last :: proc(p: ^Proc, b: int) -> ^Instr {
    return &p.blocks[b].instrs[len(p.blocks[b].instrs) - 1]
}

@(test)
verify_errors :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    {
        // A use in a block that the definition does not dominate.
        m, p, _ := build_module()
        last(p, 0)^ = {op = .Br_If, args = {Const_Int{1}}, then_block = 1, else_block = 2}
        expect_error(t, m, "the definition of r4 does not dominate the use")
    }
    {
        // Too few arguments; a variadic call can have more.
        m, p, _ := build_module()
        call    := &p.blocks[1].instrs[2]
        call.args = call.args[:2]
        expect_error(t, m, "1 arguments for 2 parameters")
    }
    {
        m, p, _ := build_module()
        p.blocks[1].instrs[2].args[1] = Const_Float{1}
        expect_error(t, m, "operand 1 is not of type")
    }
    {
        m, p, _ := build_module()
        last(p, 1).then_block = 0
        expect_error(t, m, "branch to b0")
    }
    {
        m, p, _ := build_module()
        last(p, 2).args = last(p, 2).args[:1]
        expect_error(t, m, "1 values for 2 results")
    }
    {
        // A guaranteed tail call must be followed by a Ret of its results.
        m, p, _ := build_module()
        pop(&p.blocks[2].instrs)
        r := emit(m, p, 2, {op = .Call, sig = p.sig, flags = {.Must_Tail}, args = {Proc_Ref(1), param(0), Const_Int{2}, param(2)}})
        emit(m, p, 2, {op = .Ret, args = {r, Const_Float{1}}})
        expect_error(t, m, "does not return its results")
        last(p, 2).args[1] = r + 1
        err, ok := verify(m)
        testing.expectf(t, ok, "verify: %s", err)
    }
    {
        // A call of a procedure with another signature.
        m, p, callee := build_module()
        p.blocks[1].instrs[2].sig = m.procs[1].sig
        p.blocks[1].instrs[2].args = {callee, param(0), Const_Int{1}, param(2)}
        expect_error(t, m, "the signature is not the signature of puts")
    }
}

@(test)
debug_vars_and_inline_scopes :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    table: types.Table
    types.init(&table)
    void_fn := types.proc_type(&table, nil, nil)
    one_arg := types.proc_type(&table, {types.t_s64}, nil)

    m, p, _ := build_module()
    p.debug_type = void_fn
    inl := add_inline_scope(p, 0, {}, Inline_Info{name = "helper", type = one_arg})
    s   := add_slot(p, 8, 8, "x")
    p.slots[s].var = {type = types.t_s64, name = "x", scope = inl, arg = 1}
    steps := []Addr_Step{{offset = 8, deref = true}, {offset = 4, deref = false}}
    append(&p.debug_vars, Debug_Var{var = {type = types.t_s32, name = "Y", scope = inl, deref = true}, slot = s, steps = steps})
    err, ok := verify(m)
    testing.expectf(t, ok, "verify: %s", err)
    text := to_string(m)
    testing.expect(t, strings.contains(text, "var Y = s1 deref +8 deref +4"), text)

    // Invalid parameter index for inline scope.
    p.slots[s].var.arg = 2
    expect_error(t, m, "invalid parameter number 2")
    p.slots[s].var.arg = 1

    // Out-of-range Debug_Var slot.
    p.debug_vars[0].slot = Slot(99)
    expect_error(t, m, "base slot s99 out of range")
    p.debug_vars[0].slot = s

    // Invalid inline callee reference.
    add_inline_scope(p, 0, {}, Inline_Info{callee = Proc_Ref(0), has_callee = true, type = void_fn})
    expect_error(t, m, "invalid callee 0")
}
