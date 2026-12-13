// Builds: LLVM passes and the object file in the process; clang discovery, the LLVM version pin
// check, the C runtime cache and linking with clang.
package llvm

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/llvmc"

Clang_Version :: struct {
    major: int,
    minor: int,
    patch: int,
    raw:   string,
}

Build_Timings :: struct {
    emit:     time.Duration, // building the LLVM module (and writing the .ll file for -keep-ll)
    optimize: time.Duration, // the LLVM pass pipeline
    codegen:  time.Duration, // machine code and the object file
    runtime:  time.Duration, // locating and compiling the cached C runtime
    link:     time.Duration, // clang discovery and linking
}

Build_Mode :: enum u8 {
    Executable,
    Shared_Library, // .dll on Windows, .so on Linux, .dylib on macOS
    Static_Library, // .lib on Windows, .a elsewhere
}

Sanitizer :: enum u8 {
    None,
    Thread, // -fsanitize=thread; clang supports it on Linux, not on Windows
}

Build_Options :: struct {
    output_path: string,
    mode:        Build_Mode,
    clang_path:  string, // empty searches PATH
    runtime_c:   string, // empty searches next to the compiler and in the working directory
    cache_dir:   string, // empty uses a directory inside the OS temp directory
    release:     bool,   // false: -O0 with debug info, true: -O2
    keep_ll:     bool,   // write the LLVM module as .ll text next to output_path
    sanitize:    Sanitizer,
    timings:     ^Build_Timings, // optional per-subphase timing collector
}

// Finds clang from clang_path or PATH and checks that it matches PINNED_LLVM_MAJOR.
find_clang :: proc(clang_path := "", allocator := context.allocator) -> (resolved: string, version: Clang_Version, err_msg: string) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
    candidate := clang_path != "" ? clang_path : "clang"

    state, stdout, stderr, exec_err := os.process_exec({command = {candidate, "--version"}}, context.temp_allocator)
    if exec_err != nil || state.exit_code != 0 {
        if clang_path != "" {
            return "", {}, fmt.aprintf("cannot run clang at '%s'", clang_path, allocator = allocator)
        }
        return "", {}, strings.clone("clang not found on PATH; install LLVM 23 or pass -clang <path>", allocator)
    }

    parsed, ok := parse_clang_version(string(stdout))
    if !ok {
        parsed, ok = parse_clang_version(string(stderr))
    }
    if !ok {
        return "", {}, fmt.aprintf("cannot parse clang version from '%s --version'", candidate, allocator = allocator)
    }
    if parsed.major != PINNED_LLVM_MAJOR {
        return "", {}, fmt.aprintf("expected clang version %d.x (pinned LLVM %d), found %s", PINNED_LLVM_MAJOR, PINNED_LLVM_MAJOR, parsed.raw, allocator = allocator)
    }

    parsed.raw = strings.clone(parsed.raw, allocator)
    return strings.clone(candidate, allocator), parsed, ""
}

// Parses "clang version X.Y.Z" from `clang --version` output.
parse_clang_version :: proc(output: string) -> (version: Clang_Version, ok: bool) {
    marker :: "clang version "
    idx := strings.index(output, marker)
    if idx < 0 {
        return {}, false
    }
    rest := output[idx + len(marker):]
    end  := 0
    for end < len(rest) && (rest[end] >= '0' && rest[end] <= '9' || rest[end] == '.') {
        end += 1
    }
    if end == 0 {
        return {}, false
    }
    raw   := rest[:end]
    parts := strings.split(raw, ".", context.temp_allocator)
    if len(parts) < 1 {
        return {}, false
    }
    major, maj_ok := strconv.parse_int(parts[0])
    if !maj_ok {
        return {}, false
    }
    minor := 0
    if len(parts) >= 2 {
        minor, _ = strconv.parse_int(parts[1])
    }
    patch := 0
    if len(parts) >= 3 {
        patch, _ = strconv.parse_int(parts[2])
    }
    return Clang_Version{major = major, minor = minor, patch = patch, raw = raw}, true
}

