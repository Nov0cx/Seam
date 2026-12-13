// Deterministic generator of valid Seam programs for differential fuzzing.
package fuzz

import "core:fmt"
import "core:slice"
import "core:strings"

Gen_Options :: struct {
    allow_traps: bool, // allow occasional runtime traps (div-by-zero, bounds, shift, slice)
    max_procs:   int,  // 0 uses default (4)
    max_stmts:   int,  // 0 uses default (8)
}

// SplitMix64 PRNG so a seed produces the exact same program on every host and Odin version.
Rng :: struct {
    state: u64,
}

rng_init :: proc(seed: u64) -> Rng {
    return Rng{state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed}
}

rng_u64 :: proc(r: ^Rng) -> u64 {
    r.state += 0x9E37_79B9_7F4A_7C15
    z := r.state
    z = (z ~ (z >> 30)) * 0xBF58_476D_1CE4_E5B9
    z = (z ~ (z >> 27)) * 0x94D0_49BB_1331_11EB
    return z ~ (z >> 31)
}

rng_int :: proc(r: ^Rng, n: int) -> int {
    if n <= 1 {
        return 0
    }
    return int(rng_u64(r) % u64(n))
}

rng_bool :: proc(r: ^Rng, num: int, den: int) -> bool {
    return rng_int(r, den) < num
}

@(private = "file")
pick :: proc(r: ^Rng, items: []$T) -> T {
    return items[rng_int(r, len(items))]
}

@(private = "file")
Type_Kind :: enum u8 {
    S8,
    S16,
    S32,
    S64,
    U8,
    U16,
    U32,
    U64,
    F32,
    F64,
    Bool,
    String,
    Enum0,
    Struct_Small, // <= 8 bytes
    Struct_Med,   // 9..16 bytes (Seam ABI two-register split)
    Struct_Large, // > 16 bytes (Seam ABI by-ref param / hidden result ptr)
    Arr_S64,      // [4] s64
    Arr_S32,      // [4] s32
    Arr_U8,       // [4] u8
    Slice_S64,    // [] s64
    Ptr_S64,      // *s64
    Ptr_S32,      // *s32
}

@(private = "file")
Field_Info :: struct {
    name: string,
    kind: Type_Kind,
}

@(private = "file")
Struct_Info :: struct {
    name:   string,
    kind:   Type_Kind,
    fields: []Field_Info,
}

@(private = "file")
Var_Info :: struct {
    name:    string,
    kind:    Type_Kind,
    mutable: bool,
    is_ptr:  bool, // pointer to a scalar local/param
}

@(private = "file")
Proc_Modifier :: enum u8 {
    None,
    Force_Inline,
    Cold,
}

@(private = "file")
Proc_Info :: struct {
    name:     string,
    params:   []Var_Info,
    results:  []Type_Kind,
    modifier: Proc_Modifier,
}

@(private = "file")
Gen :: struct {
    rng:          Rng,
    opts:         Gen_Options,
    b:            strings.Builder,
    indent:       int,
    next_var:     int,
    structs:      [3]Struct_Info,
    globals:      [dynamic]Var_Info,
    procs:        [dynamic]Proc_Info,
    locals:       [dynamic]Var_Info,
    cur_proc_idx: int,
}

// Generates a self-contained, syntactically and type-valid Seam program from seed.
generate_program :: proc(seed: u64, opts := Gen_Options{allow_traps = true}, allocator := context.allocator) -> string {
    g := Gen{
        rng          = rng_init(seed),
        opts         = opts,
        b            = strings.builder_make(allocator),
        globals      = make([dynamic]Var_Info, context.temp_allocator),
        procs        = make([dynamic]Proc_Info, context.temp_allocator),
        locals       = make([dynamic]Var_Info, context.temp_allocator),
        cur_proc_idx = -1,
    }
    if g.opts.max_procs <= 0 {
        g.opts.max_procs = 4
    }
    if g.opts.max_stmts <= 0 {
        g.opts.max_stmts = 8
    }

    fmt.sbprintfln(&g.b, "// Generated differential fuzz program (seed=%d)", seed)
    strings.write_string(&g.b, "#import \"Core\";\n\n")

    emit_types(&g)
    emit_globals(&g)
    emit_procs(&g)
    emit_main(&g)

    return strings.to_string(g.b)
}

@(private = "file")
type_name :: proc(k: Type_Kind) -> string {
    switch k {
    case .S8:
        return "s8"
    case .S16:
        return "s16"
    case .S32:
        return "s32"
    case .S64:
        return "s64"
    case .U8:
        return "u8"
    case .U16:
        return "u16"
    case .U32:
        return "u32"
    case .U64:
        return "u64"
    case .F32:
        return "f32"
    case .F64:
        return "f64"
    case .Bool:
        return "bool"
    case .String:
        return "string"
    case .Enum0:
        return "Kind"
    case .Struct_Small:
        return "Small"
    case .Struct_Med:
        return "Med"
    case .Struct_Large:
        return "Large"
    case .Arr_S64:
        return "[4] s64"
    case .Arr_S32:
        return "[4] s32"
    case .Arr_U8:
        return "[4] u8"
    case .Slice_S64:
        return "[] s64"
    case .Ptr_S64:
        return "*s64"
    case .Ptr_S32:
        return "*s32"
    }
    return "s64"
}

@(private = "file")
is_signed_int :: proc(k: Type_Kind) -> bool {
    return k == .S8 || k == .S16 || k == .S32 || k == .S64
}

@(private = "file")
is_unsigned_int :: proc(k: Type_Kind) -> bool {
    return k == .U8 || k == .U16 || k == .U32 || k == .U64
}

@(private = "file")
is_int :: proc(k: Type_Kind) -> bool {
    return is_signed_int(k) || is_unsigned_int(k)
}

@(private = "file")
is_float :: proc(k: Type_Kind) -> bool {
    return k == .F32 || k == .F64
}

@(private = "file")
int_bits :: proc(k: Type_Kind) -> int {
    #partial switch k {
    case .S8, .U8:
        return 8
    case .S16, .U16:
        return 16
    case .S32, .U32:
        return 32
    case .S64, .U64:
        return 64
    }
    return 64
}

@(private = "file")
is_struct :: proc(k: Type_Kind) -> bool {
    return k == .Struct_Small || k == .Struct_Med || k == .Struct_Large
}

@(private = "file")
struct_info_for :: proc(g: ^Gen, k: Type_Kind) -> Struct_Info {
    #partial switch k {
    case .Struct_Small:
        return g.structs[0]
    case .Struct_Med:
        return g.structs[1]
    case .Struct_Large:
        return g.structs[2]
    }
    return g.structs[0]
}

