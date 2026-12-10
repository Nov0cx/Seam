// Module discovery, file loading (#load), imports (#import) and module parameters.
package check

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/lexer"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"
import "seam:compiler-bootstrap/types"

MAX_IMPORT_DEPTH :: 64

Module :: struct {
    name:            string, // module name or "" for the root program module
    entry_path:      string, // canonical path of the entry file
    is_root:         bool,
    implicit:        bool,   // a prelude module, which every program uses without an import, or a module that one imports
    export_scope:    ^Scope, // exported declarations, module parameters and module-level bare imports
    loaded_files:    map[string]bool,
    open_producers:  int, // unresolved top-level #if and bare #import tasks in this module
    // An interface instance: its export scope holds the interface parameters and members.
    iface:           ^Interface_Schema,
    impl_mod:        ^Module, // the module of the bound impl
    // An impl: it sees the export scope of its instance after its own names.
    instance:        ^Module,
    impl_schema:     ^Impl_Schema,
    import_dir:      ^ast.Directive, // the import that bound the impl
    import_file:     ^source.Source_File,
    type_info:       ^Instance_Info, // typeInfo of an interface instance, made at its first use
    check_only:      ^Check_Only,    // checkAllImplementations or implementationsOf, and its imports: checked, not lowered
    has_add_context: bool,           // module adds fields to Context via #add_context
    schema_enums:    []Schema_Enum,  // top-level enums pre-checked for #module_parameters
    // An impl: its #where tasks and their results.
    where_tasks:     [dynamic]^Task,
    where_true:      int,
    where_false:     bool,
}

@(private)
Module_Param :: struct {
    name:        string,
    span:        source.Span,
    file:        ^source.Source_File,
    type:        ^types.Type,
    has_default: bool,
    default_val: Value,
    iface:       ^Interface_Schema, // an interface-typed parameter: its argument is an instance of iface
}

@(private)
Schema_Enum :: struct {
    name: string,
    type: ^types.Type,
}

@(private)
Module_Schema :: struct {
    params:       []Module_Param,
    entry_file:   ^source.Source_File,
    schema_enums: []Schema_Enum,
}

@(private)
Pending_Import :: struct {
    directive:       ^ast.Directive,
    file:            ^source.Source_File,
    scope:           ^Scope,
    module:          ^Module,
    is_file_private: bool,
    suppressed:      Warning_Set,
    origin:          ^Origin,
}

@(private)
Pending_File :: struct {
    file:     ^source.Source_File,
    root:     ^ast.File, // optional pre-parsed AST for the entry file
    is_entry: bool,
}

@(private)
Pending_If :: struct {
    node:            ^ast.If,
    file:            ^source.Source_File,
    scope:           ^Scope,
    module:          ^Module,
    is_file_private: bool,
    suppressed:      Warning_Set,
    origin:          ^Origin,
}

// The absolute path of a file with '/' separators.
full_path :: proc(path: string, allocator := context.allocator) -> string {
    abs := path
    if a, err := os.get_absolute_path(path, context.temp_allocator); err == nil {
        abs = a
    }
    norm, _ := strings.replace_all(abs, "\\", "/", context.temp_allocator)
    return strings.clone(norm, allocator)
}

// The key of a source file. The case of a Windows path does not matter.
@(private)
canonical_path :: proc(path: string, allocator := context.allocator) -> string {
    norm := full_path(path, context.temp_allocator)
    when ODIN_OS == .Windows {
        return strings.to_lower(norm, allocator)
    } else {
        return strings.clone(norm, allocator)
    }
}

// Builds the module search path list:
// 1. modules/ next to the entry program
// 2. -module-path directories in order
// 3. standard modules directory
@(private)
build_search_paths :: proc(entry_path: string, opts: Options) -> []string {
    paths := make([dynamic]string)
    seen  := make(map[string]bool, context.temp_allocator)

    add_dir :: proc(paths: ^[dynamic]string, seen: ^map[string]bool, dir: string) {
        if dir == "" || !os.is_directory(dir) {
            return
        }
        key := canonical_path(dir, context.temp_allocator)
        if seen[key] {
            return
        }
        seen[key] = true
        append(paths, strings.clone(dir))
    }

    // 1. modules/ next to the program.
    entry_dir, _ := os.split_path(entry_path)
    if entry_dir != "" {
        if cand, err := os.join_path({entry_dir, "modules"}, context.temp_allocator); err == nil {
            add_dir(&paths, &seen, cand)
        }
    } else {
        add_dir(&paths, &seen, "modules")
    }

    // 2. Explicit -module-path directories.
    for dir in opts.module_paths {
        add_dir(&paths, &seen, dir)
    }

    // 3. Standard modules directory.
    if opts.std_modules_dir != "" {
        add_dir(&paths, &seen, opts.std_modules_dir)
    } else {
        for dir in default_std_dirs() {
            add_dir(&paths, &seen, dir)
        }
    }

    return paths[:]
}

