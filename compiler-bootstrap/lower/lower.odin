// Lowering: a checked file to Seam IR.
package lower

import "base:runtime"
import "core:fmt"
import "core:strings"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/check"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

@(private)
Loop :: struct {
    node:        ^ast.For,
    break_to:    ir.Block_Id,
    continue_to: ir.Block_Id,
    defer_count: int, // the deferred statements outside of the loop
}

@(private)
Defer_Entry :: struct {
    stmt:   ^ast.Node,
    is_err: bool,
    ctx:    ir.Value, // the context of the scope of the defer
    scope:  ir.Scope_Id,
}

@(private)
Inline_Frame :: struct {
    lit:           ^ast.Proc_Lit,
    type:          ^types.Type,
    result_slots:  []ir.Slot,
    exit_block:    ir.Block_Id,
    defer_base:    int,
    // A macro expansion: its `defer statements, which join the scope of the call when it ends.
    is_macro:      bool,
    expansion:     ^check.Expansion,
    caller_defers: [dynamic]Defer_Entry,
}

@(private)
Push_Ctx_Key :: struct {
    scope: ir.Scope_Id,
    node:  ^ast.Push_Context,
}

@(private)
Inline_Cache_Key :: struct {
    parent: ir.Scope_Id,
    call:   ^ast.Call,
}

@(private)
Inline_Cache_Entry :: struct {
    scope:  ir.Scope_Id,
    slots:  map[^check.Entity]ir.Slot,
    scopes: map[^ast.Node]ir.Scope_Id,
}

@(private)
Lowerer :: struct {
    m:                ^ir.Module,
    checked:          ^check.Checked_File,
    proc_refs:        map[^ast.Proc_Lit]ir.Proc_Ref,
    globals:          map[^check.Entity]ir.Global,
    strings:          map[string]ir.String_Ref,
    type_infos:       map[^types.Type]ir.Global,
    type_info_data:   [dynamic]ir.Global,                  // the arrays that Type_Info globals point to
    iface_infos:      map[^check.Interface_Info]ir.Global, // TypeInfoInterface globals
    instance_infos:   map[^check.Instance_Info]ir.Global,  // TypeInfoInterfaceInstance globals
    // State of the current procedure.
    p:                ^ir.Proc,
    block:            ir.Block_Id,
    span:             source.Span,
    ctx:              ir.Value, // the address of the current context; nil in a #c_call procedure outside of push_context
    slots:            map[^check.Entity]ir.Slot,
    scope:            ir.Scope_Id,
    // The scope of a statement that declares variables. A deferred statement is lowered at each exit
    // and uses one scope.
    scopes:           map[^ast.Node]ir.Scope_Id,
    push_ctx_slots:   map[Push_Ctx_Key]ir.Slot,
    inline_cache:     map[Inline_Cache_Key]Inline_Cache_Entry,
    defers:           [dynamic]Defer_Entry, // the deferred statements of all open scopes, in order
    loops:            [dynamic]Loop,
    no_bounds_check:  bool,
    inserted:         int, // > 0 in the code of an #insert: instructions keep the span of the #insert
    inline_stack:     [dynamic]^ast.Proc_Lit,
    inline_frames:    [dynamic]Inline_Frame,
    inline_call_span: source.Span,
    in_place:         [dynamic]In_Place_Decl,
    // Values and addresses computed before an operator call that uses the nodes again.
    precomputed:      map[^ast.Node]ir.Value,
    precomputed_addr: map[^ast.Node]ir.Value,
    // Procedures made but not lowered yet, and their names.
    worklist:         [dynamic]Work,
    names:            map[^ast.Proc_Lit]string,
    used_names:       map[string]int,
    // lower_run: lower only what is reachable; missing is the first procedure whose body is not checked.
    lazy:             bool,
    missing:          ^check.Proc_Info,
    // The globals of #run data results: the constant, and blocks 1.. that all roots share.
    run_roots:        map[^check.Run_Data]ir.Global,
    run_blocks:       map[^check.Run_Data][]ir.Global,
}

@(private)
Work :: struct {
    p:    ^ir.Proc,
    info: ^check.Proc_Info,
}

// Lowers a file without errors. The module lives in allocator.
lower_file :: proc(file: ^source.Source_File, checked: ^check.Checked_File, allocator := context.allocator) -> ^ir.Module {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
    context.allocator = allocator
    l := make_lowerer(file, checked)
    m := l.m

    init_names(&l)
    // Every procedure, foreign procedure and global first, in the order of the checker, so that
    // the names and the IR order do not depend on the order of use. The Memory module gives only
    // what the program uses.
    for info in checked.procs {
        if !info.compile_time && info.check_only == nil && !is_implicit(info.module) {
            proc_ref(&l, info.lit)
        }
    }
    for info in checked.foreign_procs {
        if !is_implicit(info.module) {
            proc_ref(&l, info.lit)
        }
    }
    for lib in checked.libraries {
        append(&m.libraries, ir.Library{name = lib.name, system = lib.system})
    }
    for e in checked.globals {
        if !is_implicit(e.module) {
            global_ref(&l, e)
        }
    }
    add_default_context(&l)
    lower_worklist(&l)
    when ODIN_DEBUG {
        if err, ok := ir.verify(m, context.temp_allocator); !ok {
            panic(err)
        }
    }
    return m
}

@(private)
is_implicit :: proc(m: ^check.Module) -> bool {
    return m != nil && (m.implicit || m.check_only != nil)
}

// A lowerer with a new module in context.allocator. Its maps are in context.temp_allocator.
@(private)
make_lowerer :: proc(file: ^source.Source_File, checked: ^check.Checked_File) -> Lowerer {
    m := new(ir.Module)
    m.file = file
    m.context_ptr = types.pointer_to(&checked.table, checked.context_type)
    m.procs = make([dynamic]^ir.Proc)
    m.globals = make([dynamic]ir.Global_Info)
    m.strings = make([dynamic]string)
    m.aggregates = make([dynamic]ir.Const_Agg)
    return Lowerer{
        m                = m,
        checked          = checked,
        proc_refs        = make(map[^ast.Proc_Lit]ir.Proc_Ref, context.temp_allocator),
        globals          = make(map[^check.Entity]ir.Global, context.temp_allocator),
        strings          = make(map[string]ir.String_Ref, context.temp_allocator),
        type_infos       = make(map[^types.Type]ir.Global, context.temp_allocator),
        type_info_data   = make([dynamic]ir.Global, context.temp_allocator),
        iface_infos      = make(map[^check.Interface_Info]ir.Global, context.temp_allocator),
        instance_infos   = make(map[^check.Instance_Info]ir.Global, context.temp_allocator),
        slots            = make(map[^check.Entity]ir.Slot, context.temp_allocator),
        scopes           = make(map[^ast.Node]ir.Scope_Id, context.temp_allocator),
        push_ctx_slots   = make(map[Push_Ctx_Key]ir.Slot, context.temp_allocator),
        inline_cache     = make(map[Inline_Cache_Key]Inline_Cache_Entry, context.temp_allocator),
        defers           = make([dynamic]Defer_Entry, context.temp_allocator),
        loops            = make([dynamic]Loop, context.temp_allocator),
        inline_stack     = make([dynamic]^ast.Proc_Lit, context.temp_allocator),
        inline_frames    = make([dynamic]Inline_Frame, context.temp_allocator),
        in_place         = make([dynamic]In_Place_Decl, context.temp_allocator),
        precomputed      = make(map[^ast.Node]ir.Value, context.temp_allocator),
        precomputed_addr = make(map[^ast.Node]ir.Value, context.temp_allocator),
        worklist         = make([dynamic]Work, context.temp_allocator),
        names            = make(map[^ast.Proc_Lit]string, context.temp_allocator),
        used_names       = make(map[string]int, context.temp_allocator),
        run_roots        = make(map[^check.Run_Data]ir.Global, context.temp_allocator),
        run_blocks       = make(map[^check.Run_Data][]ir.Global, context.temp_allocator),
    }
}

// The module of a #run. ref is a procedure __run(out: *result), or __run() for a void result.
// missing is the first reachable procedure whose body is not checked or has errors; then the
// module is incomplete.
Run_Module :: struct {
    m:              ^ir.Module,
    ref:            ir.Proc_Ref,
    missing:        ^check.Proc_Info,
    entities:       []^check.Entity, // by ir.Global: the variable of the global; nil for other globals
    lits:           []^ast.Proc_Lit, // by ir.Proc_Ref: the procedure literal; nil for __run
    type_infos:     []^types.Type,   // by ir.Global: the type of a Type_Info global; nil for other globals
    type_info_data: []bool,          // by ir.Global: true for the arrays that Type_Info globals point to
}

