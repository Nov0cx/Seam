// Workspaces of the build metaprogram. A workspace is one compilation with its own build options,
// modules and output. The file given to the compiler is the default workspace; #run code makes
// more with the Compiler module. The #compiler procedures run in this package.
package workspace

import "core:fmt"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:time"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/comptime"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/interp"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/llvm"
import "seam:compiler-bootstrap/lower"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"

Host_Options :: struct {
    build:              llvm.Build_Options, // of the default workspace; clang_path, runtime_c and cache_dir are for all
    module_paths:       []string,
    library_paths:      []string,
    cli_args:           []string,         // CompileTimeCommandLine
    out_dir:            string,           // OutputPath of the workspaces that #run code makes
    write:              bool,             // false: workspaces are only checked
    out:                ^strings.Builder, // print in #run code; nil writes to the standard output
    timed:              bool,             // collect Host.timings
    no_warnings:        bool,             // -no-warnings
    warnings_as_errors: bool,             // -Werror
    expand_smi:         bool,             // expand a standalone .smi file
    explain_call:       string,           // record call resolution details for calls to this name
}

Host_Timings :: struct {
    check:   check.Timings,
    lower:   time.Duration,
    backend: time.Duration,
    llvm:    llvm.Build_Timings,
}

// All workspaces of one compiler run. Data lives in allocator until destroy.
Host :: struct {
    opts:          Host_Options,
    allocator:     mem.Allocator,
    state:         comptime.State,
    workspaces:    [dynamic]^Workspace, // workspaces[id - 1]
    sessions:      map[^check.Session]^Workspace,
    base_dir:      string, // relative paths of addBuildFile start here
    timings:       Host_Timings,
    // The .InterfaceInstance message that the last compilerWaitForMessage gave, for implementationsOf.
    last_instance: struct {
        msg:      uintptr,
        ws:       ^Workspace,
        instance: ^check.Module,
    },
}

Workspace_State :: enum u8 {
    Created,
    Checking,
    Checked,
    Writing,
    Written,
    Complete,
}

Output_Type :: enum u32 {
    Executable,
    Dynamic_Library,
    Static_Library,
    No_Output,
}

Source :: struct {
    is_file: bool,
    path:    string, // a file, or the name of a string
    text:    string,
}

Workspace :: struct {
    id:            i64,
    name:          string,
    state:         Workspace_State,
    // Build options.
    output_type:   Output_Type,
    exe_name:      string, // without the extension; empty: the name or the first file
    out_dir:       string,
    release:       bool,
    module_paths:  []string,
    do_output:     bool,            // setBuildOptionsDc
    check_all:     bool,            // checkAllImplementations
    exe_path:      string,          // the output file; the default workspace has it from the command line
    written:       bool,            // the output file was written
    // Compilation.
    sources:       [dynamic]Source, // before the check starts
    strings_added: int,
    intercepted:   bool,
    busy:          bool, // a step of the check runs; its #run code cannot wait for its messages
    diags:         diag.Diagnostics,
    entry:         ^source.Source_File,
    session:       ^check.Session,
    checked:       ^check.Checked_File,
    parse_arena:   vmem.Arena,
    check_arena:   vmem.Arena,
    arenas:        bool,
}

// One message for the metaprogram.
Event_Kind :: enum u8 {
    None,
    Typechecked,
    Phase,
    Complete,
    Interface_Instance,
}

Phase :: enum u32 {
    Typechecked_All_We_Can,
    Pre_Write_Executable,
    Post_Write_Executable,
}

Event :: struct {
    kind:     Event_Kind,
    entities: []^check.Entity,
    instance: check.Instance_Event,
    phase:    Phase,
    failed:   bool,
}

init :: proc(h: ^Host, opts: Host_Options, allocator := context.allocator) {
    h^ = {
        opts       = opts,
        allocator  = allocator,
        workspaces = make([dynamic]^Workspace, allocator),
        sessions   = make(map[^check.Session]^Workspace, allocator = allocator),
    }
    h.state.allocator = allocator
    h.state.out = opts.out != nil ? strings.to_writer(opts.out) : os.to_stream(os.stdout)
    h.state.opts.compiler = {call_compiler, h}
}

