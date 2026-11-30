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
