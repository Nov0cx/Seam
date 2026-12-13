// Name resolution and type checking across one or more files and modules.
package check

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/ir"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

// Per-phase timings collected during check_file when Options.timings is non-nil.
Timings :: struct {
    files: int,           // additional files loaded via #load or #import
    load:  time.Duration, // loading #load / #import source files
    lex:   time.Duration, // lexing loaded, imported or injected files
    parse: time.Duration, // parsing loaded, imported or injected files
    check: time.Duration, // checking, excluding nested load, lex, parse and #run
    run:   time.Duration, // #run in the interpreter
}

Options :: struct {
    module_paths:       []string,      // extra -module-path directories
    library_paths:      []string,      // directories for '#library' after the directory of the declaring file
    std_modules_dir:    string,        // override standard modules directory (empty uses default lookup)
    no_memory_module:   bool,          // tests: do not load the prelude modules
    no_warnings:        bool,          // suppress all compiler warnings
    warnings_as_errors: bool,          // treat warnings as errors (-Werror)
    expand_smi:         bool,          // expand a standalone .smi file without binding an impl
    explain_call:       string,        // record call resolution details for calls to this name
    source_allocator:   mem.Allocator, // where loaded Source_Files live (defaults to allocator)
    parse_allocator:    mem.Allocator, // where parsed ASTs of loaded/imported files live (defaults to allocator)
    timings:            ^Timings,      // optional per-phase timing collector
    // Runs the code of a #run and sets run.value or run.data. The driver sets it (package comptime).
    // Without it a #run is an error. Errors go to diags.
    run_eval:           proc(s: ^Session, run: ^Run_Info, diags: ^diag.Diagnostics, user_data: rawptr) -> Run_Outcome,
    run_user_data:      rawptr,
}

Run_Outcome :: struct {
    ok:      bool,
    missing: ^Proc_Info, // the code reaches this procedure, whose body is not checked yet
}

// ASCII DLE (Data Link Escape): produced by \% in quoted string literals,
// written back as '%' by format procedures.
ESCAPED_PERCENT :: u8(0x10)

// The value of a constant.
Value :: types.Const_Value

Entity_Kind :: enum u8 {
    Const,
    Var,
    Type,
    Proc, // a constant procedure: name :: (...) { ... }
    Poly_Struct,
    Poly_Proc,
    Builtin,
    Module,
    Field_Alias,  // field brought into scope by a 'using' parameter
    Overload_Set, // procedures with the same name in one scope
    Context,      // the implicit 'context'
    Library,      // #library or #system_library
    Interface,    // #interface "X": the interface itself, not an instance
}

Field_Step :: struct {
    index:      int,
    type:       ^types.Type,
    deref:      bool, // true when this field is a *Struct dereferenced to reach the next step
    bit_offset: int,  // a #bits field: the low bit in the storage unit of type `type`
    bit_size:   int,  // a #bits field: N; 0 for other fields
}

// The last field step when n names a #bits field: a selector or a 'using' alias.
bitfield_step :: proc(out: ^Checked_File, n: ^ast.Node) -> (Field_Step, bool) {
    steps: []Field_Step
    #partial switch v in n.derived {
    case ^ast.Paren:
        return bitfield_step(out, v.expr)
    case ^ast.Selector:
        steps = out.selector_paths[v]
    case ^ast.Ident:
        if e := out.uses[v]; e != nil && e.kind == .Field_Alias {
            steps = e.using_steps
        }
    }
    if len(steps) == 0 || steps[len(steps) - 1].bit_size == 0 {
        return {}, false
    }
    return steps[len(steps) - 1], true
}

Entity_State :: enum u8 {
    Unresolved,
    Resolving,
    Resolved,
}

Builtin :: enum u8 {
    None,
    Move,
    Array_Add,
    Array_Reserve,
    Array_Free,
    Array_Reset,
    Array_Pop,
    Compiler_Report,
    Size_Of,
    Align_Of,
    Offset_Of,
    Type_Info,
    // The #intrinsic procedures of the Thread module. Keep the order: Atomic_Load .. Cpu_Relax is a range.
    Atomic_Load,
    Atomic_Store,
    Atomic_Exchange,
    Atomic_Compare_Exchange,
    Atomic_Compare_Exchange_Weak,
    Atomic_Add,
    Atomic_Sub,
    Atomic_And,
    Atomic_Or,
    Atomic_Xor,
    Atomic_Nand,
    Atomic_Min,
    Atomic_Max,
    Atomic_Increment_Wrap,
    Atomic_Decrement_Wrap,
    Atomic_Fence,
    Atomic_Signal_Fence,
    Cpu_Relax,
    // The #intrinsic procedures of the Math module. Keep the order: Math_Sqrt .. Math_Fma is a range.
    Math_Sqrt,
    Math_Floor,
    Math_Ceil,
    Math_Trunc,
    Math_Round,
    Math_Abs,
    Math_Fma,
    // The #intrinsic procedure of the Syscall module.
    Syscall,
}

// The Seam names of the #intrinsic procedures.
ATOMIC_BUILTIN_NAMES := #partial [Builtin]string{
    .Atomic_Load                  = "atomicLoad",
    .Atomic_Store                 = "atomicStore",
    .Atomic_Exchange              = "atomicExchange",
    .Atomic_Compare_Exchange      = "atomicCompareExchange",
    .Atomic_Compare_Exchange_Weak = "atomicCompareExchangeWeak",
    .Atomic_Add                   = "atomicAdd",
    .Atomic_Sub                   = "atomicSub",
    .Atomic_And                   = "atomicAnd",
    .Atomic_Or                    = "atomicOr",
    .Atomic_Xor                   = "atomicXor",
    .Atomic_Nand                  = "atomicNand",
    .Atomic_Min                   = "atomicMin",
    .Atomic_Max                   = "atomicMax",
    .Atomic_Increment_Wrap        = "atomicIncrementWrap",
    .Atomic_Decrement_Wrap        = "atomicDecrementWrap",
    .Atomic_Fence                 = "atomicFence",
    .Atomic_Signal_Fence          = "atomicSignalFence",
    .Cpu_Relax                    = "cpuRelax",
}

MATH_BUILTIN_NAMES := #partial [Builtin]string{
    .Math_Sqrt  = "intrinsicSqrt",
    .Math_Floor = "intrinsicFloor",
    .Math_Ceil  = "intrinsicCeil",
    .Math_Trunc = "intrinsicTrunc",
    .Math_Round = "intrinsicRound",
    .Math_Abs   = "intrinsicFabs",
    .Math_Fma   = "intrinsicFma",
}

// A checked call of an atomic built-in. type is T, the pointed-to type; nil for fences.
Atomic_Call :: struct {
    type:       ^types.Type,
    order:      types.Memory_Order,
    fail_order: types.Memory_Order, // compare-exchange
}

Entity :: struct {
    kind:                Entity_Kind,
    state:               Entity_State,
    name:                string,
    key:                 string, // the key in its scope when it is not name: a hygienic name of inserted code
    span:                source.Span,
    file:                ^source.Source_File,
    scope:               ^Scope,
    module:              ^Module,
    is_file_private:     bool,
    in_static_if:        bool,           // a top-level declaration inside a top-level '#if'
    insert_dir:          ^ast.Directive, // top-level '#insert' that produced this declaration, or nil
    thread_local:        bool,           // Var: a #thread_local global
    decl:                ^ast.Decl,      // nil for built-in names, parameters, module params and loop variables
    index:               int,            // the position of the name in decl.names
    type:                ^types.Type,
    value:               Value,                 // Const
    proc_lit:            ^ast.Proc_Lit,         // Proc
    poly_struct:         ^Poly_Struct_Template, // Poly_Struct
    poly_proc:           ^Poly_Proc_Template,   // Poly_Proc
    mod:                 ^Module,               // Module
    builtin:             Builtin,
    owner:               ^ast.Proc_Lit,     // the procedure of a local variable; nil for globals
    using_base:          ^Entity,           // Field_Alias: the 'using' parameter entity
    using_base_deref:    bool,              // Field_Alias: true when using_base.type is *Struct
    using_steps:         []Field_Step,      // Field_Alias: field path from using_base
    overloads:           [dynamic]^Entity,  // Overload_Set: the members in declaration order
    overload_set:        ^Entity,           // the set that declares this procedure; nil when the name has one procedure
    library:             ^Library,          // Library
    iface:               ^Interface_Schema, // Interface
    run:                 ^Run_Info,         // Const, Var: a #run whose result is global data
    aggregate:           bool,              // Const: a compound literal of constants, without a Value
    const_impl:          ^Entity,           // Const: a required aggregate constant of an interface; the impl constant gives the value
    notes:               []types.Note,
    changed:             bool, // Var: the procedure assigns to it or takes its address
    missing_optional:    bool, // Proc: an #optional interface procedure that the bound impl does not declare
    used:                bool, // read or referenced
    written:             bool, // Var: assigned to
    implicit:            bool, // implicit loop variable (it, itIndex)
    suppressed_warnings: Warning_Set,
    origin:              ^Origin,
    current_insert_dir:  ^ast.Directive, // non-nil while declaring top-level statements of an #insert
}

// The entity whose declaration gives the value of the aggregate constant e.
aggregate_source :: proc(e: ^Entity) -> ^Entity {
    return e.const_impl != nil ? e.const_impl : e
}

// A C library from #library (a file path without extension) or #system_library (a name).
Library :: struct {
    name:   string,
    system: bool,
}

Scope :: struct {
    parent:          ^Scope,
    entities:        map[string]^Entity,
    lower_entities:  map[string]^Entity,
    imports:         [dynamic]^Module,
    import_trackers: map[^Module]^Tracked_Import,
    module:          ^Module, // non-nil on a file scope: looks up module exports before imports
    defers:          int,     // the defer statements checked in this scope so far
}

Mode :: enum u8 {
    Invalid,  // an error was reported
    No_Value, // a call without results
    Value,
    Var, // addressable
    Const,
    Type,
    Poly_Struct,
    Poly_Proc,
    Builtin,
    Module,
    Overloaded, // an overload set; a call or an expected procedure type selects one member
    Library,
    Interface, // #interface "X"
}

Operand :: struct {
    mode:        Mode,
    type:        ^types.Type,
    value:       Value,
    mod:         ^Module,
    builtin:     Builtin,
    poly_struct: ^Poly_Struct_Template,
    poly_proc:   ^Poly_Proc_Template,
    overloads:   []^Entity, // Overloaded: the resolved Proc and Poly_Proc members
    library:     ^Library,
    iface:       ^Interface_Schema, // Interface
}

