package check

import vmem "core:mem/virtual"
import "core:strings"
import "core:testing"

import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"

@(private = "file")
explain_source :: proc(t: ^testing.T, src: string, name: string) -> (out: string, err_count: int) {
    arena: vmem.Arena
    testing.expect(t, vmem.arena_init_growing(&arena) == nil)
    defer vmem.arena_destroy(&arena)
    alloc := vmem.arena_allocator(&arena)

    file := source.make_file("main.sm", src, alloc)
    diags: diag.Diagnostics
    diag.init(&diags, alloc)
    root := parser.parse_file(file, &diags, alloc)
    testing.expect_value(t, diags.error_count, 0)

    checked := check_file(file, root, &diags, alloc, opts = {no_memory_module = true, explain_call = name})
    b       := strings.builder_make(context.temp_allocator)
    write_explanations(strings.to_writer(&b), checked.explanations[:], name)
    return strings.to_string(b), diags.error_count
}

@(test)
explain_call_overload_ranking :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    src       := `
pick :: (x: s32) -> s32 { return x; }
pick :: (x: s64) -> s64 { return x; }
pick :: (x: $T) -> T { return x; }

main :: () {
    a: s32 = 1;
    b: s64 = 2;
    c: f32 = 3.0;
    _ = pick(a);
    _ = pick(b);
    _ = pick(c);
}
`
    out, errs := explain_source(t, src, "pick")
    testing.expect_value(t, errs, 0)
    testing.expect(t, strings.contains(out, "pick(a)"))
    testing.expect(t, strings.contains(out, "pick(b)"))
    testing.expect(t, strings.contains(out, "pick(c)"))
    testing.expect(t, strings.contains(out, "concrete procedure beats polymorphic"))
    testing.expect(t, strings.contains(out, "T = f32"))
    testing.expect(t, strings.contains(out, "the only candidate that matches"))
}

@(test)
explain_call_conversion_cost_and_errors :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    src         := `
conv :: (x: f64) -> f64 { return x; }
conv :: (x: f32) -> f32 { return x; }

ambig :: (a: s64, b: f64) {}
ambig :: (a: f64, b: s64) {}

only :: (x: s32) -> s32 { return x; }

main :: () {
    v: f32 = 1.0;
    _ = conv(v);
    _ = only(1);
    ambig(1, 2);
}
`
    out_conv, _ := explain_source(t, src, "conv")
    testing.expect(t, strings.contains(out_conv, "exact match beats implicit conversion"))

    out_only, _ := explain_source(t, src, "only")
    testing.expect(t, strings.contains(out_only, "selected: the only candidate"))

    out_ambig, errs := explain_source(t, src, "ambig")
    testing.expect(t, errs > 0)
    testing.expect(t, strings.contains(out_ambig, "result: ambiguous"))

    out_missing, _ := explain_source(t, src, "doesNotExist")
    testing.expect(t, strings.contains(out_missing, "no calls of 'doesNotExist' found"))
}