// The standard modules directories without -std-modules-dir: next to the executable, one
// level above it, and modules/ in the current directory. In context.temp_allocator.
@(private)
default_std_dirs :: proc() -> []string {
    dirs := make([dynamic]string, context.temp_allocator)
    if exe_path, err := os.get_executable_path(context.temp_allocator); err == nil {
        exe_dir := os.dir(exe_path)
        if cand, jerr := os.join_path({exe_dir, "modules"}, context.temp_allocator); jerr == nil {
            append(&dirs, cand)
        }
        if cand, jerr := os.join_path({exe_dir, "..", "modules"}, context.temp_allocator); jerr == nil {
            append(&dirs, cand)
        }
    }
    append(&dirs, "modules")
    return dirs[:]
}

MEMORY_MODULE :: "Memory"
PRELUDE_DIR   :: "Prelude"

// Loads each module in the Prelude folder of the standard modules directory, Memory first. Every
// program uses them without an import. Their names are visible in every file, below the names of
// the program. An explicit #import of a prelude module gives the same module.
@(private)
load_prelude_modules :: proc(c: ^Checker, root_file: ^source.Source_File) {
    dirs := make([dynamic]string, context.temp_allocator)
    if c.opts.std_modules_dir != "" {
        append(&dirs, c.opts.std_modules_dir)
    }
    // A replaced standard modules directory without a Prelude folder gets the one of the compiler.
    append(&dirs, ..default_std_dirs())
    prelude_dir: string
    for dir in dirs {
        cand, err := os.join_path({dir, PRELUDE_DIR}, context.temp_allocator)
        if err == nil && os.is_directory(cand) {
            c.prelude_root = strings.clone(dir)
            prelude_dir = cand
            break
        }
    }
    if prelude_dir == "" {
        diag.error(c.out_diags, root_file, {}, "cannot find the folder 'modules/Prelude' with the module 'Memory', which every program uses")
        return
    }

    names := make([dynamic]string, context.temp_allocator)
    if entries, err := os.read_all_directory_by_path(prelude_dir, context.temp_allocator); err == nil {
        for fi in entries {
            name := fi.name
            if fi.type == .Directory {
                append(&names, name)
            } else if strings.has_suffix(name, ".sm") {
                append(&names, name[:len(name) - 3])
            }
        }
    }
    slice.sort_by(names[:], proc(a, b: string) -> bool {
        if (a == MEMORY_MODULE) != (b == MEMORY_MODULE) {
            return a == MEMORY_MODULE
        }
        return a < b
    })
    if len(names) == 0 || names[0] != MEMORY_MODULE {
        diag.error(c.out_diags, root_file, {}, "the folder '%s' has no module 'Memory', which every program uses", prelude_dir)
        return
    }

    saved := c.search_paths
    c.search_paths = {prelude_dir}
    defer c.search_paths = saved
    for name in names {
        path, is_iface, found := find_module_entry(c, name)
        if !found || is_iface {
            continue
        }
        if canonical_path(path, context.temp_allocator) == c.root_mod.entry_path {
            continue // the program is the prelude module
        }
        file, canon, err := load_source_cached(c, path)
        if err != nil {
            diag.error(c.out_diags, root_file, {}, "cannot read the prelude module '%s' at '%s'", name, path)
            continue
        }
        root   := parse_file_timed(c, file)
        schema := extract_module_schema(c, file, root)
        c.module_schemas[canon] = schema
        mod := new_module(c, name, canon, is_root = false)
        mod.implicit = true
        if name == MEMORY_MODULE {
            c.memory_mod = mod
        }
        append(&c.prelude_mods, mod)
        c.module_cache[instance_key(canon, schema.params, nil)] = mod
        load_module(c, mod, file, root, schema, nil)
        append(&c.universe.imports, mod)
    }
}

// The prelude module with the name, or nil.
@(private)
prelude_module :: proc(c: ^Checker, name: string) -> ^Module {
    for m in c.prelude_mods {
        if m.name == name {
            return m
        }
    }
    return nil
}

// True when the module that imports is a prelude module or a module that one imports. Its imports
// look only in the standard modules directory, and their modules are implicit too.
@(private)
importer_implicit :: proc(c: ^Checker) -> bool {
    return c.module != nil && c.module.implicit
}

// Finds the entry of an import: for an implicit importer, only in the standard modules directory.
@(private)
find_import_entry :: proc(c: ^Checker, name: string) -> (path: string, is_interface: bool, found: bool) {
    if !importer_implicit(c) || c.prelude_root == "" {
        return find_module_entry(c, name)
    }
    saved := c.search_paths
    c.search_paths = {c.prelude_root}
    defer c.search_paths = saved
    return find_module_entry(c, name)
}

// The instance key of an import. An implicit importer gets its own instances, so the instances of
// the program are the same with or without the prelude.
@(private)
import_key :: proc(c: ^Checker, key: string) -> string {
    return importer_implicit(c) ? fmt.tprintf("prelude|%s", key) : key
}

@(private)
is_regular_file :: proc(path: string) -> bool {
    return os.exists(path) && !os.is_directory(path)
}