// Builds the LLVM module for m, runs the LLVM passes and writes the object file in the process,
// compiles and caches the C runtime, and links an executable or a library with clang.
// A library has no entry point and exports the #export procedures. A static library holds the
// object of m and the C runtime, but not the libraries of #library and #system_library.
// Returns an empty error string on success, or a diagnostic/build error message.
// Compiler errors on m (such as a missing or invalid main) are added to diags.
build_module :: proc(m: ^ir.Module, diags: ^diag.Diagnostics, opts: Build_Options, allocator := context.allocator) -> (err_msg: string, ok: bool) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)

    if opts.output_path == "" {
        return strings.clone("missing output path", allocator), false
    }
    timed :: proc(opts: Build_Options, field: ^time.Duration, t0: time.Tick) {
        if opts.timings != nil {
            field^ += time.tick_since(t0)
        }
    }
    timings: Build_Timings

    t0                      := time.tick_now()
    clang_exe, _, clang_err := find_clang(opts.clang_path, context.temp_allocator)
    timed(opts, &timings.link, t0)
    if clang_err != "" {
        return strings.clone(clang_err, allocator), false
    }
    defer if opts.timings != nil {
        opts.timings.emit += timings.emit
        opts.timings.optimize += timings.optimize
        opts.timings.codegen += timings.codegen
        opts.timings.runtime += timings.runtime
        opts.timings.link += timings.link
    }

    // Linux and macOS executables are position independent (PIE), as clang makes them.
    pic := ODIN_OS != .Windows
    t0 = time.tick_now()
    tm, tm_err := create_target_machine(opts.release, pic, context.temp_allocator)
    if tm_err != "" {
        return strings.clone(tm_err, allocator), false
    }
    defer llvmc.DisposeTargetMachine(tm)
    em, emit_ok := emit_module(m, diags, Emit_Options{
        emit_entry_point = opts.mode == .Executable,
        shared_library   = opts.mode == .Shared_Library,
        emit_debug       = !opts.release,
        release          = opts.release,
        sanitize_thread  = opts.sanitize == .Thread,
        discard_names    = !opts.keep_ll,
        machine          = tm,
    })
    if !emit_ok {
        return "", false
    }
    defer dispose_module(em)
    if pic {
        add_pic_flags(em, opts.mode == .Executable)
    }

    out_dir := os.dir(opts.output_path)
    if out_dir != "" && out_dir != "." {
        if mk_err := ensure_dir(out_dir); mk_err != nil {
            return fmt.aprintf("cannot create output directory '%s': %v", out_dir, mk_err, allocator = allocator), false
        }
    }
    if opts.keep_ll {
        ll_path := output_with_ext(opts.output_path, "ll", context.temp_allocator)
        msg: cstring
        if llvmc.PrintModuleToFile(em.mod, strings.clone_to_cstring(ll_path, context.temp_allocator), &msg) {
            defer llvmc.DisposeMessage(msg)
            return fmt.aprintf("cannot write '%s': %s", ll_path, msg, allocator = allocator), false
        }
    }
    timed(opts, &timings.emit, t0)

    t0 = time.tick_now()
    if msg := run_passes(em, tm, opts, allocator); msg != "" {
        return msg, false
    }
    timed(opts, &timings.optimize, t0)

    t0 = time.tick_now()
    obj_path := output_with_ext(opts.output_path, ODIN_OS == .Windows ? "obj" : "o", context.temp_allocator)
    msg: cstring
    if llvmc.TargetMachineEmitToFile(tm, em.mod, strings.clone_to_cstring(obj_path, context.temp_allocator), .Object, &msg) {
        defer llvmc.DisposeMessage(msg)
        return fmt.aprintf("cannot write '%s': %s", obj_path, msg, allocator = allocator), false
    }
    defer os.remove(obj_path)
    timed(opts, &timings.codegen, t0)

    t0 = time.tick_now()
    runtime_c, rt_err := locate_runtime_c(opts.runtime_c, context.temp_allocator)
    if rt_err != "" {
        return strings.clone(rt_err, allocator), false
    }
    shared_pic             := opts.mode == .Shared_Library && ODIN_OS != .Windows
    runtime_obj, cache_err := ensure_runtime_object(clang_exe, runtime_c, opts.cache_dir, opts.release, shared_pic, opts.sanitize, context.temp_allocator)
    timed(opts, &timings.runtime, t0)
    if cache_err != "" {
        return strings.clone(cache_err, allocator), false
    }

    t0 = time.tick_now()
    defer timed(opts, &timings.link, t0)
    if opts.mode == .Static_Library {
        if msg := make_static_library(clang_exe, opts.output_path, {obj_path, runtime_obj}, allocator); msg != "" {
            return msg, false
        }
        return "", true
    }
    cmd := make([dynamic]string, 0, 16, context.temp_allocator)
    append(&cmd, clang_exe)
    if !opts.release {
        // The linker writes the debug information (a PDB on Windows).
        append(&cmd, "-g")
    }
    if opts.sanitize == .Thread {
        append(&cmd, "-fsanitize=thread")
    }
    if opts.mode == .Shared_Library {
        append(&cmd, "-shared")
    }
    append(&cmd, obj_path, runtime_obj)
    append_library_args(&cmd, m.libraries[:])
    when ODIN_OS == .Linux {
        // LLVM math intrinsics lower to libm calls.
        append(&cmd, "-lm")
    }
    append(&cmd, "-o", opts.output_path)
    if msg := run_tool(cmd[:], allocator); msg != "" {
        return msg, false
    }
    return "", true
}