@(private = "file")
rand_int_type :: proc(r: ^Rng) -> Type_Kind {
    return pick(r, []Type_Kind{.S8, .S16, .S32, .S64, .U8, .U16, .U32, .U64})
}

@(private = "file")
rand_scalar_type :: proc(r: ^Rng) -> Type_Kind {
    return pick(r, []Type_Kind{.S8, .S16, .S32, .S64, .U8, .U16, .U32, .U64, .F32, .F64, .Bool, .String, .Enum0})
}

@(private = "file")
rand_value_type :: proc(r: ^Rng) -> Type_Kind {
    return pick(r, []Type_Kind{
        .S8,
        .S16,
        .S32,
        .S64,
        .U8,
        .U16,
        .U32,
        .U64,
        .F32,
        .F64,
        .Bool,
        .String,
        .Enum0,
        .Struct_Small,
        .Struct_Med,
        .Struct_Large,
    })
}

@(private = "file")
write_indent :: proc(g: ^Gen) {
    for _ in 0 ..< g.indent {
        strings.write_string(&g.b, "    ")
    }
}

@(private = "file")
emit_types :: proc(g: ^Gen) {
    strings.write_string(&g.b, "Kind :: enum u8 {\n    A;\n    B;\n    C;\n    D;\n}\n\n")

    // Small struct (<= 8 bytes)
    small_variants := [?][]Field_Info{
        {{name = "A", kind = .S8}, {name = "B", kind = .U16}, {name = "C", kind = .Bool}},
        {{name = "A", kind = .S32}, {name = "B", kind = .U8}},
        {{name = "A", kind = .F32}, {name = "B", kind = .S16}, {name = "C", kind = .Enum0}},
    }
    // Med struct (9..16 bytes, exercises Seam ABI two-register splitting)
    med_variants   := [?][]Field_Info{
        {{name = "X", kind = .S64}, {name = "Y", kind = .F32}, {name = "Z", kind = .S16}},
        {{name = "X", kind = .F64}, {name = "Y", kind = .U32}, {name = "Z", kind = .Bool}},
        {{name = "X", kind = .S32}, {name = "Y", kind = .S64}},
    }
    // Large struct (> 16 bytes, exercises Seam ABI by-ref params and hidden result pointers)
    large_variants := [?][]Field_Info{
        {{name = "A", kind = .S64}, {name = "B", kind = .F64}, {name = "C", kind = .S32}, {name = "D", kind = .U64}},
        {{name = "A", kind = .U64}, {name = "B", kind = .S32}, {name = "C", kind = .F32}, {name = "D", kind = .S64}, {name = "E", kind = .U8}},
        {{name = "A", kind = .S64}, {name = "B", kind = .S64}, {name = "C", kind = .S64}, {name = "D", kind = .Enum0}},
    }

    g.structs[0] = Struct_Info{name = "Small", kind = .Struct_Small, fields = slice.clone(small_variants[rng_int(&g.rng, len(small_variants))], context.temp_allocator)}
    g.structs[1] = Struct_Info{name = "Med", kind = .Struct_Med, fields = slice.clone(med_variants[rng_int(&g.rng, len(med_variants))], context.temp_allocator)}
    g.structs[2] = Struct_Info{name = "Large", kind = .Struct_Large, fields = slice.clone(large_variants[rng_int(&g.rng, len(large_variants))], context.temp_allocator)}

    for s in g.structs {
        fmt.sbprintfln(&g.b, "%s :: struct {{", s.name)
        for f in s.fields {
            fmt.sbprintfln(&g.b, "    %s: %s;", f.name, type_name(f.kind))
        }
        strings.write_string(&g.b, "}\n\n")
    }
}

@(private = "file")
emit_globals :: proc(g: ^Gen) {
    append(&g.globals, Var_Info{name = "gAcc", kind = .S64, mutable = true})
    append(&g.globals, Var_Info{name = "gS32", kind = .S32, mutable = true})
    append(&g.globals, Var_Info{name = "gU32", kind = .U32, mutable = true})
    append(&g.globals, Var_Info{name = "gArr", kind = .Arr_S64, mutable = true})

    fmt.sbprintfln(&g.b, "gZ: s64 = 0;")
    fmt.sbprintfln(&g.b, "gAcc: s64 = %d;", rng_int(&g.rng, 19) - 9)
    fmt.sbprintfln(&g.b, "gS32: s32 = %d;", rng_int(&g.rng, 19) - 9)
    fmt.sbprintfln(&g.b, "gU32: u32 = %d;", rng_int(&g.rng, 100))
    fmt.sbprintfln(&g.b, "gArr: [4] s64 = .[%d, %d, %d, %d];\n", rng_int(&g.rng, 21) - 10, rng_int(&g.rng, 21) - 10, rng_int(&g.rng, 21) - 10, rng_int(&g.rng, 21) - 10)
}

