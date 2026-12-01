// Module discovery, file loading (#load), imports (#import) and module parameters.
package check

import "core:fmt"
import "core:os"
import "core:strings"

import "seam:compiler/ast"
import "seam:compiler/parser"
import "seam:compiler/source"
import "seam:compiler/types"

MAX_IMPORT_DEPTH :: 64

Module :: struct {
    name:         string, // module name or "" for the root program module
    entry_path:   string, // canonical path of the entry file
    is_root:      bool,
    export_scope: ^Scope, // exported declarations, module parameters and module-level bare imports
    loaded_files: map[string]bool,
}

@(private)
Module_Param :: struct {
    name:        string,
    span:        source.Span,
    file:        ^source.Source_File,
    type:        ^types.Type,
    has_default: bool,
    default_val: Value,
}

@(private)
Module_Schema :: struct {
    params:     []Module_Param,
    entry_file: ^source.Source_File,
}

@(private)
Pending_Import :: struct {
    directive:       ^ast.Directive,
    file:            ^source.Source_File,
    scope:           ^Scope,
    module:          ^Module,
    is_file_private: bool,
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
}

@(private)
canonical_path :: proc(path: string, allocator := context.allocator) -> string {
    abs := path
    if a, err := os.get_absolute_path(path, context.temp_allocator); err == nil {
        abs = a
    }
    norm, _ := strings.replace_all(abs, "\\", "/", context.temp_allocator)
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
        if exe_path, err := os.get_executable_path(context.temp_allocator); err == nil {
            exe_dir := os.dir(exe_path)
            if cand, jerr := os.join_path({exe_dir, "modules"}, context.temp_allocator); jerr == nil {
                add_dir(&paths, &seen, cand)
            }
            if cand, jerr := os.join_path({exe_dir, "..", "modules"}, context.temp_allocator); jerr == nil {
                add_dir(&paths, &seen, cand)
            }
        }
        add_dir(&paths, &seen, "modules")
    }

    return paths[:]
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
    saw_interface := false
    base          := os.base(name)
    lower         := strings.to_lower(base, context.temp_allocator)

    for dir in c.search_paths {
        // Single-file module: <dir>/<Name>.sm
        if cand, err := os.join_path({dir, fmt.tprintf("%s.sm", name)}, context.temp_allocator); err == nil && is_regular_file(cand) {
            return strings.clone(cand), false, true
        }

        // Folder module: <dir>/<Name>/module.sm, <dir>/<Name>/<name>.sm, or <dir>/<Name>/<Name>.sm
        mod_dir, derr := os.join_path({dir, name}, context.temp_allocator)
        if derr != nil || !os.is_directory(mod_dir) {
            continue
        }
        if cand, err := os.join_path({mod_dir, "module.sm"}, context.temp_allocator); err == nil && is_regular_file(cand) {
            return strings.clone(cand), false, true
        }
        if cand, err := os.join_path({mod_dir, fmt.tprintf("%s.sm", lower)}, context.temp_allocator); err == nil && is_regular_file(cand) {
            return strings.clone(cand), false, true
        }
        if base != lower {
            if cand, err := os.join_path({mod_dir, fmt.tprintf("%s.sm", base)}, context.temp_allocator); err == nil && is_regular_file(cand) {
                return strings.clone(cand), false, true
            }
        }
        // Check for an interface file (.smi) so we can give a clear message.
        if cand, err := os.join_path({mod_dir, fmt.tprintf("%s.smi", lower)}, context.temp_allocator); err == nil && is_regular_file(cand) {
            saw_interface = true
        } else if base != lower {
            if cand2, err2 := os.join_path({mod_dir, fmt.tprintf("%s.smi", base)}, context.temp_allocator); err2 == nil && is_regular_file(cand2) {
                saw_interface = true
            }
        }
    }

    if saw_interface {
        return "", true, false
    }
    return "", false, false
}

