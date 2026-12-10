package suite

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Runs the repository tests/run/*.sm and tests/error/*.sm suite.
@(test)
repository_test_suite :: proc(t: ^testing.T) {
    out := strings.builder_make()
    defer strings.builder_destroy(&out)

    summary := run_suite(Options{dir = "tests", require_golden = true}, strings.to_writer(&out))
    defer destroy_summary(&summary)

    testing.expect(t, summary.run_total > 0)
    testing.expect(t, summary.error_total > 0)
    if len(summary.failures) > 0 {
        testing.fail_now(t, strings.to_string(out))
    }
    testing.expect_value(t, summary.run_passed, summary.run_total)
    testing.expect_value(t, summary.error_passed, summary.error_total)
}

// When clang is missing, the LLVM half is skipped with a message rather than failing.
@(test)
missing_clang_skips_llvm_half :: proc(t: ^testing.T) {
    out := strings.builder_make()
    defer strings.builder_destroy(&out)

    summary := run_suite(Options{
        dir        = "tests",
        clang_path = "nonexistent_clang_binary_seam_suite_test",
    }, strings.to_writer(&out))
    defer destroy_summary(&summary)

    text := strings.to_string(out)
    testing.expect(t, summary.llvm_skipped)
    testing.expect(t, strings.contains(text, "skipping LLVM"))
    if len(summary.failures) > 0 {
        testing.fail_now(t, text)
    }
    testing.expect_value(t, summary.run_passed, summary.run_total)
    testing.expect_value(t, summary.error_passed, summary.error_total)
}

// Parsing of /* expected ... */ blocks and '// error: line N' annotations, plus failure detection.
@(test)
annotations_and_failure_detection :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    exp, err1 := extract_expected_output("main :: () {}\n/* expected\nhello\r\n42\r\n*/\n")
    testing.expect_value(t, err1, "")
    testing.expect_value(t, exp, "hello\n42\n")

    empty_exp, err_empty := extract_expected_output("main :: () {}\n/* expected\n*/\n")
    testing.expect_value(t, err_empty, "")
    testing.expect_value(t, empty_exp, "")

    _, err_missing := extract_expected_output("main :: () {}\n")
    testing.expect(t, err_missing != "")

    errs, err2 := parse_expected_errors("// error: line 3\n// error: line 7: cannot convert\n")
    testing.expect_value(t, err2, "")
    testing.expect_value(t, len(errs), 2)
    testing.expect_value(t, errs[0].line, 3)
    testing.expect_value(t, errs[0].substr, "")
    testing.expect_value(t, errs[1].line, 7)
    testing.expect_value(t, errs[1].substr, "cannot convert")

    _, err_bad := parse_expected_errors("// error: bad\n")
    testing.expect(t, err_bad != "")

    // Verify runner reports mismatches on synthetic temp test files.
    tmp, tmp_err := os.temp_directory(context.temp_allocator)
    if tmp_err != nil {
        testing.fail_now(t, "cannot get temp directory")
    }
    dir, _ := os.join_path({tmp, fmt.tprintf("seam-suite-neg-%d", os.get_pid())}, context.temp_allocator)
    os.remove_all(dir)
    defer os.remove_all(dir)

    run_dir, _ := os.join_path({dir, "run"}, context.temp_allocator)
    err_dir, _ := os.join_path({dir, "error"}, context.temp_allocator)
    os.make_directory_all(run_dir)
    os.make_directory_all(err_dir)

    bad_run, _ := os.join_path({run_dir, "wrong_output.sm"}, context.temp_allocator)
    if werr := os.write_entire_file(bad_run, transmute([]byte)string("#import \"Core\";\nmain :: () { print(\"actual\\n\"); }\n/* expected\ndifferent\n*/\n")); werr != nil {
        testing.fail_now(t, "cannot write temp run test")
    }

    bad_err, _ := os.join_path({err_dir, "wrong_line.sm"}, context.temp_allocator)
    if werr := os.write_entire_file(bad_err, transmute([]byte)string("// error: line 99\nx: u8 : 300;\n")); werr != nil {
        testing.fail_now(t, "cannot write temp error test")
    }

    out := strings.builder_make()
    s   := run_suite(Options{dir = dir, clang_path = "nonexistent_clang_binary_seam_suite_test"}, strings.to_writer(&out))
    defer destroy_summary(&s)

    testing.expect_value(t, s.run_total, 1)
    testing.expect_value(t, s.run_passed, 0)
    testing.expect_value(t, s.error_total, 1)
    testing.expect_value(t, s.error_passed, 0)
    testing.expect_value(t, len(s.failures), 2)
}

