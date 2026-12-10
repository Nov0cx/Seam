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

// Bitfield layouts where the MSVC and System V rules differ. The expected bit offsets and sizes
// are clang's (-fdump-record-layouts-simple) for x86_64-pc-windows-msvc and x86_64-unknown-linux-gnu.
@(test)
bitfield_layout :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)
    table: Table
    init(&table)

    Case :: struct {
        fields:     []Field,
        msvc, sysv: [3]int, // bit offsets of the fields
        msvc_size:  int,
        sysv_size:  int,
    }
    cases := []Case{
        // A: u8 a : 3; u32 b : 20; u8 c;
        {{{type = t_u8, bit_size = 3}, {type = t_u32, bit_size = 20}, {type = t_u8}}, {0, 32, 64}, {0, 3, 24}, 12, 4},
        // B: u16 a : 4; u32 b : 30; u16 c : 12;
        {{{type = t_u16, bit_size = 4}, {type = t_u32, bit_size = 30}, {type = t_u16, bit_size = 12}}, {0, 32, 64}, {0, 32, 64}, 12, 12},
        // C: u32 a : 31; u32 b : 2; u8 c : 7;
        {{{type = t_u32, bit_size = 31}, {type = t_u32, bit_size = 2}, {type = t_u8, bit_size = 7}}, {0, 32, 64}, {0, 32, 40}, 12, 8},
        // D: u8 a; u64 b : 40; u16 c : 9;
        {{{type = t_u8}, {type = t_u64, bit_size = 40}, {type = t_u16, bit_size = 9}}, {0, 64, 128}, {0, 8, 48}, 24, 8},
        // E: s32 a : 5; s16 b : 9; u8 c : 1;
        {{{type = t_s32, bit_size = 5}, {type = t_s16, bit_size = 9}, {type = t_u8, bit_size = 1}}, {0, 32, 48}, {0, 5, 14}, 8, 4},
    }
    for c, i in cases {
        for rules in Bitfield_Rules {
            s      := new_struct(&table, "S")
            fields := make([]Field, len(c.fields))
            copy(fields, c.fields)
            set_fields(s, fields, rules)
            want      := rules == .Msvc ? c.msvc : c.sysv
            want_size := rules == .Msvc ? c.msvc_size : c.sysv_size
            for f, k in s.fields {
                testing.expectf(t, f.offset * 8 + f.bit_offset == want[k], "case %d %v field %d: bit %d, want %d", i, rules, k, f.offset * 8 + f.bit_offset, want[k])
                if f.bit_size > 0 {
                    // The storage unit is aligned and holds all bits of the field.
                    testing.expectf(t, f.offset % f.type.align == 0 && f.bit_offset + f.bit_size <= f.type.size * 8, "case %d %v field %d: unit", i, rules, k)
                }
            }
            testing.expectf(t, s.size == want_size, "case %d %v: size %d, want %d", i, rules, s.size, want_size)
        }
    }
}