@(private = "file")
emit_procs :: proc(g: ^Gen) {
    num_procs := 2 + rng_int(&g.rng, max(1, g.opts.max_procs - 1))
    // Pre-generate signatures so earlier procs can be called by later procs.
    for i in 0 ..< num_procs {
        pname   := fmt.tprintf("fn%d", i)
        nparams := 1 + rng_int(&g.rng, 4)
        params  := make([]Var_Info, nparams, context.temp_allocator)
        for j in 0 ..< nparams {
            pk: Type_Kind
            r := rng_int(&g.rng, 12)
            switch {
            case r < 6:
                pk = rand_scalar_type(&g.rng)
            case r == 6:
                pk = .Struct_Small
            case r == 7:
                pk = .Struct_Med
            case r == 8:
                pk = .Struct_Large
            case r == 9:
                pk = .Slice_S64
            case r == 10:
                pk = .Ptr_S64
            case:
                pk = .Ptr_S32
            }
            params[j] = Var_Info{
                name    = fmt.tprintf("p%d", j),
                kind    = pk,
                mutable = true,
                is_ptr  = pk == .Ptr_S64 || pk == .Ptr_S32,
            }
        }

        // Return count: 0, 1, 2, or 3 results (exercises multi-return ABI).
        nres_roll := rng_int(&g.rng, 10)
        nres      := 1
        if nres_roll == 0 {
            nres = 0
        } else if nres_roll >= 6 && nres_roll <= 8 {
            nres = 2
        } else if nres_roll == 9 {
            nres = 3
        }
        results := make([]Type_Kind, nres, context.temp_allocator)
        for j in 0 ..< nres {
            results[j] = rand_value_type(&g.rng)
        }

        mod      := Proc_Modifier.None
        mod_roll := rng_int(&g.rng, 10)
        if mod_roll == 0 {
            mod = .Force_Inline
        } else if mod_roll == 1 {
            mod = .Cold
        }

        append(&g.procs, Proc_Info{
            name     = pname,
            params   = params,
            results  = results,
            modifier = mod,
        })
    }

    // Emit each helper procedure body.
    for p, idx in g.procs {
        g.cur_proc_idx = idx
        clear(&g.locals)
        g.next_var = 0

        fmt.sbprintf(&g.b, "%s :: (", p.name)
        for param, j in p.params {
            if j > 0 {
                strings.write_string(&g.b, ", ")
            }
            fmt.sbprintf(&g.b, "%s: %s", param.name, type_name(param.kind))
            append(&g.locals, param)
        }
        strings.write_string(&g.b, ")")
        if len(p.results) > 0 {
            strings.write_string(&g.b, " -> ")
            for rk, j in p.results {
                if j > 0 {
                    strings.write_string(&g.b, ", ")
                }
                strings.write_string(&g.b, type_name(rk))
            }
        }
        switch p.modifier {
        case .None:
        case .Force_Inline:
            strings.write_string(&g.b, " #force_inline")
        case .Cold:
            strings.write_string(&g.b, " #cold")
        }
        strings.write_string(&g.b, " {\n")
        g.indent = 1

        // Seed local arrays so array/slice ops always have targets.
        emit_local_decl(g, .Arr_S64)
        if rng_bool(&g.rng, 1, 2) {
            emit_local_decl(g, .Arr_U8)
        }

        nstmts := 2 + rng_int(&g.rng, max(1, g.opts.max_stmts - 2))
        for _ in 0 ..< nstmts {
            emit_stmt(g, 0, false, p.results)
        }

        // Occasionally end with a #tail call to an earlier proc with matching return types
        // (not inside a #cold proc, because LLVM does not allow coldcc musttail).
        emitted_tail := false
        if p.modifier != .Cold && rng_bool(&g.rng, 1, 3) {
            for prev_idx := idx - 1; prev_idx >= 0; prev_idx -= 1 {
                prev := g.procs[prev_idx]
                if prev.modifier == .None && same_results(prev.results, p.results) && same_params(prev.params, p.params) {
                    write_indent(g)
                    if len(p.results) > 0 {
                        strings.write_string(&g.b, "return #tail ")
                    } else {
                        strings.write_string(&g.b, "#tail ")
                    }
                    emit_call(g, prev_idx, 1)
                    strings.write_string(&g.b, ";\n")
                    emitted_tail = true
                    break
                }
            }
        }

        if !emitted_tail && len(p.results) > 0 {
            emit_return(g, p.results)
        }
        g.indent = 0
        strings.write_string(&g.b, "}\n\n")
    }
}

