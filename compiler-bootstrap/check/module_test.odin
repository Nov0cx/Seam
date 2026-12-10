package check

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"

import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"

@(private = "file")
File_Spec :: struct {
    rel_path: string,
    content:  string,
}

@(private = "file")
make_temp_project :: proc(t: ^testing.T, tag: string, files: []File_Spec, loc := #caller_location) -> string {
    tmp, err := os.temp_directory(context.temp_allocator)
    if err != nil {
        testing.fail_now(t, "cannot get temp directory", loc)
    }
    root, _ := os.join_path({tmp, fmt.tprintf("seam-mod-test-%s-%d", tag, os.get_pid())}, context.temp_allocator)
    os.remove_all(root)
    if mk_err := os.make_directory_all(root); mk_err != nil && !(mk_err == .Exist && os.is_directory(root)) {
        testing.fail_now(t, "cannot create temp project directory", loc)
    }
    for f in files {
        full, _ := os.join_path({root, f.rel_path}, context.temp_allocator)
        dir, _  := os.split_path(full)
        if dir != "" && !os.is_directory(dir) {
            if derr := os.make_directory_all(dir); derr != nil && !(derr == .Exist && os.is_directory(dir)) {
                testing.fail_now(t, fmt.tprintf("cannot create dir for %s", f.rel_path), loc)
            }
        }
        if werr := os.write_entire_file(full, transmute([]byte)f.content); werr != nil {
            testing.fail_now(t, fmt.tprintf("cannot write %s", f.rel_path), loc)
        }
    }
    return root
}

@(private = "file")
check_project :: proc(t: ^testing.T, root, entry_rel: string, opts := Options{}, loc := #caller_location) -> diag.Diagnostics {
    entry_path, _ := os.join_path({root, entry_rel}, context.temp_allocator)
    file, err     := source.load_file(entry_path, context.temp_allocator)
    if err != nil {
        testing.fail_now(t, fmt.tprintf("cannot load entry file %s", entry_path), loc)
    }
    diags: diag.Diagnostics
    diag.init(&diags, context.temp_allocator)
    ast_root := parser.parse_file(file, &diags, context.temp_allocator)
    if diags.error_count == 0 {
        o := opts
        o.source_allocator = context.temp_allocator
        o.parse_allocator = context.temp_allocator
        check_file(file, ast_root, &diags, context.temp_allocator, o)
    }
    return diags
}

@(private = "file")
expect_project_ok :: proc(t: ^testing.T, root, entry_rel: string, opts := Options{}, loc := #caller_location) {
    diags := check_project(t, root, entry_rel, opts, loc)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags, context.temp_allocator), loc)
    }
}

@(private = "file")
expect_project_error :: proc(t: ^testing.T, root, entry_rel: string, substr: string, opts := Options{}, loc := #caller_location) {
    diags := check_project(t, root, entry_rel, opts, loc)
    if diags.error_count == 0 {
        testing.fail_now(t, fmt.tprintf("expected an error containing %q, but checking succeeded", substr), loc)
    }
    for d in diags.list {
        if d.severity == .Error && strings.contains(d.message, substr) {
            return
        }
    }
    log.error(diag.to_string(&diags, context.temp_allocator), location = loc)
    testing.fail_now(t, fmt.tprintf("no error contained %q", substr), loc)
}