// __run(out: *ModifyResult) { out.Names = args; out.Ok, out.Message = __run_body(*out.Names); }
@(private)
add_modify_wrapper :: proc(l: ^Lowerer, run: ^check.Run_Info, body_ref: ir.Proc_Ref) -> ir.Proc_Ref {
    table  := &l.checked.table
    wt     := types.proc_type(table, {types.pointer_to(table, run.result)}, nil)
    w, ref := ir.make_proc(l.m, "__run", wt)
    w.file = run.file
    w.span = run.node.span
    span   := run.node.span
    fields := run.result.fields
    field :: proc(w: ^ir.Proc, span: source.Span, t: ^types.Type, index: int) -> ir.Value {
        args := make([]ir.Value, 1, context.temp_allocator)
        args[0] = ir.param(0)
        return ir.emit(w, 0, {op = .Field_Addr, type = t, index = index, args = args, span = span})
    }
    args := make([dynamic]ir.Value)
    append(&args, body_ref)
    for arg, i in run.modify.args {
        fi := run.modify.fields[i]
        if fi < 0 {
            continue
        }
        t    := fields[fi].type
        addr := field(w, span, t, fi)
        value: ir.Value
        if arg.is_type {
            ti := emit_type_info(l, arg.type)
            value = ir.emit(w, 0, {op = .Ptr_Cast, type = t, args = {ti}, span = span})
        } else {
            value = const_value(l, arg.value, t)
        }
        ir.emit(w, 0, {op = .Store, type = t, args = {addr, value}, span = span})
        append(&args, addr)
    }
    append(&args, ir.context_param(w))
    results := run.info.type.results
    for t, i in results {
        if ir.result_by_ref(run.info.type, i) {
            append(&args, field(w, span, t, i))
        }
    }
    values := ir.value_results(run.info.type)
    call_t := len(values) == 1 ? values[0] : types.tuple(table, values)
    res    := ir.emit(w, 0, {op = .Call, type = len(values) == 0 ? types.t_void : call_t, args = args[:], span = span})
    vi     := 0
    for t, i in results {
        if ir.result_by_ref(run.info.type, i) {
            continue
        }
        value := res
        if len(values) > 1 {
            value = ir.emit(w, 0, {op = .Extract, type = t, index = vi, args = {res}, span = span})
        }
        vi += 1
        ir.emit(w, 0, {op = .Store, type = t, args = {field(w, span, t, i), value}, span = span})
    }
    ir.emit(w, 0, {op = .Ret, span = span})
    return ref
}

// Lowers the code of a #run and only the procedures and globals it can reach.
lower_run :: proc(file: ^source.Source_File, checked: ^check.Checked_File, run: ^check.Run_Info, allocator := context.allocator) -> (r: Run_Module) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
    context.allocator = allocator
    l := make_lowerer(file, checked)
    l.lazy = true
    m := l.m
    init_names(&l)
    for lib in checked.libraries {
        append(&m.libraries, ir.Library{name = lib.name, system = lib.system})
    }
    add_default_context(&l)

    body, body_ref := ir.make_proc(m, "__run_body", run.info.type)
    append(&l.worklist, Work{body, run.info})
    ref := body_ref
    if run.modify != nil {
        ref = add_modify_wrapper(&l, run, body_ref)
    } else if run.result != types.t_void {
        // __run(out: *T) { out.* = __run_body(); }
        wt    := types.proc_type(&checked.table, {types.pointer_to(&checked.table, run.result)}, nil)
        w, wr := ir.make_proc(m, "__run", wt)
        w.file = run.file
        w.span = run.node.span
        if ir.result_by_ref(run.info.type, 0) {
            ir.emit(w, 0, {op = .Call, type = types.t_void, args = {body_ref, ir.context_param(w), ir.param(0)}, span = run.node.span})
        } else {
            res := ir.emit(w, 0, {op = .Call, type = run.result, args = {body_ref, ir.context_param(w)}, span = run.node.span})
            ir.emit(w, 0, {op = .Store, type = run.result, args = {ir.param(0), res}, span = run.node.span})
        }
        ir.emit(w, 0, {op = .Ret, span = run.node.span})
        ref = wr
    }
    lower_worklist(&l)
    when ODIN_DEBUG {
        if l.missing == nil {
            if err, ok := ir.verify(m, context.temp_allocator); !ok {
                panic(err)
            }
        }
    }

    r = {m = m, ref = ref, missing = l.missing}
    r.entities = make([]^check.Entity, len(m.globals))
    for e, g in l.globals {
        r.entities[g] = e
    }
    r.lits = make([]^ast.Proc_Lit, len(m.procs))
    for lit, p in l.proc_refs {
        r.lits[p] = lit
    }
    r.type_infos = make([]^types.Type, len(m.globals))
    for t, g in l.type_infos {
        r.type_infos[g] = t
    }
    r.type_info_data = make([]bool, len(m.globals))
    for g in l.type_info_data {
        r.type_info_data[g] = true
    }
    return r
}

// The global of a constant whose value is #run data.
@(private)
run_data_global :: proc(l: ^Lowerer, data: ^check.Run_Data) -> ir.Global {
    if g, ok := l.run_roots[data]; ok {
        return g
    }
    append(&l.m.globals, ir.Global_Info{name = "run_data", type = data.blocks[0].type})
    g := ir.Global(len(l.m.globals) - 1)
    l.run_roots[data] = g
    set_run_root(l, data, g)
    return g
}

// Sets the data of g to block 0 of data. The other blocks are globals that all roots share.
@(private)
set_run_root :: proc(l: ^Lowerer, data: ^check.Run_Data, g: ir.Global) {
    d := run_const_data(l, data.blocks[0], run_block_globals(l, data))
    l.m.globals[g].data = d
}

// The globals of blocks 1.. of data. Index 0 is not used.
@(private)
run_block_globals :: proc(l: ^Lowerer, data: ^check.Run_Data) -> []ir.Global {
    if globals, ok := l.run_blocks[data]; ok {
        return globals
    }
    globals := make([]ir.Global, len(data.blocks))
    for b, i in data.blocks[1:] {
        append(&l.m.globals, ir.Global_Info{name = "run_data", type = b.type})
        globals[i + 1] = ir.Global(len(l.m.globals) - 1)
    }
    l.run_blocks[data] = globals
    for b, i in data.blocks[1:] {
        // run_const_data can add globals, so the element is found after it.
        d := run_const_data(l, b, globals)
        l.m.globals[globals[i + 1]].data = d
    }
    return globals
}

// The bytes and relocations of one block of a #run result. globals has the global of each block.
@(private)
run_const_data :: proc(l: ^Lowerer, b: check.Run_Block, globals: []ir.Global) -> ^ir.Const_Data {
    d := new(ir.Const_Data)
    d.bytes = b.bytes
    d.relocs = make([]ir.Data_Reloc, len(b.relocs))
    for r, i in b.relocs {
        target: ir.Value
        addend := r.addend
        switch r.kind {
        case .Block:
            assert(r.block > 0)
            target = globals[r.block]
        case .Global:
            target = global_ref(l, r.global)
        case .Proc:
            target = proc_ref(l, r.lit)
            addend = 0
        case .Type_Info:
            target = emit_type_info(l, r.type)
        }
        d.relocs[i] = {offset = r.offset, target = target, addend = addend}
    }
    return d
}

// Base IR name of a procedure before deduplication.
@(private)
proc_base_name :: proc(l: ^Lowerer, info: ^check.Proc_Info) -> string {
    if info.instance_name != "" {
        return info.instance_name
    }
    name := l.names[info.lit] or_else "lit"
    if info.module != nil && !info.module.is_root {
        return fmt.aprintf("%s.%s", sanitize_symbol(info.module.name), name)
    }
    return name
}

