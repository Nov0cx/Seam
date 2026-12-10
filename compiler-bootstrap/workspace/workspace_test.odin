package workspace

import vmem "core:mem/virtual"
import "core:os"
import "core:testing"

import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"

@(test)
workspace_records_declared_inputs :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    arena: vmem.Arena
    testing.expect(t, vmem.arena_init_growing(&arena) == nil)
    defer vmem.arena_destroy(&arena)
    alloc := vmem.arena_allocator(&arena)

    os.set_env("SEAM_WS_TEST_VAR", "ok")
    defer os.unset_env("SEAM_WS_TEST_VAR")

    src  := `#import "Compiler";

#run {
    opts := getBuildOptions();
    v, found := compilerGetEnv("SEAM_WS_TEST_VAR");
    if !found || v != "ok" || opts.CompileTimeCommandLine.Count != 1  compilerReport("unexpected input");
}

main :: () {}
`
    file := source.make_file("ws_test.sm", src, alloc)
    h: Host
    init(&h, {cli_args = {"flag"}, write = false}, alloc)
    defer destroy(&h)

    def := add_default(&h, file)
    run_until(&h, def, .Checked)
    complete_all(&h)

    diags: diag.Diagnostics
    diag.init(&diags, alloc)
    write_diagnostics(&h, &diags)
    testing.expect_value(t, diags.error_count, 0)
    testing.expect_value(t, len(h.state.records), 1)
    testing.expect_value(t, len(h.state.records[0].inputs), 2)
    testing.expect_value(t, h.state.records[0].inputs[0].kind, .Command_Line)
    testing.expect_value(t, h.state.records[0].inputs[1].kind, .Get_Env)
}