@(test)
interface_discovery :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "iface", {
        // An impl as a file and as a folder with a loaded file.
        {"modules/Store/Store.smi", "#interface Store(LIMIT := 4);\nCAP :: s64;\nget :: () -> s64;\n"},
        {"modules/Store/Small.sm", "#implements Store, \"Small\";\nCAP :: LIMIT;\nget :: () -> s64 { return CAP; }\n"},
        {"modules/Store/Big/Big.sm", "#implements Store, \"Big\";\n#load \"extra.sm\";\nCAP :: LIMIT * 100;\nget :: () -> s64 { return twice(CAP); }\n"},
        {"modules/Store/Big/extra.sm", "twice :: (x: s64) -> s64 { return 2 * x; }\n"},
        {"ok.sm", "A :: #import \"Store\"(impl = \"Small\");\nB :: #import \"Store\"(impl = \"Big\", LIMIT = 2);\nX :: A.CAP + B.CAP;\nmain :: () { y := A.get() + B.get(); }\n"},
        // A folder with an interface and a module file of the same name.
        {"modules/Both/Both.smi", "#interface Both;\n"},
        {"modules/Both/Both.sm", "#implements Both, \"Both\";\n"},
        {"both.sm", "B :: #import \"Both\"(impl = \"Both\");\n"},
        // The name of #interface is not the folder name.
        {"modules/Named/Named.smi", "#interface Other;\n"},
        {"modules/Named/X.sm", "#implements Named, \"X\";\n"},
        {"named.sm", "N :: #import \"Named\"(impl = \"X\");\n"},
        // The interface file does not start with #interface.
        {"modules/Late/Late.smi", "V :: s64;\n#interface Late;\n"},
        {"modules/Late/X.sm", "#implements Late, \"X\";\nV :: 1;\n"},
        {"late.sm", "L :: #import \"Late\"(impl = \"X\");\n"},
        // The impl file does not start with #implements; an impl of another interface.
        {"modules/Plain/Plain.smi", "#interface Plain;\n"},
        {"modules/Plain/NoDir.sm", "V :: 1;\n"},
        {"modules/Plain/Other.sm", "#implements Store, \"Other\";\n"},
        {"nodir.sm", "P :: #import \"Plain\"(impl = \"NoDir\");\n"},
        {"other.sm", "P :: #import \"Plain\"(impl = \"Other\");\n"},
        // 'impl' as an interface parameter; an impl parameter with the name of an interface parameter.
        {"modules/Param/Param.smi", "#interface Param(impl := 1, N := 2);\n"},
        {"param.sm", "P :: #import \"Param\"(impl = \"X\");\n"},
        {"modules/Clash/Clash.smi", "#interface Clash(N := 2);\n"},
        {"modules/Clash/X.sm", "#implements Clash, \"X\"(N := 3);\n"},
        {"clash.sm", "C :: #import \"Clash\"(impl = \"X\");\n"},
        // #where outside an impl.
        {"where.sm", "#where true;\n"},
    })
    defer os.remove_all(root)

    expect_project_ok(t, root, "ok.sm")
    expect_project_error(t, root, "both.sm", "has both 'Both.smi' and 'Both.sm'")
    expect_project_error(t, root, "named.sm", "must have the name of its folder")
    expect_project_error(t, root, "late.sm", "must start with '#interface Late;'")
    expect_project_error(t, root, "nodir.sm", "must start with '#implements Plain, \"NoDir\";'")
    expect_project_error(t, root, "other.sm", "this impl is in the folder of the interface 'Plain'")
    expect_project_error(t, root, "param.sm", "'impl' is the parameter that binds the impl")
    expect_project_error(t, root, "clash.sm", "has the name of a parameter of the interface 'Clash'")
    expect_project_error(t, root, "where.sm", "'#where' is only allowed")
}

@(test)
module_search_paths_and_precedence :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "search", {
        // Local modules/ next to program: single-file, folder/<Name>.sm, folder/Module.sm, and override of -module-path.
        {
            "app/main.sm",
            `
Single :: #import "Single";
Lower  :: #import "Lower";
Jai    :: #import "Jai";
Extra  :: #import "Extra";
Std    :: #import "StdOnly";
Over   :: #import "Override";

main :: () {
    a: s64 = Single.V + Lower.V + Jai.V + Extra.V + Std.V;
    // Override resolves to local modules/ (V = 1), not -module-path (V = 2) or std (V = 3).
    arr: [Over.V] u8;
    _ = a;
    _ = arr.Count;
}
`,
        },
        {"app/modules/Single.sm", "V :: 10;\n"},
        {"app/modules/Lower/Lower.sm", "V :: 20;\n"},
        {"app/modules/Jai/Module.sm", "V :: 30;\n"},
        {"app/modules/Override/Override.sm", "V :: 1;\n"},
        // -module-path directory.
        {"extra_mods/Extra/Extra.sm", "V :: 40;\n"},
        {"extra_mods/Override/Override.sm", "V :: 2;\n"},
        {"extra_mods/OverStd/OverStd.sm", "V :: 2;\n"},
        // Standard modules directory.
        {"std_mods/StdOnly/StdOnly.sm", "V :: 50;\n"},
        {"std_mods/Override/Override.sm", "V :: 3;\n"},
        {"std_mods/OverStd/OverStd.sm", "V :: 3;\n"},
        // An interface module needs an impl at the import.
        {"app/modules/Iface/Iface.smi", "#interface Iface;\n"},
        {"app/use_iface.sm", "#import \"Iface\";\n"},
        {"app/use_missing.sm", "#import \"DoesNotExist\";\n"},
    })
    defer os.remove_all(root)

    extra_dir, _ := os.join_path({root, "extra_mods"}, context.temp_allocator)
    std_dir, _   := os.join_path({root, "std_mods"}, context.temp_allocator)
    opts         := Options{module_paths = {extra_dir}, std_modules_dir = std_dir}

    expect_project_ok(t, root, "app/main.sm", opts)
    expect_project_error(t, root, "app/use_iface.sm", "the interface 'Iface' needs an impl", opts)
    expect_project_error(t, root, "app/use_missing.sm", "cannot find module 'DoesNotExist'", opts)
}