@(test)
golden_error_files :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    tmp, tmp_err := os.temp_directory(context.temp_allocator)
    if tmp_err != nil {
        testing.fail_now(t, "cannot get temp directory")
    }
    dir, _ := os.join_path({tmp, fmt.tprintf("seam-suite-golden-%d", os.get_pid())}, context.temp_allocator)
    os.remove_all(dir)
    defer os.remove_all(dir)

    err_dir, _ := os.join_path({dir, "error"}, context.temp_allocator)
    os.make_directory_all(err_dir)

    sm_path, _ := os.join_path({err_dir, "bad.sm"}, context.temp_allocator)
    g_path     := golden_path_for(sm_path, context.temp_allocator)
    if werr := os.write_entire_file(sm_path, transmute([]byte)string("x: u8 : 300;\n")); werr != nil {
        testing.fail_now(t, "cannot write temp error test")
    }

    // 1. Missing golden file fails when require_golden is set.
    {
        out := strings.builder_make()
        defer strings.builder_destroy(&out)
        s := run_suite(Options{dir = dir, clang_path = "nonexistent_clang", require_golden = true}, strings.to_writer(&out))
        defer destroy_summary(&s)
        testing.expect_value(t, s.error_total, 1)
        testing.expect_value(t, s.error_passed, 0)
    }

    // 2. -update-golden writes the normalized golden file and passes.
    {
        out := strings.builder_make()
        defer strings.builder_destroy(&out)
        s := run_suite(Options{dir = dir, clang_path = "nonexistent_clang", update_golden = true}, strings.to_writer(&out))
        defer destroy_summary(&s)
        testing.expect_value(t, s.error_passed, 1)
        testing.expect(t, os.exists(g_path))
        bytes, rerr := os.read_entire_file_from_path(g_path, context.temp_allocator)
        testing.expect_value(t, rerr, nil)
        testing.expect(t, strings.has_prefix(string(bytes), "bad.sm:1:9: error: "))
    }

    // 3. Matching golden file passes with require_golden.
    {
        out := strings.builder_make()
        defer strings.builder_destroy(&out)
        s := run_suite(Options{dir = dir, clang_path = "nonexistent_clang", require_golden = true}, strings.to_writer(&out))
        defer destroy_summary(&s)
        testing.expect_value(t, s.error_passed, 1)
        testing.expect_value(t, len(s.failures), 0)
    }

    // 4. Stale golden file fails with a mismatch message.
    if werr := os.write_entire_file(g_path, transmute([]byte)string("stale golden output\n")); werr != nil {
        testing.fail_now(t, "cannot overwrite golden file")
    }
    out4 := strings.builder_make()
    defer strings.builder_destroy(&out4)
    s4 := run_suite(Options{dir = dir, clang_path = "nonexistent_clang", require_golden = true}, strings.to_writer(&out4))
    defer destroy_summary(&s4)
    testing.expect_value(t, s4.error_passed, 0)
    testing.expect_value(t, len(s4.failures), 1)
    if len(s4.failures) == 1 {
        testing.expect(t, strings.contains(s4.failures[0].message, "does not match golden file"))
    }
}