// Finds the entry file for module name along the configured search paths.
@(private)
find_module_entry :: proc(c: ^Checker, name: string) -> (path: string, is_interface: bool, found: bool) {
    if name == "" {
        return "", false, false
    }
    base := os.base(name)

    for dir in c.search_paths {
        // Single-file module: <dir>/<Name>.sm
        if cand, err := os.join_path({dir, fmt.tprintf("%s.sm", name)}, context.temp_allocator); err == nil && is_regular_file(cand) {
            return strings.clone(cand), false, true
        }

        // Folder module: <dir>/<Name>/<Name>.smi (an interface), <dir>/<Name>/Module.sm or <dir>/<Name>/<Name>.sm
        mod_dir, derr := os.join_path({dir, name}, context.temp_allocator)
        if derr != nil || !os.is_directory(mod_dir) {
            continue
        }
        if cand, err := os.join_path({mod_dir, fmt.tprintf("%s.smi", base)}, context.temp_allocator); err == nil && is_regular_file(cand) {
            return strings.clone(cand), true, true
        }
        if cand, err := os.join_path({mod_dir, "Module.sm"}, context.temp_allocator); err == nil && is_regular_file(cand) {
            return strings.clone(cand), false, true
        }
        if cand, err := os.join_path({mod_dir, fmt.tprintf("%s.sm", base)}, context.temp_allocator); err == nil && is_regular_file(cand) {
            return strings.clone(cand), false, true
        }
    }
    return "", false, false
}

@(private)
load_source_cached :: proc(c: ^Checker, path: string) -> (file: ^source.Source_File, canon: string, err: os.Error) {
    canon = canonical_path(path)
    if existing, ok := c.source_files[canon]; ok {
        return existing, canon, nil
    }
    t0: time.Tick
    if c.timings != nil {
        t0 = time.tick_now()
    }
    // The file keeps its path, which must live as long as the file.
    loaded, load_err := source.load_file(strings.clone(path, c.source_allocator), c.source_allocator)
    if c.timings != nil {
        c.timings.load += time.tick_since(t0)
    }
    if load_err != nil {
        return nil, canon, load_err
    }
    if c.timings != nil {
        c.timings.files += 1
    }
    c.source_files[canon] = loaded
    return loaded, canon, nil
}

@(private)
parse_file_timed :: proc(c: ^Checker, file: ^source.Source_File) -> ^ast.File {
    if c.timings == nil {
        return parser.parse_file(file, c.diags, c.parse_allocator)
    }
    t0     := time.tick_now()
    tokens := lexer.tokenize(file, c.diags, c.parse_allocator)
    t1     := time.tick_now()
    root   := parser.parse_tokens(file, tokens, c.diags, c.parse_allocator)
    t2     := time.tick_now()
    c.timings.lex += time.tick_diff(t0, t1)
    c.timings.parse += time.tick_diff(t1, t2)
    return root
}

@(private)
new_module :: proc(c: ^Checker, name, entry_path: string, is_root: bool) -> ^Module {
    m := new(Module)
    m.name = strings.clone(name)
    m.entry_path = entry_path
    m.is_root = is_root
    m.export_scope = new_scope(c.universe)
    m.loaded_files = make(map[string]bool)
    return m
}

// Loads all files of mod (entry file + transitive #loads) and schedules top-level
// declarations, #if directives and bare #imports onto the checker scheduler.
@(private)
load_module :: proc(c: ^Checker, mod: ^Module, entry_file: ^source.Source_File, entry_root: ^ast.File, schema: Module_Schema, param_values: []Value, param_mods: []^Module = nil) {
    saved := c.ctx
    defer c.ctx = saved

    // Bind module parameters as resolved constants in the module's export scope.
    for p, i in schema.params {
        e := new(Entity)
        e.kind = .Const
        e.state = .Resolved
        e.name = p.name
        e.span = p.span
        e.file = p.file
        e.module = mod
        e.type = p.type
        e.value = i < len(param_values) ? param_values[i] : p.default_val
        if p.iface != nil {
            e.kind = .Module
            e.mod = param_mods[i]
        }
        mod.export_scope.entities[e.name] = e
        check_case_collision(c, mod.export_scope, e)
    }

    queue       := make([dynamic]Pending_File, context.temp_allocator)
    entry_canon := canonical_path(entry_file.path)
    mod.loaded_files[entry_canon] = true
    append(&queue, Pending_File{file = entry_file, root = entry_root, is_entry = true})

    drain_loaded_files(c, mod, &queue)
}

@(private)
drain_loaded_files :: proc(c: ^Checker, mod: ^Module, queue: ^[dynamic]Pending_File) {
    for len(queue) > 0 {
        item := queue[0]
        ordered_remove(queue, 0)

        root := item.root
        if root == nil {
            root = parse_file_timed(c, item.file)
        }

        fscope := new_scope(c.universe)
        fscope.module = mod
        if mod.is_root && item.is_entry && c.root_file_scope == nil {
            c.root_file_scope = fscope
        }

        c.file = item.file
        c.file_scope = fscope
        c.scope = fscope
        c.module = mod
        c.proc_info = nil
        c.loop_depth = 0
        c.defer_depth = 0

        in_file_scope := false
        file_suppressed: Warning_Set
        process_file_stmts(c, root.stmts, mod, fscope, item.is_entry, false, &in_file_scope, &file_suppressed, queue)
    }
}

