// The #compiler procedures of the Compiler module.
package workspace

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/comptime"
import "seam:compiler-bootstrap/interp"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/source"

// The Seam layouts of the Compiler module structs. Compiler.sm asserts the same sizes and offsets.
Seam_String :: mem.Raw_String

Seam_Slice :: struct {
    data:  uintptr,
    count: int,
}

Seam_Build_Options :: struct {
    output_type:              u32,
    output_executable_name:   Seam_String,
    output_path:              Seam_String,
    optimization:             u32,
    import_path:              Seam_Slice, // [] string
    compile_time_commandline: Seam_Slice, // [] string
}
#assert(size_of(Seam_Build_Options) == 80)
#assert(offset_of(Seam_Build_Options, import_path) == 48)

Seam_Build_Options_During_Compile :: struct {
    do_output: bool,
}

Seam_Message :: struct {
    kind:      u32,
    workspace: i64,
}
#assert(size_of(Seam_Message) == 16)

Seam_Location :: struct {
    path:   Seam_String,
    line:   i64,
    column: i64,
}

Seam_Declaration :: struct {
    name:                Seam_String,
    kind:                u32,
    polymorphic:         bool,
    type:                uintptr,
    location:            Seam_Location,
    notes:               Seam_Slice,
    instance_parameters: Seam_Slice, // [] string
}
#assert(size_of(Seam_Declaration) == 96)
#assert(offset_of(Seam_Declaration, location) == 32)
#assert(offset_of(Seam_Declaration, instance_parameters) == 80)

Seam_Message_Typechecked :: struct {
    using base:   Seam_Message,
    declarations: Seam_Slice,
}

Seam_Message_Phase :: struct {
    using base:      Seam_Message,
    phase:           u32,
    executable_name: Seam_String,
}
#assert(offset_of(Seam_Message_Phase, executable_name) == 24)

Seam_Message_Complete :: struct {
    using base: Seam_Message,
    failed:     bool,
}

Seam_Interface_Argument :: struct {
    name:  Seam_String,
    value: Seam_String,
}

Seam_Message_Interface_Instance :: struct {
    using base:     Seam_Message,
    interface_name: Seam_String,
    impl_names:     Seam_Slice, // [] string
    arguments:      Seam_Slice, // [] InterfaceArgument
    location:       Seam_Location,
}
#assert(size_of(Seam_Message_Interface_Instance) == 96)
#assert(offset_of(Seam_Message_Interface_Instance, location) == 64)

// Seam MessageKind and DeclarationKind values.
MESSAGE_TYPECHECKED        :: 0
MESSAGE_PHASE              :: 1
MESSAGE_COMPLETE           :: 2
MESSAGE_INTERFACE_INSTANCE :: 3