@(test)
load_order_cycles_and_scope_file :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "load_scope", {
        // Mutual references across #load, nested relative #load, diamond & cyclic #load, and #scope_file isolation.
        {
            "main.sm",
            `
#load "sub/a.sm";
#load "b.sm";

A_FROM_MAIN :: B_VAL + SUB_VAL;

#scope_file
PRIVATE :: 1;
helper :: () -> s32 { return 10; }

#scope_export
main :: () {
    x: s32 = helper() + bHelper() + subCall(3);
    p := Pair.{A = A_FROM_MAIN, B = PRIVATE};
    _ = x;
    _ = p;
}
`,
        },
        {
            "b.sm",
            `
#load "main.sm"; // cyclic load deduplicates
#load "sub/common.sm";

B_VAL :: COMMON_VAL + 5;
Pair :: struct { A: s64; B: s64; }

#scope_file
PRIVATE :: 2;
helper :: () -> s32 { return 20; }

#scope_export
bHelper :: () -> s32 { return helper() + cast(s32) PRIVATE; }
`,
        },
        {
            "sub/a.sm",
            `
#load "common.sm"; // relative to sub/, diamond with b.sm

SUB_VAL :: COMMON_VAL * 2;
subCall :: (n: s32) -> s32 {
    if n <= 0  return 0;
    return n + subCall(n - 1);
}
`,
        },
        {"sub/common.sm", "COMMON_VAL :: 7;\n"},
        // Error: accessing #scope_file symbol from another file.
        {"err_priv.sm", "#load \"b.sm\";\nX :: PRIVATE;\n"},
        // Error: cross-file constant cycle.
        {"cyc_a.sm", "#load \"cyc_b.sm\";\nCA :: CB;\n"},
        {"cyc_b.sm", "CB :: CA;\n"},
        // Error: duplicate in same file between export and #scope_file.
        {"dup_same.sm", "DUP :: 1;\n#scope_file\nDUP :: 2;\n"},
        // Error: missing #load target.
        {"missing_load.sm", "#load \"no_such_file.sm\";\n"},
    })
    defer os.remove_all(root)

    expect_project_ok(t, root, "main.sm")
    expect_project_error(t, root, "err_priv.sm", "undeclared name 'PRIVATE'")
    expect_project_error(t, root, "cyc_a.sm", "depends on itself")
    expect_project_error(t, root, "dup_same.sm", "declared more than once")
    expect_project_error(t, root, "missing_load.sm", "cannot load 'no_such_file.sm'")
}