@(private = "file")
same_results :: proc(a, b: []Type_Kind) -> bool {
    if len(a) != len(b) {
        return false
    }
    for i in 0 ..< len(a) {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

@(private = "file")
same_params :: proc(a, b: []Var_Info) -> bool {
    if len(a) != len(b) {
        return false
    }
    for i in 0 ..< len(a) {
        if a[i].kind != b[i].kind || a[i].is_ptr != b[i].is_ptr {
            return false
        }
    }
    return true
}

@(private = "file")
emit_main :: proc(g: ^Gen) {
    g.cur_proc_idx = len(g.procs)
    clear(&g.locals)
    g.next_var = 0

    strings.write_string(&g.b, "main :: () {\n")
    g.indent = 1

    // Local variables covering arrays, structs, scalars, and pointer targets.
    emit_local_decl(g, .S64)
    emit_local_decl(g, .S32)
    emit_local_decl(g, .Arr_S64)
    emit_local_decl(g, .Arr_S32)
    emit_local_decl(g, .Arr_U8)
    emit_local_decl(g, .Struct_Small)
    emit_local_decl(g, .Struct_Med)
    emit_local_decl(g, .Struct_Large)

    // Call every helper procedure at least once and print its results.
    for p, idx in g.procs {
        write_indent(g)
        if len(p.results) == 0 {
            emit_call(g, idx, 1)
            strings.write_string(&g.b, ";\n")
        } else {
            res_names := make([]string, len(p.results), context.temp_allocator)
            for j in 0 ..< len(p.results) {
                vname := fmt.tprintf("r%d_%d", idx, j)
                res_names[j] = vname
                if j > 0 {
                    strings.write_string(&g.b, ", ")
                }
                strings.write_string(&g.b, vname)
            }
            strings.write_string(&g.b, " := ")
            emit_call(g, idx, 1)
            strings.write_string(&g.b, ";\n")
            for rk, j in p.results {
                append(&g.locals, Var_Info{name = res_names[j], kind = rk, mutable = true})
                emit_print_value(g, res_names[j], rk)
            }
        }
    }

    // Exercise an indirect procedure call through a procedure variable.
    for p in g.procs {
        if p.modifier == .None {
            write_indent(g)
            strings.write_string(&g.b, "fp: (")
            for param, j in p.params {
                if j > 0 {
                    strings.write_string(&g.b, ", ")
                }
                fmt.sbprintf(&g.b, "%s: %s", param.name, type_name(param.kind))
            }
            strings.write_string(&g.b, ")")
            if len(p.results) > 0 {
                strings.write_string(&g.b, " -> ")
                for rk, j in p.results {
                    if j > 0 {
                        strings.write_string(&g.b, ", ")
                    }
                    strings.write_string(&g.b, type_name(rk))
                }
            }
            fmt.sbprintfln(&g.b, " = %s;", p.name)
            write_indent(g)
            if len(p.results) == 0 {
                emit_call_by_name(g, "fp", p.params, 1)
                strings.write_string(&g.b, ";\n")
            } else {
                for j in 0 ..< len(p.results) {
                    if j > 0 {
                        strings.write_string(&g.b, ", ")
                    }
                    fmt.sbprintf(&g.b, "ir%d", j)
                }
                strings.write_string(&g.b, " := ")
                emit_call_by_name(g, "fp", p.params, 1)
                strings.write_string(&g.b, ";\n")
                for rk, j in p.results {
                    emit_print_value(g, fmt.tprintf("ir%d", j), rk)
                }
            }
            break
        }
    }

    // Additional random statements in main.
    nstmts := 3 + rng_int(&g.rng, g.opts.max_stmts)
    for _ in 0 ..< nstmts {
        emit_stmt(g, 0, false, nil)
    }

    // Final observable state dump.
    write_indent(g)
    strings.write_string(&g.b, "print(\"END % % % [% % % %]\\n\", gAcc, gS32, gU32, gArr[0], gArr[1], gArr[2], gArr[3]);\n")

    g.indent = 0
    strings.write_string(&g.b, "}\n")
}

@(private = "file")
emit_local_decl :: proc(g: ^Gen, k: Type_Kind) {
    vname := fmt.tprintf("v%d", g.next_var)
    g.next_var += 1
    write_indent(g)
    if rng_bool(&g.rng, 1, 5) {
        // Zero-initialized declaration.
        fmt.sbprintfln(&g.b, "%s: %s;", vname, type_name(k))
    } else {
        fmt.sbprintf(&g.b, "%s: %s = ", vname, type_name(k))
        emit_expr(g, k, 2)
        strings.write_string(&g.b, ";\n")
    }
    append(&g.locals, Var_Info{name = vname, kind = k, mutable = true})
}

@(private = "file")
emit_print_value :: proc(g: ^Gen, expr: string, k: Type_Kind) {
    if is_struct(k) {
        si := struct_info_for(g, k)
        write_indent(g)
        fmt.sbprintf(&g.b, "print(\"%s(", si.name)
        for _, i in si.fields {
            if i > 0 {
                strings.write_string(&g.b, ",")
            }
            strings.write_string(&g.b, "%")
        }
        strings.write_string(&g.b, ")\\n\"")
        for f in si.fields {
            fmt.sbprintf(&g.b, ", %s.%s", expr, f.name)
        }
        strings.write_string(&g.b, ");\n")
        return
    }
    write_indent(g)
    fmt.sbprintfln(&g.b, "print(\"%%\\n\", %s);", expr)
}

@(private = "file")
emit_return :: proc(g: ^Gen, results: []Type_Kind) {
    write_indent(g)
    strings.write_string(&g.b, "return")
    if len(results) > 0 {
        strings.write_string(&g.b, " ")
        for rk, j in results {
            if j > 0 {
                strings.write_string(&g.b, ", ")
            }
            emit_expr(g, rk, 2)
        }
    }
    strings.write_string(&g.b, ";\n")
}

@(private = "file")
emit_stmt :: proc(g: ^Gen, depth: int, in_loop: bool, ret_types: []Type_Kind) {
    max_depth := 2
    choice    := rng_int(&g.rng, depth >= max_depth ? 7 : 13)

    switch choice {
    case 0:
        // Declare a new local variable.
        k := rand_value_type(&g.rng)
        emit_local_decl(g, k)
    case 1, 2:
        // Assign or op-assign to a local, global, struct field, array element, or pointer deref.
        emit_assignment(g)
    case 3:
        // Update global accumulator.
        write_indent(g)
        strings.write_string(&g.b, "gAcc += ")
        emit_expr(g, .S64, 2)
        strings.write_string(&g.b, ";\n")
    case 4:
        // Pointer local + mutation through pointer.
        target, found := find_mutable_var(g, rng_bool(&g.rng, 1, 2) ? .S64 : .S32)
        if found {
            pname := fmt.tprintf("ptr%d", g.next_var)
            g.next_var += 1
            write_indent(g)
            fmt.sbprintfln(&g.b, "%s := *%s;", pname, target.name)
            write_indent(g)
            fmt.sbprintf(&g.b, "%s.* = ", pname)
            emit_expr(g, target.kind, 1)
            strings.write_string(&g.b, ";\n")
        } else {
            emit_assignment(g)
        }
    case 5:
        // Defer statement (tests LIFO ordering, scope exit, loop break/continue, return-before-defer).
        write_indent(g)
        tag := rng_int(&g.rng, 100)
        if rng_bool(&g.rng, 1, 2) {
            fmt.sbprintfln(&g.b, "defer gAcc += %d;", rng_int(&g.rng, 11) - 5)
        } else {
            fmt.sbprintfln(&g.b, "defer print(\"d%d;\\n\");", tag)
        }
    case 6:
        // Print a random expression.
        k := rand_scalar_type(&g.rng)
        write_indent(g)
        strings.write_string(&g.b, "print(\"%\\n\", ")
        emit_expr(g, k, 2)
        strings.write_string(&g.b, ");\n")
    case 7:
        // If / else statement (with occasional #likely / #unlikely).
        saved_len := len(g.locals)
        write_indent(g)
        strings.write_string(&g.b, "if ")
        hint := rng_int(&g.rng, 5)
        if hint == 0 {
            strings.write_string(&g.b, "#likely ")
        } else if hint == 1 {
            strings.write_string(&g.b, "#unlikely ")
        }
        emit_expr(g, .Bool, 2)
        strings.write_string(&g.b, " {\n")
        g.indent += 1
        n1 := 1 + rng_int(&g.rng, 2)
        for _ in 0 ..< n1 {
            emit_stmt(g, depth + 1, in_loop, ret_types)
        }
        if in_loop && rng_bool(&g.rng, 1, 4) {
            write_indent(g)
            strings.write_string(&g.b, rng_bool(&g.rng, 1, 2) ? "break;\n" : "continue;\n")
        } else if len(ret_types) > 0 && rng_bool(&g.rng, 1, 5) {
            emit_return(g, ret_types)
        }
        g.indent -= 1
        resize(&g.locals, saved_len)
        if rng_bool(&g.rng, 2, 3) {
            write_indent(g)
            strings.write_string(&g.b, "} else {\n")
            g.indent += 1
            n2 := 1 + rng_int(&g.rng, 2)
            for _ in 0 ..< n2 {
                emit_stmt(g, depth + 1, in_loop, ret_types)
            }
            g.indent -= 1
            resize(&g.locals, saved_len)
        }
        write_indent(g)
        strings.write_string(&g.b, "}\n")
    case 8:
        // Switch statement (integer or #complete enum).
        emit_switch_stmt(g, depth, in_loop, ret_types)
    case 9, 10:
        // Bounded for loop (range ..<, inclusive ..=, reverse < ..=, pointer array, or fuel while).
        emit_for_stmt(g, depth, ret_types)
    case 11:
        // Slice operation on a local or global [4] s64 array.
        emit_slice_stmt(g)
    case 12:
        // Call an earlier helper procedure if available.
        if g.cur_proc_idx > 0 {
            callee_idx := rng_int(&g.rng, g.cur_proc_idx)
            callee     := g.procs[callee_idx]
            write_indent(g)
            if len(callee.results) == 0 {
                emit_call(g, callee_idx, 1)
                strings.write_string(&g.b, ";\n")
            } else {
                new_names := make([]string, len(callee.results), context.temp_allocator)
                for j in 0 ..< len(callee.results) {
                    vname := fmt.tprintf("v%d", g.next_var)
                    g.next_var += 1
                    new_names[j] = vname
                    if j > 0 {
                        strings.write_string(&g.b, ", ")
                    }
                    strings.write_string(&g.b, vname)
                }
                strings.write_string(&g.b, " := ")
                emit_call(g, callee_idx, 1)
                strings.write_string(&g.b, ";\n")
                for j in 0 ..< len(callee.results) {
                    append(&g.locals, Var_Info{name = new_names[j], kind = callee.results[j], mutable = true})
                }
            }
        } else {
            emit_assignment(g)
        }
    }
}

@(private = "file")
emit_switch_stmt :: proc(g: ^Gen, depth: int, in_loop: bool, ret_types: []Type_Kind) {
    saved_len := len(g.locals)
    if rng_bool(&g.rng, 1, 2) {
        // #complete enum switch.
        write_indent(g)
        strings.write_string(&g.b, "if #complete ")
        emit_expr(g, .Enum0, 1)
        strings.write_string(&g.b, " == {\n")
        g.indent += 1
        for variant in ([4]string{".A", ".B", ".C", ".D"}) {
            write_indent(g)
            fmt.sbprintfln(&g.b, "case %s;", variant)
            g.indent += 1
            emit_stmt(g, depth + 1, in_loop, ret_types)
            g.indent -= 1
            resize(&g.locals, saved_len)
        }
        g.indent -= 1
        write_indent(g)
        strings.write_string(&g.b, "}\n")
    } else {
        // Integer switch with multi-value case and default.
        write_indent(g)
        strings.write_string(&g.b, "if (")
        emit_expr(g, .S32, 1)
        strings.write_string(&g.b, " & 3) == {\n")
        g.indent += 1
        write_indent(g)
        strings.write_string(&g.b, "case 0;\n")
        g.indent += 1
        emit_stmt(g, depth + 1, in_loop, ret_types)
        g.indent -= 1
        resize(&g.locals, saved_len)

        write_indent(g)
        strings.write_string(&g.b, "case 1, 2;\n")
        g.indent += 1
        emit_stmt(g, depth + 1, in_loop, ret_types)
        g.indent -= 1
        resize(&g.locals, saved_len)

        write_indent(g)
        strings.write_string(&g.b, "case;\n")
        g.indent += 1
        emit_stmt(g, depth + 1, in_loop, ret_types)
        g.indent -= 1
        resize(&g.locals, saved_len)

        g.indent -= 1
        write_indent(g)
        strings.write_string(&g.b, "}\n")
    }
}

@(private = "file")
emit_for_stmt :: proc(g: ^Gen, depth: int, ret_types: []Type_Kind) {
    saved_len := len(g.locals)
    form      := rng_int(&g.rng, 5)
    iter_name := fmt.tprintf("i%d", g.next_var)
    g.next_var += 1

    switch form {
    case 0:
        // Exclusive range 0..<N
        n := 1 + rng_int(&g.rng, 5)
        write_indent(g)
        fmt.sbprintfln(&g.b, "for %s: 0..<%d {{", iter_name, n)
        append(&g.locals, Var_Info{name = iter_name, kind = .S64, mutable = false})
    case 1:
        // Inclusive u8 range near type max (252..=255) to test wrap-safe inclusive loops.
        lo := 252 + rng_int(&g.rng, 4)
        write_indent(g)
        fmt.sbprintfln(&g.b, "for %s: cast(u8) %d..=cast(u8) 255 {{", iter_name, lo)
        append(&g.locals, Var_Info{name = iter_name, kind = .U8, mutable = false})
    case 2:
        // Reverse inclusive u8 range ending at 0.
        hi := 1 + rng_int(&g.rng, 4)
        write_indent(g)
        fmt.sbprintfln(&g.b, "for < %s: cast(u8) 0..=cast(u8) %d {{", iter_name, hi)
        append(&g.locals, Var_Info{name = iter_name, kind = .U8, mutable = false})
    case 3:
        // Pointer iteration over a [4] s64 array.
        arr, found := find_mutable_var(g, .Arr_S64)
        arr_name   := found ? arr.name : "gArr"
        write_indent(g)
        fmt.sbprintfln(&g.b, "for * %s: %s {{", iter_name, arr_name)
        append(&g.locals, Var_Info{name = iter_name, kind = .Ptr_S64, mutable = false, is_ptr = true})
    case 4:
        // While-style loop with guaranteed small fuel counter.
        fuel_name := fmt.tprintf("f%d", g.next_var)
        g.next_var += 1
        write_indent(g)
        fmt.sbprintfln(&g.b, "%s: s32 = %d;", fuel_name, 1 + rng_int(&g.rng, 5))
        write_indent(g)
        fmt.sbprintfln(&g.b, "for %s > 0 {{", fuel_name)
        g.indent += 1
        write_indent(g)
        fmt.sbprintfln(&g.b, "%s -= 1;", fuel_name)
        g.indent -= 1
    }

    g.indent += 1
    body_stmts := 1 + rng_int(&g.rng, 2)
    for _ in 0 ..< body_stmts {
        emit_stmt(g, depth + 1, true, ret_types)
    }
    g.indent -= 1
    resize(&g.locals, saved_len)
    write_indent(g)
    strings.write_string(&g.b, "}\n")
}

@(private = "file")
emit_slice_stmt :: proc(g: ^Gen) {
    arr, found := find_mutable_var(g, .Arr_S64)
    arr_name   := found ? arr.name : "gArr"
    sname      := fmt.tprintf("sl%d", g.next_var)
    g.next_var += 1

    write_indent(g)
    if g.opts.allow_traps && rng_bool(&g.rng, 1, 25) {
        // Occasionally generate runtime slice bounds that may trap (tests slice-bounds trap equivalence).
        lo_var := fmt.tprintf("lo%d", g.next_var)
        hi_var := fmt.tprintf("hi%d", g.next_var + 1)
        g.next_var += 2
        fmt.sbprintfln(&g.b, "%s: s64 = %d; %s: s64 = %d;", lo_var, rng_int(&g.rng, 6) - 1, hi_var, rng_int(&g.rng, 7) - 1)
        write_indent(g)
        op := rng_bool(&g.rng, 1, 2) ? "..<" : "..="
        fmt.sbprintfln(&g.b, "%s := %s[%s%s%s];", sname, arr_name, lo_var, op, hi_var)
    } else {
        lo := rng_int(&g.rng, 3)
        hi := lo + 1 + rng_int(&g.rng, 4 - lo)
        fmt.sbprintfln(&g.b, "%s := %s[%d..<%d];", sname, arr_name, lo, hi)
    }
    write_indent(g)
    fmt.sbprintfln(&g.b, "gAcc += %s.Count;", sname)
    write_indent(g)
    fmt.sbprintfln(&g.b, "if %s.Count > 0  gAcc += %s[0];", sname, sname)
}

@(private = "file")
emit_assignment :: proc(g: ^Gen) {
    // Collect mutable targets (locals + globals).
    candidates := make([dynamic]Var_Info, context.temp_allocator)
    for v in g.locals {
        if v.mutable || v.is_ptr {
            append(&candidates, v)
        }
    }
    for v in g.globals {
        append(&candidates, v)
    }
    if len(candidates) == 0 {
        return
    }
    v := candidates[rng_int(&g.rng, len(candidates))]

    // Pointer deref write.
    if v.kind == .Ptr_S64 || v.kind == .Ptr_S32 {
        elem_k := v.kind == .Ptr_S64 ? Type_Kind.S64 : Type_Kind.S32
        write_indent(g)
        fmt.sbprintf(&g.b, "%s.* = ", v.name)
        emit_expr(g, elem_k, 1)
        strings.write_string(&g.b, ";\n")
        return
    }

    // Slice element write (guarded by Count > 0).
    if v.kind == .Slice_S64 {
        write_indent(g)
        fmt.sbprintf(&g.b, "if %s.Count > 0  %s[0] = ", v.name, v.name)
        emit_expr(g, .S64, 1)
        strings.write_string(&g.b, ";\n")
        return
    }

    // Array element write.
    if v.kind == .Arr_S64 || v.kind == .Arr_S32 || v.kind == .Arr_U8 {
        elem_k := Type_Kind.S64
        if v.kind == .Arr_S32 {
            elem_k = .S32
        } else if v.kind == .Arr_U8 {
            elem_k = .U8
        }
        write_indent(g)
        fmt.sbprintf(&g.b, "%s[", v.name)
        emit_index_expr(g, 4)
        strings.write_string(&g.b, "] = ")
        emit_expr(g, elem_k, 1)
        strings.write_string(&g.b, ";\n")
        return
    }

    // Struct field write or whole-struct write.
    if is_struct(v.kind) && rng_bool(&g.rng, 2, 3) {
        si := struct_info_for(g, v.kind)
        f  := si.fields[rng_int(&g.rng, len(si.fields))]
        write_indent(g)
        fmt.sbprintf(&g.b, "%s.%s = ", v.name, f.name)
        emit_expr(g, f.kind, 1)
        strings.write_string(&g.b, ";\n")
        return
    }

    // Scalar or whole-struct assignment, with compound ops for integers.
    write_indent(g)
    if is_int(v.kind) && rng_bool(&g.rng, 1, 2) {
        op := pick(&g.rng, []string{"+=", "-=", "*=", "&=", "|=", "^="})
        fmt.sbprintf(&g.b, "%s %s ", v.name, op)
    } else {
        fmt.sbprintf(&g.b, "%s = ", v.name)
    }
    emit_expr(g, v.kind, 2)
    strings.write_string(&g.b, ";\n")
}

@(private = "file")
emit_index_expr :: proc(g: ^Gen, bound: int) {
    if g.opts.allow_traps && rng_bool(&g.rng, 1, 35) {
        // Runtime index that may be out of bounds (negative or >= bound).
        strings.write_string(&g.b, "((gAcc & 7) - 2)")
        return
    }
    fmt.sbprintf(&g.b, "((gAcc & %d))", bound - 1)
}

@(private = "file")
emit_call :: proc(g: ^Gen, proc_idx: int, depth: int) {
    p := g.procs[proc_idx]
    emit_call_by_name(g, p.name, p.params, depth)
}

@(private = "file")
emit_call_by_name :: proc(g: ^Gen, name: string, params: []Var_Info, depth: int) {
    fmt.sbprintf(&g.b, "%s(", name)
    for param, j in params {
        if j > 0 {
            strings.write_string(&g.b, ", ")
        }
        emit_arg(g, param.kind, depth)
    }
    strings.write_string(&g.b, ")")
}

@(private = "file")
emit_arg :: proc(g: ^Gen, k: Type_Kind, depth: int) {
    if k == .Ptr_S64 {
        if v, ok := find_var_of_kind(g, .Ptr_S64); ok && rng_bool(&g.rng, 1, 2) {
            strings.write_string(&g.b, v.name)
            return
        }
        if v, ok := find_mutable_var(g, .S64); ok {
            fmt.sbprintf(&g.b, "*%s", v.name)
            return
        }
        strings.write_string(&g.b, "*gAcc")
        return
    }
    if k == .Ptr_S32 {
        if v, ok := find_var_of_kind(g, .Ptr_S32); ok && rng_bool(&g.rng, 1, 2) {
            strings.write_string(&g.b, v.name)
            return
        }
        if v, ok := find_mutable_var(g, .S32); ok {
            fmt.sbprintf(&g.b, "*%s", v.name)
            return
        }
        if arr, ok := find_mutable_var(g, .Arr_S32); ok {
            fmt.sbprintf(&g.b, "*%s[0]", arr.name)
            return
        }
        strings.write_string(&g.b, "*gS32")
        return
    }
    if k == .Slice_S64 {
        if arr, ok := find_mutable_var(g, .Arr_S64); ok && rng_bool(&g.rng, 1, 2) {
            fmt.sbprintf(&g.b, "%s[0..<4]", arr.name)
            return
        }
        strings.write_string(&g.b, "gArr[0..<4]")
        return
    }
    emit_expr(g, k, depth)
}

@(private = "file")
find_var_of_kind :: proc(g: ^Gen, k: Type_Kind) -> (Var_Info, bool) {
    matches := make([dynamic]Var_Info, context.temp_allocator)
    for v in g.locals {
        if v.kind == k {
            append(&matches, v)
        }
    }
    for v in g.globals {
        if v.kind == k {
            append(&matches, v)
        }
    }
    if len(matches) == 0 {
        return {}, false
    }
    return matches[rng_int(&g.rng, len(matches))], true
}

@(private = "file")
find_mutable_var :: proc(g: ^Gen, k: Type_Kind) -> (Var_Info, bool) {
    matches := make([dynamic]Var_Info, context.temp_allocator)
    for v in g.locals {
        if v.kind == k && v.mutable {
            append(&matches, v)
        }
    }
    for v in g.globals {
        if v.kind == k && v.mutable {
            append(&matches, v)
        }
    }
    if len(matches) == 0 {
        return {}, false
    }
    return matches[rng_int(&g.rng, len(matches))], true
}

@(private = "file")
emit_expr :: proc(g: ^Gen, k: Type_Kind, depth: int) {
    // Arrays and structs.
    if k == .Arr_S64 || k == .Arr_S32 || k == .Arr_U8 {
        elem_k := Type_Kind.S64
        if k == .Arr_S32 {
            elem_k = .S32
        } else if k == .Arr_U8 {
            elem_k = .U8
        }
        strings.write_string(&g.b, ".[")
        for i in 0 ..< 4 {
            if i > 0 {
                strings.write_string(&g.b, ", ")
            }
            emit_expr(g, elem_k, max(0, depth - 1))
        }
        strings.write_string(&g.b, "]")
        return
    }

    if is_struct(k) {
        if depth <= 0 || rng_bool(&g.rng, 1, 2) {
            if v, ok := find_var_of_kind(g, k); ok {
                strings.write_string(&g.b, v.name)
                return
            }
        }
        si := struct_info_for(g, k)
        fmt.sbprintf(&g.b, "%s.{{", si.name)
        for f, i in si.fields {
            if i > 0 {
                strings.write_string(&g.b, ", ")
            }
            fmt.sbprintf(&g.b, "%s = ", f.name)
            emit_expr(g, f.kind, max(0, depth - 1))
        }
        strings.write_string(&g.b, "}")
        return
    }

    // Leaf expression.
    if depth <= 0 || rng_bool(&g.rng, 1, 3) {
        emit_leaf(g, k)
        return
    }

    // Conditional ifx expression.
    if rng_bool(&g.rng, 1, 7) {
        strings.write_string(&g.b, "(ifx ")
        emit_expr(g, .Bool, depth - 1)
        strings.write_string(&g.b, " then ")
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, " else ")
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, ")")
        return
    }

    // Exhaustive enum ifx switch expression.
    if rng_bool(&g.rng, 1, 12) {
        strings.write_string(&g.b, "(ifx #complete ")
        emit_expr(g, .Enum0, 0)
        strings.write_string(&g.b, " == { case .A; ")
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, "; case .B; ")
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, "; case .C; ")
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, "; case .D; ")
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, "; })")
        return
    }

    if is_int(k) {
        emit_int_expr(g, k, depth)
        return
    }
    if is_float(k) {
        emit_float_expr(g, k, depth)
        return
    }
    if k == .Bool {
        emit_bool_expr(g, depth)
        return
    }
    emit_leaf(g, k)
}

