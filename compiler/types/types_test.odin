package types

import "core:testing"

@(test)
struct_layout :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    table: Table
    init(&table)

    empty := new_struct(&table, "Empty")
    set_fields(empty, {})
    testing.expect_value(t, empty.size, 0)
    testing.expect_value(t, empty.align, 1)
    testing.expect_value(t, array_of(&table, empty, 4).size, 0)
    testing.expect_value(t, t_void.size, 0)

    // A zero-size field adds no bytes.
    s      := new_struct(&table, "S")
    fields := []Field{{name = "a", type = t_u8}, {name = "e", type = empty}, {name = "b", type = t_u8}}
    set_fields(s, fields)
    testing.expect_value(t, s.size, 2)
    testing.expect_value(t, s.fields[2].offset, 1)

    // Padding before a field and at the end.
    p := new_struct(&table, "P")
    set_fields(p, []Field{{name = "a", type = t_u8}, {name = "b", type = t_s32}, {name = "c", type = t_u8}})
    testing.expect_value(t, p.fields[1].offset, 4)
    testing.expect_value(t, p.size, 12)
    testing.expect_value(t, p.align, 4)

    // Union layout: all fields at offset 0, size rounded up to max alignment.
    u_empty := new_union(&table, "Empty_Union")
    set_union_fields(u_empty, {})
    testing.expect_value(t, u_empty.size, 0)
    testing.expect_value(t, u_empty.align, 1)

    u        := new_union(&table, "U")
    u_fields := []Field{{name = "a", type = t_u64}, {name = "b", type = array_of(&table, t_u8, 9)}}
    set_union_fields(u, u_fields)
    testing.expect_value(t, u.fields[0].offset, 0)
    testing.expect_value(t, u.fields[1].offset, 0)
    testing.expect_value(t, u.align, 8)
    testing.expect_value(t, u.size, 16)
}

@(test)
pointer_conversions :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    table: Table
    init(&table)

    p := pointer_to(&table, t_s32)
    v := pointer_to(&table, t_void)
    testing.expect(t, can_convert_implicit(p, v))
    testing.expect(t, !can_convert_implicit(v, p))
    testing.expect(t, !can_convert_implicit(p, pointer_to(&table, t_u32)))
}