@(test)
imports_visibility_ambiguity_and_cycles :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "imports", {
        // Mutual #import between ModA and ModB, non-transitive bare #import, and ambiguity detection.
        {
            "modules/ModA/ModA.sm",
            `
#import "ModB";
#import "Internal"; // not re-exported to importers of ModA

fromA :: (n: s32) -> s32 {
    if n <= 0  return INTERNAL_CONST;
    return fromB(n - 1);
}
SHARED :: 1;
`,
        },
        {
            "modules/ModB/ModB.sm",
            `
#import "ModA";

fromB :: (n: s32) -> s32 {
    if n <= 0  return 0;
    return fromA(n - 1);
}
SHARED :: 2;
`,
        },
        {"modules/Internal/Internal.sm", "INTERNAL_CONST :: 99;\n"},
        // Valid: both ModA and ModB imported, SHARED is not referenced; local shadowing works; local #import works.
        {
            "ok.sm",
            `
#import "ModA";
#import "ModB";

main :: () {
    A :: #import "ModA";
    x := fromA(3) + A.SHARED;
    {
        #import "Internal";
        y := INTERNAL_CONST;
        _ = y;
    }
    _ = x;
}
`,
        },
        // Error: ambiguous reference to SHARED.
        {"err_ambig.sm", "#import \"ModA\";\n#import \"ModB\";\nX :: SHARED;\n"},
        // Error: ModA does not re-export Internal.
        {"err_nontrans.sm", "#import \"ModA\";\nX :: INTERNAL_CONST;\n"},
        // Error: using := instead of :: on #import.
        {"err_var_import.sm", "M := #import \"ModA\";\n"},
    })
    defer os.remove_all(root)

    expect_project_ok(t, root, "ok.sm")
    expect_project_error(t, root, "err_ambig.sm", "ambiguous")
    expect_project_error(t, root, "err_nontrans.sm", "undeclared name 'INTERNAL_CONST'")
    expect_project_error(t, root, "err_var_import.sm", "must be a constant: use '::'")
}

@(test)
module_parameters_and_instance_identity :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "params", {
        {
            "modules/Buf/Buf.sm",
            `
#module_parameters(N: s64 = 4, TAG := "def");

Buf :: struct {
    Data: [N] s32;
}
size :: () -> s64 { return N; }
tag  :: () -> string { return TAG; }
`,
        },
        {
            "modules/Req/Req.sm",
            `
#module_parameters(K: s32, M := 2);
VAL :: K * cast(s32) M;
`,
        },
        {"modules/NoParam/NoParam.sm", "X :: 1;\n"},
        // Valid: defaults, named, positional, out-of-order constant, same-instance type identity.
        {
            "ok.sm",
            `
A :: #import "Buf";
B :: #import "Buf"(N = 4, TAG = "def");
C :: #import "Buf"(8, TAG = "eight");
R :: #import "Req"(K = LATE_K);

LATE_K :: 5;

main :: () {
    x: A.Buf;
    y: B.Buf;
    x = y; // identical instances
    z: C.Buf;
    k: s32 = R.VAL;
    _ = x;
    _ = z;
    _ = k;
}
`,
        },
        // Error: different parameter instances have distinct nominal struct types.
        {
            "err_diff_inst.sm",
            `
A :: #import "Buf"(N = 4);
B :: #import "Buf"(N = 8);
main :: () { a: A.Buf; b: B.Buf; a = b; }
`,
        },
        // Error: #distinct creates a separate instance even with identical arguments.
        {
            "err_distinct.sm",
            `
A :: #import "Buf"(N = 4);
B :: #import "Buf"(N = 4) #distinct;
main :: () { a: A.Buf; b: B.Buf; a = b; }
`,
        },
        // Error: missing required parameter.
        {"err_missing_req.sm", "R :: #import \"Req\";\n"},
        // Error: unknown parameter name.
        {"err_unknown.sm", "A :: #import \"Buf\"(NOPE = 1);\n"},
        // Error: duplicate parameter.
        {"err_dup_arg.sm", "A :: #import \"Buf\"(N = 4, N = 8);\n"},
        // Error: positional after named.
        {"err_pos_after_named.sm", "A :: #import \"Buf\"(N = 4, \"x\");\n"},
        // Error: passing arg to parameterless module.
        {"err_no_params.sm", "A :: #import \"NoParam\"(1);\n"},
        // Error: non-constant argument.
        {"err_non_const.sm", "g: s64 = 4;\nA :: #import \"Buf\"(N = g);\n"},
        // Error: type argument not supported yet in phase 1.
        {"err_type_arg.sm", "A :: #import \"Buf\"(N = s64);\n"},
        // Error: #module_parameters inside a #loaded file.
        {"modules/BadLoad/BadLoad.sm", "#load \"part.sm\";\n"},
        {"modules/BadLoad/part.sm", "#module_parameters(N := 1);\n"},
        {"err_param_in_loaded.sm", "B :: #import \"BadLoad\";\n"},
    })
    defer os.remove_all(root)

    expect_project_ok(t, root, "ok.sm")
    expect_project_error(t, root, "err_diff_inst.sm", "cannot convert Buf to Buf")
    expect_project_error(t, root, "err_distinct.sm", "cannot convert Buf to Buf")
    expect_project_error(t, root, "err_missing_req.sm", "missing required module parameter 'K'")
    expect_project_error(t, root, "err_unknown.sm", "has no parameter 'NOPE'")
    expect_project_error(t, root, "err_dup_arg.sm", "given more than once")
    expect_project_error(t, root, "err_pos_after_named.sm", "positional argument cannot follow a named argument")
    expect_project_error(t, root, "err_no_params.sm", "takes no parameters")
    expect_project_error(t, root, "err_non_const.sm", "must be a constant")
    expect_project_error(t, root, "err_type_arg.sm", "not supported yet")
    expect_project_error(t, root, "err_param_in_loaded.sm", "only allowed in the module's entry file")
}