@(private = "file")
emit_int_expr :: proc(g: ^Gen, k: Type_Kind, depth: int) {
    op_roll := rng_int(&g.rng, 11)
    switch op_roll {
    case 0, 1, 2:
        // Binary arithmetic: +, -, *
        op := pick(&g.rng, []string{"+", "-", "*"})
        strings.write_string(&g.b, "(")
        emit_expr(g, k, depth - 1)
        fmt.sbprintf(&g.b, " %s ", op)
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, ")")
    case 3, 4:
        // Bitwise binary: &, |, ^
        op := pick(&g.rng, []string{"&", "|", "^"})
        strings.write_string(&g.b, "(")
        emit_expr(g, k, depth - 1)
        fmt.sbprintf(&g.b, " %s ", op)
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, ")")
    case 5:
        // Unary: ~ or (for signed) -
        if is_signed_int(k) && rng_bool(&g.rng, 1, 2) {
            strings.write_string(&g.b, "(-")
            emit_expr(g, k, depth - 1)
            strings.write_string(&g.b, ")")
        } else {
            strings.write_string(&g.b, "(~")
            emit_expr(g, k, depth - 1)
            strings.write_string(&g.b, ")")
        }
    case 6, 7:
        // Division or remainder.
        op := rng_bool(&g.rng, 1, 2) ? "/" : "%"
        if g.opts.allow_traps && rng_bool(&g.rng, 1, 30) {
            // Potentially trapping runtime divisor (may be 0).
            strings.write_string(&g.b, "(")
            emit_expr(g, k, depth - 1)
            fmt.sbprintf(&g.b, " %s ", op)
            emit_expr(g, k, depth - 1)
            strings.write_string(&g.b, ")")
        } else if is_signed_int(k) && rng_bool(&g.rng, 1, 6) {
            // Explicitly exercise MIN / -1 and MIN % -1 (defined to wrap to MIN and 0).
            fmt.sbprintf(&g.b, "(%s %s (cast(%s) -1))", min_int_literal(k), op, type_name(k))
        } else {
            // Non-zero runtime divisor via (d | 1).
            strings.write_string(&g.b, "(")
            emit_expr(g, k, depth - 1)
            fmt.sbprintf(&g.b, " %s (", op)
            emit_expr(g, k, depth - 1)
            fmt.sbprintf(&g.b, " | cast(%s) 1))", type_name(k))
        }
    case 8:
        // Shift left or right.
        op   := rng_bool(&g.rng, 1, 2) ? "<<" : ">>"
        bits := int_bits(k)
        strings.write_string(&g.b, "(")
        emit_expr(g, k, depth - 1)
        fmt.sbprintf(&g.b, " %s ", op)
        if g.opts.allow_traps && rng_bool(&g.rng, 1, 35) {
            // Runtime shift count that may be out of range (< 0 or >= bits).
            fmt.sbprintf(&g.b, "cast(%s) (gAcc & %d)", type_name(k), bits * 2 - 1)
        } else {
            // Masked shift count guaranteed in 0..<bits.
            fmt.sbprintf(&g.b, "(cast(%s) (", type_name(k))
            emit_expr(g, .U32, 0)
            fmt.sbprintf(&g.b, " & %d))", bits - 1)
        }
        strings.write_string(&g.b, ")")
    case 9, 10:
        // Integer cast from another integer width/signedness.
        src := rand_int_type(&g.rng)
        fmt.sbprintf(&g.b, "(cast(%s) ", type_name(k))
        emit_expr(g, src, depth - 1)
        strings.write_string(&g.b, ")")
    }
}

