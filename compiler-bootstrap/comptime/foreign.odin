package comptime

import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strings"

import "seam:compiler-bootstrap/ir"

when ODIN_OS == .Windows {
    @(private = "file")
    C_RUNTIME :: []string{"ucrtbase.dll", "msvcrt.dll"}
    @(private = "file")
    DYNAMIC_EXT :: ".dll"
} else {
    @(private = "file")
    C_RUNTIME :: []string{"libc.so.6", "libm.so.6"}
    @(private = "file")
    DYNAMIC_EXT :: ".so"
}

// The loaded libraries and found symbols, for the whole compilation. A failed load is kept as nil.
@(private)
Foreign_Cache :: struct {
    libs:    map[string]dynlib.Library,
    symbols: map[string]rawptr,
}

// Unloads the libraries that #run code loaded.
destroy :: proc(state: ^State) {
    for path, lib in state.cache.libs {
        if lib != nil {
            dynlib.unload_library(lib)
        }
        delete(path, state.allocator)
    }
    for symbol in state.cache.symbols {
        delete(symbol, state.allocator)
    }
    for rec in state.records {
        for inp in rec.inputs {
            delete(inp.key, state.allocator)
            delete(inp.value, state.allocator)
        }
        delete(rec.inputs, state.allocator)
        for name in rec.foreign_calls {
            delete(name, state.allocator)
        }
        delete(rec.foreign_calls, state.allocator)
    }
    delete(state.records)
    delete(state.cache.libs)
    delete(state.cache.symbols)
    delete(state.runs)
}

// Finds the C function of p: in the dynamic form of each library of the program, then in the C runtime.
@(private)
resolve_foreign :: proc(user_data: rawptr, m: ^ir.Module, p: ^ir.Proc) -> (rawptr, string) {
    state := (^State)(user_data)
    cache := &state.cache
    if fn := cache.symbols[p.c_name]; fn != nil {
        return fn, ""
    }
    static_only: string
    for lib in m.libraries {
        path, ok := dynamic_path(lib)
        if !ok {
            static_only = lib.name
            continue
        }
        if fn := find_symbol(cache, path, p.c_name); fn != nil {
            return fn, ""
        }
    }
    for name in C_RUNTIME {
        if fn := find_symbol(cache, name, p.c_name); fn != nil {
            return fn, ""
        }
    }
    if static_only != "" {
        return nil, fmt.tprintf("the symbol is not in a dynamic library, and '%s' has no %s form that #run can load", static_only, DYNAMIC_EXT)
    }
    return nil, "the symbol is not in the C runtime or in a library of the program"
}

// Flushes the output buffers of the C runtimes, so the output of C code in #run comes before later output.
@(private)
flush_c_output :: proc(state: ^State) {
    for name in C_RUNTIME {
        lib := state.cache.libs[name]
        if lib == nil {
            continue
        }
        if f, found := dynlib.symbol_address(lib, "fflush"); found {
            (proc "c"(_: rawptr) -> i32)(f)(nil)
        }
    }
}

// The file to load for lib. ok is false for a library file without a dynamic form.
@(private = "file")
dynamic_path :: proc(lib: ir.Library) -> (path: string, ok: bool) {
    if lib.system {
        when ODIN_OS == .Windows {
            if lib.name == "libc" || lib.name == "libm" {
                return "", true
            }
            return strings.concatenate({lib.name, ".dll"}, context.temp_allocator), true
        } else {
            return strings.concatenate({"lib", strings.trim_prefix(lib.name, "lib"), ".so"}, context.temp_allocator), true
        }
    }
    if strings.has_suffix(lib.name, DYNAMIC_EXT) {
        return lib.name, true
    }
    stem := lib.name[:len(lib.name) - len(os.ext(lib.name))]
    path = strings.concatenate({stem, DYNAMIC_EXT}, context.temp_allocator)
    return path, os.exists(path)
}

@(private = "file")
find_symbol :: proc(cache: ^Foreign_Cache, path, symbol: string) -> rawptr {
    if path == "" {
        return nil
    }
    lib, seen := cache.libs[path]
    if !seen {
        lib, _ = dynlib.load_library(path)
        cache.libs[strings.clone(path, cache.libs.allocator)] = lib
    }
    if lib == nil {
        return nil
    }
    fn, found := dynlib.symbol_address(lib, symbol)
    if !found {
        return nil
    }
    cache.symbols[strings.clone(symbol, cache.symbols.allocator)] = fn
    return fn
}