// The IR procedure of lit. The first use makes it and queues its body.
@(private)
proc_ref :: proc(l: ^Lowerer, lit: ^ast.Proc_Lit) -> ir.Proc_Ref {
    if ref, ok := l.proc_refs[lit]; ok {
        return ref
    }
    info := l.checked.lits[lit]
    if info.foreign_name != "" {
        p, ref := ir.make_foreign_proc(l.m, info.foreign_name, info.foreign_name, info.type)
        p.file = info.file
        p.span = info.lit.span
        l.proc_refs[lit] = ref
        return ref
    }
    name := proc_base_name(l, info)
    if n, exists := l.used_names[name]; exists {
        l.used_names[name] = n + 1
        name = fmt.aprintf("%s.%d", name, n + 1)
    } else {
        l.used_names[name] = 0
    }
    p, ref := ir.make_proc(l.m, name, info.type)
    p.debug_name = info.display_name
    if info.export_name != "" {
        p.c_name = info.export_name
        p.export = true
    }
    l.proc_refs[lit] = ref
    if info.body_state != .Done && l.missing == nil {
        l.missing = info
    }
    append(&l.worklist, Work{p, info})
    return ref
}

// The IR global of e. The first use makes it with its initializer.
@(private)
global_ref :: proc(l: ^Lowerer, orig: ^check.Entity) -> ir.Global {
    e := check.aggregate_source(orig)
    if g, ok := l.globals[e]; ok {
        return g
    }
    gname := e.name
    if e.module != nil && !e.module.is_root {
        gname = fmt.aprintf("%s.%s", sanitize_symbol(e.module.name), e.name)
    }
    // Registered before the initializer, which can use the address of the global.
    append(&l.m.globals, ir.Global_Info{name = gname, type = e.type, thread_local = e.thread_local, file = e.file, span = e.span})
    g := ir.Global(len(l.m.globals) - 1)
    l.globals[e] = g

    if e.run != nil {
        if e.run.data != nil {
            set_run_root(l, e.run.data, g)
        }
        return g
    }
    value: ir.Value
    d := e.decl
    if e.index < len(d.values) {
        value = lower_const_expr(l, d.values[e.index], e.type)
    } else if types.has_default_init(e.type) {
        value = lower_const_default(l, e.type)
    }
    l.m.globals[g].value = value
    return g
}

@(private)
add_default_context :: proc(l: ^Lowerer) {
    ctx_t := l.checked.context_type
    value := types.has_default_init(ctx_t) ? lower_const_default(l, ctx_t) : nil
    append(&l.m.globals, ir.Global_Info{name = "__seam_default_context", type = ctx_t, value = value})
    l.m.default_context = ir.Global(len(l.m.globals) - 1)
}

// Lowers the bodies of the queued procedures. A body can queue more procedures.
@(private)
lower_worklist :: proc(l: ^Lowerer) {
    for i := 0; i < len(l.worklist); i += 1 {
        w := l.worklist[i]
        if w.info.body_state == .Done || !l.lazy {
            lower_proc(l, w.p, w.info)
        }
    }
}

// The name of each procedure literal: the name of its declaration.
@(private)
init_names :: proc(l: ^Lowerer) {
    for _, e in l.checked.defs {
        if e.kind == .Proc && e.proc_lit != nil {
            is_def := e.decl != nil && e.index < len(e.decl.values) && e.decl.values[e.index] == e.proc_lit
            if is_def || !(e.proc_lit in l.names) {
                l.names[e.proc_lit] = e.name
            }
        }
    }
}
@(private)
sanitize_symbol :: proc(name: string) -> string {
    b := strings.builder_make(context.temp_allocator)
    for i in 0 ..< len(name) {
        ch := name[i]
        if ('a' <= ch && ch <= 'z') || ('A' <= ch && ch <= 'Z') || ('0' <= ch && ch <= '9') || ch == '_' || ch == '.' {
            strings.write_byte(&b, ch)
        } else {
            strings.write_byte(&b, '_')
        }
    }
    return strings.to_string(b)
}

@(private)
lower_proc :: proc(l: ^Lowerer, p: ^ir.Proc, info: ^check.Proc_Info) {
    l.p = p
    l.block = 0
    l.span = info.lit.span
    p.file = info.file
    p.span = info.lit.span
    p.cold = info.cold
    l.no_bounds_check = info.no_bounds_check
    l.inserted = 0
    l.ctx = ir.has_context_param(l.m, p.type) ? ir.context_param(p) : nil
    clear(&l.slots)
    l.scope = 0
    clear(&l.scopes)
    clear(&l.push_ctx_slots)
    clear(&l.inline_cache)
    clear(&l.defers)
    clear(&l.loops)
    clear(&l.inline_stack)
    clear(&l.inline_frames)
    clear(&l.in_place)
    append(&l.inline_stack, info.lit)

    by_ref := make([dynamic]By_Ref_Param, context.temp_allocator)
    for e, i in info.params {
        if e == nil {
            continue
        }
        s := slot_for(l, e)
        p.slots[s].arg = i + 1
        if ir.param_by_ref(p.type, i) {
            append(&by_ref, By_Ref_Param{s, i})
        } else {
            emit(l, {op = .Store, type = e.type}, s, ir.param(i))
        }
    }
    if ir.has_context_param(l.m, p.type) {
        add_context_debug_var(l, ir.context_param(p), p.span)
    }
    add_using_debug_vars(l, info)
    body := info.lit.body
    lower_stmts(l, body.stmts)
    if !terminated(l) {
        l.span = {body.span.hi - 1, body.span.hi}
        emit(l, {op = len(info.type.results) == 0 ? .Ret : .Unreachable})
    }
    removed := make([]bool, len(p.slots), context.temp_allocator)
    if len(by_ref) > 0 {
        bind_by_ref_params(l, by_ref[:], removed)
    }
    if len(l.in_place) > 0 {
        merge_in_place_decls(l, removed)
    }
    remove_slots(p, removed)
}

// A declaration x := f() or x := T.{...} that built its value in tmp and copied it to the slot of x with
// the load to copy and a store.
@(private)
In_Place_Decl :: struct {
    tmp, var: ir.Slot,
    copy:     ir.Reg,
}

// The value of x := f() or x := T.{...} is built in the slot of x when the procedure does not take the
// address of x. Else a pointer from an earlier loop iteration could read the value while it is built,
// so the value stays in its temporary.
@(private)
merge_in_place_decls :: proc(l: ^Lowerer, removed: []bool) {
    p        := l.p
    dead_reg := make([]bool, len(p.reg_types), context.temp_allocator)
    any_dead := false
    for d in l.in_place {
        if !slot_is_local(l.m, p, d.var, allow_writes = true) {
            continue
        }
        removed[d.tmp] = true
        dead_reg[d.copy] = true
        any_dead = true
        for &block in p.blocks {
            #reverse for &instr, i in block.instrs {
                if instr.op == .Load && instr.dst == d.copy {
                    ordered_remove(&block.instrs, i)
                    continue
                }
                if instr.op == .Store && len(instr.args) == 2 {
                    if r, is_reg := instr.args[1].(ir.Reg); is_reg && r == d.copy {
                        ordered_remove(&block.instrs, i)
                        continue
                    }
                }
                for &arg in instr.args {
                    if s, is_slot := arg.(ir.Slot); is_slot && s == d.tmp {
                        arg = d.var
                    }
                }
            }
        }
        for &dv in p.debug_vars {
            if s, is_slot := dv.base.(ir.Slot); is_slot && s == d.tmp {
                dv.base = d.var
            }
        }
    }
    if any_dead {
        remove_regs(p, dead_reg)
    }
}

// Removes the registers marked in dead, which no instruction writes or reads, and renumbers the others.
@(private)
remove_regs :: proc(p: ^ir.Proc, dead: []bool) {
    remap := make([]ir.Reg, len(p.reg_types), context.temp_allocator)
    n     := 0
    for d, i in dead {
        if d {
            continue
        }
        remap[i] = ir.Reg(n)
        p.reg_types[n] = p.reg_types[i]
        n += 1
    }
    resize(&p.reg_types, n)
    for &block in p.blocks {
        for &instr in block.instrs {
            if instr.dst != ir.NO_REG {
                instr.dst = remap[instr.dst]
            }
            for &arg in instr.args {
                if r, is_reg := arg.(ir.Reg); is_reg {
                    arg = remap[r]
                }
            }
        }
    }
    for &dv in p.debug_vars {
        if r, is_reg := dv.base.(ir.Reg); is_reg {
            dv.base = remap[r]
        }
    }
}