Proc_Info :: struct {
    lit:                 ^ast.Proc_Lit,
    type:                ^types.Type,
    params:              []^Entity,
    file:                ^source.Source_File,
    file_scope:          ^Scope,
    scope:               ^Scope, // the scope around the literal
    module:              ^Module,
    no_bounds_check:     bool,
    force_inline:        bool,
    cold:                bool,
    instance_name:       string, // stable IR/LLVM name for polymorphic instances
    display_name:        string, // human-readable debug name for polymorphic instances
    poly_depth:          int,    // instantiation nesting depth
    inst_file:           ^source.Source_File,
    inst_span:           source.Span,
    foreign_name:        string,           // the C symbol of a #foreign procedure; it has no body
    compiler_proc:       ir.Compiler_Proc, // a #compiler procedure; it has no body
    export_name:         string,           // the C symbol of an #export procedure
    body_state:          Body_State,
    uses_failed:         bool,                // the body names a declaration that failed; its error is reported there
    is_run:              bool,                // the frame of #run code
    compile_time:        bool,                // #compile_time: only #run code and other #compile_time procedures use it
    is_macro:            bool,                // #expand: its body is checked at each call; it is not lowered
    is_modify:           bool,                // the frame of a #modify block: 'return b;' gives an empty message
    tail_params:         [dynamic]Tail_Param, // by-reference parameters that #tail calls pass on
    using_aliases:       [dynamic]^Entity,    // members brought into scope by 'using' parameters
    suppressed_warnings: Warning_Set,
    origin:              ^Origin,
    current_insert_dir:  ^ast.Directive,   // non-nil while declaring top-level statements of an #insert
    used_as_value:       bool,             // referenced as a procedure value (e.g. callback)
    locals:              [dynamic]^Entity, // local variables and constants declared in this procedure
    // A procedure of a module that only check-only code uses: a polymorphic instance that it made,
    // or a literal in the body of one. It is not lowered.
    check_only:          ^Check_Only,
    made:                [dynamic]^Proc_Info, // check-only procedures that this one made
}

// A by-reference parameter of a procedure that a #tail call passes as a by-reference argument.
Tail_Param :: struct {
    param: ^Entity,
    span:  source.Span, // the argument
}

Run_Reason :: enum u8 {
    Constant,          // constant or expression #run
    Assert,            // #assert
    Global_Init,       // global initializer
    Insert,            // #insert
    Modify,            // #modify
    Build_Metaprogram, // file-scope #run statement
}

RUN_REASON_NAMES := [Run_Reason]string{
    .Constant          = "constant",
    .Assert            = "#assert",
    .Global_Init       = "global initializer",
    .Insert            = "#insert",
    .Modify            = "#modify",
    .Build_Metaprogram = "build metaprogram",
}

// A #run, or the initializer of a global that is not constant. The code is the body of info.lit,
// a procedure literal made by the checker: () -> result. For #run expr the body is "return expr;".
Run_Info :: struct {
    node:       ^ast.Node, // the #run directive or the global initializer
    file:       ^source.Source_File,
    info:       ^Proc_Info,  // the code; not in Checked_File.procs
    result:     ^types.Type, // void for #run { }
    reason:     Run_Reason,
    state:      Run_State,
    value:      Value,        // the result when it is a constant
    data:       ^Run_Data,    // the result when it is not a constant
    type_value: ^types.Type,  // the result of a #run that gives a Type
    modify:     ^Modify_Call, // set when this runs a #modify block; result is its output struct
}

Run_State :: enum u8 {
    Pending,
    Done,
    Failed, // an error was reported
}

// A #run result that is not a constant: blocks of memory copied out of the interpreter. Block 0 is the
// result. Pointers between blocks, to globals and to procedures are relocations.
Run_Data :: struct {
    blocks: []Run_Block,
}

Run_Block :: struct {
    type:   ^types.Type, // the type of the memory: the result type, or an array of the pointed-to type
    bytes:  []byte,
    relocs: []Run_Reloc,
}

Run_Reloc_Kind :: enum u8 {
    Block,     // the address of blocks[block] + addend
    Global,    // the address of the global variable global + addend
    Proc,      // the procedure lit
    Type_Info, // the Type_Info of type
}

Run_Reloc :: struct {
    offset: int,
    kind:   Run_Reloc_Kind,
    block:  int,
    global: ^Entity,
    lit:    ^ast.Proc_Lit,
    type:   ^types.Type,
    addend: int,
}

Body_State :: enum u8 {
    Pending, // the body is not checked yet
    Done,    // checked without errors
    Failed,  // checked with errors
}

For_Kind :: enum u8 {
    Cond,
    Range,
    Array,
    Slice,
    Expansion,
}

For_Info :: struct {
    kind:    For_Kind,
    reverse: bool,
    value:   ^Entity,   // it or the first name; nil for Cond and Expansion
    index:   ^Entity,   // it_index or the second name; Array and Slice only
    call:    ^ast.Call, // Expansion only: the synthetic call to forExpansion
}

Field_Default_Key :: struct {
    type:  ^types.Type,
    index: int,
}

Call_Arg_Kind :: enum u8 {
    Expr,
    Spread_Fixed,
}

Call_Eval :: struct {
    kind:        Call_Arg_Kind,
    expr:        ^ast.Node,
    param_index: int,
    spread_len:  int,
}

Call_Plan :: struct {
    evals:           []Call_Eval, // in call-site evaluation order
    defaults:        []int,       // parameter indices filled from default values
    variadic_param:  int,         // -1 if none
    variadic_spread: ^ast.Node,   // non-nil when variadic parameter is passed via ..slice/array
    variadic_elems:  []^ast.Node, // individual variadic argument expressions in order
    c_var_args:      []^ast.Node, // #c_variadic: the arguments after the parameters, converted to their promoted types
}

// A call of a user operator procedure for a Binary, Unary or Index node.
Operator_Call :: struct {
    call:    ^ast.Call, // synthetic call; its arguments are the operand nodes
    swapped: bool,      // '#symmetric' operator with the operands in the other order
    negate:  bool,      // '!=' from 'operator =='
    deref:   bool,      // 'operator *[]': the result is the address of the element
}

Assign_Op_Kind :: enum u8 {
    Compound,        // operator += (*a, b)
    Binary_Fallback, // a = operator + (a, b)
    Index_Update,    // a[i] op= b with 'operator []' and 'operator []='
}

Assign_Op :: struct {
    kind:  Assign_Op_Kind,
    call:  ^ast.Call,
    value: ^ast.Node, // Index_Update: the synthetic binary node with the new value
}

// The results of the checker. The syntax tree is not changed.
Checked_File :: struct {
    // The type of each expression. For a constant it is the type after the implicit conversion.
    expr_types:       map[^ast.Node]^types.Type,
    // The target type of a value that converts implicitly.
    converts:         map[^ast.Node]^types.Type,
    type_values:      map[^ast.Node]^types.Type, // type expressions used as Type values
    values:           map[^ast.Node]Value,       // constant expressions
    uses:             map[^ast.Ident]^Entity,
    defs:             map[^ast.Ident]^Entity,
    module_selectors: map[^ast.Selector]^Entity, // also 'c.name' of a #caller_scope parameter c
    selector_paths:   map[^ast.Selector][]Field_Step,
    compound_paths:   map[^ast.Field_Value][]Field_Step,
    field_defaults:   map[Field_Default_Key]^ast.Node,
    call_plans:       map[^ast.Call]Call_Plan,
    atomic_calls:     map[^ast.Call]Atomic_Call,
    poly_calls:       map[^ast.Call]^ast.Proc_Lit, // polymorphic call -> instantiated Proc_Lit
    operator_calls:   map[^ast.Node]Operator_Call,
    assign_ops:       map[^ast.Assign]Assign_Op,
    index_writes:     map[^ast.Node]^ast.Call,          // 'a[i] = v' with 'operator []=': Index node -> call
    proc_of_call:     map[^ast.Directive]^ast.Proc_Lit, // #procedure_of_call
    procs:            [dynamic]^Proc_Info,              // in the order of their bodies
    lits:             map[^ast.Proc_Lit]^Proc_Info,
    fors:             map[^ast.For]For_Info,
    static_ifs:       map[^ast.Node]bool,
    branch_hints:     map[^ast.Node]ast.Branch_Hint, // effective hint for If, Ifx and Case_Clause
    globals:          [dynamic]^Entity,
    push_aliases:     map[^ast.Push_Context]bool, // true when the operand is addressable and becomes the context
    context_type:     ^types.Type,
    grow_array:       ^ast.Proc_Lit, // growArray and freeArray of the Memory module, when a program uses them
    free_array:       ^ast.Proc_Lit,
    foreign_procs:    [dynamic]^Proc_Info, // #foreign procedures; their lit has no body
    libraries:        [dynamic]^Library,
    runs:             map[^ast.Node]^Run_Info,           // #run directives and global initializers that run
    codes:            [dynamic]Code_Value,               // by Code handle - 1
    explanations:     [dynamic]Call_Explanation,         // recorded when Options.explain_call is set
    quotes:           map[^ast.Directive]Code_Handle,    // the template of each #code
    inserts:          map[^ast.Directive][]^ast.Node,    // the code of each #insert
    expansions:       map[^ast.Call]^Expansion,          // the calls of #expand procedures
    return_targets:   map[^ast.Return]^Expansion,        // a return in inserted Code targeting an outer expansion or proc (nil)
    branch_targets:   map[^ast.Branch]^ast.For,          // a break/continue in inserted Code targeting an outer loop
    node_files:       map[^ast.Node]^source.Source_File, // the file of each root of inserted code
    // typeInfo of an interface or an interface instance: the argument node -> its info.
    interface_infos:  map[^ast.Node]Interface_Type_Info_Use,
    root:             ^ast.File,
    poly_structs:     map[^ast.Struct_Type]^Poly_Struct_Template,
    table:            types.Table,
}

// Per-location cursor saved and restored across lazy resolution and procedure bodies.
@(private)
Check_Context :: struct {
    file:                ^source.Source_File,
    file_scope:          ^Scope,
    scope:               ^Scope,
    module:              ^Module,
    proc_info:           ^Proc_Info,
    loop_depth:          int,
    current_loop:        ^ast.For,
    defer_depth:         int,
    push_depth:          int,  // push_context blocks around the current statement
    has_context:         bool, // false at file scope and in #c_call procedures outside of push_context
    c_call_sig:          bool, // checking the parameters of a #c_call procedure
    compile_time_sig:    bool, // checking the parameters of a #compile_time procedure
    suppressed_warnings: Warning_Set,
    origin:              ^Origin,        // active chain of #insert and #expand invocations
    current_insert_dir:  ^ast.Directive, // non-nil while declaring top-level statements of an #insert
    lhs_write_ident:     ^ast.Ident,     // plain '=' target ident (writes do not mark a local variable as read)
    expansion:           ^Expansion,     // the macro expansion that is checked now, or nil
    return_expansion:    ^Expansion,     // the expansion that plain 'return' targets, or nil for the enclosing proc
    selector_base:       ^ast.Node,      // the left side of the selector that is checked now
    caller_scope_arg:    ^ast.Node,      // the argument expression checked for a #caller_scope parameter
    run_reason:          Run_Reason,     // why the #run currently being checked is running
}

