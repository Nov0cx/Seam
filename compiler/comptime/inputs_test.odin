package comptime

import "core:strings"
import "core:testing"
import "core:time"

import "seam:compiler/check"
import "seam:compiler/source"

@(test)
trace_and_profile_formatting :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    file    := source.make_file("main.sm", "X :: #run f();\n", context.temp_allocator)
    records := []Run_Record{
        {
            file        = file,
            span        = {5, 13},
            reason      = .Constant,
            duration    = 1500 * time.Microsecond,
            peak_memory = 2048,
            inputs      = {
                {kind = .Read_File, key = "cfg.txt", found = true, count = 42},
                {kind = .Get_Env, key = "MODE", value = "dev", found = true},
            },
            cacheable   = true,
            ok          = true,
        },
        {
            file          = file,
            span          = {0, 14},
            reason        = .Build_Metaprogram,
            duration      = 5 * time.Millisecond,
            peak_memory   = 2 * 1024 * 1024,
            foreign_calls = {"cos"},
            cacheable     = false,
            ok            = true,
        },
    }

    tb := strings.builder_make(context.temp_allocator)
    write_trace_run(strings.to_writer(&tb), records)
    trace := strings.to_string(tb)
    testing.expect(t, strings.contains(trace, "main.sm:1:6  constant"))
    testing.expect(t, strings.contains(trace, `input: compilerReadFile("cfg.txt") (42 bytes)`))
    testing.expect(t, strings.contains(trace, `input: compilerGetEnv("MODE") = "dev"`))
    testing.expect(t, strings.contains(trace, "untracked #foreign: cos (not cacheable)"))

    pb := strings.builder_make(context.temp_allocator)
    write_profile_run(strings.to_writer(&pb), records)
    prof := strings.to_string(pb)
    testing.expect(t, strings.contains(prof, "2.0 KiB"))
    testing.expect(t, strings.contains(prof, "2.0 MiB"))
    testing.expect(t, strings.contains(prof, "(peak)"))
}