@(private)
load_source_cached :: proc(c: ^Checker, path: string) -> (file: ^source.Source_File, canon: string, err: os.Error) {
    canon = canonical_path(path)
    if existing, ok := c.source_files[canon]; ok {
        return existing, canon, nil
    }
    loaded, load_err := source.load_file(path, c.source_allocator)
    if load_err != nil {
        return nil, canon, load_err
    }
    c.source_files[canon] = loaded
    return loaded, canon, nil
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

// Loads all files of mod (entry file + transitive #loads), collects top-level declarations,
// and resolves bare #imports in mod.
@(private)
load_module :: proc(c: ^Checker, mod: ^Module, entry_file: ^source.Source_File, entry_root: ^ast.File, schema: Module_Schema, param_values: []Value) {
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
        mod.export_scope.entities[e.name] = e
    }

    queue       := make([dynamic]Pending_File, context.temp_allocator)
    entry_canon := canonical_path(entry_file.path)
    mod.loaded_files[entry_canon] = true
    append(&queue, Pending_File{file = entry_file, root = entry_root, is_entry = true})

    bare_imports := make([dynamic]Pending_Import, context.temp_allocator)
    pending_ifs  := make([dynamic]Pending_If, context.temp_allocator)

    for len(queue) > 0 || len(bare_imports) > 0 || len(pending_ifs) > 0 {
        // Parse and scan every loaded file, collecting declarations, #load, bare #import and #if.
        for len(queue) > 0 {
            item := queue[0]
            ordered_remove(&queue, 0)

            root := item.root
            if root == nil {
                root = parser.parse_file(item.file, c.diags, c.parse_allocator)
            }

            fscope := new_scope(c.universe)
            fscope.module = mod

            c.file = item.file
            c.file_scope = fscope
            c.scope = fscope
            c.module = mod
            c.proc_info = nil
            c.loop_depth = 0
            c.defer_depth = 0

            in_file_scope := false
            process_file_stmts(c, root.stmts, mod, fscope, item.is_entry, false, &in_file_scope, &queue, &bare_imports, &pending_ifs)
        }

        // Attach parameterless bare #imports before evaluating #if conditions.
        attached_any := false
        for i := 0; i < len(bare_imports); {
            if len(bare_imports[i].directive.args) == 0 {
                imp := bare_imports[i]
                ordered_remove(&bare_imports, i)
                attach_bare_import(c, imp)
                attached_any = true
            } else {
                i += 1
            }
        }
        if attached_any && len(queue) > 0 {
            continue
        }

        // Evaluate top-level #if statements whose referenced names are already in scope.
        if len(pending_ifs) > 0 {
            progress := false
            for i := 0; i < len(pending_ifs); {
                if cond_names_ready(pending_ifs[i].scope, pending_ifs[i].node.cond) {
                    pif := pending_ifs[i]
                    ordered_remove(&pending_ifs, i)
                    eval_top_level_if(c, pif, &queue, &bare_imports, &pending_ifs)
                    progress = true
                } else {
                    i += 1
                }
            }
            if progress {
                continue
            }
            // No #if made progress: attach any remaining parameterized #imports in case they provide names.
            if len(bare_imports) > 0 {
                rem := make([]Pending_Import, len(bare_imports), context.temp_allocator)
                copy(rem, bare_imports[:])
                clear(&bare_imports)
                for imp in rem {
                    attach_bare_import(c, imp)
                }
                continue
            }
            // Force-evaluate the first remaining #if to report its missing name error.
            pif := pending_ifs[0]
            ordered_remove(&pending_ifs, 0)
            eval_top_level_if(c, pif, &queue, &bare_imports, &pending_ifs)
            continue
        }

        // Attach remaining parameterized bare #imports.
        if len(bare_imports) > 0 {
            rem := make([]Pending_Import, len(bare_imports), context.temp_allocator)
            copy(rem, bare_imports[:])
            clear(&bare_imports)
            for imp in rem {
                attach_bare_import(c, imp)
            }
        }
    }
}