@(private)
Checker :: struct {
    using ctx:             Check_Context,
    diags:                 ^diag.Diagnostics,
    out_diags:             ^diag.Diagnostics, // persistent diagnostics; c.diags points to a task buffer during run_task
    out:                   ^Checked_File,
    universe:              ^Scope,
    opts:                  Options,
    timings:               ^Timings,
    search_paths:          []string,
    source_allocator:      mem.Allocator,
    parse_allocator:       mem.Allocator,
    source_files:          map[string]^source.Source_File,
    module_schemas:        map[string]Module_Schema,
    module_cache:          map[string]^Module,
    interface_schemas:     map[string]^Interface_Schema, // by the path of the .smi; nil when the file has errors
    impl_schemas:          map[string]^Impl_Schema,      // by the path of the impl entry file; nil when it has errors
    open_schemas:          map[string]bool,              // the .smi files whose schema is being extracted
    distinct_imports:      map[^ast.Directive]^Module,
    all_top_decls:         [dynamic]^Entity,
    tracked_imports:       [dynamic]^Tracked_Import,
    import_depth:          int,
    root_mod:              ^Module,
    memory_mod:            ^Module, // the prelude module Memory
    prelude_mods:          [dynamic]^Module,
    prelude_root:          string, // the standard modules directory with the Prelude folder
    root_file:             ^source.Source_File,
    root_file_scope:       ^Scope,
    active_explain:        ^Explain_Candidate,
    // Out-of-order wait/resume scheduler state.
    tasks:                 [dynamic]^Task,
    ready_decls:           [dynamic]^Task,
    ready_procs:           [dynamic]^Task,
    entity_tasks:          map[^Entity]^Task,
    entity_waiters:        map[^Entity][dynamic]^Task,
    type_waiters:          map[^types.Type][dynamic]^Task,
    proc_waiters:          map[^Proc_Info][dynamic]^Task,
    implicit_runs:         map[^ast.Node]^ast.Directive, // by initializer of a global variable, and by #assert
    name_waiters:          [dynamic]^Task,
    open_producers:        int,
    producers_blocked:     bool, // each open producer waits for a name or a procedure body: overload sets are complete
    yielded:               bool,
    wait:                  Wait_Info,
    final_pass:            bool,
    stall_exhausted:       bool,
    // Session state (begin, step, finish).
    allocator:             mem.Allocator,
    session:               ^Session,
    intercept:             bool,                     // step returns Typechecked and Idle events
    idle_tasks:            int,                      // len(tasks) at the last Idle event; -1 when there is none to answer
    typechecked:           [dynamic]^Entity,         // top-level entities checked since the last step
    instances:             [dynamic]Instance_Record, // the instances that imports made
    new_instances:         [dynamic]Instance_Event,  // intercept only: instances for .InterfaceInstance messages
    sent_instance:         bool,                     // the last step gave new_instances[0]
    check_all:             [dynamic]^Check_Only,     // check-only instances whose diagnostics wait
    check_only_cache:      map[string]^Module,       // check-only modules by instance key
    check_all_state:       enum u8 {
        Off,
        Requested,
        Added,
    },
    check_start:           time.Tick,
    timings_before:        Timings,
    active_task:           ^Task,
    active_entity:         ^Entity,
    active_types:          [dynamic]^types.Type,
    poly_struct_origins:   map[^types.Type]Poly_Struct_Origin,
    type_instances:        map[^types.Type]^Module, // the interface instance of a named type declared in it or in its impl
    type_modules:          map[^types.Type]^Module, // the module that declares a named type
    in_poly_sig:           bool,
    poly_struct_depth:     int,
    // Overload resolution.
    arg_cache:             map[^ast.Node]Operand, // operands checked before the trials; check_expr returns them
    speculative:           int,                   // > 0 during an overload trial: no instances, errors are removed
    spec_converts:         [dynamic]^ast.Node,    // nodes written to out.converts during trials
    trial_call:            ^ast.Call,
    trial_cost:            int,
    index_addr:            ^ast.Index,           // the Index node that must give an address ('*a[i]', 'a[i] += v')
    callee:                ^ast.Node,            // the callee expression while check_call checks it
    tail_return:           ^ast.Directive,       // the #tail directive that is the value of the current return
    poly_placeholders:     [dynamic]^types.Type, // opaque types for comparing polymorphic signatures
    // Implicit context.
    add_contexts:          [dynamic]Pending_Add_Context,
    context_queued:        bool,                               // the Context_Type task exists; later #add_context is an error
    // C interop.
    c_symbols:             map[string]^Proc_Info,              // #foreign symbol -> first declaration
    // Interfaces.
    signature_lits:        map[^ast.Directive]^ast.Proc_Lit,   // name :: #signature { } in an impl
    // Inserted code.
    hygiene:               map[^ast.Ident]Hygiene,             // the identifiers of inserted Code without backtick
    compiler_mod:          ^Module,                            // the Compiler module, after its first #compiler procedure
    typed_quotes:          map[^ast.Directive]bool,            // the '#code' of each TypedCode argument of a macro call
    auto_quoted:           map[^ast.Directive]bool,            // synthetic '#code' directives created for macro Code arguments
    macro_quotes:          map[Macro_Quote_Key]^ast.Directive, // cached synthetic '#code' per argument node so re-checks reuse the handle
    insert_return_exps:    map[^ast.Directive]^Expansion,      // #insert of a Code from a proc -> its return_expansion
    insert_branch_targets: map[^ast.Branch]^ast.For,           // unreplaced break/continue in inserted Code -> target loop (or nil)
    for_body_quotes:       map[^ast.Directive]bool,            // synthetic '#code' of a forExpansion body
    for_expansion_calls:   map[^ast.Call]^ast.For,             // synthetic forExpansion call -> its ast.For
    implicit_idents:       map[^ast.Ident]bool,                // unnamed `it / `itIndex in a forExpansion body
    node_types:            map[^ast.Node]^types.Type,          // the nodes of TypedCode and their copies: the type of each
    expansion_overflow:    bool,                               // an expansion did not end; its notes are reported
    marks:                 int,                                // the last mark of an insertion
}

@(private)
Macro_Quote_Key :: struct {
    node:     ^ast.Node,
    is_typed: bool,
}

@(private)
Pending_Add_Context :: struct {
    directive: ^ast.Directive,
    decl:      ^ast.Decl,
    file:      ^source.Source_File,
    scope:     ^Scope,
    module:    ^Module,
}

// Checks a program starting from its entry file, following #load and #import directives.
// All checker results live in allocator.
check_file :: proc(file: ^source.Source_File, root: ^ast.File, diags: ^diag.Diagnostics, allocator := context.allocator, opts := Options{}) -> ^Checked_File {
    s := begin(file, root, diags, allocator, opts)
    for step(s) != .Done {}
    return finish(s)
}

// Starts a check at the entry file. Call step until it gives Done, then finish.
// All checker results live in allocator.
begin :: proc(file: ^source.Source_File, root: ^ast.File, diags: ^diag.Diagnostics, allocator := context.allocator, opts := Options{}) -> ^Session {
    context.allocator = allocator
    out := new(Checked_File)
    out.root = root
    out.poly_structs = make(map[^ast.Struct_Type]^Poly_Struct_Template)
    out.expr_types = make(map[^ast.Node]^types.Type)
    out.converts = make(map[^ast.Node]^types.Type)
    out.type_values = make(map[^ast.Node]^types.Type)
    out.values = make(map[^ast.Node]Value)
    out.uses = make(map[^ast.Ident]^Entity)
    out.defs = make(map[^ast.Ident]^Entity)
    out.module_selectors = make(map[^ast.Selector]^Entity)
    out.selector_paths = make(map[^ast.Selector][]Field_Step)
    out.compound_paths = make(map[^ast.Field_Value][]Field_Step)
    out.field_defaults = make(map[Field_Default_Key]^ast.Node)
    out.call_plans = make(map[^ast.Call]Call_Plan)
    out.atomic_calls = make(map[^ast.Call]Atomic_Call)
    out.poly_calls = make(map[^ast.Call]^ast.Proc_Lit)
    out.operator_calls = make(map[^ast.Node]Operator_Call)
    out.assign_ops = make(map[^ast.Assign]Assign_Op)
    out.index_writes = make(map[^ast.Node]^ast.Call)
    out.proc_of_call = make(map[^ast.Directive]^ast.Proc_Lit)
    out.lits = make(map[^ast.Proc_Lit]^Proc_Info)
    out.fors = make(map[^ast.For]For_Info)
    out.static_ifs = make(map[^ast.Node]bool)
    out.branch_hints = make(map[^ast.Node]ast.Branch_Hint)
    out.push_aliases = make(map[^ast.Push_Context]bool)
    out.runs = make(map[^ast.Node]^Run_Info)
    out.interface_infos = make(map[^ast.Node]Interface_Type_Info_Use)
    types.init(&out.table)
    out.context_type = types.new_struct(&out.table, "Context")
    out.context_type.symbol_name = "Context"

    src_alloc   := opts.source_allocator.procedure != nil ? opts.source_allocator : allocator
    parse_alloc := opts.parse_allocator.procedure != nil ? opts.parse_allocator : allocator

    c := new(Checker)
    c^ = Checker{
        ctx                 = {file = file},
        diags               = diags,
        out_diags           = diags,
        out                 = out,
        opts                = opts,
        root_file           = file,
        timings             = opts.timings,
        search_paths        = build_search_paths(file.path, opts),
        source_allocator    = src_alloc,
        parse_allocator     = parse_alloc,
        source_files        = make(map[string]^source.Source_File),
        module_schemas      = make(map[string]Module_Schema),
        module_cache        = make(map[string]^Module),
        interface_schemas   = make(map[string]^Interface_Schema),
        open_schemas        = make(map[string]bool),
        impl_schemas        = make(map[string]^Impl_Schema),
        distinct_imports    = make(map[^ast.Directive]^Module),
        all_top_decls       = make([dynamic]^Entity),
        tracked_imports     = make([dynamic]^Tracked_Import),
        tasks               = make([dynamic]^Task),
        ready_decls         = make([dynamic]^Task),
        ready_procs         = make([dynamic]^Task),
        entity_tasks        = make(map[^Entity]^Task),
        entity_waiters      = make(map[^Entity][dynamic]^Task),
        type_waiters        = make(map[^types.Type][dynamic]^Task),
        proc_waiters        = make(map[^Proc_Info][dynamic]^Task),
        implicit_runs       = make(map[^ast.Node]^ast.Directive),
        name_waiters        = make([dynamic]^Task),
        active_types        = make([dynamic]^types.Type),
        poly_struct_origins = make(map[^types.Type]Poly_Struct_Origin),
        type_instances      = make(map[^types.Type]^Module),
        type_modules        = make(map[^types.Type]^Module),
        arg_cache           = make(map[^ast.Node]Operand),
        spec_converts       = make([dynamic]^ast.Node),
        add_contexts        = make([dynamic]Pending_Add_Context),
        c_symbols           = make(map[string]^Proc_Info),
        signature_lits      = make(map[^ast.Directive]^ast.Proc_Lit),
        allocator           = allocator,
        idle_tasks          = -1,
        typechecked         = make([dynamic]^Entity),
        instances           = make([dynamic]Instance_Record),
        new_instances       = make([dynamic]Instance_Event),
        check_all           = make([dynamic]^Check_Only),
        check_only_cache    = make(map[string]^Module),
    }
    c.session = new(Session)
    c.session.checker = c
    if opts.timings != nil {
        c.check_start = time.tick_now()
        c.timings_before = opts.timings^
    }
    c.universe = make_universe(&out.table, out.context_type)

    root_canon := canonical_path(file.path)
    c.source_files[root_canon] = file

    root_schema := extract_module_schema(c, file, root)
    c.module_schemas[root_canon] = root_schema
    root_vals := make([]Value, len(root_schema.params))
    for p, i in root_schema.params {
        if p.has_default {
            root_vals[i] = p.default_val
        } else {
            diag.error(diags, p.file, p.span, "module parameter '%s' has no default value", p.name)
        }
    }

    root_mod := new_module(c, "", root_canon, is_root = true)
    c.root_mod = root_mod
    c.module_cache[instance_key(root_canon, root_schema.params, root_vals)] = root_mod

    if !opts.no_memory_module {
        load_prelude_modules(c, file)
    }
    load_module(c, root_mod, file, root, root_schema, root_vals)
    return c.session
}