// The LLVM pass pipeline of the build: the default O0 or O2 pipeline, then the thread sanitizer.
@(private = "file")
run_passes :: proc(em: Emitted_Module, tm: llvmc.TargetMachineRef, opts: Build_Options, allocator := context.allocator) -> (err_msg: string) {
    passes: cstring = opts.release ? "default<O2>" : "default<O0>"
    if opts.sanitize == .Thread {
        passes = opts.release ? "default<O2>,tsan-module,function(tsan)" : "default<O0>,tsan-module,function(tsan)"
    }
    pbo := llvmc.CreatePassBuilderOptions()
    defer llvmc.DisposePassBuilderOptions(pbo)
    if err := llvmc.RunPasses(em.mod, passes, tm, pbo); err != nil {
        msg := llvmc.GetErrorMessage(err)
        defer llvmc.DisposeErrorMessage(msg)
        return fmt.aprintf("LLVM passes failed: %s", msg, allocator = allocator)
    }
    return ""
}

// Position independent code: "PIC Level" 2, and "PIE Level" 2 for an executable, as clang writes them.
// With them a definition of the module is local, also without dso_local.
@(private = "file")
add_pic_flags :: proc(em: Emitted_Module, pie: bool) {
    two       := llvmc.ValueAsMetadata(llvmc.ConstInt(llvmc.IntTypeInContext(em.ctx, 32), 2, false))
    pic_level := "PIC Level"
    llvmc.AddModuleFlag(em.mod, .Warning, raw_data(pic_level), len(pic_level), two)
    if pie {
        pie_level := "PIE Level"
        llvmc.AddModuleFlag(em.mod, .Warning, raw_data(pie_level), len(pie_level), two)
    }
}

// Writes a static library of the objects with llvm-lib (Windows) or llvm-ar, which is taken from
// the directory of clang_exe, else from PATH. An old file at lib_path is replaced.
make_static_library :: proc(clang_exe, lib_path: string, objects: []string, allocator := context.allocator) -> (err_msg: string) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
    tool_name    := ODIN_OS == .Windows ? "llvm-lib" : "llvm-ar"
    tool         := tool_name
    clang_dir, _ := os.split_path(clang_exe)
    if clang_dir != "" {
        tool, _ = os.join_path({clang_dir, tool_name}, context.temp_allocator)
    }
    // llvm-ar adds to an archive that exists.
    os.remove(lib_path)
    cmd := make([dynamic]string, 0, len(objects) + 3, context.temp_allocator)
    when ODIN_OS == .Windows {
        append(&cmd, tool, "/nologo", strings.concatenate({"/out:", lib_path}, context.temp_allocator))
    } else {
        append(&cmd, tool, "rcs", lib_path)
    }
    append(&cmd, ..objects)
    return run_tool(cmd[:], allocator)
}