@(private = "file")
emit_float_expr :: proc(g: ^Gen, k: Type_Kind, depth: int) {
    roll := rng_int(&g.rng, 5)
    switch roll {
    case 0, 1:
        op := pick(&g.rng, []string{"+", "-", "*"})
        strings.write_string(&g.b, "(")
        emit_expr(g, k, depth - 1)
        fmt.sbprintf(&g.b, " %s ", op)
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, ")")
    case 2:
        // Division by a guaranteed non-zero finite constant.
        denom := pick(&g.rng, []string{"2.0", "4.0", "-2.0", "0.5"})
        strings.write_string(&g.b, "(")
        emit_expr(g, k, depth - 1)
        fmt.sbprintf(&g.b, " / cast(%s) %s)", type_name(k), denom)
    case 3:
        strings.write_string(&g.b, "(-")
        emit_expr(g, k, depth - 1)
        strings.write_string(&g.b, ")")
    case 4:
        // Cast from a small integer type or the other float type.
        src := rng_bool(&g.rng, 1, 2) ? (k == .F32 ? Type_Kind.F64 : Type_Kind.F32) : Type_Kind.S16
        fmt.sbprintf(&g.b, "(cast(%s) ", type_name(k))
        emit_expr(g, src, depth - 1)
        strings.write_string(&g.b, ")")
    }
}

