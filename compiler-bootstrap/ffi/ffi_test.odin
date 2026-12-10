package ffi

import "core:c/libc"
import "core:testing"

// A float argument and result, and a variadic call with an integer and a double.
@(test)
call_c_functions :: proc(t: ^testing.T) {
    cif: Cif
    args := [1]^Type{&type_double}
    testing.expect_value(t, prep_cif(&cif, DEFAULT_ABI, 1, &type_double, raw_data(args[:])), Status.OK)
    x := 2.25
    r: f64
    avalues := [1]rawptr{&x}
    sqrt: proc "c"(x: f64) -> f64 = libc.sqrt
    call(&cif, rawptr(sqrt), &r, raw_data(avalues[:]))
    testing.expect_value(t, r, 1.5)

    buf: [32]u8
    fmt_str: cstring = "%d %.1f"
    vtypes := [5]^Type{&type_pointer, &type_uint64, &type_pointer, &type_sint32, &type_double}
    testing.expect_value(t, prep_cif_var(&cif, DEFAULT_ABI, 3, 5, &type_sint32, raw_data(vtypes[:])), Status.OK)
    p    := raw_data(buf[:])
    n    := u64(len(buf))
    i    := i32(42)
    d    := 0.5
    vals := [5]rawptr{&p, &n, &fmt_str, &i, &d}
    ret: i64
    call(&cif, rawptr(libc.snprintf), &ret, raw_data(vals[:]))
    testing.expect_value(t, i32(ret), 6)
    testing.expect_value(t, string(cstring(p)), "42 0.5")
}