destroy :: proc(h: ^Host) {
    for ws in h.workspaces {
        free_arenas(ws, all = true)
    }
    comptime.destroy(&h.state)
}

// Makes the default workspace for the program file.
add_default :: proc(h: ^Host, file: ^source.Source_File) -> ^Workspace {
    context.allocator = h.allocator
    h.base_dir = os.dir(check.full_path(file.path))
    h.state.base_dir = h.base_dir
    ws := new_workspace(h, "")
    ws.do_output = true
    ws.exe_path = h.opts.build.output_path
    #partial switch h.opts.build.mode {
    case .Shared_Library:
        ws.output_type = .Dynamic_Library
    case .Static_Library:
        ws.output_type = .Static_Library
    }
    ws.release = h.opts.build.release
    append(&ws.sources, Source{is_file = true, path = file.path})
    ws.entry = file
    return ws
}

@(private)
new_workspace :: proc(h: ^Host, name: string) -> ^Workspace {
    ws := new(Workspace)
    ws.id = i64(len(h.workspaces) + 1)
    ws.name = strings.clone(name)
    ws.module_paths = h.opts.module_paths
    ws.out_dir = h.opts.out_dir
    ws.sources = make([dynamic]Source)
    diag.init(&ws.diags, h.allocator)
    if def := default_workspace(h); def != nil {
        ws.output_type = def.output_type
        ws.release = def.release
        ws.module_paths = def.module_paths
    }
    append(&h.workspaces, ws)
    return ws
}

default_workspace :: proc(h: ^Host) -> ^Workspace {
    return len(h.workspaces) > 0 ? h.workspaces[0] : nil
}

// Compiles ws until it reaches state or is complete. Messages are dropped.
run_until :: proc(h: ^Host, ws: ^Workspace, state: Workspace_State) {
    for ws.state < state {
        next_event(h, ws)
    }
}

// Completes the workspaces that #run code made, in the order they were made. Messages are dropped.
complete_created :: proc(h: ^Host) {
    for i := 1; i < len(h.workspaces); i += 1 {
        ws := h.workspaces[i]
        ws.intercepted = false
        run_until(h, ws, .Complete)
    }
}

// Completes the made workspaces, then the default workspace.
complete_all :: proc(h: ^Host) {
    complete_created(h)
    if def := default_workspace(h); def != nil {
        run_until(h, def, .Complete)
    }
}

// The diagnostics of all workspaces, in the order of the workspaces.
error_count :: proc(h: ^Host) -> int {
    n := 0
    for ws in h.workspaces {
        n += ws.diags.error_count
    }
    return n
}

write_diagnostics :: proc(h: ^Host, out: ^diag.Diagnostics) {
    for ws in h.workspaces {
        for d in ws.diags.list {
            append(&out.list, d)
        }
        out.error_count += ws.diags.error_count
        out.warning_count += ws.diags.warning_count
    }
}

// Runs the compilation of ws to its next event. Workspaces that are not intercepted run until
// they are complete.
next_event :: proc(h: ^Host, ws: ^Workspace) -> Event {
    context.allocator = h.allocator
    for {
        switch ws.state {
        case .Created:
            start(h, ws)
        case .Checking:
            check.set_intercept(ws.session, ws.intercepted)
            ws.busy = true
            ev := check.step(ws.session)
            ws.busy = false
            switch ev {
            case .Typechecked:
                return {kind = .Typechecked, entities = check.session_typechecked(ws.session)}
            case .Interface_Instance:
                return {kind = .Interface_Instance, instance = check.session_instance(ws.session)}
            case .Idle:
                return {kind = .Phase, phase = .Typechecked_All_We_Can}
            case .Done:
                ws.checked = check.finish(ws.session)
                ws.state = .Checked
            }
        case .Checked:
            if ws.diags.error_count > 0 || !has_output(h, ws) {
                ws.state = .Written
                continue
            }
            ws.exe_path = output_path(h, ws)
            ws.state = .Writing
            return {kind = .Phase, phase = .Pre_Write_Executable}
        case .Writing:
            write_output(h, ws)
            ws.state = .Written
            if ws.diags.error_count == 0 {
                return {kind = .Phase, phase = .Post_Write_Executable}
            }
        case .Written:
            free_arenas(ws)
            ws.state = .Complete
            return {kind = .Complete, failed = ws.diags.error_count > 0}
        case .Complete:
            return {}
        }
    }
}