// Removes the slots marked in removed and renumbers the other slots.
@(private)
remove_slots :: proc(p: ^ir.Proc, removed: []bool) {
    remap := make([]int, len(p.slots), context.temp_allocator)
    n     := 0
    for r, i in removed {
        if r {
            remap[i] = -1
            continue
        }
        remap[i] = n
        p.slots[n] = p.slots[i]
        n += 1
    }
    if n == len(p.slots) {
        return
    }
    resize(&p.slots, n)
    for &block in p.blocks {
        for &instr in block.instrs {
            for &arg in instr.args {
                if s, is_slot := arg.(ir.Slot); is_slot {
                    arg = ir.Slot(remap[s])
                }
            }
        }
    }
    for &dv in p.debug_vars {
        if s, is_slot := dv.base.(ir.Slot); is_slot {
            dv.base = ir.Slot(remap[s])
        }
    }
}

@(private)
By_Ref_Param :: struct {
    slot:  ir.Slot,
    index: int,
}

// A by-reference parameter that the procedure only reads uses the address from the caller in place of
// its slot. When the procedure writes to the parameter or takes its address, the entry block copies
// the value into the slot.
@(private)
bind_by_ref_params :: proc(l: ^Lowerer, params: []By_Ref_Param, removed: []bool) {
    p      := l.p
    copies := make([dynamic]ir.Instr, context.temp_allocator)
    for bp in params {
        if slot_is_local(l.m, p, bp.slot, allow_writes = false) {
            removed[bp.slot] = true
            append(&p.ref_params, ir.Ref_Param{bp.index, p.slots[bp.slot]})
            for &block in p.blocks {
                for &instr in block.instrs {
                    for &arg in instr.args {
                        if s, is_slot := arg.(ir.Slot); is_slot && s == bp.slot {
                            arg = ir.param(bp.index)
                        }
                    }
                }
            }
            for &dv in p.debug_vars {
                if s, is_slot := dv.base.(ir.Slot); is_slot && s == bp.slot {
                    dv.base = ir.param(bp.index)
                }
            }
            continue
        }
        // The checker allows a #tail call to pass only a parameter that the procedure does not change.
        for block in p.blocks {
            for instr in block.instrs {
                if !instr.tail {
                    continue
                }
                for arg in instr.args {
                    s, is_slot := arg.(ir.Slot)
                    assert(!is_slot || s != bp.slot, "a #tail call passes a by-reference parameter that is copied")
                }
            }
        }
        t := p.slots[bp.slot].type
        append(&p.reg_types, t)
        r         := ir.Reg(len(p.reg_types) - 1)
        load_args := make([]ir.Value, 1, p.blocks.allocator)
        load_args[0] = ir.param(bp.index)
        store_args := make([]ir.Value, 2, p.blocks.allocator)
        store_args[0] = bp.slot
        store_args[1] = r
        append(&copies, ir.Instr{op = .Load, dst = r, type = t, args = load_args, span = p.span})
        append(&copies, ir.Instr{op = .Store, dst = ir.NO_REG, type = t, args = store_args, span = p.span})
    }
    inject_at(&p.blocks[0].instrs, 0, ..copies[:])
}

// True when the address of the slot s does not leave the instructions that use it: p loads from s and
// from field and element addresses of s, and passes these addresses only as by-reference arguments.
// With allow_writes, p can also store to them and pass them as by-reference result destinations.
@(private)
slot_is_local :: proc(m: ^ir.Module, p: ^ir.Proc, s: ir.Slot, allow_writes: bool) -> bool {
    derived := make([]bool, len(p.reg_types), context.temp_allocator)
    is_addr :: proc(derived: []bool, s: ir.Slot, v: ir.Value) -> bool {
        #partial switch x in v {
        case ir.Slot:
            return x == s
        case ir.Reg:
            return derived[x]
        }
        return false
    }
    // Field and element addresses of s. Blocks are not in dominance order, so repeat until no change.
    for changed := true; changed; {
        changed = false
        for block in p.blocks {
            for instr in block.instrs {
                if (instr.op == .Field_Addr || instr.op == .Index_Addr) && !derived[instr.dst] && is_addr(derived, s, instr.args[0]) {
                    derived[instr.dst] = true
                    changed = true
                }
            }
        }
    }
    for block in p.blocks {
        for instr in block.instrs {
            for arg, k in instr.args {
                if !is_addr(derived, s, arg) {
                    continue
                }
                #partial switch instr.op {
                case .Load, .Field_Addr, .Index_Addr:
                    if k == 0 {
                        continue
                    }
                case .Store:
                    if allow_writes && k == 0 {
                        continue
                    }
                case .Call:
                    callee: ^types.Type
                    #partial switch x in instr.args[0] {
                    case ir.Proc_Ref:
                        callee = m.procs[x].type
                    case ir.Reg:
                        callee = p.reg_types[x]
                    }
                    if k > 0 && callee != nil && k - 1 < len(types.underlying(callee).params) && ir.param_by_ref(callee, k - 1) {
                        continue
                    }
                    // The by-reference result destinations are the last arguments.
                    if allow_writes && k > 0 && callee != nil && k >= len(instr.args) - ir.by_ref_result_count(callee) {
                        continue
                    }
                }
                return false
            }
        }
    }
    return true
}

// Appends an instruction to the current block.
@(private)
emit :: proc(l: ^Lowerer, instr: ir.Instr, args: ..ir.Value) -> ir.Reg {
    i := instr
    i.args = args
    i.span = l.span
    i.scope = l.scope
    return ir.emit(l.p, l.block, i)
}

@(private)
branch_weight :: proc(l: ^Lowerer, n: ^ast.Node) -> ir.Branch_Weight {
    switch l.checked.branch_hints[n] {
    case .None:
        return .None
    case .Likely:
        return .Likely
    case .Unlikely:
        return .Unlikely
    }
    return .None
}

@(private)
current_results :: proc(l: ^Lowerer) -> []^types.Type {
    if len(l.inline_frames) > 0 {
        return l.inline_frames[len(l.inline_frames) - 1].type.results
    }
    return l.p.type.results
}

@(private)
current_defer_base :: proc(l: ^Lowerer) -> int {
    if len(l.inline_frames) > 0 {
        return l.inline_frames[len(l.inline_frames) - 1].defer_base
    }
    return 0
}

@(private)
emit_return :: proc(l: ^Lowerer, values: []ir.Value) {
    if len(l.inline_frames) > 0 {
        frame := l.inline_frames[len(l.inline_frames) - 1]
        for v, i in values {
            emit(l, {op = .Store, type = frame.type.results[i]}, frame.result_slots[i], v)
        }
        emit(l, {op = .Br, then_block = frame.exit_block})
        return
    }
    if ir.by_ref_result_count(l.p.type) == 0 {
        emit(l, {op = .Ret}, ..values)
        return
    }
    // A by-reference result is stored through its address; nil: it is already there.
    rets := make([dynamic]ir.Value, 0, len(values), context.temp_allocator)
    for v, i in values {
        if !ir.result_by_ref(l.p.type, i) {
            append(&rets, v)
        } else if v != nil {
            emit(l, {op = .Store, type = l.p.type.results[i]}, ir.result_param(l.m, l.p, i), v)
        }
    }
    emit(l, {op = .Ret}, ..rets[:])
}

@(private)
terminated :: proc(l: ^Lowerer) -> bool {
    instrs := l.p.blocks[l.block].instrs
    return len(instrs) > 0 && ir.is_terminator(instrs[len(instrs) - 1].op)
}

// Ends the current block with a jump to b, when it has no terminator.
@(private)
branch_to :: proc(l: ^Lowerer, b: ir.Block_Id) {
    if !terminated(l) {
        emit(l, {op = .Br, then_block = b})
    }
}

@(private)
slot_for :: proc(l: ^Lowerer, e: ^check.Entity) -> ir.Slot {
    if s, ok := l.slots[e]; ok {
        return s
    }
    s := ir.add_slot(l.p, e.type, e.name)
    if e.name != "" && e.name != "_" {
        info := &l.p.slots[s]
        info.is_var = true
        info.span = e.span
        info.scope = l.scope
    }
    l.slots[e] = s
    return s
}

@(private)
temp_slot :: proc(l: ^Lowerer, t: ^types.Type) -> ir.Slot {
    return ir.add_slot(l.p, t, "")
}

// Statements of a scope. The deferred statements of the scope run at its end.
// Statements after a terminator cannot run and are not lowered.
@(private)
lower_block :: proc(l: ^Lowerer, stmts: []^ast.Node) {
    saved := l.scope
    defer l.scope = saved
    enter_decl_scope(l, stmts)
    lower_stmts(l, stmts)
}