// Runs a #compiler call: args are the addresses of the arguments, then of the result.
@(private)
call_compiler :: proc(data: rawptr, mach: ^interp.Machine, id: ir.Compiler_Proc, args: []uintptr, span: source.Span) -> bool {
    h := (^Host)(data)
    context.allocator = h.allocator
    if id == .Read_File || id == .List_Files || id == .Get_Env {
        return comptime.call_input(&h.state, mach, id, args, span)
    }
    if id >= .Get_Nodes {
        return comptime.call_code(&h.state, mach, id, args, span)
    }
    cur, run := current_workspace(h, mach)
    if cur == nil {
        return interp.call_error(mach, span, "'%s' can only run in #run code of a workspace", ir.COMPILER_PROC_NAMES[id])
    }
    w := comptime.machine_writer(run)

    switch id {
    case .None:
    case .Create_Workspace:
        ws := new_workspace(h, read_string(args[0]))
        (^i64)(args[1])^ = ws.id
    case .Current_Workspace:
        (^i64)(args[0])^ = cur.id
    case .Get_Build_Options:
        ws := find_workspace(h, cur, mach, span, args[0]) or_return
        comptime.record_command_line(run, h.opts.cli_args)
        write_build_options(h, &w, ws, (^Seam_Build_Options)(args[1]))
    case .Set_Build_Options:
        ws := find_workspace(h, cur, mach, span, args[1]) or_return
        if ws.id == 1 {
            return interp.call_error(mach, span, "the options of the default workspace are set by the command line; use setBuildOptionsDc")
        }
        if ws.state != .Created {
            return interp.call_error(mach, span, "workspace %d already compiles; set its options before its first message", ws.id)
        }
        read_build_options(ws, (^Seam_Build_Options)(args[0]))
    case .Set_Build_Options_Dc:
        cur.do_output = (^Seam_Build_Options_During_Compile)(args[0]).do_output
    case .Add_Build_File, .Add_Build_String:
        ws := find_workspace(h, cur, mach, span, args[1]) or_return
        if ws.state > .Checking {
            return interp.call_error(mach, span, "workspace %d is checked; no source can be added to it", ws.id)
        }
        src := Source{is_file = id == .Add_Build_File}
        if src.is_file {
            path := read_string(args[0])
            if !os.is_absolute_path(path) {
                path, _ = os.join_path({h.base_dir, path}, h.allocator)
            }
            if !os.is_file(path) {
                return interp.call_error(mach, span, "cannot find the file '%s'", path)
            }
            src.path = path
        } else {
            ws.strings_added += 1
            src.text = read_string(args[0])
            src.path, _ = os.join_path({h.base_dir, string_name(ws)}, h.allocator)
        }
        if ws.state == .Created {
            append(&ws.sources, src)
        } else {
            add_source(h, ws, src)
        }
    case .Begin_Intercept, .End_Intercept:
        ws := find_workspace(h, cur, mach, span, args[0]) or_return
        if ws == cur {
            return interp.call_error(mach, span, "a workspace cannot get its own messages")
        }
        ws.intercepted = id == .Begin_Intercept
    case .Check_All_Impls:
        ws := find_workspace(h, cur, mach, span, args[0]) or_return
        if ws.state > .Checking {
            return interp.call_error(mach, span, "workspace %d is checked; call checkAllImplementations before its check ends", ws.id)
        }
        ws.check_all = true
        if ws.session != nil {
            check.set_check_all(ws.session)
        }
    case .Wait_For_Message:
        for {
            ws := waiting_workspace(h)
            if ws == nil {
                return interp.call_error(mach, span, "no intercepted workspace waits for compilerWaitForMessage")
            }
            ev := next_event(h, ws)
            if ev.kind == .None {
                continue
            }
            msg := write_message(h, &w, ws, ev)
            if !w.ok {
                return false
            }
            (^uintptr)(args[0])^ = msg
            h.last_instance = {}
            if ev.kind == .Interface_Instance {
                h.last_instance = {msg, ws, ev.instance.instance}
            }
            break
        }
    case .Read_File, .List_Files, .Get_Env, .Get_Nodes, .Get_Code, .Node_Children, .Make_Ident, .Make_Literal, .Make_Call, .Make_Block, .Make_Procedure, .Make_Procedure_Text:
    case .Implementations_Of:
        last := h.last_instance
        if last.msg == 0 || (^uintptr)(args[0])^ != last.msg || last.ws.state != .Checking {
            return interp.call_error(mach, span, "implementationsOf takes the .InterfaceInstance message that the last compilerWaitForMessage returned")
        }
        check.set_intercept(last.ws.session, last.ws.intercepted)
        last.ws.busy = true
        names := check.session_implementations(last.ws.session, last.instance, context.temp_allocator)
        last.ws.busy = false
        (^Seam_Slice)(args[1])^ = write_strings(&w, names)
    }
    return w.ok
}

// The first intercepted workspace that is not complete and whose check does not run now.
@(private)
waiting_workspace :: proc(h: ^Host) -> ^Workspace {
    for ws in h.workspaces {
        if ws.intercepted && ws.state != .Complete && !ws.busy {
            return ws
        }
    }
    return nil
}

@(private)
find_workspace :: proc(h: ^Host, cur: ^Workspace, mach: ^interp.Machine, span: source.Span, addr: uintptr) -> (^Workspace, bool) {
    id := (^i64)(addr)^
    if id == 0 {
        return cur, true
    }
    if id < 1 || id > i64(len(h.workspaces)) {
        interp.call_error(mach, span, "there is no workspace %d", id)
        return nil, false
    }
    return h.workspaces[id - 1], true
}

@(private)
string_name :: proc(ws: ^Workspace) -> string {
    return fmt.aprintf("%s_string_%d.sm", ws.name != "" ? ws.name : "workspace", ws.strings_added)
}

// A copy of the Seam string at addr in host memory.
@(private)
read_string :: proc(addr: uintptr) -> string {
    raw := (^Seam_String)(addr)^
    if raw.len <= 0 {
        return ""
    }
    return strings.clone(string(raw.data[:raw.len]))
}

@(private)
read_strings :: proc(s: Seam_Slice) -> []string {
    list := make([]string, s.count)
    for &item, i in list {
        item = read_string(s.data + uintptr(i * size_of(Seam_String)))
    }
    return list
}

@(private)
write_strings :: proc(w: ^comptime.Machine_Writer, list: []string) -> Seam_Slice {
    if len(list) == 0 {
        return {}
    }
    data := comptime.machine_alloc(w, len(list) * size_of(Seam_String), 8)
    if data == 0 {
        return {}
    }
    for s, i in list {
        (^Seam_String)(data + uintptr(i * size_of(Seam_String)))^ = comptime.machine_string(w, s)
    }
    return {data, len(list)}
}