@(private)
process_file_stmts :: proc(c: ^Checker, stmts: []^ast.Node, mod: ^Module, fscope: ^Scope, is_entry: bool, in_static_if: bool, in_file_scope: ^bool, queue: ^[dynamic]Pending_File, bare_imports: ^[dynamic]Pending_Import, pending_ifs: ^[dynamic]Pending_If) {
    for stmt in stmts {
        #partial switch s in stmt.derived {
        case ^ast.Decl:
            declare_top_level(c, s, mod, fscope, in_file_scope^)
        case ^ast.If:
            if s.is_static {
                if _, is_switch := s.cond.derived.(^ast.Switch); is_switch {
                    not_supported(c, s, "a static switch")
                } else {
                    append(pending_ifs, Pending_If{
                        node            = s,
                        file            = c.file,
                        scope           = fscope,
                        module          = mod,
                        is_file_private = in_file_scope^,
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
            case "module_parameters":
                if in_static_if {
                    error(c, s.span, "#module_parameters cannot be inside '#if'")
                } else if !is_entry {
                    error(c, s.span, "#module_parameters is only allowed in the module's entry file")
                }
            case "load":
                handle_load(c, s, mod, queue)
            case:
                not_supported_at_file_scope(c, stmt)
            }
        case ^ast.Expr_Stmt:
            if d, is_dir := s.expr.derived.(^ast.Directive); is_dir && d.name == "import" {
                append(bare_imports, Pending_Import{
                    directive       = d,
                    file            = c.file,
                    scope           = fscope,
                    module          = mod,
                    is_file_private = in_file_scope^,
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
eval_top_level_if :: proc(c: ^Checker, pif: Pending_If, queue: ^[dynamic]Pending_File, bare_imports: ^[dynamic]Pending_Import, pending_ifs: ^[dynamic]Pending_If) {
    saved := c.ctx
    defer c.ctx = saved

    c.file = pif.file
    c.file_scope = pif.scope
    c.scope = pif.scope
    c.module = pif.module
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0

    taken, ok := check_static_cond(c, pif.node.cond)
    if !ok {
        return
    }
    c.out.static_ifs[pif.node] = taken
    branch := taken ? pif.node.body : pif.node.else_stmt
    if branch == nil {
        return
    }
    in_file_scope := pif.is_file_private
    if b, is_block := branch.derived.(^ast.Block); is_block {
        process_file_stmts(c, b.stmts, pif.module, pif.scope, false, true, &in_file_scope, queue, bare_imports, pending_ifs)
    } else {
        process_file_stmts(c, {branch}, pif.module, pif.scope, false, true, &in_file_scope, queue, bare_imports, pending_ifs)
    }
}

// True when every root identifier referenced by a #if condition is already visible in scope.
@(private)
cond_names_ready :: proc(scope: ^Scope, n: ^ast.Node) -> bool {
    if n == nil {
        return true
    }
    #partial switch v in n.derived {
    case ^ast.Ident:
        res := lookup(scope, v.name)
        return res.entity != nil || res.ambiguous
    case ^ast.Selector:
        return cond_names_ready(scope, v.expr)
    case ^ast.Paren:
        return cond_names_ready(scope, v.expr)
    case ^ast.Unary:
        return cond_names_ready(scope, v.expr)
    case ^ast.Binary:
        return cond_names_ready(scope, v.left) && cond_names_ready(scope, v.right)
    case ^ast.Cast:
        return cond_names_ready(scope, v.type) && cond_names_ready(scope, v.expr)
    case ^ast.Ifx:
        return cond_names_ready(scope, v.cond)
    case ^ast.Call:
        if !cond_names_ready(scope, v.expr) {
            return false
        }
        for arg in v.args {
            if !cond_names_ready(scope, arg) {
                return false
            }
        }
    }
    return true
}

@(private)
attach_bare_import :: proc(c: ^Checker, imp: Pending_Import) {
    saved := c.ctx
    defer c.ctx = saved

    c.file = imp.file
    c.file_scope = imp.scope
    c.scope = imp.scope
    c.module = imp.module
    c.proc_info = nil
    c.loop_depth = 0
    c.defer_depth = 0

    target := resolve_import(c, imp.directive)
    if target == nil {
        return
    }
    if imp.is_file_private {
        append(&imp.scope.imports, target)
    } else {
        append(&imp.module.export_scope.imports, target)
    }
}

@(private)
declare_top_level :: proc(c: ^Checker, d: ^ast.Decl, mod: ^Module, fscope: ^Scope, in_file_scope: bool) {
    entities := declare_decl(c, d, add = false)
    for e in entities {
        if e == nil {
            continue
        }
        e.file = c.file
        e.scope = fscope
        e.module = mod
        e.is_file_private = in_file_scope

        if e.name != "_" {
            if in_file_scope {
                if _, exists := fscope.entities[e.name]; exists {
                    error(c, e.span, "'%s' is declared more than once in this file", e.name)
                } else if existing, exp_exists := mod.export_scope.entities[e.name]; exp_exists && existing.file == c.file {
                    error(c, e.span, "'%s' is declared more than once in this file", e.name)
                } else {
                    fscope.entities[e.name] = e
                }
            } else {
                if _, exists := mod.export_scope.entities[e.name]; exists {
                    error(c, e.span, "'%s' is declared more than once in this scope", e.name)
                } else if _, priv_exists := fscope.entities[e.name]; priv_exists {
                    error(c, e.span, "'%s' is declared more than once in this file", e.name)
                } else {
                    mod.export_scope.entities[e.name] = e
                }
            }
        }
        append(&c.all_top_decls, e)
    }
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

        for f in d.params {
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
                file = entry_file,
                type = types.t_invalid,
            }

            if f.type == nil {
                // P := default
                if f.default_value == nil {
                    error(c, f.span, "module parameter '%s' needs a type or a default value", f.name.name)
                    append(&params, mp)
                    continue
                }
                op := check_expr(c, f.default_value, nil)
                if op.mode == .Invalid {
                    append(&params, mp)
                    continue
                }
                if op.mode != .Const {
                    error(c, f.default_value.span, "the default value of a module parameter must be a constant")
                    append(&params, mp)
                    continue
                }
                if op.type.kind == .Untyped_Null {
                    error(c, f.default_value.span, "module parameter '%s' cannot default to null", f.name.name)
                    append(&params, mp)
                    continue
                }
                finalize(c, &op, f.default_value)
                if !is_const_param_type(op.type) {
                    error(c, f.default_value.span, "module parameter '%s' of type %s is not supported yet", f.name.name, type_name(op.type))
                    append(&params, mp)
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
            append(&params, mp)
        }
    }

    return Module_Schema{
        params     = params[:],
        entry_file = entry_file,
    }
}

@(private)
is_const_param_type :: proc(t: ^types.Type) -> bool {
    #partial switch t.kind {
    case .Int, .Float, .Bool, .String:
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

    entry_path, is_iface, found := find_module_entry(c, mod_name)
    if !found {
        if is_iface {
            error(c, d.span, "interface module '%s' (.smi) is not supported yet", mod_name)
        } else {
            error(c, d.span, "cannot find module '%s'", mod_name)
        }
        return nil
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
        first_root = parser.parse_file(entry_file, c.diags, c.parse_allocator)
        schema = extract_module_schema(c, entry_file, first_root)
        c.module_schemas[canon] = schema
    }

    // Evaluate and match import arguments in the caller's scope.
    param_values, args_ok := check_import_args(c, d, mod_name, schema)
    if !args_ok {
        return nil
    }

    // Deduplicate identical module instances unless #distinct is specified.
    key := instance_key(canon, schema.params, param_values)
    if !d.flag {
        if cached, exists := c.module_cache[key]; exists {
            return cached
        }
    }

    if c.import_depth >= MAX_IMPORT_DEPTH {
        error(c, d.span, "module import depth limit exceeded while importing '%s'", mod_name)
        return nil
    }

    mod := new_module(c, mod_name, canon, is_root = false)
    if !d.flag {
        c.module_cache[key] = mod
    }

    c.import_depth += 1
    defer c.import_depth -= 1

    // Reuse first_root if this is the first instance of this module; otherwise parse fresh AST nodes.
    load_module(c, mod, entry_file, first_root, schema, param_values)
    return mod
}

@(private)
check_import_args :: proc(c: ^Checker, d: ^ast.Directive, mod_name: string, schema: Module_Schema) -> ([]Value, bool) {
    nparams  := len(schema.params)
    values   := make([]Value, nparams)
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
            val, vok := check_module_arg_value(c, fv.value, schema.params[idx])
            assigned[idx] = true
            if vok {
                values[idx] = val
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
        val, vok := check_module_arg_value(c, arg, schema.params[pos_idx])
        assigned[pos_idx] = true
        if vok {
            values[pos_idx] = val
        } else {
            all_ok = false
        }
        pos_idx += 1
    }

    for p, i in schema.params {
        if !assigned[i] {
            if p.has_default {
                values[i] = p.default_val
            } else {
                error(c, d.span, "missing required module parameter '%s'", p.name)
                all_ok = false
            }
        }
    }

    return values, all_ok
}

@(private)
check_module_arg_value :: proc(c: ^Checker, node: ^ast.Node, param: Module_Param) -> (Value, bool) {
    op := check_expr(c, node, param.type)
    switch op.mode {
    case .Invalid:
        return nil, false
    case .Type:
        not_supported(c, node, "a type module parameter")
        return nil, false
    case .Module:
        not_supported(c, node, "a module parameter of module type")
        return nil, false
    case .Const:
        if param.type.kind == .Invalid {
            return nil, false
        }
        if !convert(c, &op, param.type, node) {
            return nil, false
        }
        return op.value, true
    case .Value, .Var, .No_Value, .Builtin:
    }
    error(c, node.span, "a module parameter argument must be a constant")
    return nil, false
}

@(private)
instance_key :: proc(canon: string, params: []Module_Param, values: []Value) -> string {
    b := strings.builder_make()
    strings.write_string(&b, canon)
    strings.write_byte(&b, 0)
    for p, i in params {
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