@(test)
cross_module_out_of_order_wait_resume :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "wait_resume", {
        // Parameterized bare import whose arg comes from a later #if, plus #if consuming imported const.
        {
            "modules/Cfg/Cfg.sm",
            `
#module_parameters(N := 2);
#if N > 10 {
    LIMIT :: N * 2;
} else {
    LIMIT :: N;
}
`,
        },
        {
            "modules/Gen/Gen.sm",
            `
#if ENABLED {
    GEN_VAL :: 99;
}
ENABLED :: true;
`,
        },
        {
            "main.sm",
            `
#import "Cfg"(N = BASE * 2);
G :: #import "Gen";

#if LIMIT > 10 {
    TAG :: G.GEN_VAL + 1;
} else {
    TAG :: 0;
}

#if USE_BIG {
    BASE :: 8;
} else {
    BASE :: 1;
}
USE_BIG :: true;

main :: () {
    a: [TAG] u8;
    _ = a.Count;
    localImport();
}

localImport :: () {
    #import "Gen";
    x: s64 = GEN_VAL;
    _ = x;
}
`,
        },
    })
    defer os.remove_all(root)

    expect_project_ok(t, root, "main.sm")
}

@(test)
module_timings_track_nested_files :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "timings", {
        {"main.sm", "#load \"helper.sm\";\nM :: #import \"Mod\";\nM2 :: #import \"Mod\";\nmain :: () { x := H + M.V + M2.V; _ = x; }\n"},
        {"helper.sm", "H :: 1;\n"},
        {"modules/Mod/Mod.sm", "V :: 2;\n"},
    })
    defer os.remove_all(root)

    timings: Timings
    expect_project_ok(t, root, "main.sm", Options{timings = &timings})
    // main.sm, Mod.sm, and the prelude: Memory.sm and its OS file, OSMemory.smi and an impl, Rand.sm,
    // Random.smi, OS.sm and its OS file
    testing.expect_value(t, timings.files, 10)
    testing.expect(t, timings.load >= 0)
    testing.expect(t, timings.lex >= 0)
    testing.expect(t, timings.parse >= 0)
    testing.expect(t, timings.check >= 0)
    testing.expect(t, timings.load + timings.lex + timings.parse + timings.check > 0)
}

// Procedures with one name from the program and from two imports form one overload set.
// Equal signatures from two modules make the call ambiguous. A non-procedure name keeps the import ambiguity.
@(test)
overloads_across_imports :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    root := make_temp_project(t, "overloads", {
        {"modules/A/A.sm", "f :: (x: s64) -> s64 { return 1; }\nsame :: (x: s64) {}\nC :: 1;\n"},
        {"modules/B/B.sm", "f :: (x: string) -> s64 { return 2; }\nsame :: (x: s64) {}\nC :: 2;\n"},
        {"ok.sm", "#import \"A\";\n#import \"B\";\nf :: (x: bool) -> s64 { return 3; }\nmain :: () { _ = f(1) + f(\"s\") + f(true); }\n"},
        {"ambiguous.sm", "#import \"A\";\n#import \"B\";\nmain :: () { same(1); }\n"},
        {"constant.sm", "#import \"A\";\n#import \"B\";\nmain :: () { x := C; }\n"},
    })
    defer os.remove_all(root)
    expect_project_ok(t, root, "ok.sm")
    expect_project_error(t, root, "ambiguous.sm", "the call of 'same' is ambiguous")
    expect_project_error(t, root, "constant.sm", "'C' is ambiguous")
}