@(private)
has_output :: proc(h: ^Host, ws: ^Workspace) -> bool {
    if !h.opts.write || ws.checked == nil {
        return false
    }
    if ws.id == 1 {
        return ws.do_output
    }
    return ws.output_type != .No_Output
}

@(private)
build_mode :: proc(t: Output_Type) -> llvm.Build_Mode {
    #partial switch t {
    case .Dynamic_Library:
        return .Shared_Library
    case .Static_Library:
        return .Static_Library
    }
    return .Executable
}

@(private)
output_path :: proc(h: ^Host, ws: ^Workspace) -> string {
    if ws.id == 1 && ws.exe_name == "" {
        return ws.exe_path
    }
    stem := ws.exe_name
    if stem == "" {
        stem = ws.name
    }
    if stem == "" && ws.entry != nil {
        stem = strings.trim_suffix(os.base(ws.entry.path), os.ext(ws.entry.path))
    }
    if stem == "" {
        stem = fmt.aprintf("workspace%d", ws.id)
    }
    name := output_file_name(stem, build_mode(ws.output_type))
    if ws.out_dir == "" {
        return name
    }
    path, _ := os.join_path({ws.out_dir, name}, h.allocator)
    return path
}

// The output file name for stem in the convention of the host: foo.exe, foo.dll and foo.lib on
// Windows; foo, libfoo.so (libfoo.dylib on macOS) and libfoo.a elsewhere.
output_file_name :: proc(stem: string, mode: llvm.Build_Mode, allocator := context.allocator) -> string {
    when ODIN_OS == .Windows {
        switch mode {
        case .Executable:
            return fmt.aprintf("%s.exe", stem, allocator = allocator)
        case .Shared_Library:
            return fmt.aprintf("%s.dll", stem, allocator = allocator)
        case .Static_Library:
            return fmt.aprintf("%s.lib", stem, allocator = allocator)
        }
    } else {
        switch mode {
        case .Executable:
            return strings.clone(stem, allocator)
        case .Shared_Library:
            return fmt.aprintf("lib%s.%s", stem, ODIN_OS == .Darwin ? "dylib" : "so", allocator = allocator)
        case .Static_Library:
            return fmt.aprintf("lib%s.a", stem, allocator = allocator)
        }
    }
    return strings.clone(stem, allocator)
}

// Parses the first source and begins the check; the other sources follow it.
@(private)
start :: proc(h: ^Host, ws: ^Workspace) {
    ws.state = .Checking
    if len(ws.sources) == 0 {
        ws.state = .Written
        return
    }
    if vmem.arena_init_growing(&ws.parse_arena) != nil || vmem.arena_init_growing(&ws.check_arena) != nil {
        diag.error(&ws.diags, nil, {}, "out of memory")
        ws.state = .Written
        return
    }
    ws.arenas = true
    parse_alloc := vmem.arena_allocator(&ws.parse_arena)

    first := ws.sources[0]
    if ws.entry == nil {
        ws.entry = source_file(h, ws, first)
        if ws.entry == nil {
            ws.state = .Written
            return
        }
    }
    root := parse(h, ws.entry, &ws.diags, parse_alloc)
    if ws.diags.error_count > 0 {
        ws.state = .Written
        return
    }

    opts := check.Options{
        module_paths       = ws.module_paths,
        library_paths      = h.opts.library_paths,
        no_warnings        = h.opts.no_warnings,
        warnings_as_errors = h.opts.warnings_as_errors,
        expand_smi         = h.opts.expand_smi && ws == default_workspace(h),
        explain_call       = ws == default_workspace(h) ? h.opts.explain_call : "",
        source_allocator   = h.allocator,
        parse_allocator    = parse_alloc,
    }
    if h.opts.timed {
        opts.timings = &h.timings.check
    }
    comptime.install(&opts, &h.state)
    ws.session = check.begin(ws.entry, root, &ws.diags, vmem.arena_allocator(&ws.check_arena), opts)
    if ws.check_all {
        check.set_check_all(ws.session)
    }
    h.sessions[ws.session] = ws
    for src in ws.sources[1:] {
        add_source(h, ws, src)
    }
    clear(&ws.sources)
}