// Enters a new scope when a statement of stmts declares a variable. The caller restores l.scope.
@(private)
enter_decl_scope :: proc(l: ^Lowerer, stmts: []^ast.Node) {
    for s in stmts {
        if d, is_decl := s.derived.(^ast.Decl); is_decl && !d.is_constant {
            enter_scope(l, stmts[0])
            return
        }
    }
}

// Makes the scope of the statement n the current scope. The caller restores l.scope.
@(private)
enter_scope :: proc(l: ^Lowerer, n: ^ast.Node) {
    if s, ok := l.scopes[n]; ok {
        l.scope = s
        return
    }
    l.scope = ir.add_scope(l.p, l.scope, n.span)
    l.scopes[n] = l.scope
}

// lower_block without a new scope.
@(private)
lower_stmts :: proc(l: ^Lowerer, stmts: []^ast.Node) {
    base := len(l.defers)
    for s in stmts {
        if terminated(l) {
            break
        }
        lower_stmt(l, s)
    }
    run_defers(l, base)
    resize(&l.defers, base)
}

// A body of if, for and defer: a scope with one statement.
@(private)
lower_body :: proc(l: ^Lowerer, n: ^ast.Node) {
    if b, is_block := n.derived.(^ast.Block); is_block {
        lower_block(l, b.stmts)
    } else {
        lower_block(l, {n})
    }
}

// Lowers the deferred statements above base, the last one first.
// is_err == nil means a normal scope exit (errdefer is skipped).
// is_err == Const_Int{1} runs errdefer unconditionally; a runtime bool guards each errdefer.
@(private)
run_defers :: proc(l: ^Lowerer, base: int, is_err: ir.Value = nil) {
    static_err := false
    has_dyn    := false
    if is_err != nil {
        if ci, is_c := is_err.(ir.Const_Int); is_c {
            static_err = ci.value != 0
        } else {
            has_dyn = true
        }
    }
    saved_ctx, saved_scope := l.ctx, l.scope
    defer l.ctx, l.scope = saved_ctx, saved_scope
    for i := len(l.defers) - 1; i >= base && !terminated(l); i -= 1 {
        entry := l.defers[i]
        l.ctx, l.scope = entry.ctx, entry.scope
        if !entry.is_err {
            lower_body(l, entry.stmt)
            continue
        }
        if static_err {
            lower_body(l, entry.stmt)
        } else if has_dyn {
            run_b, skip_b := ir.add_block(l.p), ir.add_block(l.p)
            emit(l, {op = .Br_If, then_block = run_b, else_block = skip_b}, is_err)
            l.block = run_b
            lower_body(l, entry.stmt)
            branch_to(l, skip_b)
            l.block = skip_b
        }
    }
}

@(private)
has_errdefer :: proc(l: ^Lowerer, base: int) -> bool {
    for i := len(l.defers) - 1; i >= base; i -= 1 {
        if l.defers[i].is_err {
            return true
        }
    }
    return false
}

// Produces a bool IR value that is true when val represents an error of type t.
@(private)
lower_is_error :: proc(l: ^Lowerer, val: ir.Value, t: ^types.Type) -> ir.Value {
    u := types.underlying(t)
    if u.kind == .Bool {
        if ci, ok := val.(ir.Const_Int); ok {
            return ir.Const_Int{ci.value == 0 ? 1 : 0}
        }
        if _, ok := val.(ir.Zero); ok {
            return ir.Const_Int{1}
        }
        return emit(l, {op = .Not, type = types.t_bool}, val)
    }
    if ci, ok := val.(ir.Const_Int); ok {
        return ir.Const_Int{ci.value != 0 ? 1 : 0}
    }
    if _, ok := val.(ir.Zero); ok {
        return ir.Const_Int{0}
    }
    if sr, ok := val.(ir.String_Ref); ok {
        return ir.Const_Int{len(l.m.strings[sr]) != 0 ? 1 : 0}
    }
    if u.kind == .String {
        cnt := emit(l, {op = .Extract, type = types.t_s64, index = 1}, val)
        return emit(l, {op = .Cmp, cmp = .Ne, type = types.t_s64}, cnt, ir.Const_Int{0})
    }
    return emit(l, {op = .Cmp, cmp = .Ne, type = t}, val, ir.Zero{})
}

// The span of the next instructions. Inserted code keeps the span of its #insert.
@(private)
set_span :: proc(l: ^Lowerer, span: source.Span) {
    if l.inserted == 0 {
        l.span = span
    }
}

@(private)
lower_stmt :: proc(l: ^Lowerer, n: ^ast.Node) {
    saved := l.span
    set_span(l, n.span)
    defer l.span = saved

    #partial switch v in n.derived {
    case ^ast.Block:
        lower_block(l, v.stmts)
    case ^ast.Expr_Stmt:
        // #run ran during checking; an unused result needs no code.
        if d, is_dir := v.expr.derived.(^ast.Directive); is_dir && (d.name == "import" || d.name == "run") {
            return
        } else if is_dir && d.name == "insert" {
            l.inserted += 1
            lower_stmts(l, l.checked.inserts[d])
            l.inserted -= 1
            return
        }
        lower_expr(l, v.expr)
    case ^ast.Decl:
        lower_local_decl(l, v)
    case ^ast.Assign:
        lower_assign(l, v)
    case ^ast.If:
        lower_if(l, v)
    case ^ast.For:
        lower_for(l, v)
    case ^ast.Return:
        lower_return(l, v)
    case ^ast.Backtick_Stmt:
        lower_backtick(l, v)
    case ^ast.Defer:
        append(&l.defers, Defer_Entry{stmt = v.stmt, is_err = v.is_err, ctx = l.ctx, scope = l.scope})
    case ^ast.Push_Context:
        lower_push_context(l, v)
    case ^ast.Branch:
        loop := l.loops[len(l.loops) - 1]
        if target, has_target := l.checked.branch_targets[v]; has_target {
            for i := len(l.loops) - 1; i >= 0; i -= 1 {
                if l.loops[i].node == target {
                    loop = l.loops[i]
                    break
                }
            }
        }
        run_defers(l, loop.defer_count)
        branch_to(l, v.kind == .Break ? loop.break_to : loop.continue_to)
    case ^ast.Directive:
        if v.name == "no_bounds_check" && v.operand != nil {
            saved_nbc := l.no_bounds_check
            l.no_bounds_check = true
            lower_stmt(l, v.operand)
            l.no_bounds_check = saved_nbc
            return
        }
        if v.name == "no_warnings" {
            if v.operand != nil {
                lower_stmt(l, v.operand)
            }
            return
        }
        if v.name == "assert" {
            // The checker evaluated it.
            return
        }
        panic("lower: directive outside of the checked subset")
    case:
        panic("lower: statement outside of the checked subset")
    }
}

@(private)
lower_local_decl :: proc(l: ^Lowerer, d: ^ast.Decl) {
    if d.is_constant {
        return // procedures are lowered on their own; constants are values
    }
    list := make([]^check.Entity, len(d.names), context.temp_allocator)
    for name, i in d.names {
        list[i] = l.checked.defs[name.derived.(^ast.Ident)]
    }

    if len(d.values) == 0 {
        for e in list {
            s := slot_for(l, e)
            emit(l, {op = .Store, type = e.type}, s, ir.Zero{})
            if types.has_default_init(e.type) {
                emit_default_fields(l, s, e.type)
            }
        }
        return
    }
    // a, b := f();
    if len(d.values) == 1 && len(list) > 1 {
        tuple := lower_expr(l, d.values[0])
        tt    := type_of(l, d.values[0])
        for e, i in list {
            x := emit(l, {op = .Extract, type = tt.results[i], index = i}, tuple)
            v := convert_value(l, x, tt.results[i], e.type)
            emit(l, {op = .Store, type = e.type}, slot_for(l, e), v)
        }
        return
    }
    // A single variable: construct compound literals, relative pointers and call results in place.
    if len(list) == 1 {
        e := list[0]
        if !builds_in_place(l, d.values[0], e.type) {
            lower_store_to(l, slot_for(l, e), d.values[0], e.type)
            return
        }
        // Built in a temporary; merge_in_place_decls uses the slot of e when its address is not taken.
        tmp := temp_slot(l, e.type)
        lower_store_to(l, tmp, d.values[0], e.type)
        r := emit(l, {op = .Load, type = e.type}, tmp)
        emit(l, {op = .Store, type = e.type}, slot_for(l, e), r)
        append(&l.in_place, In_Place_Decl{tmp, slot_for(l, e), r})
        return
    }
    // All values are computed before the new names exist.
    values := make([]ir.Value, len(list), context.temp_allocator)
    for e, i in list {
        if types.underlying(e.type).kind == .Relative_Ptr {
            values[i] = lower_ptr_for_rel(l, d.values[i], e.type)
        } else {
            values[i] = lower_expr(l, d.values[i])
        }
    }
    for e, i in list {
        if types.underlying(e.type).kind == .Relative_Ptr {
            store_rel_ptr(l, slot_for(l, e), values[i], e.type)
        } else {
            emit(l, {op = .Store, type = e.type}, slot_for(l, e), values[i])
        }
    }
}