@(test)
module_main_c_call_and_proc_body_add_context :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    root := make_temp_project(t, "ctx_rules", {
        {"modules/ModMain/ModMain.sm", "main :: () #c_call {}\n"},
        {"modules/LateCtx/LateCtx.sm", "#add_context LateVal: s32 = 1;\nVAL :: 7;\n"},
        {"ok_mod_main.sm", "M :: #import \"ModMain\";\nmain :: () { M.main(); }\n"},
        {"proc_import.sm", "main :: () {\n    L :: #import \"LateCtx\";\n    _ = L.VAL;\n}\n"},
    })
    defer os.remove_all(root)
    expect_project_ok(t, root, "ok_mod_main.sm")
    expect_project_error(t, root, "proc_import.sm", "#add_context comes after the Context type is complete")
}

@(test)
module_memory_is_implicit :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "memory", {
        // A replaced standard modules directory without Memory still gets it.
        {"app/use.sm", "main :: () { a: Allocator; m: AllocatorMode = .Caps; _ = a; _ = m; }\n"},
        // An explicit import gives the same module and the same types.
        {"app/explicit.sm", "M :: #import \"Memory\";\nmain :: () { a: M.Allocator; b: Allocator = a; _ = b; }\n"},
        // A declaration of the program hides the name of Memory.
        {"app/hide.sm", "Allocator :: struct { X: s32; }\nmain :: () { a := Allocator.{ X = 1 }; _ = a; }\n"},
        {"std_mods/Other/Other.sm", "V :: 1;\n"},
    })
    defer os.remove_all(root)

    std_dir, _ := os.join_path({root, "std_mods"}, context.temp_allocator)
    opts       := Options{std_modules_dir = std_dir}
    expect_project_ok(t, root, "app/use.sm", opts)
    expect_project_ok(t, root, "app/explicit.sm", opts)
    expect_project_ok(t, root, "app/hide.sm", opts)
}

// An import inside a prelude module looks only in the standard modules directory, and its instance
// is implicit: no .InterfaceInstance event, and a program import of the same arguments is its own.
@(test)
prelude_imports :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "prelude", {
        {"std_mods/Prelude/Memory/Memory.sm", "MEMORY_V :: 1;\n"},
        {"std_mods/Prelude/Uses/Uses.sm", "#scope_file\nC :: #import \"Choice\"(impl = \"Std\");\n#scope_export\nchosen :: () -> s64 { return C.value(); }\n"},
        {"std_mods/Choice/Choice.smi", "#interface Choice;\nvalue :: () -> s64;\n"},
        {"std_mods/Choice/Std.sm", "#implements Choice, \"Std\";\nvalue :: () -> s64 { return 1; }\n"},
        // The program has its own Choice, which the prelude import does not see.
        {"app/modules/Choice/Choice.smi", "#interface Choice;\nother :: () -> s64;\n"},
        {"app/modules/Choice/Std.sm", "#implements Choice, \"Std\";\nother :: () -> s64 { return 2; }\n"},
        {"app/main.sm", "main :: () { x := chosen() + MEMORY_V; _ = x; }\n"},
        {"app/both.sm", "C :: #import \"Choice\"(impl = \"Std\");\nmain :: () { x := chosen() + C.other(); _ = x; }\n"},
        {"app/explicit.sm", "U :: #import \"Uses\";\nmain :: () { x := U.chosen(); _ = x; }\n"},
    })
    defer os.remove_all(root)

    std_dir, _ := os.join_path({root, "std_mods"}, context.temp_allocator)
    opts       := Options{std_modules_dir = std_dir}
    expect_project_ok(t, root, "app/main.sm", opts)
    expect_project_ok(t, root, "app/explicit.sm", opts)

    entry_path, _ := os.join_path({root, "app/both.sm"}, context.temp_allocator)
    file, _       := source.load_file(entry_path, context.temp_allocator)
    diags: diag.Diagnostics
    diag.init(&diags, context.temp_allocator)
    ast_root := parser.parse_file(file, &diags, context.temp_allocator)
    opts.source_allocator = context.temp_allocator
    opts.parse_allocator = context.temp_allocator
    s := begin(file, ast_root, &diags, context.temp_allocator, opts)
    set_intercept(s, true)
    instances := 0
    for ev := step(s); ev != .Done; ev = step(s) {
        if ev == .Interface_Instance {
            instances += 1
        }
    }
    finish(s)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags, context.temp_allocator))
    }
    testing.expect_value(t, instances, 1)
}

