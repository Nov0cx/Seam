package fuzz

import "core:strings"
import "core:testing"

@(test)
generator_is_deterministic :: proc(t: ^testing.T) {
    a := generate_program(42, {allow_traps = true}, context.temp_allocator)
    b := generate_program(42, {allow_traps = true}, context.temp_allocator)
    testing.expect_value(t, a, b)
    c := generate_program(43, {allow_traps = true}, context.temp_allocator)
    testing.expect(t, a != c, "different seeds should generate different programs")
}

@(test)
differential_fuzz_batch :: proc(t: ^testing.T) {
    out := strings.builder_make(context.temp_allocator)
    s   := run_fuzz(Options{
        count = 10,
        seed  = 1,
        gen   = {allow_traps = true},
    }, strings.to_writer(&out))
    defer destroy_summary(&s)

    for f in s.failures {
        testing.expectf(t, false, "seed %d [%s]: %s", f.seed, f.kind, f.message)
    }
    testing.expect_value(t, s.passed, s.total)
}