@(private)
write_build_options :: proc(h: ^Host, w: ^comptime.Machine_Writer, ws: ^Workspace, out: ^Seam_Build_Options) {
    name, dir := ws.exe_name, ws.out_dir
    if ws.id == 1 && name == "" && ws.exe_path != "" {
        dir = os.dir(ws.exe_path)
        base := os.base(ws.exe_path)
        name = strings.trim_suffix(base, os.ext(base))
    }
    out^ = {
        output_type              = u32(ws.output_type),
        output_executable_name   = comptime.machine_string(w, name),
        output_path              = comptime.machine_string(w, dir),
        optimization             = u32(ws.release),
        import_path              = write_strings(w, ws.module_paths),
        compile_time_commandline = write_strings(w, h.opts.cli_args),
    }
}

@(private)
read_build_options :: proc(ws: ^Workspace, opts: ^Seam_Build_Options) {
    ws.output_type = Output_Type(min(opts.output_type, u32(max(Output_Type))))
    ws.exe_name = read_string(uintptr(&opts.output_executable_name))
    ws.out_dir = read_string(uintptr(&opts.output_path))
    ws.release = opts.optimization != 0
    ws.module_paths = read_strings(opts.import_path)
}

// Writes the message of ev into the machine and gives its address.
@(private)
write_message :: proc(h: ^Host, w: ^comptime.Machine_Writer, ws: ^Workspace, ev: Event) -> uintptr {
    switch ev.kind {
    case .None:
    case .Typechecked:
        msg := (^Seam_Message_Typechecked)(comptime.machine_alloc(w, size_of(Seam_Message_Typechecked), 8))
        if msg == nil {
            return 0
        }
        msg.base = {MESSAGE_TYPECHECKED, ws.id}
        n     := len(ev.entities)
        decls := comptime.machine_alloc(w, n * size_of(Seam_Declaration), 8)
        for e, i in ev.entities {
            if !w.ok {
                break
            }
            d := (^Seam_Declaration)(decls + uintptr(i * size_of(Seam_Declaration)))
            d.name = comptime.machine_string(w, e.name)
            d.kind = declaration_kind(e.kind)
            if e.kind == .Poly_Proc {
                d.polymorphic = true
                d.instance_parameters = write_strings(w, e.poly_proc.instance_params)
            } else {
                d.type = comptime.machine_type_info(w, e.type)
            }
            lc := source.line_col(e.file, e.span.lo)
            d.location = {comptime.machine_string(w, check.full_path(e.file.path)), i64(lc.line), i64(lc.col)}
            notes, count := comptime.machine_notes(w, e.notes)
            d.notes = {notes, count}
        }
        msg.declarations = {decls, n}
        return uintptr(msg)
    case .Phase:
        msg := (^Seam_Message_Phase)(comptime.machine_alloc(w, size_of(Seam_Message_Phase), 8))
        if msg == nil {
            return 0
        }
        msg.base = {MESSAGE_PHASE, ws.id}
        msg.phase = u32(ev.phase)
        if ev.phase != .Typechecked_All_We_Can {
            msg.executable_name = comptime.machine_string(w, ws.exe_path)
        }
        return uintptr(msg)
    case .Interface_Instance:
        msg := (^Seam_Message_Interface_Instance)(comptime.machine_alloc(w, size_of(Seam_Message_Interface_Instance), 8))
        if msg == nil {
            return 0
        }
        inst := ev.instance
        msg.base = {MESSAGE_INTERFACE_INSTANCE, ws.id}
        msg.interface_name = comptime.machine_string(w, inst.iface_name)
        msg.impl_names = write_strings(w, {inst.impl_name})
        n    := len(inst.args)
        args := comptime.machine_alloc(w, n * size_of(Seam_Interface_Argument), 8)
        for a, i in inst.args {
            if !w.ok {
                break
            }
            (^Seam_Interface_Argument)(args + uintptr(i * size_of(Seam_Interface_Argument)))^ = {comptime.machine_string(w, a.name), comptime.machine_string(w, a.value)}
        }
        msg.arguments = {args, n}
        lc := source.line_col(inst.file, inst.span.lo)
        msg.location = {comptime.machine_string(w, check.full_path(inst.file.path)), i64(lc.line), i64(lc.col)}
        return uintptr(msg)
    case .Complete:
        msg := (^Seam_Message_Complete)(comptime.machine_alloc(w, size_of(Seam_Message_Complete), 8))
        if msg == nil {
            return 0
        }
        msg.base = {MESSAGE_COMPLETE, ws.id}
        msg.failed = ev.failed
        return uintptr(msg)
    }
    return 0
}

@(private)
declaration_kind :: proc(k: check.Entity_Kind) -> u32 {
    #partial switch k {
    case .Proc, .Poly_Proc:
        return 0
    case .Type:
        return 1
    case .Const:
        return 2
    }
    return 3
}