// Ends a check after step gave Done and gives its results.
finish :: proc(s: ^Session) -> ^Checked_File {
    c := s.checker
    context.allocator = c.allocator
    check_lifecycle_directives(c)
    check_post_warnings(c)
    for e in c.all_top_decls {
        if e.kind == .Var {
            append(&c.out.globals, e)
        }
    }
    if t := c.opts.timings; t != nil {
        b           := c.timings_before
        total_check := time.tick_since(c.check_start)
        nested      := (t.load - b.load) + (t.lex - b.lex) + (t.parse - b.parse) + (t.run - b.run) + (t.check - b.check)
        if total_check > nested {
            t.check += total_check - nested
        }
    }
    return c.out
}

@(private)
make_universe :: proc(table: ^types.Table, context_type: ^types.Type) -> ^Scope {
    s := new_scope(nil)
    for p in types.primitives {
        add_builtin_entity(s, {kind = .Type, name = p.name, type = p.type})
    }
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoTag", type = table.t_type_info_tag})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfo", type = table.t_type_info})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoInteger", type = table.t_type_info_int})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoPointer", type = table.t_type_info_ptr})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoEnum", type = table.t_type_info_enum})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoStruct", type = table.t_type_info_struct})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoArray", type = table.t_type_info_array})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoDistinct", type = table.t_type_info_distinct})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoRelativePointer", type = table.t_type_info_rel_ptr})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoProcedure", type = table.t_type_info_proc})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoStructMember", type = table.t_type_info_member})
    add_builtin_entity(s, {kind = .Type, name = "InterfaceProcedureKind", type = table.t_interface_proc_kind})
    add_builtin_entity(s, {kind = .Type, name = "InterfaceLifecycle", type = table.t_interface_lifecycle})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoInterfaceParameter", type = table.t_ti_iface_param})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoInterfaceProcedure", type = table.t_ti_iface_proc})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoInterfaceConstant", type = table.t_ti_iface_const})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoInterfaceType", type = table.t_ti_iface_type})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoInterface", type = table.t_ti_interface})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoInterfaceArgument", type = table.t_ti_iface_arg})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoInterfaceValue", type = table.t_ti_iface_value})
    add_builtin_entity(s, {kind = .Type, name = "TypeInfoInterfaceInstance", type = table.t_ti_iface_instance})
    add_builtin_entity(s, {kind = .Type, name = "Note", type = table.t_note})
    add_builtin_entity(s, {kind = .Type, name = "NoteArg", type = table.t_note_arg})
    add_builtin_entity(s, {kind = .Type, name = "Any", type = table.t_any})
    add_builtin_entity(s, {kind = .Type, name = "SourceCodeLocation", type = table.t_source_code_location})
    add_builtin_entity(s, {kind = .Type, name = "OperatingSystem", type = table.t_operating_system})
    add_builtin_entity(s, {kind = .Const, name = "OS", type = table.t_operating_system, value = i128(types.TARGET_OS)})
    add_builtin_entity(s, {kind = .Type, name = "ForFlags", type = table.t_for_flags})
    add_builtin_entity(s, {kind = .Type, name = "Context", type = context_type})
    add_builtin_entity(s, {kind = .Context, name = "context", type = context_type})
    add_builtin_entity(s, {kind = .Builtin, name = "move", builtin = .Move})
    add_builtin_entity(s, {kind = .Builtin, name = "compilerReport", builtin = .Compiler_Report})
    add_builtin_entity(s, {kind = .Builtin, name = "arrayAdd", builtin = .Array_Add})
    add_builtin_entity(s, {kind = .Builtin, name = "arrayReserve", builtin = .Array_Reserve})
    add_builtin_entity(s, {kind = .Builtin, name = "arrayFree", builtin = .Array_Free})
    add_builtin_entity(s, {kind = .Builtin, name = "arrayReset", builtin = .Array_Reset})
    add_builtin_entity(s, {kind = .Builtin, name = "arrayPop", builtin = .Array_Pop})
    add_builtin_entity(s, {kind = .Builtin, name = "sizeOf", builtin = .Size_Of})
    add_builtin_entity(s, {kind = .Builtin, name = "typeInfo", builtin = .Type_Info})
    add_builtin_entity(s, {kind = .Builtin, name = "alignOf", builtin = .Align_Of})
    add_builtin_entity(s, {kind = .Builtin, name = "offsetOf", builtin = .Offset_Of})
    return s
}

@(private)
add_builtin_entity :: proc(s: ^Scope, e: Entity) {
    n := new(Entity)
    n^ = e
    n.state = .Resolved
    s.entities[n.name] = n
}

@(private)
new_scope :: proc(parent: ^Scope) -> ^Scope {
    s := new(Scope)
    s.parent = parent
    s.entities = make(map[string]^Entity)
    return s
}

@(private)
open_scope :: proc(c: ^Checker) {
    c.scope = new_scope(c.scope)
}

@(private)
close_scope :: proc(c: ^Checker) {
    c.scope = c.scope.parent
}

@(private)
Lookup_Result :: struct {
    entity:    ^Entity,
    ambiguous: bool,
}

// Finds a name from scope s outward. At a module file scope, the procedures with the name in the file,
// the module and the imports form one overload set.
@(private)
lookup :: proc(s: ^Scope, name: string) -> Lookup_Result {
    for scope := s; scope != nil; scope = scope.parent {
        lv: Level_Lookup
        if e, ok := scope.entities[name]; ok {
            if scope.module == nil || !is_overloadable(e) {
                return {entity = e}
            }
            level_add(&lv, e, own = true)
        }
        used_trackers: [dynamic]^Tracked_Import
        if scope.module != nil {
            if e, ok := scope.module.export_scope.entities[name]; ok {
                if lv.first == nil && !is_overloadable(e) {
                    return {entity = e}
                }
                level_add(&lv, e, own = true)
            }
            // An impl sees the parameters and members of its interface after its own names.
            if inst := scope.module.instance; inst != nil && lv.first == nil {
                if e, ok := inst.export_scope.entities[name]; ok {
                    if !is_overloadable(e) {
                        return {entity = e}
                    }
                    level_add(&lv, e, own = true)
                }
            }
            for m in scope.imports {
                if e, ok := m.export_scope.entities[name]; ok {
                    level_add(&lv, e, own = false)
                    if tr := scope.import_trackers[m]; tr != nil {
                        if used_trackers == nil {
                            used_trackers = make([dynamic]^Tracked_Import, 0, 2, context.temp_allocator)
                        }
                        append(&used_trackers, tr)
                    }
                }
            }
            for m in scope.module.export_scope.imports {
                if e, ok := m.export_scope.entities[name]; ok {
                    level_add(&lv, e, own = false)
                    if tr := scope.module.export_scope.import_trackers[m]; tr != nil {
                        if used_trackers == nil {
                            used_trackers = make([dynamic]^Tracked_Import, 0, 2, context.temp_allocator)
                        }
                        append(&used_trackers, tr)
                    }
                }
            }
        } else {
            for m in scope.imports {
                if e, ok := m.export_scope.entities[name]; ok {
                    level_add(&lv, e, own = false)
                    if tr := scope.import_trackers[m]; tr != nil {
                        if used_trackers == nil {
                            used_trackers = make([dynamic]^Tracked_Import, 0, 2, context.temp_allocator)
                        }
                        append(&used_trackers, tr)
                    }
                }
            }
        }
        if lv.ambiguous {
            for tr in used_trackers {
                tr.used = true
            }
            return {ambiguous = true}
        }
        if lv.set != nil {
            for tr in used_trackers {
                tr.used = true
            }
            return {entity = lv.set}
        }
        if lv.first != nil {
            if !lv.first_own {
                for tr in used_trackers {
                    tr.used = true
                }
            }
            return {entity = lv.first}
        }
    }
    return {}
}

// Adds an entity to the current scope. A second name in the same scope is an error.
@(private)
add_entity :: proc(c: ^Checker, e: ^Entity) -> bool {
    if e.name == "_" {
        return true
    }
    existed := scope_key(e) in c.scope.entities
    if !add_overload(c, &c.scope.entities, e) {
        error(c, e.span, "'%s' is declared more than once in this scope", e.name)
        return false
    }
    if !existed {
        check_case_collision(c, c.scope, e)
    }
    return true
}

@(private)
new_entity :: proc(c: ^Checker, kind: Entity_Kind, name: ^ast.Ident) -> ^Entity {
    e := new(Entity)
    e.kind = kind
    e.name = name.name
    e.key = ident_key(c, name)
    e.span = name.span
    e.file = c.file
    e.module = c.module
    e.suppressed_warnings = c.suppressed_warnings
    e.origin = c.origin
    if c.implicit_idents[name] {
        e.implicit = true
    }
    if c.proc_info != nil {
        e.owner = c.proc_info.lit
    }
    c.out.defs[name] = e
    return e
}

// Makes one entity for each name of a declaration and adds it to the current scope.
@(private)
declare_decl :: proc(c: ^Checker, d: ^ast.Decl, add := true, top_level := false) -> []^Entity {
    thread_local := false
    for dir in d.directives {
        if dir.name != "thread_local" {
            not_supported(c, dir, "this directive")
        } else if d.is_constant {
            error(c, dir.span, "'#thread_local' is only allowed on a global variable, not on a constant")
        } else if !top_level {
            error(c, dir.span, "'#thread_local' is only allowed on a global variable, not on a local variable")
        } else if thread_local {
            error(c, dir.span, "the variable already has '#thread_local'")
        } else {
            thread_local = true
        }
    }
    if !d.is_constant && len(d.values) > 1 && len(d.values) != len(d.names) {
        error(c, d.span, "%d names but %d values", len(d.names), len(d.values))
    }
    list := make([]^Entity, len(d.names))
    for name_node, i in d.names {
        name, is_ident := name_node.derived.(^ast.Ident)
        if !is_ident || name.backtick {
            not_supported(c, name_node, "this kind of name")
            continue
        }
        kind := Entity_Kind.Var
        if d.is_constant {
            kind = .Const
        }
        e := new_entity(c, kind, name)
        e.decl = d
        e.index = i
        e.thread_local = thread_local
        list[i] = e
        if add {
            add_entity(c, e)
        }
    }
    return list
}