@(private)
process_file_stmts :: proc(c: ^Checker, stmts: []^ast.Node, mod: ^Module, fscope: ^Scope, is_entry: bool, in_static_if: bool, in_file_scope: ^bool, file_suppressed: ^Warning_Set, queue: ^[dynamic]Pending_File) {
    saved_suppressed := c.suppressed_warnings
    saved_file       := c.file
    defer c.suppressed_warnings, c.file = saved_suppressed, saved_file
    for stmt in stmts {
        c.suppressed_warnings = file_suppressed^
        c.file = saved_file
        if len(c.out.node_files) > 0 {
            // Inserted code from another file.
            if f := c.out.node_files[stmt]; f != nil {
                c.file = f
            }
        }
        #partial switch s in stmt.derived {
        case ^ast.Decl:
            declare_top_level(c, s, mod, fscope, in_file_scope^, in_static_if)
        case ^ast.If:
            if s.is_static {
                if _, is_switch := s.cond.derived.(^ast.Switch); is_switch {
                    not_supported(c, s, "a static switch")
                } else {
                    enqueue_static_if(c, Pending_If{
                        node            = s,
                        file            = c.file,
                        scope           = fscope,
                        module          = mod,
                        is_file_private = in_file_scope^,
                        suppressed      = file_suppressed^,
                        origin          = c.origin,
                    })
                }
            } else {
                error(c, stmt.span, "only declarations can be at file scope")
            }
        case ^ast.Directive:
            switch s.name {
            case "scope_file":
                in_file_scope^ = true
            case "scope_export":
                in_file_scope^ = false
            case "no_warnings":
                extra := parse_no_warnings(c, s)
                if s.operand == nil {
                    file_suppressed^ += extra
                } else {
                    prev := file_suppressed^
                    file_suppressed^ += extra
                    process_file_stmts(c, {s.operand}, mod, fscope, is_entry, in_static_if, in_file_scope, file_suppressed, queue)
                    file_suppressed^ = prev
                }
            case "module_parameters":
                if in_static_if {
                    error(c, s.span, "#module_parameters cannot be inside '#if'")
                } else if !is_entry {
                    error(c, s.span, "#module_parameters is only allowed in the module's entry file")
                }
            case "load":
                handle_load(c, s, mod, queue)
            case "add_context":
                collect_add_context(c, s, mod, fscope)
            case "assert":
                enqueue_run_stmt(c, Pending_Run{directive = s, file = c.file, scope = fscope, module = mod, suppressed = file_suppressed^})
            case "interface":
                if mod.is_root && c.opts.expand_smi && is_entry && !in_static_if {} else if mod.is_root {
                    error(c, s.span, "an interface file is checked through an import that binds an impl: '#import \"Name\"(impl = \"Impl\")'")
                } else if !is_entry || in_static_if || mod.iface == nil || s.span != mod.iface.directive_span {
                    error(c, s.span, "'#interface' is only allowed once, at the start of an interface file (.smi)")
                }
            case "implements":
                if !is_entry || in_static_if || mod.impl_schema == nil || s.span != mod.impl_schema.directive_span {
                    error(c, s.span, "'#implements' is only allowed once, at the start of the entry file of an impl")
                }
            case "where":
                if !is_entry || in_static_if || mod.instance == nil {
                    error(c, s.span, "'#where' is only allowed at file scope of the entry file of an impl")
                } else {
                    append(&mod.where_tasks, enqueue_run_stmt(c, Pending_Run{directive = s, file = c.file, scope = fscope, module = mod, suppressed = file_suppressed^}))
                }
            case:
                not_supported_at_file_scope(c, stmt)
            }
        case ^ast.Expr_Stmt:
            if d, is_dir := s.expr.derived.(^ast.Directive); is_dir && d.name == "import" {
                enqueue_bare_import(c, Pending_Import{
                    directive       = d,
                    file            = c.file,
                    scope           = fscope,
                    module          = mod,
                    is_file_private = in_file_scope^,
                    suppressed      = file_suppressed^,
                    origin          = c.origin,
                })
            } else if is_dir && d.name == "run" {
                enqueue_run_stmt(c, Pending_Run{directive = d, file = c.file, scope = fscope, module = mod, suppressed = file_suppressed^, origin = c.origin})
            } else if is_dir && d.name == "insert" {
                enqueue_insert(c, Pending_Insert{
                    directive       = d,
                    file            = c.file,
                    scope           = fscope,
                    module          = mod,
                    is_file_private = in_file_scope^,
                    in_static_if    = in_static_if,
                    suppressed      = file_suppressed^,
                    origin          = c.origin,
                })
            } else {
                error(c, stmt.span, "only declarations can be at file scope")
            }
        case ^ast.Bad:
        case:
            not_supported_at_file_scope(c, stmt)
        }
    }
}

