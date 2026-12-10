package main

import vmem "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/comptime"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/workspace"

@(test)
compile_time_inputs_and_trace_run :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    tmp_dir := "build/test_tooling_inputs"
    os.remove_all(tmp_dir)
    defer os.remove_all(tmp_dir)
    testing.expect(t, os.make_directory_all(tmp_dir) == nil)

    sub_dir := "build/test_tooling_inputs/assets"
    testing.expect(t, os.make_directory_all(sub_dir) == nil)
    testing.expect(t, os.write_entire_file("build/test_tooling_inputs/data.txt", transmute([]byte)string("hello seam")) == nil)
    testing.expect(t, os.write_entire_file("build/test_tooling_inputs/assets/b.txt", transmute([]byte)string("b")) == nil)
    testing.expect(t, os.write_entire_file("build/test_tooling_inputs/assets/a.txt", transmute([]byte)string("a")) == nil)

    os.set_env("SEAM_TEST_TOOLING_ENV", "enabled")
    defer os.unset_env("SEAM_TEST_TOOLING_ENV")

    src        := `#import "Compiler";

LIBC :: #system_library "libc";
c_abs :: (x: s32) -> s32 #foreign LIBC "abs";

getNumber :: () -> s64 { return 42; }

checkNonZero :: (x: s64) -> bool { return x != 0; }

genDecl :: () -> string {
    return "GENERATED :: 99;";
}

#insert #run genDecl();

CONST_VAL :: #run getNumber();

#assert checkNonZero(CONST_VAL);

globalVal := getNumber();

lerp :: (a: $T, b: T, t: f32) -> T #modify {
    if T == s64  return false, "lerp: s64 rejected";
    return true, "";
} {
    return a;
}

lerp :: (a: s64, b: s64, t: f32) -> s64 {
    return a;
}

FOREIGN_VAL :: #run c_abs(-7);

#run {
    opts := getBuildOptions();
    #assert true;
    data, ok1 := compilerReadFile("data.txt");
    _, ok2 := compilerReadFile("missing.txt");
    files, ok3 := compilerListFiles("assets");
    env, ok4 := compilerGetEnv("SEAM_TEST_TOOLING_ENV");
    _, ok5 := compilerGetEnv("SEAM_TEST_TOOLING_MISSING_9999");
    if !ok1 || data != "hello seam"  compilerReport("bad file read");
    if ok2  compilerReport("missing file should fail");
    if !ok3 || files.Count != 2 || files[0] != "a.txt" || files[1] != "b.txt"  compilerReport("bad list files");
    if !ok4 || env != "enabled"  compilerReport("bad env");
    if ok5  compilerReport("missing env should fail");
    if opts.CompileTimeCommandLine.Count != 1 || opts.CompileTimeCommandLine[0] != "release"  compilerReport("bad cli");
}

main :: () {
    _ = lerp(1, 2, 0.5);
    _ = GENERATED + globalVal + cast(s64) FOREIGN_VAL;
}
`
    entry_path := "build/test_tooling_inputs/main.sm"
    testing.expect(t, os.write_entire_file(entry_path, transmute([]byte)src) == nil)

    arena: vmem.Arena
    testing.expect(t, vmem.arena_init_growing(&arena) == nil)
    defer vmem.arena_destroy(&arena)
    alloc := vmem.arena_allocator(&arena)

    file, load_err := source.load_file(entry_path, alloc)
    testing.expect(t, load_err == nil)

    h: workspace.Host
    workspace.init(&h, {
        cli_args     = {"release"},
        write        = false,
        explain_call = "lerp",
    }, alloc)
    defer workspace.destroy(&h)

    def := workspace.add_default(&h, file)
    workspace.run_until(&h, def, .Checked)
    workspace.complete_all(&h)

    diags: diag.Diagnostics
    diag.init(&diags, alloc)
    workspace.write_diagnostics(&h, &diags)
    if diags.error_count > 0 {
        db := strings.builder_make(context.temp_allocator)
        diag.write_all(strings.to_writer(&db), &diags)
        testing.expectf(t, false, "unexpected errors:\n%s", strings.to_string(db))
    }

    // Verify -trace-run output.
    trace_b := strings.builder_make(context.temp_allocator)
    comptime.write_trace_run(strings.to_writer(&trace_b), h.state.records[:])
    trace_out := strings.to_string(trace_b)

    testing.expect(t, strings.contains(trace_out, "#insert"))
    testing.expect(t, strings.contains(trace_out, "constant"))
    testing.expect(t, strings.contains(trace_out, "#assert"))
    testing.expect(t, strings.contains(trace_out, "global initializer"))
    testing.expect(t, strings.contains(trace_out, "#modify"))
    testing.expect(t, strings.contains(trace_out, "build metaprogram"))
    testing.expect(t, strings.contains(trace_out, `input: CompileTimeCommandLine = ["release"]`))
    testing.expect(t, strings.contains(trace_out, `input: compilerReadFile("data.txt") (10 bytes)`))
    testing.expect(t, strings.contains(trace_out, `input: compilerReadFile("missing.txt") (not found)`))
    testing.expect(t, strings.contains(trace_out, `input: compilerListFiles("assets") (2 entries)`))
    testing.expect(t, strings.contains(trace_out, `input: compilerGetEnv("SEAM_TEST_TOOLING_ENV") = "enabled"`))
    testing.expect(t, strings.contains(trace_out, `input: compilerGetEnv("SEAM_TEST_TOOLING_MISSING_9999") (not set)`))
    testing.expect(t, strings.contains(trace_out, "untracked #foreign: abs (not cacheable)"))

    // Verify cacheable flag on records.
    saw_uncacheable := false
    saw_cacheable   := false
    for rec in h.state.records {
        if len(rec.foreign_calls) > 0 {
            testing.expect(t, !rec.cacheable)
            saw_uncacheable = true
        } else {
            testing.expect(t, rec.cacheable)
            saw_cacheable = true
        }
        testing.expect(t, rec.peak_memory > 0)
    }
    testing.expect(t, saw_uncacheable)
    testing.expect(t, saw_cacheable)

    // Verify -profile-run output.
    prof_b := strings.builder_make(context.temp_allocator)
    comptime.write_profile_run(strings.to_writer(&prof_b), h.state.records[:])
    prof_out := strings.to_string(prof_b)
    testing.expect(t, strings.contains(prof_out, "compile-time profile:"))
    testing.expect(t, strings.contains(prof_out, "ms"))
    testing.expect(t, strings.contains(prof_out, "total"))
    testing.expect(t, strings.contains(prof_out, "(peak)"))

    // Verify explain-call output with #modify rejection and concrete winner.
    exp_b := strings.builder_make(context.temp_allocator)
    check.write_explanations(strings.to_writer(&exp_b), def.checked.explanations[:], "lerp")
    exp_out := strings.to_string(exp_b)
    testing.expect(t, strings.contains(exp_out, "lerp(1, 2, 0.5)"))
    testing.expect(t, strings.contains(exp_out, "T = s64"))
    testing.expect(t, strings.contains(exp_out, `#modify: false, "lerp: s64 rejected"`))
    testing.expect(t, strings.contains(exp_out, "rejected by #modify"))
    testing.expect(t, strings.contains(exp_out, "selected: the only candidate that matches"))
}

@(test)
parse_tooling_cli_flags :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    arena: vmem.Arena
    testing.expect(t, vmem.arena_init_growing(&arena) == nil)
    defer vmem.arena_destroy(&arena)
    saved := context.allocator
    context.allocator = vmem.arena_allocator(&arena)
    defer context.allocator = saved

    b, ok := parse_build_args("build", {"main.sm", "-trace-run", "-profile-run", "-", "arg1"})
    testing.expect(t, ok)
    testing.expect(t, b.trace_run)
    testing.expect(t, b.profile_run)
    testing.expect_value(t, len(b.compile_time_args), 1)

    path, name, _, _, _, ok2 := parse_explain_call_args({"src/main.sm", "lerp"})
    testing.expect(t, ok2)
    testing.expect_value(t, path, "src/main.sm")
    testing.expect_value(t, name, "lerp")
}