// Resolves a top-level declaration entity inside its scheduler task.
@(private)
resolve_top_entity :: proc(c: ^Checker, e: ^Entity) {
    if e.state == .Resolved {
        return
    }
    e.state = .Resolving
    prev_active := c.active_entity
    c.active_entity = e
    defer c.active_entity = prev_active

    saved := c.ctx
    c.file = e.file
    c.file_scope = e.scope
    c.scope = e.scope
    c.module = e.module
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0
    c.push_depth = 0
    c.suppressed_warnings = e.suppressed_warnings
    c.origin = e.origin
    defer c.ctx = saved

    d := e.decl
    if d.is_constant {
        resolve_constant(c, e, d)
    } else {
        resolve_variable(c, e, d)
        if !c.yielded {
            check_code_var(c, e)
        }
    }
    if !c.yielded {
        check_entity_notes(c, e, d)
    }
    if c.yielded {
        e.state = .Unresolved
        return
    }
    if e.type == nil {
        e.type = types.t_invalid
    }
    if e.kind == .Var && !check_opaque_use(c, e.type, e.span) {
        e.type = types.t_invalid
    }
    if e.module != nil && e.module.is_root && e.name == "main" && e.kind == .Proc && e.type.kind == .Proc && e.type.c_call {
        span := e.span
        if e.proc_lit != nil && e.decl != nil && e.index < len(e.decl.values) && e.decl.values[e.index] == e.proc_lit {
            if dir := find_proc_directive(e.proc_lit.type, "c_call"); dir != nil {
                span = dir.span
            }
        }
        error(c, span, "'main' cannot be #c_call")
    }
    e.state = .Resolved
    record_typechecked(c, e)
    wake_entity_waiters(c, e)
}

// Resolves a local declaration entity inside a procedure body.
@(private)
resolve_local_entity :: proc(c: ^Checker, e: ^Entity) {
    switch e.state {
    case .Resolved:
        return
    case .Resolving:
        diag.error(c.diags, e.file != nil ? e.file : c.file, e.span, "the declaration of '%s' depends on itself", e.name)
        e.type = types.t_invalid
        e.state = .Resolved
        return
    case .Unresolved:
    }
    e.state = .Resolving

    d := e.decl
    if d.is_constant {
        resolve_constant(c, e, d)
    } else {
        resolve_variable(c, e, d)
        if !c.yielded {
            check_code_var(c, e)
        }
    }
    if !c.yielded {
        check_entity_notes(c, e, d)
    }
    if c.yielded {
        e.state = .Unresolved
        return
    }
    if e.type == nil {
        e.type = types.t_invalid
    }
    if e.kind == .Var && !check_opaque_use(c, e.type, e.span) {
        e.type = types.t_invalid
    }
    e.state = .Resolved
}

@(private)
resolve_constant :: proc(c: ^Checker, e: ^Entity, d: ^ast.Decl) {
    if len(d.values) != len(d.names) {
        if e.index == 0 {
            error(c, d.span, "%d names but %d values", len(d.names), len(d.values))
        }
        return
    }
    value := d.values[e.index]
    if e.owner == nil && e.module != nil && e.module.iface != nil && (resolve_interface_member(c, e, d) || resolve_shared_type(c, e, d)) {
        return
    }
    if sd, is_dir := value.derived.(^ast.Directive); is_dir && sd.name == "signature" {
        lit := signature_lit(c, e, sd)
        if lit == nil {
            return
        }
        value = lit
    }

    declared: ^types.Type
    if d.type != nil {
        declared = check_type(c, d.type)
        if c.yielded {
            return
        }
    }

    if pt, is_pt := value.derived.(^ast.Proc_Type); is_pt && has_proc_directive(pt, "foreign") {
        resolve_foreign_proc(c, e, pt, declared)
        return
    }
    if pt, is_pt := value.derived.(^ast.Proc_Type); is_pt && has_proc_directive(pt, "compiler") {
        resolve_compiler_proc(c, e, pt, declared)
        return
    }
    if pt, is_pt := value.derived.(^ast.Proc_Type); is_pt && has_proc_directive(pt, "intrinsic") {
        resolve_intrinsic_proc(c, e, pt)
        return
    }

    // A procedure: the type comes from the signature, the body is checked later.
    if lit, is_lit := value.derived.(^ast.Proc_Lit); is_lit {
        is_operator := is_operator_name(e.name)
        if is_poly_proc_type(lit.type) {
            instance_params: []string
            if c.intercept {
                instance_params = template_instance_params(c, lit)
                if c.yielded {
                    return
                }
            }
            if declared != nil {
                error(c, d.type.span, "a polymorphic procedure cannot have an explicit type")
            }
            tmpl := make_poly_proc_template(c, lit, e.name)
            if c.yielded {
                return
            }
            tmpl.instance_params = instance_params
            tmpl.is_exported = e.owner == nil && !e.is_file_private
            if is_operator || e.overload_set != nil {
                tmpl.symbol_base = poly_overload_base(e)
            }
            e.kind = .Poly_Proc
            e.poly_proc = tmpl
            e.type = types.t_void
            check_symmetric_use(c, e, lit)
            if is_operator {
                validate_operator(c, e, lit, nil)
            }
            check_duplicate_overload(c, e)
            return
        }
        info := check_proc_lit(c, lit, e.name)
        if c.yielded {
            return
        }
        e.kind = .Proc
        e.proc_lit = lit
        e.type = info.type
        if declared != nil && declared != e.type {
            error(c, d.type.span, "the type %s does not match the procedure type %s", type_name(declared), type_name(e.type))
        }
        if (e.owner == nil && !e.is_file_private) || info.export_name != "" {
            check_exported_proc_results(c, lit.type, info.type)
        }
        if is_operator || e.overload_set != nil {
            name_overload(e, info)
        }
        check_symmetric_use(c, e, lit)
        if is_operator {
            validate_operator(c, e, lit, info.type)
        }
        check_duplicate_overload(c, e)
        return
    }
    if is_operator_name(e.name) {
        error(c, value.span, "an operator must be declared with a procedure literal")
        return
    }

    // A struct or enum declaration gets the name.
    #partial switch v in value.derived {
    case ^ast.Struct_Type:
        if len(v.poly_params) > 0 {
            if declared != nil {
                error(c, d.type.span, "a polymorphic %s cannot have an explicit type", v.is_union ? "union" : "struct")
            }
            tmpl := make_poly_struct_template(c, v, e.name)
            if c.yielded {
                return
            }
            if tmpl != nil {
                tmpl.span = e.span
                tmpl.opaque = is_impl_opaque(e)
                tmpl.is_file_private = e.is_file_private
                e.kind = .Poly_Struct
                e.poly_struct = tmpl
                e.type = types.t_void
                c.out.poly_structs[v] = tmpl
            }
            return
        }
        if !v.has_body && c.opts.expand_smi && c.module.is_root {
            t := v.is_union ? types.new_union(&c.out.table, e.name) : types.new_struct(&c.out.table, e.name)
            t.opaque_owner = c.module
            t.file = c.file
            c.type_modules[t] = c.module
            t.span = e.span
            e.kind = .Type
            e.type = t
            return
        }
        t := check_struct_type(c, v, e)
        if c.yielded {
            return
        }
        mark_impl_opaque(e, t)
        e.kind = .Type
        e.type = t
        return
    case ^ast.Proc_Type:
        if c.opts.expand_smi && c.module.is_root {
            pt := check_proc_type(c, v, is_def = true)
            if c.yielded {
                return
            }
            lit := ast.new_node(ast.Proc_Lit, v.span, c.parse_allocator)
            lit.type = v
            e.kind = .Proc
            e.proc_lit = lit
            e.type = pt
            return
        }
    case ^ast.Enum_Type:
        t: ^types.Type
        if e.module != nil {
            for se in e.module.schema_enums {
                if se.name == e.name {
                    t = se.type
                    break
                }
            }
        }
        if t == nil {
            t = check_enum_type(c, v, e.name)
            if c.yielded {
                return
            }
        }
        if t.kind == .Enum {
            t.span = e.span
            t.is_file_private = e.is_file_private
        }
        e.kind = .Type
        e.type = t
        return
    case ^ast.Directive:
        if v.name == "type" {
            t := v.flag ? check_distinct_type(c, v, e.name) : check_type(c, v.operand)
            if c.yielded {
                return
            }
            if v.flag && t.kind == .Distinct {
                t.span = e.span
                t.is_file_private = e.is_file_private
            }
            e.kind = .Type
            e.type = t
            return
        }
        if v.name == "library" || v.name == "system_library" {
            if declared != nil {
                error(c, d.type.span, "a library cannot have an explicit type")
            }
            resolve_library(c, e, v)
            return
        }
    }

    op := check_expr(c, value, declared)
    if c.yielded {
        return
    }
    switch op.mode {
    case .Invalid:
        return
    case .Type:
        e.kind = .Type
        e.type = op.type
        return
    case .Poly_Struct:
        if declared != nil {
            error(c, d.type.span, "a polymorphic %s cannot have an explicit type", op.poly_struct.node.is_union ? "union" : "struct")
        }
        e.kind = .Poly_Struct
        e.poly_struct = op.poly_struct
        e.type = types.t_void
        return
    case .Poly_Proc:
        if declared != nil {
            error(c, d.type.span, "a polymorphic procedure cannot have an explicit type")
        }
        e.kind = .Poly_Proc
        e.poly_proc = op.poly_proc
        e.type = types.t_void
        return
    case .Module:
        if declared != nil {
            error(c, d.type.span, "a module import cannot have an explicit type")
        }
        e.kind = .Module
        e.mod = op.mod
        e.type = types.t_void
        return
    case .Interface:
        if declared != nil {
            error(c, d.type.span, "an interface cannot have an explicit type")
        }
        e.kind = .Interface
        e.iface = op.iface
        e.type = types.t_void
        return
    case .Builtin:
        error(c, value.span, "a built-in procedure cannot be a constant")
        return
    case .Overloaded, .Library:
        use_as_value(c, &op, value)
        return
    case .Const:
        if declared != nil {
            convert(c, &op, declared, value)
        }
        e.type = op.type
        e.value = op.value
        return
    case .Value:
        if run := run_data_of(c.out, value); run != nil {
            if declared != nil && declared != op.type {
                mismatch(c, value.span, op.type, declared)
                return
            }
            e.type = op.type
            e.run = run
            return
        }
        if lit := resolve_const_proc_lit(c, value); lit != nil {
            e.kind = .Proc
            e.proc_lit = lit
            e.type = op.type
            if declared != nil && declared != e.type {
                error(c, d.type.span, "the type %s does not match the procedure type %s", type_name(declared), type_name(e.type))
            }
            return
        }
        if is_aggregate_const(c, value, op.type) {
            e.type = op.type
            e.aggregate = true
            return
        }
    case .Var, .No_Value:
    }
    error(c, value.span, "the value of a constant must be known at compile time")
}