@(private)
declare_top_level :: proc(c: ^Checker, d: ^ast.Decl, mod: ^Module, fscope: ^Scope, in_file_scope: bool, in_static_if: bool) {
    entities := declare_decl(c, d, add = false, top_level = true)
    for e in entities {
        if e == nil {
            continue
        }
        e.file = c.file
        e.scope = fscope
        e.module = mod
        e.is_file_private = in_file_scope
        e.in_static_if = in_static_if
        e.insert_dir = c.current_insert_dir

        if e.name != "_" {
            if in_file_scope {
                existed := scope_key(e) in fscope.entities
                if existing, exp_exists := mod.export_scope.entities[scope_key(e)]; exp_exists && existing.file == c.file && !(is_overloadable(existing) && is_overloadable(e)) {
                    report_duplicate(c, e, existing, "file")
                } else if !add_overload(c, &fscope.entities, e) {
                    report_duplicate(c, e, fscope.entities[scope_key(e)], "file")
                } else if !existed {
                    check_case_collision(c, fscope, e, mod.export_scope, same_file_only = true)
                }
            } else {
                existed := scope_key(e) in mod.export_scope.entities
                if existing, priv_exists := fscope.entities[scope_key(e)]; priv_exists && !(is_overloadable(existing) && is_overloadable(e)) {
                    report_duplicate(c, e, existing, "file")
                } else if !add_overload(c, &mod.export_scope.entities, e) {
                    report_duplicate(c, e, mod.export_scope.entities[scope_key(e)], "scope")
                } else if !existed {
                    check_case_collision(c, mod.export_scope, e, fscope)
                }
            }
        }
        append(&c.all_top_decls, e)
        enqueue_top_decl(c, e)
    }
}

// A second top-level declaration of e.name. '#signature' gives one procedure, so it cannot
// overload a name.
@(private = "file")
report_duplicate :: proc(c: ^Checker, e, existing: ^Entity, where_: string) {
    if is_signature_decl(e) || is_signature_decl(existing) || existing.kind == .Overload_Set && is_signature_decl(existing.overloads[0]) {
        error(c, e.span, "'%s' is declared more than once; '#signature' is not allowed for an overloaded procedure. Write the signature", e.name)
        return
    }
    error(c, e.span, "'%s' is declared more than once in this %s", e.name, where_)
}

@(private = "file")
is_signature_decl :: proc(e: ^Entity) -> bool {
    if e == nil || e.decl == nil || e.index >= len(e.decl.values) {
        return false
    }
    d, is_dir := e.decl.values[e.index].derived.(^ast.Directive)
    return is_dir && d.name == "signature"
}

@(private)
extract_string_lit :: proc(c: ^Checker, n: ^ast.Node, what: string) -> (string, bool) {
    if n == nil {
        return "", false
    }
    lit, is_lit := n.derived.(^ast.Basic_Lit)
    if !is_lit || (lit.kind != .String && lit.kind != .Raw_String) {
        if _, is_bad_node := n.derived.(^ast.Bad); !is_bad_node {
            error(c, n.span, "%s expects a string literal", what)
        }
        return "", false
    }
    if lit.kind == .Raw_String {
        return lit.text, true
    }
    val, ok := unquote_string(lit.text)
    if !ok {
        error(c, n.span, "invalid escape sequence in the string")
        return "", false
    }
    return val, true
}

@(private)
handle_load :: proc(c: ^Checker, d: ^ast.Directive, mod: ^Module, queue: ^[dynamic]Pending_File) {
    rel_path, ok := extract_string_lit(c, d.operand, "#load")
    if !ok {
        return
    }
    if rel_path == "" {
        error(c, d.operand.span, "#load path cannot be empty")
        return
    }

    target_path := rel_path
    is_abs      := os.is_path_separator(rel_path[0]) || (len(rel_path) >= 2 && rel_path[1] == ':')
    if !is_abs {
        cur_dir, _ := os.split_path(c.file.path)
        if cur_dir != "" {
            if joined, jerr := os.join_path({cur_dir, rel_path}, context.temp_allocator); jerr == nil {
                target_path = joined
            }
        }
    }

    canon := canonical_path(target_path)
    if mod.loaded_files[canon] {
        return
    }

    loaded, _, load_err := load_source_cached(c, target_path)
    if load_err != nil {
        error(c, d.span, "cannot load '%s'", rel_path)
        return
    }
    mod.loaded_files[canon] = true
    append(queue, Pending_File{file = loaded, is_entry = false})
}