// A polymorphic procedure instance that only a check-only impl makes is check-only, so it is not
// lowered; when the program makes the same instance, it is not.
@(test)
check_only_poly_instances :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)
    files := []File_Spec{
        {"modules/Log/Log.smi", "#interface Log;\nnote :: (value: $T) -> s64 #default { return sizeOf(T); }\n"},
        {"modules/Log/Quiet.sm", "#implements Log, \"Quiet\";\n"},
        {"modules/Stack/Stack.smi", "#interface Stack(L: Log);\nLog :: #interface \"Log\";\npush :: (value: s64) -> s64;\n"},
        {"modules/Stack/A.sm", "#implements Stack, \"A\";\npush :: (value: s64) -> s64 { return L.note(value); }\n"},
        {"modules/Stack/B.sm", "#implements Stack, \"B\";\npush :: (value: s64) -> s64 { return L.note(cast(u16) value); }\n"},
        {"main.sm", "Log :: #import \"Log\"(impl = \"Quiet\");\nS :: #import \"Stack\"(impl = \"A\", L = Log);\nmain :: () { n := S.push(1); }\n"},
        {"both.sm", "Log :: #import \"Log\"(impl = \"Quiet\");\nS :: #import \"Stack\"(impl = \"A\", L = Log);\nmain :: () { n := S.push(1) + Log.note(cast(u16) 2); }\n"},
    }
    root  := make_temp_project(t, "checkonlypoly", files)
    defer os.remove_all(root)

    for entry in ([]string{"main.sm", "both.sm"}) {
        entry_path, _ := os.join_path({root, entry}, context.temp_allocator)
        file, _       := source.load_file(entry_path, context.temp_allocator)
        diags: diag.Diagnostics
        diag.init(&diags, context.temp_allocator)
        ast_root := parser.parse_file(file, &diags, context.temp_allocator)
        s        := begin(file, ast_root, &diags, context.temp_allocator, {source_allocator = context.temp_allocator, parse_allocator = context.temp_allocator})
        set_check_all(s)
        for step(s) != .Done {}
        checked := finish(s)
        testing.expect_value(t, diags.error_count, 0)
        found_u16, found_s64 := false, false
        for info in checked.procs {
            if !strings.contains(info.display_name, "note") {
                continue
            }
            if strings.contains(info.display_name, "u16") {
                found_u16 = true
                testing.expectf(t, (info.check_only != nil) == (entry == "main.sm"), "%s: %s check-only %v", entry, info.display_name, info.check_only != nil)
            } else if strings.contains(info.display_name, "s64") {
                found_s64 = true
                testing.expect(t, info.check_only == nil)
            }
        }
        testing.expect(t, found_u16 && found_s64)
    }
}