@(private)
resolve_variable :: proc(c: ^Checker, e: ^Entity, d: ^ast.Decl) {
    declared: ^types.Type
    if d.type != nil {
        declared = check_type(c, d.type)
        if c.yielded {
            return
        }
    }

    // a, b := f(); f has two results.
    if len(d.values) == 1 && len(d.names) > 1 {
        if e.index > 0 && e.owner == nil {
            list := entities_of(c, d)
            if len(list) > 0 && list[0] != nil && list[0].state != .Resolved && !c.final_pass {
                yield_entity(c, list[0])
                return
            }
        }
        if e.index == 0 {
            op := check_expr(c, d.values[0], nil)
            if c.yielded {
                return
            }
            check_multi_value(c, op, d.values[0], len(d.names))
            if op.mode != .Invalid && op.type.kind == .Tuple && len(op.type.results) == len(d.names) {
                list := entities_of(c, d)
                for x, i in list {
                    if x != nil {
                        x.type = declared != nil ? declared : op.type.results[i]
                        if declared != nil && !types.can_convert_implicit(op.type.results[i], declared) {
                            mismatch(c, d.values[0].span, op.type.results[i], declared)
                        }
                        x.state = .Resolved
                        if x != e && e.owner == nil {
                            if t, ok := c.entity_tasks[x]; ok {
                                t.done = true
                            }
                            wake_entity_waiters(c, x)
                        }
                    }
                }
            }
        }
        if e.type == nil {
            e.type = declared != nil ? declared : types.t_invalid
        }
        return
    }

    if len(d.values) == 0 {
        if declared == nil {
            error(c, e.span, "'%s' needs a type or a value", e.name)
        }
        e.type = declared
        return
    }
    if e.index >= len(d.values) {
        e.type = declared
        return
    }

    value := d.values[e.index]
    op    := check_expr(c, value, declared)
    if c.yielded {
        return
    }
    if op.mode == .Module {
        error(c, value.span, "a module import must be a constant: use '::'")
        return
    }
    if e.owner == nil && !is_const_default_expr(c, value, op) {
        if !run_global_init(c, e, value, &op) {
            return
        }
    }
    if declared != nil {
        convert(c, &op, declared, value)
        e.type = declared
        return
    }
    if !use_as_value(c, &op, value) {
        return
    }
    if !check_no_copy(c, &op, value) {
        return
    }
    if op.type.kind == .Untyped_Null {
        error(c, value.span, "'null' needs a type: write '%s: *T = null'", e.name)
        return
    }
    finalize(c, &op, value)
    e.type = op.type
}

// The entities of a declaration, in the order of its names.
@(private)
entities_of :: proc(c: ^Checker, d: ^ast.Decl) -> []^Entity {
    list := make([]^Entity, len(d.names))
    for name, i in d.names {
        if ident, ok := name.derived.(^ast.Ident); ok {
            list[i] = c.out.defs[ident]
        }
    }
    return list
}

@(private)
check_multi_value :: proc(c: ^Checker, op: Operand, node: ^ast.Node, count: int) {
    if op.mode == .Invalid {
        return
    }
    if op.type.kind != .Tuple {
        error(c, node.span, "expected %d values, found 1", count)
    } else if len(op.type.results) != count {
        error(c, node.span, "expected %d values, found %d", count, len(op.type.results))
    }
}

// Checks the signature of a procedure literal and queues its body.
@(private)
check_proc_lit :: proc(c: ^Checker, lit: ^ast.Proc_Lit, name := "") -> ^Proc_Info {
    if info, ok := c.out.lits[lit]; ok {
        return info
    }
    pt    := lit.type
    ptype := check_proc_type(c, pt, is_def = true)
    if c.yielded {
        return nil
    }

    info := new(Proc_Info)
    info.lit = lit
    info.file = c.file
    info.file_scope = c.file_scope
    info.scope = c.scope
    info.module = c.module
    info.type = ptype
    info.suppressed_warnings = c.suppressed_warnings
    info.origin = c.origin
    c.out.lits[lit] = info
    mark_check_only(c, info)

    force_inline_dir: ^ast.Directive
    cold_dir: ^ast.Directive
    for d in pt.directives {
        switch d.name {
        case "export":
            check_export(c, info, d, name)
        case "no_bounds_check":
            info.no_bounds_check = true
        case "no_warnings":
            info.suppressed_warnings += parse_no_warnings(c, d)
        case "force_inline":
            info.force_inline = true
            force_inline_dir = d
        case "cold":
            info.cold = true
            cold_dir = d
        case "compile_time":
            info.compile_time = true
        case "expand":
            info.is_macro = true
        }
    }
    if info.is_macro {
        check_macro_directives(c, pt)
    }
    if info.force_inline && info.cold {
        err_dir := cold_dir.span.lo > force_inline_dir.span.lo ? cold_dir : force_inline_dir
        error(c, err_dir.span, "'#force_inline' and '#cold' cannot be used together")
    }
    params := make([]^Entity, len(pt.params))
    for f, i in pt.params {
        if f.name == nil {
            error(c, f.span, "a procedure parameter must have a name")
            continue
        }
        e := new(Entity)
        e.kind = .Var
        e.state = .Resolved
        e.name = f.name.name
        e.key = ident_key(c, f.name)
        e.span = f.name.span
        e.file = c.file
        e.module = c.module
        e.type = info.type.params[i] if i < len(info.type.params) else types.t_invalid
        e.owner = lit
        c.out.defs[f.name] = e
        params[i] = e
    }
    info.params = params
    if info.is_macro {
        info.body_state = .Done
        return info
    }
    enqueue_proc_body(c, info)
    return info
}

@(private)
check_proc_type :: proc(c: ^Checker, pt: ^ast.Proc_Type, is_def := false, is_foreign := false, is_compiler := false) -> ^types.Type {
    if !is_def && !c.in_poly_sig && is_poly_proc_type(pt) {
        error(c, pt.span, "a procedure type cannot be polymorphic")
        return types.t_invalid
    }
    is_c_call := false
    c_variadic_d: ^ast.Directive
    compile_time_d: ^ast.Directive
    for d in pt.directives {
        if d.name == "c_call" {
            is_c_call = true
            continue
        }
        if d.name == "c_variadic" {
            if !is_foreign {
                error(c, d.span, "'#c_variadic' is only allowed on a #foreign procedure")
            }
            c_variadic_d = d
            continue
        }
        if d.name == "foreign" {
            if is_foreign {
                is_c_call = true
            } else if is_def {
                error(c, d.span, "a #foreign procedure cannot have a body")
            } else {
                error(c, d.span, "'#foreign' is only allowed on a procedure constant")
            }
            continue
        }
        if d.name == "modify" {
            // The directive of a polymorphic procedure stays on the signature of its instances.
            if !c.in_poly_sig {
                error(c, d.span, "'#modify' needs a polymorphic procedure")
            }
            continue
        }
        if d.name == "compiler" {
            if is_def {
                error(c, d.span, "a #compiler procedure cannot have a body")
            } else if !is_compiler {
                error(c, d.span, "'#compiler' is only allowed on a procedure constant")
            }
            continue
        }
        if d.name == "intrinsic" {
            error(c, d.span, is_def ? "an #intrinsic procedure cannot have a body" : "'#intrinsic' is only allowed on a procedure constant")
            continue
        }
        if d.name == "compile_time" {
            if is_def || is_compiler {
                compile_time_d = d
            } else {
                error(c, d.span, "'#compile_time' is only allowed on a procedure definition")
            }
            continue
        }
        if is_def && (d.name == "no_bounds_check" || d.name == "no_warnings" || d.name == "force_inline" || d.name == "cold" || d.name == "symmetric" || d.name == "export") {
            continue
        }
        if d.name == "expand" {
            if !is_def {
                error(c, d.span, "'#expand' is only allowed on a procedure definition")
            }
            continue
        }
        if d.name == "default" || d.name == "optional" || d.name == "required_if" || is_lifecycle_directive(d.name) {
            if c.module == nil || (c.module.iface == nil && !(c.opts.expand_smi && c.module.is_root)) {
                error(c, d.span, "'#%s' is only allowed on a procedure of an interface file (.smi)", d.name)
            }
            continue
        }
        if !is_def && (d.name == "force_inline" || d.name == "cold" || d.name == "export" || d.name == "no_warnings") {
            error(c, d.span, "'#%s' is only allowed on a procedure definition", d.name)
            continue
        }
        not_supported(c, d, "this procedure directive")
    }
    if compile_time_d != nil && is_c_call {
        error(c, compile_time_d.span, "a #compile_time procedure cannot be #c_call")
    }
    // Default values are evaluated in the caller; a #c_call procedure has no context for them.
    saved_has_context, saved_c_call_sig, saved_compile_time_sig := c.has_context, c.c_call_sig, c.compile_time_sig
    c.has_context, c.c_call_sig, c.compile_time_sig = !is_c_call, is_c_call, compile_time_d != nil
    defer c.has_context, c.c_call_sig, c.compile_time_sig = saved_has_context, saved_c_call_sig, saved_compile_time_sig
    params      := make([]^types.Type, len(pt.params), context.temp_allocator)
    is_variadic := false
    c_variadic  := false
    for f, i in pt.params {
        if f.type != nil && is_caller_scope_syntax(f.type) {
            params[i] = types.t_caller_scope
            if !has_proc_directive(pt, "expand") {
                error(c, f.type.span, "'#caller_scope' is only allowed as the type of a parameter of an #expand procedure")
            } else if f.default_value != nil {
                error(c, f.default_value.span, "a #caller_scope parameter cannot have a default value")
            }
            continue
        }
        if f.type != nil {
            if vt, is_var := f.type.derived.(^ast.Variadic_Type); is_var {
                if vt.elem == nil {
                    // 'args: ..': C varargs, not a parameter of the Seam type.
                    if i != len(pt.params) - 1 {
                        error(c, f.span, "a variadic parameter must be the last parameter")
                    } else if c_variadic_d == nil {
                        error(c, vt.span, "a C variadic parameter '..' needs a #foreign #c_variadic procedure")
                    } else if is_foreign {
                        c_variadic = true
                    }
                    params[i] = types.t_invalid
                    continue
                }
                if i != len(pt.params) - 1 {
                    error(c, f.span, "a variadic parameter must be the last parameter")
                    params[i] = types.t_invalid
                    continue
                }
                if f.default_value != nil {
                    error(c, f.default_value.span, "a variadic parameter cannot have a default value")
                }
                if f.is_using {
                    error(c, f.span, "'using' cannot be used on a variadic parameter")
                }
                elem := check_type(c, vt.elem)
                if c.yielded {
                    return types.t_invalid
                }
                if elem.kind == .Void {
                    error(c, vt.elem.span, "a variadic parameter cannot have element type void")
                    params[i] = types.t_invalid
                    continue
                }
                params[i] = elem.kind == .Invalid ? types.t_invalid : types.slice_of(&c.out.table, elem)
                is_variadic = true
                continue
            }
        }
        params[i] = check_field(c, f, allow_using = true)
        if c.yielded {
            return types.t_invalid
        }
        if f.is_using && params[i].kind != .Invalid {
            if target := incomplete_using_target(params[i]); target != nil {
                if !c.final_pass {
                    yield_type_complete(c, target)
                    return types.t_invalid
                }
            }
            if !is_using_target_type(params[i]) {
                error(c, f.span, "'using' requires a struct or pointer to struct, found %s", type_name(params[i]))
            }
        }
    }
    if c_variadic_d != nil && is_foreign && !c_variadic {
        error(c, c_variadic_d.span, "'#c_variadic' needs a last parameter without a type, such as 'args: ..'")
    }
    if c_variadic {
        params = params[:len(params) - 1]
    }
    results := make([]^types.Type, len(pt.results), context.temp_allocator)
    for f, i in pt.results {
        results[i] = check_field(c, f)
        if c.yielded {
            return types.t_invalid
        }
    }
    if len(results) == 1 && results[0] == types.t_void {
        results = nil
    }
    if is_def && compile_time_d == nil && find_proc_directive(pt, "expand") == nil {
        for t, i in params {
            if types.is_code(t) {
                error(c, pt.params[i].span, "a procedure with a Code parameter must be #compile_time: a Code value exists only at compile time")
            }
        }
        for t, i in results {
            if types.is_code(t) {
                error(c, pt.results[i].span, "a procedure with a Code result must be #compile_time: a Code value exists only at compile time")
            }
        }
    }
    return types.proc_type(&c.out.table, params, results, is_variadic = is_variadic, c_call = is_c_call, c_variadic = c_variadic)
}