// Runs a tool. Returns an empty string on success, else an error with the output on stderr.
@(private = "file")
run_tool :: proc(cmd: []string, allocator := context.allocator) -> (err_msg: string) {
    state, _, stderr, exec_err := os.process_exec({command = cmd}, context.temp_allocator)
    if exec_err != nil {
        return fmt.aprintf("cannot run '%s': %v", cmd[0], exec_err, allocator = allocator)
    }
    if state.exit_code != 0 {
        msg := strings.trim_space(string(stderr))
        if msg != "" {
            return fmt.aprintf("'%s' failed (exit %d):\n%s", cmd[0], state.exit_code, msg, allocator = allocator)
        }
        return fmt.aprintf("'%s' failed (exit %d)", cmd[0], state.exit_code, allocator = allocator)
    }
    return ""
}

// Link arguments for the C libraries. A file path is passed as it is.
// A system library is -l<name>: Linux drops a "lib" prefix; on Windows clang links <name>.lib,
// and "libc" and "libm" are the C runtime that clang always links. The UCRT headers define sprintf
// and other stdio procedures inline, so "libc" links legacy_stdio_definitions, which exports them.
@(private = "file")
append_library_args :: proc(cmd: ^[dynamic]string, libs: []ir.Library) {
    seen := make(map[string]bool, context.temp_allocator)
    for lib in libs {
        arg := lib.name
        if lib.system {
            name := lib.name
            when ODIN_OS == .Windows {
                if name == "libm" {
                    continue
                }
                if name == "libc" {
                    name = "legacy_stdio_definitions"
                }
            } else {
                name = strings.trim_prefix(name, "lib")
            }
            arg = strings.concatenate({"-l", name}, context.temp_allocator)
        }
        if !(arg in seen) {
            seen[arg] = true
            append(cmd, arg)
        }
    }
}

@(private = "file")
locate_runtime_c :: proc(explicit_path: string, allocator := context.allocator) -> (path: string, err_msg: string) {
    if explicit_path != "" {
        if os.exists(explicit_path) {
            return strings.clone(explicit_path, allocator), ""
        }
        return "", fmt.aprintf("runtime source not found at '%s'", explicit_path, allocator = allocator)
    }

    // runtime/seam_runtime.c in the directory of the compiler binary or in one of its parents
    // (build/seam.exe and build/linux/seam find the runtime of the repository).
    if exe_path, err := os.get_executable_path(context.temp_allocator); err == nil {
        dir := os.dir(exe_path)
        for {
            if cand, jerr := os.join_path({dir, "runtime", "seam_runtime.c"}, context.temp_allocator); jerr == nil && os.exists(cand) {
                return strings.clone(cand, allocator), ""
            }
            parent := os.dir(dir)
            if parent == dir || parent == "" || parent == "." {
                break
            }
            dir = parent
        }
    }

    // Fallback to the current working directory.
    if cand, jerr := os.join_path({"runtime", "seam_runtime.c"}, context.temp_allocator); jerr == nil && os.exists(cand) {
        return strings.clone(cand, allocator), ""
    }

    return "", strings.clone("cannot find runtime/seam_runtime.c", allocator)
}

