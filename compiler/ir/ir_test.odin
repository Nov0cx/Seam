package ir

import "core:testing"

import "seam:compiler/types"

// sum :: (n: s64) -> s64 { r: s64; for i: 0..<n  r += i; return r; }
@(test)
print_loop :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    table: types.Table
    types.init(&table)
    s64 := types.t_s64
    m: Module

    p, _  := make_proc(&m, "sum", types.proc_type(&table, {s64}, {s64}))
    n     := add_slot(p, s64, "n")
    r     := add_slot(p, s64, "r")
    i     := add_slot(p, s64, "i")
    entry := Block_Id(0)
    cond, body, done := add_block(p), add_block(p), add_block(p)

    emit(p, entry, {op = .Store, type = s64, args = {n, param(0)}})
    emit(p, entry, {op = .Store, type = s64, args = {r, Const_Int{0}}})
    emit(p, entry, {op = .Store, type = s64, args = {i, Const_Int{0}}})
    emit(p, entry, {op = .Br, then_block = cond})

    iv := emit(p, cond, {op = .Load, type = s64, args = {i}})
    nv := emit(p, cond, {op = .Load, type = s64, args = {n}})
    lt := emit(p, cond, {op = .Cmp, cmp = .Lt_S, type = s64, args = {iv, nv}})
    emit(p, cond, {op = .Br_If, args = {lt}, then_block = body, else_block = done})

    rv  := emit(p, body, {op = .Load, type = s64, args = {r}})
    iv2 := emit(p, body, {op = .Load, type = s64, args = {i}})
    sum := emit(p, body, {op = .Add, type = s64, args = {rv, iv2}})
    emit(p, body, {op = .Store, type = s64, args = {r, sum}})
    next := emit(p, body, {op = .Add, type = s64, args = {iv2, Const_Int{1}}})
    emit(p, body, {op = .Store, type = s64, args = {i, next}})
    emit(p, body, {op = .Br, then_block = cond})

    result := emit(p, done, {op = .Load, type = s64, args = {r}})
    emit(p, done, {op = .Ret, args = {result}})

    expected := `proc sum(r0: s64) -> s64
    slot s0: s64 ; n
    slot s1: s64 ; r
    slot s2: s64 ; i
b0:
    store s64 s0, r0
    store s64 s1, 0
    store s64 s2, 0
    br b1
b1:
    r1 = load s64 s2
    r2 = load s64 s0
    r3 = cmp lt_s s64 r1, r2
    br_if r3, b2, b3
b2:
    r4 = load s64 s1
    r5 = load s64 s2
    r6 = add s64 r4, r5
    store s64 s1, r6
    r7 = add s64 r5, 1
    store s64 s2, r7
    br b1
b3:
    r8 = load s64 s1
    ret r8
`
    testing.expect_value(t, to_string(&m), expected)
    testing.expect_value(t, p.reg_types[lt], types.t_bool)
}