// First #scope_file named type contained in t, or nil.
// Skips types in allowed (polymorphic type arguments supplied by the caller).
@(private)
find_file_private_type :: proc(c: ^Checker, t: ^types.Type, allowed: ^map[^types.Type]bool = nil) -> ^types.Type {
    if t == nil || t.kind == .Invalid {
        return nil
    }
    if t.is_file_private {
        if allowed != nil && allowed[t] {
            return nil
        }
        return t
    }
    #partial switch t.kind {
    case .Pointer, .Array, .Slice, .Dynamic_Array:
        return find_file_private_type(c, t.elem, allowed)
    case .Relative_Ptr:
        if priv := find_file_private_type(c, t.elem, allowed); priv != nil {
            return priv
        }
        return find_file_private_type(c, t.offset_type, allowed)
    case .Proc:
        for p in t.params {
            if priv := find_file_private_type(c, p, allowed); priv != nil {
                return priv
            }
        }
        for r in t.results {
            if priv := find_file_private_type(c, r, allowed); priv != nil {
                return priv
            }
        }
    case .Tuple:
        for r in t.results {
            if priv := find_file_private_type(c, r, allowed); priv != nil {
                return priv
            }
        }
    case .Struct, .Union:
        if origin, ok := c.poly_struct_origins[t]; ok {
            for arg in origin.args {
                if arg.is_type {
                    if priv := find_file_private_type(c, arg.type, allowed); priv != nil {
                        return priv
                    }
                }
            }
        }
    }
    return nil
}

// Collects all #scope_file named types appearing in t into out.
@(private)
collect_file_private_types :: proc(c: ^Checker, t: ^types.Type, out: ^map[^types.Type]bool) {
    if t == nil || t.kind == .Invalid {
        return
    }
    if t.is_file_private {
        out[t] = true
    }
    #partial switch t.kind {
    case .Pointer, .Array, .Slice, .Dynamic_Array:
        collect_file_private_types(c, t.elem, out)
    case .Relative_Ptr:
        collect_file_private_types(c, t.elem, out)
        collect_file_private_types(c, t.offset_type, out)
    case .Proc:
        for p in t.params {
            collect_file_private_types(c, p, out)
        }
        for r in t.results {
            collect_file_private_types(c, r, out)
        }
    case .Tuple:
        for r in t.results {
            collect_file_private_types(c, r, out)
        }
    case .Struct, .Union:
        if origin, ok := c.poly_struct_origins[t]; ok {
            for arg in origin.args {
                if arg.is_type {
                    collect_file_private_types(c, arg.type, out)
                }
            }
        }
    }
}

// Rejects #scope_file named types in the return types of an exported procedure.
@(private)
check_exported_proc_results :: proc(c: ^Checker, pt: ^ast.Proc_Type, ptype: ^types.Type, allowed: ^map[^types.Type]bool = nil) {
    if ptype == nil || ptype.kind != .Proc {
        return
    }
    for r, i in ptype.results {
        priv := find_file_private_type(c, r, allowed)
        if priv == nil {
            continue
        }
        span := i < len(pt.results) ? pt.results[i].span : pt.span
        error(c, span, "exported procedure cannot return #scope_file type '%s'", type_name(priv))
    }
}

// name :: (...) #compile_time #compiler; a procedure of the Compiler module that the compiler implements.
@(private)
resolve_compiler_proc :: proc(c: ^Checker, e: ^Entity, pt: ^ast.Proc_Type, declared: ^types.Type) {
    dir := find_proc_directive(pt, "compiler")
    if e.module == nil || e.module.name != "Compiler" {
        error(c, dir.span, "'#compiler' is only allowed in the Compiler module")
        return
    }
    id := ir.Compiler_Proc.None
    for name, p in ir.COMPILER_PROC_NAMES {
        if p != .None && name == e.name && ir.COMPILER_PROC_PARAMS[p] == len(pt.params) {
            id = p
            break
        }
    }
    if id == .None {
        error(c, e.span, "the compiler has no procedure '%s'", e.name)
        return
    }
    c.compiler_mod = e.module
    if is_poly_proc_type(pt) {
        error(c, pt.span, "a #compiler procedure cannot be polymorphic")
        return
    }
    if find_proc_directive(pt, "compile_time") == nil {
        error(c, dir.span, "a #compiler procedure must be #compile_time")
    }
    t := check_proc_type(c, pt, is_compiler = true)
    if c.yielded {
        return
    }
    if t.kind != .Proc {
        return
    }

    lit := new(ast.Proc_Lit)
    lit.derived = lit
    lit.span = pt.span
    lit.type = pt
    info := new(Proc_Info)
    info.lit = lit
    info.file = c.file
    info.file_scope = c.file_scope
    info.scope = c.scope
    info.module = c.module
    info.type = t
    info.compiler_proc = id
    info.compile_time = true
    info.body_state = .Done
    c.out.lits[lit] = info

    e.kind = .Proc
    e.proc_lit = lit
    e.type = t
    if declared != nil && declared != t {
        error(c, e.decl.type.span, "the type %s does not match the procedure type %s", type_name(declared), type_name(t))
    }
    if e.owner == nil && !e.is_file_private {
        check_exported_proc_results(c, pt, t)
    }
    if e.overload_set != nil {
        name_overload(e, info)
    }
    check_duplicate_overload(c, e)
}

// name :: (...) #foreign lib ["symbol"]; a procedure without a body that calls a C function.
@(private)
resolve_foreign_proc :: proc(c: ^Checker, e: ^Entity, pt: ^ast.Proc_Type, declared: ^types.Type) {
    if is_poly_proc_type(pt) {
        error(c, pt.span, "a #foreign procedure cannot be polymorphic")
        return
    }
    dir: ^ast.Directive
    for d in pt.directives {
        if d.name == "foreign" {
            dir = d
            break
        }
    }
    if dir.target != nil {
        op := check_expr(c, dir.target, nil)
        if c.yielded {
            return
        }
        if op.mode != .Library && op.mode != .Invalid {
            error(c, dir.target.span, "'#foreign' needs a library from #library or #system_library")
        }
    }
    symbol := e.name
    if dir.operand != nil {
        name, ok := extract_string_lit(c, dir.operand, "#foreign")
        if ok && name == "" {
            error(c, dir.operand.span, "the C symbol name cannot be empty")
        } else if ok {
            symbol = name
        }
    }
    t := check_proc_type(c, pt, is_foreign = true)
    if c.yielded {
        return
    }
    if t.kind != .Proc {
        return
    }
    if len(t.results) > 1 {
        error(c, pt.results[1].span, "a #foreign procedure can have at most one result")
    }

    lit := new(ast.Proc_Lit)
    lit.derived = lit
    lit.span = pt.span
    lit.type = pt
    info := new(Proc_Info)
    info.lit = lit
    info.file = c.file
    info.file_scope = c.file_scope
    info.scope = c.scope
    info.module = c.module
    info.type = t
    info.foreign_name = symbol
    c.out.lits[lit] = info
    append(&c.out.foreign_procs, info)

    e.kind = .Proc
    e.proc_lit = lit
    e.type = t
    if declared != nil && declared != t {
        error(c, e.decl.type.span, "the type %s does not match the procedure type %s", type_name(declared), type_name(t))
    }
    if e.owner == nil && !e.is_file_private {
        check_exported_proc_results(c, pt, t)
    }
    if e.overload_set != nil {
        name_overload(e, info)
    }
    check_duplicate_overload(c, e)

    if first, exists := c.c_symbols[symbol]; !exists {
        c.c_symbols[symbol] = info
    } else if first.export_name != "" {
        error(c, dir.span, "C symbol '%s' is already defined by an #export procedure", symbol)
        diag.add(c.diags, .Note, first.file, first.lit.span, "the #export procedure is here")
    } else if first.type != t && !(first.file == info.file && first.lit.span == lit.span) {
        // Each instance of an impl declares the symbol again, with the types of the instance.
        error(c, dir.span, "C symbol '%s' is already declared with the type %s", symbol, type_name(first.type))
        diag.add(c.diags, .Note, first.file, first.lit.span, "the first declaration is here")
    }
}

// #export ["symbol"] on a procedure definition: a C function with the symbol, default the declared name.
@(private)
check_export :: proc(c: ^Checker, info: ^Proc_Info, d: ^ast.Directive, name: string) {
    if !info.type.c_call {
        error(c, d.span, "an #export procedure needs #c_call, because C callers do not pass a context")
    }
    if len(info.type.results) > 1 {
        error(c, info.lit.type.results[1].span, "an #export procedure can have at most one result")
    }
    symbol := name
    if d.operand != nil {
        s, ok := extract_string_lit(c, d.operand, "#export")
        if !ok {
            return
        }
        symbol = s
    }
    if symbol == "" {
        error(c, d.span, "'#export' needs a symbol name: #export \"name\"")
        return
    }
    if first, exists := c.c_symbols[symbol]; exists {
        error(c, d.span, "C symbol '%s' is already declared", symbol)
        diag.add(c.diags, .Note, first.file, first.lit.span, "the first declaration is here")
        return
    }
    c.c_symbols[symbol] = info
    info.export_name = symbol
}

// name :: #library "path" or #system_library "name".
@(private)
resolve_library :: proc(c: ^Checker, e: ^Entity, d: ^ast.Directive) {
    what     := d.name == "library" ? "#library" : "#system_library"
    name, ok := extract_string_lit(c, d.operand, what)
    if !ok {
        return
    }
    if name == "" {
        error(c, d.operand.span, "%s needs a name", what)
        return
    }
    lib := new(Library)
    lib.system = d.name == "system_library"
    lib.name = name
    if !lib.system {
        path, found := find_library_file(c, name)
        if !found {
            error(c, d.span, "cannot find a library file for '%s' next to this file or in a -library-path directory", name)
            return
        }
        lib.name = path
    }
    if e.module == nil || e.module.check_only == nil {
        append(&c.out.libraries, lib)
    }
    e.kind = .Library
    e.library = lib
    e.type = types.t_void
}

// The file of '#library "path"': path is relative to the declaring file or a library path, without the extension.
// Windows uses path.lib; other systems use path.a, else path.so.
@(private)
find_library_file :: proc(c: ^Checker, name: string) -> (path: string, found: bool) {
    file_dir, _ := os.split_path(c.file.path)
    when ODIN_OS == .Windows {
        exts := []string{".lib"}
    } else {
        exts := []string{".a", ".so"}
    }
    dirs := make([dynamic]string, 0, len(c.opts.library_paths) + 1, context.temp_allocator)
    append(&dirs, file_dir)
    append(&dirs, ..c.opts.library_paths)
    for dir in dirs {
        base := name
        if dir != "" {
            base, _ = os.join_path({dir, name}, context.temp_allocator)
        }
        for ext in exts {
            cand := strings.concatenate({base, ext}, context.temp_allocator)
            if is_regular_file(cand) {
                if abs, err := os.get_absolute_path(cand, context.allocator); err == nil {
                    return abs, true
                }
                return strings.clone(cand), true
            }
        }
    }
    return "", false
}