// Extracts and validates #module_parameters(...) from a module's entry file.
@(private)
extract_module_schema :: proc(c: ^Checker, entry_file: ^source.Source_File, root: ^ast.File) -> Module_Schema {
    saved := c.ctx
    defer c.ctx = saved

    c.file = entry_file
    c.file_scope = c.universe
    c.scope = c.universe
    c.module = nil
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0

    // Pre-check top-level enum declarations so #module_parameters can use them as parameter types.
    schema_scope := new_scope(c.universe)
    schema_enums := make([dynamic]Schema_Enum)
    for stmt in root.stmts {
        decl, is_decl := stmt.derived.(^ast.Decl)
        if !is_decl || !decl.is_constant || len(decl.names) != 1 || decl.type != nil || len(decl.values) != 1 {
            continue
        }
        enum_node, is_enum := decl.values[0].derived.(^ast.Enum_Type)
        if !is_enum {
            continue
        }
        ident, is_ident := decl.names[0].derived.(^ast.Ident)
        if !is_ident {
            continue
        }
        name := ident.name
        if name in schema_scope.entities {
            continue
        }
        trial := begin_trial(c, nil)
        t     := check_enum_type(c, enum_node, name)
        ok, _ := end_trial(c, trial)
        if !ok || c.yielded || t.kind != .Enum {
            c.yielded = false
            continue
        }
        e := new(Entity)
        e.kind = .Type
        e.name = name
        e.type = t
        e.state = .Resolved
        e.file = entry_file
        e.span = decl.names[0].span
        schema_scope.entities[name] = e
        append(&schema_enums, Schema_Enum{name = name, type = t})
    }

    c.scope = schema_scope
    params    := make([dynamic]Module_Param)
    found_dir := false

    for stmt in root.stmts {
        d, is_dir := stmt.derived.(^ast.Directive)
        if !is_dir || d.name != "module_parameters" {
            continue
        }
        if found_dir {
            error(c, d.span, "#module_parameters can only appear once per module")
            continue
        }
        found_dir = true
        check_param_fields(c, entry_file, d.params, &params)
    }

    return Module_Schema{
        params       = params[:],
        entry_file   = entry_file,
        schema_enums = schema_enums[:],
    }
}

// Checks the constant parameters of #module_parameters, #interface or #implements and appends them to params.
// Call it with c.file set to file and c.scope set to the universe.
@(private)
check_param_fields :: proc(c: ^Checker, file: ^source.Source_File, fields: []^ast.Field, params: ^[dynamic]Module_Param, pi := Param_Interfaces{}) {
    for f in fields {
        if f.is_poly || f.is_using {
            not_supported(c, f, "this kind of module parameter")
            continue
        }
        if f.name == nil {
            continue
        }
        dup := false
        for prev in params {
            if prev.name == f.name.name {
                error(c, f.name.span, "the module parameter '%s' is declared more than once", f.name.name)
                dup = true
                break
            }
        }
        if dup {
            continue
        }

        mp := Module_Param{
            name = f.name.name,
            span = f.name.span,
            file = file,
            type = types.t_invalid,
        }

        if iface, is_iface := param_interface(c, f.type, pi); is_iface {
            if f.default_value != nil {
                error(c, f.default_value.span, "the interface parameter '%s' cannot have a default value; every import passes an instance", f.name.name)
            } else if iface != nil {
                mp.type = types.t_void
                mp.iface = iface
            }
            append(params, mp)
            continue
        }
        if f.type == nil {
            // P := default
            if f.default_value == nil {
                error(c, f.span, "module parameter '%s' needs a type or a default value", f.name.name)
                append(params, mp)
                continue
            }
            op := check_expr(c, f.default_value, nil)
            if op.mode == .Invalid {
                append(params, mp)
                continue
            }
            if op.mode != .Const {
                error(c, f.default_value.span, "the default value of a module parameter must be a constant")
                append(params, mp)
                continue
            }
            if op.type.kind == .Untyped_Null {
                error(c, f.default_value.span, "module parameter '%s' cannot default to null", f.name.name)
                append(params, mp)
                continue
            }
            finalize(c, &op, f.default_value)
            if !is_const_param_type(op.type) {
                error(c, f.default_value.span, "module parameter '%s' of type %s is not supported yet", f.name.name, type_name(op.type))
                append(params, mp)
                continue
            }
            mp.type = op.type
            mp.has_default = true
            mp.default_val = op.value
        } else {
            pt := check_type(c, f.type)
            if pt.kind != .Invalid && !is_const_param_type(pt) {
                error(c, f.type.span, "module parameter '%s' of type %s is not supported yet", f.name.name, type_name(pt))
                pt = types.t_invalid
            }
            mp.type = pt
            if f.default_value != nil {
                op := check_expr(c, f.default_value, pt)
                if op.mode != .Invalid {
                    if op.mode != .Const {
                        error(c, f.default_value.span, "the default value of a module parameter must be a constant")
                    } else if pt.kind != .Invalid && convert(c, &op, pt, f.default_value) {
                        mp.has_default = true
                        mp.default_val = op.value
                    }
                }
            }
        }
        append(params, mp)
    }
}

@(private)
is_const_param_type :: proc(t: ^types.Type) -> bool {
    #partial switch t.kind {
    case .Int, .Float, .Bool, .String, .Enum:
        return true
    }
    return false
}