@(private = "file")
emit_bool_expr :: proc(g: ^Gen, depth: int) {
    roll := rng_int(&g.rng, 6)
    switch roll {
    case 0:
        strings.write_string(&g.b, "(!")
        emit_expr(g, .Bool, depth - 1)
        strings.write_string(&g.b, ")")
    case 1:
        // Short-circuit && / ||.
        op := rng_bool(&g.rng, 1, 2) ? "&&" : "||"
        strings.write_string(&g.b, "(")
        emit_expr(g, .Bool, depth - 1)
        fmt.sbprintf(&g.b, " %s ", op)
        emit_expr(g, .Bool, depth - 1)
        strings.write_string(&g.b, ")")
    case 2, 3:
        // Integer comparison.
        cmp := pick(&g.rng, []string{"==", "!=", "<", "<=", ">", ">="})
        ik  := rand_int_type(&g.rng)
        strings.write_string(&g.b, "(")
        emit_expr(g, ik, depth - 1)
        fmt.sbprintf(&g.b, " %s ", cmp)
        emit_expr(g, ik, depth - 1)
        strings.write_string(&g.b, ")")
    case 4:
        // Float comparison.
        cmp := pick(&g.rng, []string{"==", "!=", "<", "<=", ">", ">="})
        fk  := rng_bool(&g.rng, 1, 2) ? Type_Kind.F32 : Type_Kind.F64
        strings.write_string(&g.b, "(")
        emit_expr(g, fk, depth - 1)
        fmt.sbprintf(&g.b, " %s ", cmp)
        emit_expr(g, fk, depth - 1)
        strings.write_string(&g.b, ")")
    case 5:
        // String comparison.
        cmp := pick(&g.rng, []string{"==", "!=", "<", "<=", ">", ">="})
        strings.write_string(&g.b, "(")
        emit_leaf(g, .String)
        fmt.sbprintf(&g.b, " %s ", cmp)
        emit_leaf(g, .String)
        strings.write_string(&g.b, ")")
    }
}