@(private)
check_field :: proc(c: ^Checker, f: ^ast.Field, allow_using := false) -> ^types.Type {
    if f.is_poly {
        error(c, f.span, "polymorphic parameter '$%s' is only allowed in a polymorphic procedure or struct", f.name != nil ? f.name.name : "")
        return types.t_invalid
    }
    if f.is_using && !allow_using {
        not_supported(c, f, "this kind of parameter")
        return types.t_invalid
    }
    if f.type == nil {
        // name := default
        op := check_expr(c, f.default_value, nil)
        if c.yielded {
            return types.t_invalid
        }
        if !use_as_value(c, &op, f.default_value) {
            return types.t_invalid
        }
        finalize(c, &op, f.default_value)
        check_default(c, op, f.default_value)
        return op.type
    }
    t := check_type(c, f.type)
    if c.yielded {
        return types.t_invalid
    }
    if !check_opaque_use(c, t, f.type.span) {
        return types.t_invalid
    }
    if f.default_value != nil {
        op := check_expr(c, f.default_value, t)
        if c.yielded {
            return types.t_invalid
        }
        convert(c, &op, t, f.default_value)
        check_default(c, op, f.default_value)
    }
    return t
}

@(private)
check_default :: proc(c: ^Checker, op: Operand, node: ^ast.Node) {
    if op.mode != .Const && op.mode != .Invalid && op.mode != .Type && node not_in c.out.type_values && resolve_const_proc_lit(c, node) == nil && !is_context_expr(c, node) && !is_caller_location(node) && !is_const_default_node(c, node) {
        error(c, node.span, "a default value must be a constant")
    }
}

@(private)
check_proc_body :: proc(c: ^Checker, info: ^Proc_Info) {
    saved := c.ctx
    defer c.ctx = saved
    c.file = info.file
    c.file_scope = info.file_scope
    c.scope = new_scope(info.scope)
    c.module = info.module
    c.proc_info = info
    c.loop_depth = 0
    c.current_loop = nil
    c.defer_depth = 0
    c.push_depth = 0
    c.has_context = !info.type.c_call
    c.suppressed_warnings = info.suppressed_warnings
    c.origin = info.origin
    clear(&info.tail_params)
    clear(&info.using_aliases)
    clear(&info.locals)
    for e in info.params {
        if e != nil {
            e.used = false
            e.written = false
            add_entity(c, e)
        }
    }
    for f, i in info.lit.type.params {
        if !f.is_using || i >= len(info.params) || info.params[i] == nil {
            continue
        }
        param := info.params[i]
        if target := incomplete_using_target(param.type); target != nil {
            if !c.final_pass {
                yield_type_complete(c, target)
                return
            }
        }
        if target, base_deref, ok := unwrap_using_struct(param.type); ok {
            add_using_param_fields(c, param, base_deref, target, nil)
        }
    }
    err_before := c.diags.error_count
    body       := info.lit.body
    info.uses_failed = false
    check_stmt_list(c, body.stmts)
    if c.yielded {
        return
    }
    if len(info.type.results) > 0 && !terminates_list(c, body.stmts) {
        error(c, {body.span.hi - 1, body.span.hi}, "the procedure does not return a value on every path")
    }
    check_tail_params(c, info)
    failed := c.diags.error_count > err_before || info.uses_failed
    if failed && info.inst_file != nil {
        diag.add(c.diags, .Note, info.inst_file, info.inst_span, "in instantiation of '%s'", info.display_name)
    }
    info.body_state = failed ? .Failed : .Done
    append(&c.out.procs, info)
    wake_proc_waiters(c, info)
}

@(private)
add_using_param_fields :: proc(c: ^Checker, param: ^Entity, base_deref: bool, s: ^types.Type, prefix: []Field_Step) {
    for f, idx in s.fields {
        step := Field_Step{index = idx, type = f.type, bit_offset = f.bit_offset, bit_size = f.bit_size}
        if f.name != "" {
            path := make([]Field_Step, len(prefix) + 1)
            copy(path, prefix)
            path[len(prefix)] = step

            alias := new(Entity)
            alias.kind = .Field_Alias
            alias.state = .Resolved
            alias.name = f.name
            alias.span = param.span
            alias.file = param.file
            alias.module = param.module
            alias.type = f.type
            alias.owner = param.owner
            alias.using_base = param
            alias.using_base_deref = base_deref
            alias.using_steps = path

            if _, exists := c.scope.entities[f.name]; exists {
                error(c, param.span, "'%s' from 'using %s' collides with another name in this scope", f.name, param.name)
            } else {
                c.scope.entities[f.name] = alias
                append(&c.proc_info.using_aliases, alias)
            }
        }
        if f.is_using {
            if sub, sub_deref, ok := unwrap_using_struct(f.type); ok {
                next_prefix := make([]Field_Step, len(prefix) + 1, context.temp_allocator)
                copy(next_prefix, prefix)
                next_prefix[len(prefix)] = Field_Step{index = idx, type = f.type, deref = sub_deref}
                add_using_param_fields(c, param, base_deref, sub, next_prefix)
            }
        }
    }
}

@(private)
not_supported_at_file_scope :: proc(c: ^Checker, n: ^ast.Node) {
    #partial switch v in n.derived {
    case ^ast.Directive:
        not_supported(c, n, "#%s", v.name)
    case:
        error(c, n.span, "only declarations can be at file scope")
    }
}

@(private)
not_supported :: proc(c: ^Checker, n: ^ast.Node, what: string, args: ..any) {
    msg := fmt.tprintf(what, ..args)
    error(c, n.span, "%s is not supported yet", msg)
}

@(private)
warning :: proc(c: ^Checker, span: source.Span, format: string, args: ..any) {
    if c.yielded {
        return
    }
    diag.add(c.diags, .Warning, c.file, span, format, ..args)
}

Origin_Kind :: enum u8 {
    Insert,
    Macro,
}

Origin :: struct {
    kind:   Origin_Kind,
    file:   ^source.Source_File,
    span:   source.Span,
    name:   string, // macro name for .Macro
    parent: ^Origin,
}

@(private)
make_origin :: proc(c: ^Checker, kind: Origin_Kind, file: ^source.Source_File, span: source.Span, name := "", parent: ^Origin = nil) -> ^Origin {
    o := new(Origin, c.allocator)
    o^ = {kind = kind, file = file, span = span, name = name, parent = parent}
    return o
}

@(private)
push_origin :: proc(c: ^Checker, kind: Origin_Kind, file: ^source.Source_File, span: source.Span, name := "") -> ^Origin {
    prev := c.origin
    c.origin = make_origin(c, kind, file, span, name, prev)
    return prev
}

@(private)
emit_origin_note :: proc(c: ^Checker, o: ^Origin) {
    if o == nil || o.file == nil {
        return
    }
    switch o.kind {
    case .Insert:
        diag.add(c.diags, .Note, o.file, o.span, "in '#insert' here")
    case .Macro:
        diag.add(c.diags, .Note, o.file, o.span, "in the expansion of '%s' here", o.name)
    }
}

@(private)
emit_origin_notes :: proc(c: ^Checker, origin: ^Origin) {
    for o := origin; o != nil; o = o.parent {
        emit_origin_note(c, o)
    }
}

// Attaches the origin chain to every error appended to c.diags since from_index.
@(private)
attach_origin_notes :: proc(c: ^Checker, from_index: int, origin: ^Origin) {
    if origin == nil || from_index >= len(c.diags.list) {
        return
    }
    added := make([]diag.Diagnostic, len(c.diags.list) - from_index, context.temp_allocator)
    copy(added, c.diags.list[from_index:])
    resize(&c.diags.list, from_index)
    for d in added {
        append(&c.diags.list, d)
        if d.severity == .Error {
            emit_origin_notes(c, origin)
        }
    }
}

error :: proc(c: ^Checker, span: source.Span, format: string, args: ..any) {
    if c.yielded {
        return
    }
    diag.error(c.diags, c.file, span, format, ..args)
    emit_origin_notes(c, c.origin)
}

@(private)
mismatch :: proc(c: ^Checker, span: source.Span, from, to: ^types.Type) {
    from_name, to_name := type_name(from), type_name(to)
    if from_name != to_name {
        error(c, span, "cannot convert %s to %s", from_name, to_name)
        return
    }
    from_base, to_base := named_base(from), named_base(to)
    from_inst, to_inst := c.type_instances[from_base], c.type_instances[to_base]
    if from_inst == nil || to_inst == nil || from_inst == to_inst || c.yielded {
        error(c, span, "cannot convert %s to %s: two types with one name, from different declarations or interface instances", from_name, to_name)
        return
    }
    from_alias, to_alias := instance_alias(c, from_inst), instance_alias(c, to_inst)
    error(c, span, "cannot convert %s to %s: the types are of two interface instances", qualify_type_name(from_name, from_base.name, from_alias), qualify_type_name(to_name, to_base.name, to_alias))
    for inst, i in ([2]^Module{from_inst, to_inst}) {
        if impl := inst.impl_mod; impl != nil && impl.import_dir != nil {
            diag.add(c.diags, .Note, impl.import_file, impl.import_dir.span, "the instance '%s' is made here", i == 0 ? from_alias : to_alias)
        }
    }
}

// Records the interface instance of the named type t that the current module declares.
@(private)
record_type_instance :: proc(c: ^Checker, t: ^types.Type, mod: ^Module) {
    if mod == nil {
        return
    }
    c.type_modules[t] = mod
    if mod.iface != nil {
        c.type_instances[t] = mod
    } else if mod.instance != nil {
        c.type_instances[t] = mod.instance
    }
}

// The named type under pointers, arrays and slices of t.
@(private = "file")
named_base :: proc(t: ^types.Type) -> ^types.Type {
    t := t
    for t != nil && t.name == "" && t.elem != nil {
        t = t.elem
    }
    return t
}

// The first name of an import constant of inst that the current file sees, else the impl name.
@(private = "file")
instance_alias :: proc(c: ^Checker, inst: ^Module) -> string {
    for scope in ([2]^Scope{c.file_scope, c.module != nil ? c.module.export_scope : nil}) {
        if scope == nil {
            continue
        }
        alias := ""
        for name, e in scope.entities {
            if e.kind == .Module && e.mod == inst && (alias == "" || name < alias) {
                alias = name
            }
        }
        if alias != "" {
            return alias
        }
    }
    return instance_display_name(inst)
}

// The type name text with alias before the last occurrence of the base name.
@(private = "file")
qualify_type_name :: proc(text, base, alias: string) -> string {
    i := strings.last_index(text, base)
    if i < 0 {
        return text
    }
    return strings.concatenate({text[:i], alias, ".", text[i:]}, context.temp_allocator)
}

@(private)
type_name :: proc(t: ^types.Type) -> string {
    return types.to_string(t, context.temp_allocator)
}

// True for 'context' and field selections of it: a parameter default the caller evaluates.
// '#caller_location'. As a parameter default the caller evaluates it.
@(private)
is_caller_location :: proc(n: ^ast.Node) -> bool {
    d, ok := n.derived.(^ast.Directive)
    return ok && d.name == "caller_location"
}

@(private)
is_context_expr :: proc(c: ^Checker, n: ^ast.Node) -> bool {
    #partial switch v in n.derived {
    case ^ast.Ident:
        e := c.out.uses[v]
        return e != nil && e.kind == .Context
    case ^ast.Paren:
        return is_context_expr(c, v.expr)
    case ^ast.Selector:
        return c.out.module_selectors[v] == nil && is_context_expr(c, v.expr)
    }
    return false
}