@(test)
scope_file_return_types :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    root := make_temp_project(t, "scope_file_ret", {
        {
            "ok.sm",
            `
PublicBox :: struct ($T: Type) { V: T; }
PublicWrap :: struct { Inner: PrivateStruct; }

#scope_file
PrivateStruct :: struct { X: s32; }
PrivateUnion :: union { A: s32; B: f32; }
PrivateEnum :: enum u8 { A; B; }
PrivateDistinct :: #type,distinct s32;
PrivateBox :: struct ($T: Type) { V: T; }
AliasToInt :: s32;

privRetStruct :: () -> PrivateStruct { return .{ X = 1 }; }
privRetPtr :: () -> *PrivateStruct { return null; }
privRetProc :: () -> (x: s32) -> s32 { return privFn; }
privFn :: (x: s32) -> s32 { return x + 1; }

#scope_export
getPrivFn :: () -> (x: s32) -> s32 { return privFn; }
takePrivParam :: (p: PrivateStruct) -> s32 { return p.X; }
retAliasToPublic :: () -> AliasToInt { return 7; }
retPublicWrap :: () -> PublicWrap { return .{ Inner = privRetStruct() }; }
id :: (x: $T) -> T { return x; }

main :: () {
    localHelper :: () -> PrivateStruct { return .{ X = 2 }; }
    fn := getPrivFn();
    _ = fn(takePrivParam(localHelper()));
    _ = retAliasToPublic();
    _ = retPublicWrap();
    p := privRetStruct();
    _ = id(p);
    _ = id(privRetPtr());
    _ = privRetProc();
}
`,
        },
        {"err_struct.sm", "#scope_file\nS :: struct { X: s32; }\n#scope_export\nf :: () -> S { return .{}; }\n"},
        {"err_union.sm", "#scope_file\nU :: union { X: s32; }\n#scope_export\nf :: () -> U { return .{}; }\n"},
        {"err_enum.sm", "#scope_file\nE :: enum { A; }\n#scope_export\nf :: () -> E { return .A; }\n"},
        {"err_distinct.sm", "#scope_file\nD :: #type,distinct s32;\n#scope_export\nf :: () -> D { return cast(D) 0; }\n"},
        {"err_ptr.sm", "#scope_file\nS :: struct { X: s32; }\n#scope_export\nf :: () -> *S { return null; }\n"},
        {"err_slice.sm", "#scope_file\nS :: struct { X: s32; }\n#scope_export\nf :: () -> [] S { s: [] S; return s; }\n"},
        {"err_array.sm", "#scope_file\nS :: struct { X: s32; }\n#scope_export\nf :: () -> [2] S { a: [2] S; return a; }\n"},
        {"err_dyn_array.sm", "#scope_file\nS :: struct { X: s32; }\n#scope_export\nf :: () -> [..] S { a: [..] S; return a; }\n"},
        {"err_proc_param.sm", "#scope_file\nS :: struct { X: s32; }\ng :: (s: S) -> s32 { return s.X; }\n#scope_export\nf :: () -> (s: S) -> s32 { return g; }\n"},
        {"err_proc_ret.sm", "#scope_file\nS :: struct { X: s32; }\ng :: () -> S { return .{}; }\n#scope_export\nf :: () -> () -> S { return g; }\n"},
        {"err_poly_struct.sm", "#scope_file\nP :: struct ($T: Type) { V: T; }\n#scope_export\nf :: () -> P(s32) { return .{}; }\n"},
        {"err_poly_arg.sm", "Box :: struct ($T: Type) { V: T; }\n#scope_file\nS :: struct { X: s32; }\n#scope_export\nf :: () -> Box(S) { return .{}; }\n"},
        {"err_poly_proc.sm", "#scope_file\nS :: struct { X: s32; }\n#scope_export\nf :: ($T: Type) -> S { return .{}; }\nmain :: () { _ = f(s32); }\n"},
        {"err_multi_ret.sm", "#scope_file\nS :: struct { X: s32; }\n#scope_export\nf :: () -> s32, S { return 1, .{}; }\n"},
        {"err_c_export.sm", "#scope_file\nS :: struct { X: s32; }\nf :: () -> S #c_call #export { return .{}; }\n"},
    })
    defer os.remove_all(root)

    expect_project_ok(t, root, "ok.sm")
    expect_project_error(t, root, "err_struct.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_union.sm", "exported procedure cannot return #scope_file type 'U'")
    expect_project_error(t, root, "err_enum.sm", "exported procedure cannot return #scope_file type 'E'")
    expect_project_error(t, root, "err_distinct.sm", "exported procedure cannot return #scope_file type 'D'")
    expect_project_error(t, root, "err_ptr.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_slice.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_array.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_dyn_array.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_proc_param.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_proc_ret.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_poly_struct.sm", "exported procedure cannot return #scope_file type 'P(s32)'")
    expect_project_error(t, root, "err_poly_arg.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_poly_proc.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_multi_ret.sm", "exported procedure cannot return #scope_file type 'S'")
    expect_project_error(t, root, "err_c_export.sm", "exported procedure cannot return #scope_file type 'S'")
}