@(private)
source_file :: proc(h: ^Host, ws: ^Workspace, src: Source) -> ^source.Source_File {
    if !src.is_file {
        return source.make_file(src.path, src.text, h.allocator)
    }
    file, err := source.load_file(src.path, h.allocator)
    if err != nil {
        diag.error(&ws.diags, nil, {}, "cannot read '%s': %v", src.path, err)
        return nil
    }
    return file
}

@(private)
parse :: proc(h: ^Host, file: ^source.Source_File, diags: ^diag.Diagnostics, allocator: mem.Allocator) -> ^ast.File {
    if !h.opts.timed {
        return parser.parse_file(file, diags, allocator)
    }
    t0   := time.tick_now()
    root := parser.parse_file(file, diags, allocator)
    h.timings.check.parse += time.tick_since(t0)
    return root
}

// Adds a file or a string to a workspace whose check started.
@(private)
add_source :: proc(h: ^Host, ws: ^Workspace, src: Source) {
    if !src.is_file {
        check.add_string(ws.session, src.path, src.text)
        return
    }
    if err := check.add_file(ws.session, src.path); err != nil {
        diag.error(&ws.diags, nil, {}, "cannot read '%s': %v", src.path, err)
    }
}

// Lowers the checked program and writes its output with LLVM.
@(private)
write_output :: proc(h: ^Host, ws: ^Workspace) {
    ir_arena: vmem.Arena
    if vmem.arena_init_growing(&ir_arena) != nil {
        diag.error(&ws.diags, nil, {}, "out of memory")
        return
    }
    defer vmem.arena_destroy(&ir_arena)

    t0 := time.tick_now()
    m  := lower.lower_file(ws.entry, ws.checked, vmem.arena_allocator(&ir_arena))
    h.timings.lower += time.tick_since(t0)

    // The syntax trees are not needed after lowering.
    vmem.arena_destroy(&ws.parse_arena)
    ws.parse_arena = {}

    opts := h.opts.build
    opts.output_path = ws.exe_path
    opts.mode = build_mode(ws.output_type)
    opts.release = ws.release
    if h.opts.timed {
        opts.timings = &h.timings.llvm
    }
    t1          := time.tick_now()
    err_msg, ok := llvm.build_module(m, &ws.diags, opts, h.allocator)
    h.timings.backend += time.tick_since(t1)
    if !ok && err_msg != "" {
        diag.error(&ws.diags, nil, {}, "%s", err_msg)
    }
    ws.written = ok
}

@(private)
free_arenas :: proc(ws: ^Workspace, all := false) {
    if !ws.arenas {
        return
    }
    // The default workspace keeps its syntax trees and check results until destroy, for the
    // commands that print them.
    if ws.id != 1 || all {
        ws.arenas = false
        vmem.arena_destroy(&ws.parse_arena)
        vmem.arena_destroy(&ws.check_arena)
        ws.checked = nil
    }
}

// The interpreter of a #run in ws, for #compiler calls.
@(private)
current_workspace :: proc(h: ^Host, mach: ^interp.Machine) -> (^Workspace, ^comptime.Active_Run) {
    run := comptime.active_run(&h.state, mach)
    if run == nil {
        return nil, nil
    }
    return h.sessions[run.session], run
}

@(private)
ir_name :: proc(id: ir.Compiler_Proc) -> string {
    return ir.COMPILER_PROC_NAMES[id]
}