// Resolves #import "X" or #import "X"(P = v) and returns the module instance.
@(private)
resolve_import :: proc(c: ^Checker, d: ^ast.Directive) -> ^Module {
    mod_name, ok := extract_string_lit(c, d.operand, "#import")
    if !ok {
        return nil
    }
    if mod_name == "" {
        error(c, d.operand.span, "#import module name cannot be empty")
        return nil
    }

    entry_path, is_iface, found := find_import_entry(c, mod_name)
    if !found {
        if m := prelude_module(c, mod_name); m != nil {
            return m
        }
    }
    if !found {
        error(c, d.span, "cannot find module '%s'", mod_name)
        return nil
    }
    if is_iface {
        return resolve_interface_import(c, d, mod_name, entry_path)
    }

    entry_file, canon, load_err := load_source_cached(c, entry_path)
    if load_err != nil {
        error(c, d.span, "cannot read module '%s'", mod_name)
        return nil
    }

    // Look up or extract the module's parameter schema.
    schema, has_schema := c.module_schemas[canon]
    first_root: ^ast.File
    if !has_schema {
        saved_diags := c.diags
        c.diags = c.out_diags
        first_root = parse_file_timed(c, entry_file)
        schema = extract_module_schema(c, entry_file, first_root)
        c.diags = saved_diags
        c.module_schemas[canon] = schema
    }

    // Evaluate and match import arguments in the caller's scope.
    param_values, param_mods, args_ok := check_import_args(c, d, mod_name, schema)
    if c.yielded || !args_ok {
        return nil
    }

    // Deduplicate identical module instances unless #distinct is specified.
    key := import_key(c, instance_key(canon, schema.params, param_values, param_mods))
    if cached, exists := cached_import(c, d, key); exists {
        return cached
    }

    if c.import_depth >= MAX_IMPORT_DEPTH {
        error(c, d.span, "module import depth limit exceeded while importing '%s'", mod_name)
        return nil
    }

    mod := new_module(c, mod_name, canon, is_root = false)
    mod.check_only = importer_check_only(c)
    mod.implicit = importer_implicit(c)
    mod.schema_enums = schema.schema_enums
    cache_import(c, d, key, mod)

    c.import_depth += 1
    defer c.import_depth -= 1

    // Reuse first_root if this is the first instance of this module; otherwise parse fresh AST nodes.
    // Module loading is cached permanently, so its diagnostics go directly to out_diags.
    {
        saved_diags := c.diags
        c.diags = c.out_diags
        defer c.diags = saved_diags
        load_module(c, mod, entry_file, first_root, schema, param_values, param_mods)
    }
    return mod
}

// The Check_Only of the module that imports: a module that only check-only code imports is
// check-only too.
@(private)
importer_check_only :: proc(c: ^Checker) -> ^Check_Only {
    return c.module != nil ? c.module.check_only : nil
}

// The module of an earlier import with the instance key, or of this #distinct import. Check-only
// code also uses the check-only modules.
@(private)
cached_import :: proc(c: ^Checker, d: ^ast.Directive, key: string) -> (^Module, bool) {
    if d.flag {
        cached, exists := c.distinct_imports[d]
        return cached, exists
    }
    if cached, exists := c.module_cache[key]; exists {
        return cached, true
    }
    if importer_check_only(c) != nil {
        cached, exists := c.check_only_cache[key]
        return cached, exists
    }
    return nil, false
}

@(private)
cache_import :: proc(c: ^Checker, d: ^ast.Directive, key: string, mod: ^Module) {
    if d.flag {
        c.distinct_imports[d] = mod
    } else if mod.check_only != nil {
        c.check_only_cache[key] = mod
    } else {
        c.module_cache[key] = mod
    }
}

@(private)
check_import_args :: proc(c: ^Checker, d: ^ast.Directive, mod_name: string, schema: Module_Schema) -> ([]Value, []^Module, bool) {
    nparams  := len(schema.params)
    values   := make([]Value, nparams)
    mods     := make([]^Module, nparams)
    assigned := make([]bool, nparams, context.temp_allocator)
    all_ok   := true

    seen_named := false
    pos_idx    := 0

    for arg in d.args {
        if fv, is_named := arg.derived.(^ast.Field_Value); is_named {
            seen_named = true
            arg_ident, is_ident := fv.name.derived.(^ast.Ident)
            if !is_ident {
                error(c, fv.name.span, "expected a module parameter name")
                check_expr(c, fv.value, nil)
                all_ok = false
                continue
            }
            idx := -1
            for p, i in schema.params {
                if p.name == arg_ident.name {
                    idx = i
                    break
                }
            }
            if idx < 0 {
                error(c, arg_ident.span, "module '%s' has no parameter '%s'", mod_name, arg_ident.name)
                check_expr(c, fv.value, nil)
                all_ok = false
                continue
            }
            if assigned[idx] {
                error(c, arg_ident.span, "module parameter '%s' is given more than once", arg_ident.name)
                check_expr(c, fv.value, nil)
                all_ok = false
                continue
            }
            val, mod, vok := check_module_arg_value(c, fv.value, schema.params[idx])
            if c.yielded {
                return nil, nil, false
            }
            assigned[idx] = true
            if vok {
                values[idx] = val
                mods[idx] = mod
            } else {
                all_ok = false
            }
            continue
        }

        if _, is_spread := arg.derived.(^ast.Spread); is_spread {
            not_supported(c, arg, "a spread argument")
            all_ok = false
            continue
        }

        if seen_named {
            error(c, arg.span, "a positional argument cannot follow a named argument")
            check_expr(c, arg, nil)
            all_ok = false
            continue
        }
        if pos_idx >= nparams {
            if nparams == 0 {
                error(c, arg.span, "module '%s' takes no parameters", mod_name)
            } else {
                error(c, arg.span, "too many arguments for module '%s': expected at most %d, found %d", mod_name, nparams, len(d.args))
            }
            check_expr(c, arg, nil)
            all_ok = false
            continue
        }
        val, mod, vok := check_module_arg_value(c, arg, schema.params[pos_idx])
        if c.yielded {
            return nil, nil, false
        }
        assigned[pos_idx] = true
        if vok {
            values[pos_idx] = val
            mods[pos_idx] = mod
        } else {
            all_ok = false
        }
        pos_idx += 1
    }

    for p, i in schema.params {
        if !assigned[i] {
            if p.has_default {
                values[i] = p.default_val
            } else if p.type.kind == .Invalid {
                all_ok = false // the declaration of the parameter has an error
            } else {
                error(c, d.span, "missing required module parameter '%s'", p.name)
                all_ok = false
            }
        }
    }

    return values, mods, all_ok
}