@(private)
lower_assign :: proc(l: ^Lowerer, a: ^ast.Assign) {
    if a.op != .Eq {
        lower_op_assign(l, a)
        return
    }
    // Single-target compound literal with relative pointers: construct directly into destination.
    if len(a.lhs) == 1 && len(a.rhs) == 1 && !is_blank(a.lhs[0]) && !(a.lhs[0] in l.checked.index_writes) && types.has_relative_ptr(type_of(l, a.lhs[0])) {
        if _, is_comp := a.rhs[0].derived.(^ast.Compound_Lit); is_comp {
            if _, has_conv := l.checked.converts[a.rhs[0]]; !has_conv {
                addr := lower_addr(l, a.lhs[0])
                lower_compound_into(l, addr, a.rhs[0].derived.(^ast.Compound_Lit), type_of(l, a.lhs[0]))
                return
            }
        }
    }
    values := make([]ir.Value, len(a.lhs), context.temp_allocator)
    if len(a.rhs) == 1 && len(a.lhs) > 1 {
        tuple := lower_expr(l, a.rhs[0])
        tt    := type_of(l, a.rhs[0])
        for target, i in a.lhs {
            if !is_blank(target) {
                x := emit(l, {op = .Extract, type = tt.results[i], index = i}, tuple)
                values[i] = convert_value(l, x, tt.results[i], type_of(l, target))
            }
        }
    } else {
        for r, i in a.rhs {
            if !is_blank(a.lhs[i]) && !(a.lhs[i] in l.checked.index_writes) && types.underlying(type_of(l, a.lhs[i])).kind == .Relative_Ptr {
                values[i] = lower_ptr_for_rel(l, r, type_of(l, a.lhs[i]))
            } else {
                values[i] = lower_expr(l, r)
            }
        }
    }
    // a, b = b, a: all values and addresses are computed before the first store.
    places := make([]Place, len(a.lhs), context.temp_allocator)
    for target, i in a.lhs {
        if !is_blank(target) && !(target in l.checked.index_writes) {
            places[i] = lower_place(l, target)
        }
    }
    for target, i in a.lhs {
        if call, is_write := l.checked.index_writes[target]; is_write {
            l.precomputed[a.rhs[i]] = values[i]
            lower_call(l, call, nil)
            delete_key(&l.precomputed, a.rhs[i])
            continue
        }
        if !is_blank(target) {
            t := type_of(l, target)
            if types.underlying(t).kind == .Relative_Ptr {
                store_rel_ptr(l, places[i].addr, values[i], t)
            } else {
                store_place(l, places[i], t, values[i])
            }
        }
    }
}

// x += y: the address of x is computed once.
@(private)
lower_op_assign :: proc(l: ^Lowerer, a: ^ast.Assign) {
    if op, ok := l.checked.assign_ops[a]; ok {
        lower_assign_operator(l, a, op)
        return
    }
    target, r := a.lhs[0], a.rhs[0]
    t     := type_of(l, target)
    place := lower_place(l, target)
    x     := load_place(l, place, t)
    y     := lower_expr(l, r)

    result: ir.Value
    #partial switch a.op {
    case .Plus_Eq:
        result = types.underlying(t).kind == .Pointer ? pointer_add(l, x, t, y, type_of(l, r), false) : arith(l, .Plus, t, x, y)
    case .Minus_Eq:
        result = types.underlying(t).kind == .Pointer ? pointer_add(l, x, t, y, type_of(l, r), true) : arith(l, .Minus, t, x, y)
    case .Star_Eq:
        result = arith(l, .Star, t, x, y)
    case .Slash_Eq:
        result = arith(l, .Slash, t, x, y)
    case .Percent_Eq:
        result = arith(l, .Percent, t, x, y)
    case .Amp_Eq:
        result = arith(l, .Amp, t, x, y)
    case .Pipe_Eq:
        result = arith(l, .Pipe, t, x, y)
    case .Caret_Eq:
        result = arith(l, .Caret, t, x, y)
    case .Shl_Eq:
        result = arith(l, .Shl, t, x, shift_count(l, y, final_type(l, r), t))
    case .Shr_Eq:
        result = arith(l, .Shr, t, x, shift_count(l, y, final_type(l, r), t))
    case:
        panic("lower: unknown assignment operator")
    }
    store_place(l, place, t, result)
}

// a op= b with a user operator. The left side and an index base are evaluated once.
@(private)
lower_assign_operator :: proc(l: ^Lowerer, a: ^ast.Assign, op: check.Assign_Op) {
    target := a.lhs[0]
    switch op.kind {
    case .Compound:
        lower_call(l, op.call, nil)
    case .Binary_Fallback:
        t     := type_of(l, target)
        place := lower_place(l, target)
        x     := load_place(l, place, t)
        if to, has_conv := l.checked.converts[target]; has_conv {
            x = convert_value(l, x, t, to)
        }
        l.precomputed[target] = x
        result := lower_call(l, op.call, type_of(l, op.call))
        delete_key(&l.precomputed, target)
        store_place(l, place, t, result)
    case .Index_Update:
        idx       := target.derived.(^ast.Index)
        base_t    := type_of(l, idx.expr)
        base_addr := lower_addr(l, idx.expr)
        l.precomputed_addr[idx.expr] = base_addr
        l.precomputed[idx.expr] = emit(l, {op = .Load, type = base_t}, base_addr)
        l.precomputed[idx.index] = lower_expr(l, idx.index)
        l.precomputed[op.value] = lower_expr(l, op.value)
        lower_call(l, op.call, nil)
        delete_key(&l.precomputed_addr, idx.expr)
        delete_key(&l.precomputed, idx.expr)
        delete_key(&l.precomputed, idx.index)
        delete_key(&l.precomputed, op.value)
    }
}

@(private)
is_blank :: proc(n: ^ast.Node) -> bool {
    ident, ok := n.derived.(^ast.Ident)
    return ok && ident.name == "_"
}

@(private)
lower_static_branch :: proc(l: ^Lowerer, n: ^ast.Node) {
    if b, is_block := n.derived.(^ast.Block); is_block {
        for s in b.stmts {
            if terminated(l) {
                break
            }
            lower_stmt(l, s)
        }
    } else if !terminated(l) {
        lower_stmt(l, n)
    }
}

@(private)
lower_if :: proc(l: ^Lowerer, v: ^ast.If) {
    if v.is_static {
        if l.checked.static_ifs[v] {
            lower_static_branch(l, v.body)
        } else if v.else_stmt != nil {
            lower_static_branch(l, v.else_stmt)
        }
        return
    }
    if sw, is_switch := v.cond.derived.(^ast.Switch); is_switch {
        lower_switch_stmt(l, sw)
        return
    }
    cond   := lower_expr(l, v.cond)
    then_b := ir.add_block(l.p)
    done   := ir.add_block(l.p)
    else_b := done
    if v.else_stmt != nil {
        else_b = ir.add_block(l.p)
    }
    emit(l, {op = .Br_If, weight = branch_weight(l, v), then_block = then_b, else_block = else_b}, cond)

    l.block = then_b
    lower_body(l, v.body)
    branch_to(l, done)
    if v.else_stmt != nil {
        l.block = else_b
        lower_body(l, v.else_stmt)
        branch_to(l, done)
    }
    l.block = done
}