@(private = "file")
emit_leaf :: proc(g: ^Gen, k: Type_Kind) {
    // Prefer an existing variable of the requested type ~50% of the time.
    if rng_bool(&g.rng, 1, 2) {
        if v, ok := find_var_of_kind(g, k); ok {
            strings.write_string(&g.b, v.name)
            return
        }
    }
    // Array element read when k matches a local/global array element type.
    if (k == .S64 || k == .S32 || k == .U8) && rng_bool(&g.rng, 1, 3) {
        arr_k := Type_Kind.Arr_S64
        if k == .S32 {
            arr_k = .Arr_S32
        } else if k == .U8 {
            arr_k = .Arr_U8
        }
        if arr, ok := find_var_of_kind(g, arr_k); ok {
            fmt.sbprintf(&g.b, "%s[", arr.name)
            emit_index_expr(g, 4)
            strings.write_string(&g.b, "]")
            return
        }
    }
    // Struct field read if any struct local has a field of kind k.
    if rng_bool(&g.rng, 1, 3) {
        for v in g.locals {
            if is_struct(v.kind) {
                si := struct_info_for(g, v.kind)
                for f in si.fields {
                    if f.kind == k {
                        fmt.sbprintf(&g.b, "%s.%s", v.name, f.name)
                        return
                    }
                }
            }
        }
    }
    // Literal of type k.
    emit_literal(g, k)
}

@(private = "file")
min_int_literal :: proc(k: Type_Kind) -> string {
    #partial switch k {
    case .S8:
        return "(cast(s8) -128 ^ cast(s8) gZ)"
    case .S16:
        return "(cast(s16) -32768 ^ cast(s16) gZ)"
    case .S32:
        return "((cast(s32) -2147483647 - cast(s32) 1) ^ cast(s32) gZ)"
    case .S64:
        return "((cast(s64) -9223372036854775807 - cast(s64) 1) ^ gZ)"
    }
    return "0"
}

@(private = "file")
emit_literal :: proc(g: ^Gen, k: Type_Kind) {
    // XOR with mutable global gZ (= 0) keeps integer literals non-constant so wrapping arithmetic,
    // MIN / -1, and intentional traps are evaluated at runtime instead of failing constant checks.
    #partial switch k {
    case .S8:
        fmt.sbprintf(&g.b, "(cast(s8) %s ^ cast(s8) gZ)", pick(&g.rng, []string{"0", "1", "-1", "7", "-16", "127", "-128", "42", "-5"}))
    case .S16:
        fmt.sbprintf(&g.b, "(cast(s16) %s ^ cast(s16) gZ)", pick(&g.rng, []string{"0", "1", "-1", "255", "-256", "32767", "-32768", "1234"}))
    case .S32:
        fmt.sbprintf(&g.b, "(cast(s32) %s ^ cast(s32) gZ)", pick(&g.rng, []string{"0", "1", "-1", "100", "-100", "2147483647", "-2147483647", "42"}))
    case .S64:
        if rng_bool(&g.rng, 1, 10) {
            strings.write_string(&g.b, min_int_literal(.S64))
            return
        }
        fmt.sbprintf(&g.b, "(cast(s64) %s ^ gZ)", pick(&g.rng, []string{"0", "1", "-1", "13", "-17", "100000", "-100000", "9223372036854775807"}))
    case .U8:
        fmt.sbprintf(&g.b, "(cast(u8) %s ^ cast(u8) gZ)", pick(&g.rng, []string{"0", "1", "2", "15", "127", "128", "255"}))
    case .U16:
        fmt.sbprintf(&g.b, "(cast(u16) %s ^ cast(u16) gZ)", pick(&g.rng, []string{"0", "1", "7", "256", "32768", "65535", "1024"}))
    case .U32:
        fmt.sbprintf(&g.b, "(cast(u32) %s ^ cast(u32) gZ)", pick(&g.rng, []string{"0", "1", "5", "65536", "2147483648", "4294967295", "99"}))
    case .U64:
        fmt.sbprintf(&g.b, "(cast(u64) %s ^ cast(u64) gZ)", pick(&g.rng, []string{"0", "1", "3", "4294967296", "9223372036854775808", "18446744073709551615", "77"}))
    case .F32:
        fmt.sbprintf(&g.b, "cast(f32) %s", pick(&g.rng, []string{"0.0", "1.0", "-1.0", "0.5", "1.5", "-2.25", "4.0"}))
    case .F64:
        fmt.sbprintf(&g.b, "cast(f64) %s", pick(&g.rng, []string{"0.0", "1.0", "-1.0", "0.25", "2.5", "-3.5", "8.0"}))
    case .Bool:
        strings.write_string(&g.b, rng_bool(&g.rng, 1, 2) ? "true" : "false")
    case .String:
        strings.write_string(&g.b, pick(&g.rng, []string{`""`, `"a"`, `"ab"`, `"ba"`, `"seam"`}))
    case .Enum0:
        strings.write_string(&g.b, pick(&g.rng, []string{"Kind.A", "Kind.B", "Kind.C", "Kind.D"}))
    }
}