@(private)
check_module_arg_value :: proc(c: ^Checker, node: ^ast.Node, param: Module_Param) -> (Value, ^Module, bool) {
    if param.iface != nil {
        return check_instance_arg(c, node, param)
    }
    if param.type.kind == .Invalid {
        check_expr(c, node, nil)
        return nil, nil, false
    }
    op := check_expr(c, node, param.type)
    if c.yielded {
        return nil, nil, false
    }
    switch op.mode {
    case .Invalid:
        return nil, nil, false
    case .Type:
        not_supported(c, node, "a type module parameter")
        return nil, nil, false
    case .Module:
        not_supported(c, node, "a module parameter of module type")
        return nil, nil, false
    case .Const:
        if param.type.kind == .Invalid {
            return nil, nil, false
        }
        if !convert(c, &op, param.type, node) {
            return nil, nil, false
        }
        return op.value, nil, true
    case .Value, .Var, .No_Value, .Builtin, .Poly_Struct, .Poly_Proc, .Overloaded, .Library, .Interface:
    }
    error(c, node.span, "a module parameter argument must be a constant")
    return nil, nil, false
}

// The argument of an interface-typed parameter: an instance of its interface.
@(private = "file")
check_instance_arg :: proc(c: ^Checker, node: ^ast.Node, param: Module_Param) -> (Value, ^Module, bool) {
    op := check_expr(c, node, nil)
    if c.yielded || op.mode == .Invalid {
        return nil, nil, false
    }
    if op.mode != .Module {
        error(c, node.span, "the parameter '%s' needs an instance of the interface '%s', such as '#import \"%s\"(impl = \"Name\")'", param.name, param.iface.name, param.iface.name)
        return nil, nil, false
    }
    if op.mod.iface == nil {
        error(c, node.span, "the parameter '%s' needs an instance of the interface '%s'; '%s' is a module, not an interface instance", param.name, param.iface.name, op.mod.name)
        return nil, nil, false
    }
    if op.mod.iface != param.iface {
        error(c, node.span, "the parameter '%s' needs an instance of the interface '%s', not of '%s'", param.name, param.iface.name, op.mod.iface.name)
        return nil, nil, false
    }
    return nil, op.mod, true
}

@(private)
instance_key :: proc(canon: string, params: []Module_Param, values: []Value, mods: []^Module = nil) -> string {
    b := strings.builder_make()
    strings.write_string(&b, canon)
    strings.write_byte(&b, 0)
    for p, i in params {
        if p.iface != nil {
            // An instance argument: the identity of the instance.
            fmt.sbprintf(&b, "m:%p", mods[i])
            strings.write_byte(&b, 0)
            continue
        }
        v := values[i]
        switch x in v {
        case i128:
            fmt.sbprintf(&b, "i:%v:%s", x, p.type.name)
        case f64:
            fmt.sbprintf(&b, "f:%x:%s", transmute(u64)x, p.type.name)
        case bool:
            fmt.sbprintf(&b, "b:%d", x ? 1 : 0)
        case string:
            fmt.sbprintf(&b, "s:%d:%s", len(x), x)
        }
        strings.write_byte(&b, 0)
    }
    return strings.to_string(b)
}

@(private)
collect_add_context :: proc(c: ^Checker, d: ^ast.Directive, mod: ^Module, fscope: ^Scope) {
    decl: ^ast.Decl
    if d.operand != nil {
        decl, _ = d.operand.derived.(^ast.Decl)
    }
    if decl == nil || decl.is_constant {
        error(c, d.span, "#add_context needs a field declaration: '#add_context name: T = default;'")
        return
    }
    if c.context_queued {
        error(c, d.span, "#add_context comes after the Context type is complete")
        return
    }
    mod.has_add_context = true
    append(&c.add_contexts, Pending_Add_Context{directive = d, decl = decl, file = c.file, scope = fscope, module = mod})
}