@(private)
lower_switch_stmt :: proc(l: ^Lowerer, sw: ^ast.Switch) {
    subj   := lower_expr(l, sw.subject)
    subj_t := final_type(l, sw.subject)
    done   := ir.add_block(l.p)

    body_blocks := make([]ir.Block_Id, len(sw.cases), context.temp_allocator)
    default_idx := -1
    last_val_ci := -1
    for clause, ci in sw.cases {
        body_blocks[ci] = ir.add_block(l.p)
        if len(clause.values) == 0 {
            default_idx = ci
        } else {
            last_val_ci = ci
        }
    }

    default_block := done
    if default_idx >= 0 {
        default_block = body_blocks[default_idx]
    } else if sw.is_complete {
        default_block = ir.add_block(l.p)
    }
    default_w := default_idx >= 0 ? branch_weight(l, sw.cases[default_idx]) : ir.Branch_Weight.None

    for clause, ci in sw.cases {
        if len(clause.values) == 0 {
            continue
        }
        cw := branch_weight(l, clause)
        for val_node, vi in clause.values {
            w := cw
            if w == .None {
                if default_w == .Likely {
                    w = .Unlikely
                } else if default_w == .Unlikely && ci == last_val_ci && vi == len(clause.values) - 1 {
                    w = .Likely
                }
            }
            val := lower_expr(l, val_node)
            eq  := emit(l, {op = .Cmp, cmp = .Eq, type = subj_t}, subj, val)
            nxt := ir.add_block(l.p)
            emit(l, {op = .Br_If, weight = w, then_block = body_blocks[ci], else_block = nxt}, eq)
            l.block = nxt
        }
    }
    emit(l, {op = .Br, then_block = default_block})

    for clause, ci in sw.cases {
        l.block = body_blocks[ci]
        lower_block(l, clause.body)
        branch_to(l, done)
    }
    if default_idx < 0 && sw.is_complete {
        l.block = default_block
        emit(l, {op = .Unreachable})
    }
    l.block = done
}

// Lowers the loop body with break and continue targets.
@(private)
loop_body :: proc(l: ^Lowerer, f: ^ast.For, break_to, continue_to: ir.Block_Id) {
    append(&l.loops, Loop{f, break_to, continue_to, len(l.defers)})
    lower_body(l, f.body)
    pop(&l.loops)
    branch_to(l, continue_to)
}

@(private)
lower_for :: proc(l: ^Lowerer, f: ^ast.For) {
    info  := l.checked.fors[f]
    saved := l.scope
    defer l.scope = saved
    if info.kind != .Cond && info.kind != .Expansion {
        enter_scope(l, f) // of the loop variables
    }
    switch info.kind {
    case .Cond:
        cond_b, body_b, exit_b := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
        branch_to(l, cond_b)
        l.block = cond_b
        c := lower_expr(l, f.iter)
        emit(l, {op = .Br_If, then_block = body_b, else_block = exit_b}, c)
        l.block = body_b
        loop_body(l, f, exit_b, cond_b)
        l.block = exit_b
    case .Range:
        lower_range(l, f, info)
    case .Array, .Slice:
        lower_for_each(l, f, info)
    case .Expansion:
        lower_call(l, info.call, nil)
    }
}

// for i: a..<b, for i: a..=b and the reverse forms. a and b are computed once.
// The step tests the end before it changes i, so the loop ends also at the end of the type.
@(private)
lower_range :: proc(l: ^Lowerer, f: ^ast.For, info: check.For_Info) {
    r         := f.iter.derived.(^ast.Binary)
    t         := info.value.type
    inclusive := r.op == .Dot_Dot_Eq
    lo        := lower_expr(l, r.left)
    hi        := lower_expr(l, r.right)
    it        := slot_for(l, info.value)
    // The loop compares with the end, which is hi forward and lo in reverse.
    end_slot  := temp_slot(l, t)
    emit(l, {op = .Store, type = t}, end_slot, info.reverse ? lo : hi)

    one := ir.Const_Int{1}
    cond_b, body_b, step_b, exit_b := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
    if !info.reverse {
        // it = lo; for it < hi (it <= hi) { body; if it == hi break; it += 1 }
        emit(l, {op = .Store, type = t}, it, lo)
        branch_to(l, cond_b)
        l.block = cond_b
        i := emit(l, {op = .Load, type = t}, it)
        h := emit(l, {op = .Load, type = t}, end_slot)
        c := emit(l, {op = .Cmp, cmp = int_cmp(t, inclusive ? .Lt_Eq : .Lt), type = t}, i, h)
        emit(l, {op = .Br_If, then_block = body_b, else_block = exit_b}, c)
        l.block = body_b
        loop_body(l, f, exit_b, step_b)
        l.block = step_b
        i2 := emit(l, {op = .Load, type = t}, it)
        if inclusive {
            h2     := emit(l, {op = .Load, type = t}, end_slot)
            last   := emit(l, {op = .Cmp, cmp = .Eq, type = t}, i2, h2)
            next_b := ir.add_block(l.p)
            emit(l, {op = .Br_If, then_block = exit_b, else_block = next_b}, last)
            l.block = next_b
        }
        n := emit(l, {op = .Add, type = t}, i2, one)
        emit(l, {op = .Store, type = t}, it, n)
        emit(l, {op = .Br, then_block = cond_b})
        l.block = exit_b
        return
    }

    if !inclusive {
        // it = hi; for it > lo { it -= 1; body }
        emit(l, {op = .Store, type = t}, it, hi)
        branch_to(l, cond_b)
        l.block = cond_b
        i := emit(l, {op = .Load, type = t}, it)
        b := emit(l, {op = .Load, type = t}, end_slot)
        c := emit(l, {op = .Cmp, cmp = int_cmp(t, .Gt), type = t}, i, b)
        emit(l, {op = .Br_If, then_block = step_b, else_block = exit_b}, c)
        l.block = step_b
        n := emit(l, {op = .Sub, type = t}, i, one)
        emit(l, {op = .Store, type = t}, it, n)
        emit(l, {op = .Br, then_block = body_b})
        l.block = body_b
        loop_body(l, f, exit_b, cond_b)
        l.block = exit_b
        return
    }

    // it = hi; for it >= lo { body; if it == lo break; it -= 1 }
    emit(l, {op = .Store, type = t}, it, hi)
    branch_to(l, cond_b)
    l.block = cond_b
    i := emit(l, {op = .Load, type = t}, it)
    b := emit(l, {op = .Load, type = t}, end_slot)
    c := emit(l, {op = .Cmp, cmp = int_cmp(t, .Gt_Eq), type = t}, i, b)
    emit(l, {op = .Br_If, then_block = body_b, else_block = exit_b}, c)
    l.block = body_b
    loop_body(l, f, exit_b, step_b)
    l.block = step_b
    i2     := emit(l, {op = .Load, type = t}, it)
    b2     := emit(l, {op = .Load, type = t}, end_slot)
    last   := emit(l, {op = .Cmp, cmp = .Eq, type = t}, i2, b2)
    next_b := ir.add_block(l.p)
    emit(l, {op = .Br_If, then_block = exit_b, else_block = next_b}, last)
    l.block = next_b
    n := emit(l, {op = .Sub, type = t}, i2, one)
    emit(l, {op = .Store, type = t}, it, n)
    emit(l, {op = .Br, then_block = cond_b})
    l.block = exit_b
}