@(private = "file")
ensure_runtime_object :: proc(clang_exe, runtime_c, cache_dir_opt: string, release, pic: bool, sanitize: Sanitizer, allocator := context.allocator) -> (obj_path: string, err_msg: string) {
    cache_dir := cache_dir_opt
    if cache_dir == "" {
        tmp, err := os.temp_directory(context.temp_allocator)
        if err != nil {
            return "", fmt.aprintf("cannot find temp directory: %v", err, allocator = allocator)
        }
        jdir, jerr := os.join_path({tmp, "seam-cache"}, context.temp_allocator)
        if jerr != nil {
            return "", strings.clone("out of memory", allocator)
        }
        cache_dir = jdir
    }

    if mk_err := ensure_dir(cache_dir); mk_err != nil {
        return "", fmt.aprintf("cannot create runtime cache directory '%s': %v", cache_dir, mk_err, allocator = allocator)
    }

    ext       := ODIN_OS == .Windows ? "obj" : "o"
    opt_tag   := release ? "O2" : "O0"
    pic_tag   := pic ? "_pic" : ""
    san_tag   := sanitize == .Thread ? "_tsan" : ""
    obj_name  := fmt.tprintf("seam_runtime_llvm%d_%s%s%s.%s", PINNED_LLVM_MAJOR, opt_tag, pic_tag, san_tag, ext)
    obj, jerr := os.join_path({cache_dir, obj_name}, context.temp_allocator)
    if jerr != nil {
        return "", strings.clone("out of memory", allocator)
    }

    // Reuse the cached object when it is at least as new as seam_runtime.c.
    src_info, src_err := os.stat(runtime_c, context.temp_allocator)
    if src_err != nil {
        return "", fmt.aprintf("cannot stat '%s': %v", runtime_c, src_err, allocator = allocator)
    }
    if obj_info, obj_err := os.stat(obj, context.temp_allocator); obj_err == nil {
        if obj_info.size > 0 && time.diff(src_info.modification_time, obj_info.modification_time) >= 0 {
            return strings.clone(obj, allocator), ""
        }
    }

    opt_flag       := release ? "-O2" : "-O0"
    tmp_name       := fmt.tprintf("seam_runtime_%d_%d.%s", os.get_pid(), time.now()._nsec, ext)
    tmp_obj, tjerr := os.join_path({cache_dir, tmp_name}, context.temp_allocator)
    if tjerr != nil {
        return "", strings.clone("out of memory", allocator)
    }
    cmd := make([dynamic]string, 0, 8, context.temp_allocator)
    append(&cmd, clang_exe, "-c", opt_flag)
    if pic {
        // Only the #export procedures leave a shared library.
        append(&cmd, "-fPIC", "-fvisibility=hidden")
    }
    if sanitize == .Thread {
        append(&cmd, "-fsanitize=thread")
    }
    append(&cmd, runtime_c, "-o", tmp_obj)
    state, _, stderr, exec_err := os.process_exec({command = cmd[:]}, context.temp_allocator)
    if exec_err != nil {
        os.remove(tmp_obj)
        return "", fmt.aprintf("failed to compile runtime with clang: %v", exec_err, allocator = allocator)
    }
    if state.exit_code != 0 {
        os.remove(tmp_obj)
        msg := strings.trim_space(string(stderr))
        if msg != "" {
            return "", fmt.aprintf("failed to compile runtime '%s':\n%s", runtime_c, msg, allocator = allocator)
        }
        return "", fmt.aprintf("failed to compile runtime '%s' (exit %d)", runtime_c, state.exit_code, allocator = allocator)
    }

    if ren_err := os.rename(tmp_obj, obj); ren_err != nil {
        // Another concurrent build may have created obj; replace stale obj or reuse fresh one.
        if obj_info, stat_err := os.stat(obj, context.temp_allocator); stat_err == nil && obj_info.size > 0 && time.diff(src_info.modification_time, obj_info.modification_time) >= 0 {
            os.remove(tmp_obj)
        } else {
            os.remove(obj)
            if ren_err2 := os.rename(tmp_obj, obj); ren_err2 != nil {
                os.remove(tmp_obj)
                return "", fmt.aprintf("cannot write cached runtime '%s': %v", obj, ren_err2, allocator = allocator)
            }
        }
    }

    return strings.clone(obj, allocator), ""
}

@(private = "file")
ensure_dir :: proc(dir: string) -> os.Error {
    if os.is_directory(dir) {
        return nil
    }
    err := os.make_directory_all(dir)
    if err == .Exist && os.is_directory(dir) {
        return nil
    }
    return err
}

// output_path with its extension of an executable or library replaced by ext.
@(private = "file")
output_with_ext :: proc(output_path, ext: string, allocator := context.allocator) -> string {
    out_ext := os.ext(output_path)
    switch out_ext {
    case ".exe", ".out", ".dll", ".so", ".dylib", ".lib", ".a":
        return fmt.aprintf("%s.%s", output_path[:len(output_path) - len(out_ext)], ext, allocator = allocator)
    }
    return fmt.aprintf("%s.%s", output_path, ext, allocator = allocator)
}