// for items, for * items, for < items. it_index counts the steps.
@(private)
lower_for_each :: proc(l: ^Lowerer, f: ^ast.For, info: check.For_Info) {
    t    := types.underlying(type_of(l, f.iter))
    elem := t.elem
    s64  := types.t_s64
    data: ir.Value
    count: ir.Value
    if info.kind == .Array {
        data = addr_of_operand(l, f.iter)
        count = ir.Const_Int{i128(t.len)}
    } else {
        v := lower_expr(l, f.iter)
        data = emit(l, {op = .Extract, type = types.pointer_to(&l.checked.table, elem), index = 0}, v)
        count = emit(l, {op = .Extract, type = s64, index = 1}, v)
    }
    count_slot := temp_slot(l, s64)
    emit(l, {op = .Store, type = s64}, count_slot, count)
    idx   := slot_for(l, info.index)
    value := slot_for(l, info.value)

    cond_b, body_b, exit_b := ir.add_block(l.p), ir.add_block(l.p), ir.add_block(l.p)
    // Writes the element at index i to it.
    set_it :: proc(l: ^Lowerer, f: ^ast.For, data: ir.Value, i: ir.Value, elem: ^types.Type, value: ir.Slot, value_type: ^types.Type) {
        addr := emit(l, {op = .Index_Addr, type = elem}, data, i)
        if f.by_pointer {
            emit(l, {op = .Store, type = value_type}, value, addr)
        } else {
            x := emit(l, {op = .Load, type = elem}, addr)
            emit(l, {op = .Store, type = elem}, value, x)
        }
    }

    if !info.reverse {
        // it_index = 0; for it_index < count { it = data[it_index]; body; it_index += 1 }
        emit(l, {op = .Store, type = s64}, idx, ir.Const_Int{0})
        branch_to(l, cond_b)
        l.block = cond_b
        i := emit(l, {op = .Load, type = s64}, idx)
        n := emit(l, {op = .Load, type = s64}, count_slot)
        c := emit(l, {op = .Cmp, cmp = .Lt_S, type = s64}, i, n)
        emit(l, {op = .Br_If, then_block = body_b, else_block = exit_b}, c)
        l.block = body_b
        set_it(l, f, data, i, elem, value, info.value.type)
        step_b := ir.add_block(l.p)
        loop_body(l, f, exit_b, step_b)
        l.block = step_b
        i2   := emit(l, {op = .Load, type = s64}, idx)
        next := emit(l, {op = .Add, type = s64}, i2, ir.Const_Int{1})
        emit(l, {op = .Store, type = s64}, idx, next)
        emit(l, {op = .Br, then_block = cond_b})
        l.block = exit_b
        return
    }

    // it_index = count; for it_index > 0 { it_index -= 1; it = data[it_index]; body }
    emit(l, {op = .Store, type = s64}, idx, count)
    branch_to(l, cond_b)
    l.block = cond_b
    i := emit(l, {op = .Load, type = s64}, idx)
    c := emit(l, {op = .Cmp, cmp = .Gt_S, type = s64}, i, ir.Const_Int{0})
    emit(l, {op = .Br_If, then_block = body_b, else_block = exit_b}, c)
    l.block = body_b
    prev := emit(l, {op = .Sub, type = s64}, i, ir.Const_Int{1})
    emit(l, {op = .Store, type = s64}, idx, prev)
    set_it(l, f, data, prev, elem, value, info.value.type)
    loop_body(l, f, exit_b, cond_b)
    l.block = exit_b
}

// The results are computed before the deferred statements run.
@(private)
lower_return :: proc(l: ^Lowerer, r: ^ast.Return) {
    if target, has_target := l.checked.return_targets[r]; has_target {
        lower_return_to(l, r, target)
        return
    }
    lower_return_direct(l, r)
}

// Unwinds inline frames down to target (nil for the enclosing procedure), splicing each popped
// macro's `defer statements at its defer base, and lowers r into that target.
@(private)
lower_return_to :: proc(l: ^Lowerer, r: ^ast.Return, target: ^check.Expansion) {
    popped := make([dynamic]Inline_Frame, context.temp_allocator)
    saved  := l.defers
    all    := make([dynamic]Defer_Entry, len(saved), len(saved), context.temp_allocator)
    copy(all[:], saved[:])
    for len(l.inline_frames) > 0 {
        top := l.inline_frames[len(l.inline_frames) - 1]
        if top.expansion == target {
            break
        }
        frame := pop(&l.inline_frames)
        append(&popped, frame)
        if frame.is_macro && len(frame.caller_defers) > 0 {
            next_all := make([dynamic]Defer_Entry, 0, len(all) + len(frame.caller_defers), context.temp_allocator)
            append(&next_all, ..all[:frame.defer_base])
            append(&next_all, ..frame.caller_defers[:])
            append(&next_all, ..all[frame.defer_base:])
            all = next_all
        }
    }
    l.defers = all
    lower_return_direct(l, r)
    l.defers = saved
    for i := len(popped) - 1; i >= 0; i -= 1 {
        append(&l.inline_frames, popped[i])
    }
}

@(private)
lower_return_direct :: proc(l: ^Lowerer, r: ^ast.Return) {
    // An inlined body makes a #tail call as a normal call.
    if len(r.results) == 1 && len(l.inline_frames) == 0 {
        if d, is_dir := r.results[0].derived.(^ast.Directive); is_dir && d.name == "tail" {
            lower_call(l, d.operand.derived.(^ast.Call), type_of(l, d.operand), tail = true)
            return
        }
    }
    results    := current_results(l)
    defer_base := current_defer_base(l)
    values     := make([]ir.Value, len(results), context.temp_allocator)
    if len(r.results) == 1 && len(results) > 1 {
        tuple := lower_expr(l, r.results[0])
        tt    := type_of(l, r.results[0])
        for t, i in results {
            x := emit(l, {op = .Extract, type = tt.results[i], index = i}, tuple)
            values[i] = convert_value(l, x, tt.results[i], t)
        }
    } else {
        by_ref := len(l.inline_frames) == 0
        for x, i in r.results {
            if by_ref && ir.result_by_ref(l.p.type, i) {
                // Written to the destination of the caller; values[i] stays nil.
                lower_store_to(l, ir.result_param(l.m, l.p, i), x, results[i])
                continue
            }
            values[i] = lower_expr(l, x)
        }
    }
    is_err: ir.Value
    if len(results) > 0 && has_errdefer(l, defer_base) {
        last := len(results) - 1
        err  := values[last]
        if err == nil {
            err = emit(l, {op = .Load, type = results[last]}, ir.result_param(l.m, l.p, last))
        }
        is_err = lower_is_error(l, err, results[last])
    }
    run_defers(l, defer_base, is_err)
    if !terminated(l) {
        emit_return(l, values)
    }
}

// Records 'context' as a debug variable in the current scope when ctx is a Slot, Reg or Global.
@(private)
add_context_debug_var :: proc(l: ^Lowerer, ctx: ir.Value, span: source.Span) {
    #partial switch _ in ctx {
    case ir.Slot, ir.Reg, ir.Global:
        append(&l.p.debug_vars, ir.Debug_Var{
            info = {
                type   = l.checked.context_type,
                name   = "context",
                is_var = true,
                span   = span,
                scope  = l.scope,
            },
            base = ctx,
        })
    }
}

// Records the members brought into scope by 'using' parameters as debug variables in the current scope.
@(private)
add_using_debug_vars :: proc(l: ^Lowerer, info: ^check.Proc_Info) {
    for alias in info.using_aliases {
        if alias.name == "" || alias.name == "_" || len(alias.using_steps) == 0 {
            continue
        }
        // A #bits field shares a storage unit with other fields and has no byte address of its own.
        if alias.using_steps[len(alias.using_steps) - 1].bit_size > 0 {
            continue
        }
        base_slot, ok := l.slots[alias.using_base]
        if !ok {
            continue
        }
        steps := make([dynamic]ir.Addr_Step, 0, len(alias.using_steps), l.p.debug_vars.allocator)
        cur_t := types.underlying(alias.using_base.type)
        if alias.using_base_deref {
            cur_t = types.underlying(cur_t.elem)
        }
        for step in alias.using_steps {
            f := cur_t.fields[step.index]
            if len(steps) > 0 && !steps[len(steps) - 1].deref {
                steps[len(steps) - 1].offset += f.offset
                steps[len(steps) - 1].deref = step.deref
            } else {
                append(&steps, ir.Addr_Step{offset = f.offset, deref = step.deref})
            }
            ft := types.underlying(f.type)
            cur_t = step.deref ? types.underlying(ft.elem) : ft
        }
        append(&l.p.debug_vars, ir.Debug_Var{
            info  = {
                type   = alias.type,
                name   = alias.name,
                is_var = true,
                span   = alias.span,
                scope  = l.scope,
            },
            base  = base_slot,
            deref = alias.using_base_deref,
            steps = steps[:],
        })
    }
}

// push_context x { ... }: an addressable x becomes the context; any other value is copied first.
@(private)
lower_push_context :: proc(l: ^Lowerer, v: ^ast.Push_Context) {
    ctx: ir.Value
    key := Push_Ctx_Key{l.scope, v}
    if l.checked.push_aliases[v] {
        ctx = lower_addr(l, v.expr)
    } else {
        t         := l.checked.context_type
        s, exists := l.push_ctx_slots[key]
        if !exists {
            s = temp_slot(l, t)
            l.push_ctx_slots[key] = s
        }
        emit(l, {op = .Store, type = t}, s, lower_expr(l, v.expr))
        ctx = s
    }
    saved_ctx   := l.ctx
    saved_scope := l.scope
    is_new      := !(v in l.scopes)
    enter_scope(l, v)
    if is_new {
        add_context_debug_var(l, ctx, v.span)
    }
    l.ctx = ctx
    if b, is_block := v.body.derived.(^ast.Block); is_block {
        lower_stmts(l, b.stmts)
    } else {
        lower_stmts(l, {v.body})
    }
    l.ctx = saved_ctx
    l.scope = saved_scope
}
