# Seam compiler: implementation plan

## Overview

This plan lists the work to build the Seam compiler, in order, with the work that is done. `Seam Language Design.md` is the specification. This plan does not change the language. When the plan and the design document do not agree, the design document is correct.

- Each stage uses only earlier stages. Do not start a later stage before the earlier one is complete.
- Before a test is written, list realistic inputs and usages. Test only cases that can break.
- When a step is done, set its checkbox in the same commit.
- Long-term compile speed target: 1 million lines of code per second. No stage must meet it now, and it is not shown that it is possible. The compile-speed benchmarks (before and after self-hosting) show the distance to it.

**Decisions taken** (from the design document, "Decided")

| Topic | Decision |
| --- | --- |
| Bootstrap compiler | Odin. Implements language phases 1 to 4; removed at the swap |
| Self-hosting | The compiler moves to Seam after phase 4; at the swap the Odin compiler is removed from the repository |
| Bootstrap after the swap | A chain of tagged releases: stage 0 is the latest release (`tools/bootstrap.sh`); the compiler source uses a new feature only after a release that has it |
| Intermediate form | Seam IR: basic blocks, typed virtual registers, locals in stack slots, no phi nodes |
| `#run` | Runs only in the IR interpreter, never in a backend |
| Backends | LLVM through the LLVM C API (bootstrap, release, targets not yet in the Seam backend); Seam backend written only in the Seam compiler (x86-64 first, then ARM64 and other targets; long-term goal: become the only backend) |
| LLVM | Pinned to LLVM 23 (major version 23); the LLVM C API statically linked from `vendor/llvm/` (Git LFS); LLVM tools are test oracles |
| Format strings | `%` for each value; `\%` becomes ASCII `0x10` (DLE) in string literals and writes `%` in format strings |
| Array `.count` | Compile-time constant when the base has no side effects; otherwise evaluates the base and returns `s64` |
| Bounds checks | Checked in debug builds and the interpreter; omitted in release builds; `#no_bounds_check` opt-out |
| Shifts | Constant count checked at compile time; runtime count `< 0` or `>= bits` traps in debug and interpreter, masked with `count & (bits - 1)` in release |
| Integer division | Division or remainder by zero traps in all builds and the interpreter; signed `min / -1` wraps to `min` and `min % -1` gives `0` |
| Branch and cold hints | `#likely` / `#unlikely` before an `if` condition or `case` label; `#cold` on procedures (error with `#force_inline`); cold calls and compiler error paths mark branches unlikely; `#cold` uses LLVM `coldcc` only in optimized builds; optimization hints only, ignored by the interpreter |
| Procedure overloading | As in Jai: automatic overload sets by name; exact match beats implicit conversion, concrete beats polymorphic; `#procedure_of_call` selects an overload as a value |
| Operator overloading | As in Jai: `operator <op> :: (...)` for user-defined types, `#symmetric`, `==` provides `!=`, compound assignment with `*T` or fallback, `[]` / `[]=` / `*[]`; no `=`, `&&`, `||` |
| Error handling | No exceptions; `or_return`, `or_else`, `or_break` (Odin-style) and `errdefer` (Zig-style) |
| `#no_copy` (review A) | Opt-in `#no_copy` on any struct; moving requires `move(x)` which zeroes the source; passing by pointer is unrestricted |
| Relative pointers | Jai-style relative pointers (`~T`, `~s16 T`) stored as a signed offset from their own address |
| Thread-local storage | `#thread_local` on global variables |
| Atomics | `#intrinsic` procedures of the `Thread` module with a constant `MemoryOrder`; RMW procedures return the old value |
| `Thread` module | Threads, `Mutex`, `Condition`, `Semaphore`, `Once`; no allocation; phase 1 uses `#if OS` and `#foreign`; threads in `#run` are an error |
| SoA | Library built with `#insert` and reflection, not a built-in language feature |
| Shaders in Seam | Standard module using `TypedCode` and reflection to emit SPIR-V, HLSL/DXIL, MSL and GLSL for `#run` and `Gfx` (stage F) |
| SIMD | Portable SIMD vector types plus target intrinsics in stage F: Seam IR, interpreter, LLVM and Seam backend (x86-64 SSE/AVX, later ARM64 NEON) |
| Interfaces as capabilities | Standard library convention: pass `FileSystem`, `Clock`, `Random` and `Net` as interface parameters; no new syntax |
| Conformance tests | `@test` procedures with one instance parameter `$G: X`; the `Testing` module collects them in the build metaprogram and runs each once per instance that the build file gives (usually from `implementationsOf`) |
| `#forward` (review D) | Declaration-level forwarding only: generates constants, type aliases, required/default procs, and optional procs present in `inner`; wrapper declarations always win; `seam expand` shows the result |
| Signature repetition (review E) | Allow both full checked signatures and shorthand `name :: #signature { ... }` in impls; `seam fmt --expand-signatures` converts between them |
| Interpreter `#foreign` calls | Uses `libffi` to call C functions from `#run` |
| Impl initialization | No `#init` / `#deinit` hooks; impls initialize explicitly through interface procs |
| Partial types | None. Interfaces have shared and opaque types; create procs return `*T` and take `allocator := context.Allocator` |
| IR layers | Seam IR holds language semantics; the Lowered IR holds the code generation decisions and is what both backends read, in both compilers |
| Targets and platforms | One `Target` value; one folder per platform; LLVM knows nothing of the SDK |
| Compile-time tooling | `seam build -trace-run`, `seam build -profile-run`, `seam expand`, `seam explain-call` |
| `#run` determinism | Declared inputs are recorded; `#foreign` calls are untracked and prevent caching |

**Pipeline**

```
 .sm / .smi ──► lexer ──► parser ──► checker ──► lowering ──► Seam IR ──┬──► VM (#run, tests)
                                        ▲                               ├──► codegen ──► Lowered IR ──► LLVM backend (C API) ──► .obj ──► clang (link) ──► exe
                                        └──── #run results, #insert ◄───┘                 (Seam backend: stage E)
```

**Compiler modules** (`compiler/modules/`, Seam, Apache 2.0)

| Module | Role |
| --- | --- |
| `Source` | Source files, spans, line and column |
| `Diag` | Diagnostics with source location and expansion chains |
| `Lexer` | Tokens for the full draft syntax |
| `Ast` | Syntax tree, clone and printer |
| `Parser` | Recursive descent parser |
| `Types` | Types, interning, C and Seam layout, bitfields, implicit conversions |
| `Check` | Module loading, out-of-order wait-and-resume solver, generics, overloading, interfaces, metaprogramming |
| `IR` | Seam IR definition, verifier and text printer |
| `Lower` | Checked program to Seam IR, lazy `#run` lowering, debug scopes |
| `VM` | Register bytecode VM for `#run` and the test suite |
| `Comptime` | `#run` execution, result serialization, `#foreign` through `FFI`, `#run` cache |
| `FFI` | `libffi` binding for `#foreign` calls of the VM |
| `Workspace` | Build metaprogram workspaces, message loop, `#compiler` procedures |
| `LIR` | Lowered IR definition, verifier and text printer |
| `Codegen` | Seam IR to Lowered IR: Seam ABI, C ABI, slots, checks, traps, atomics |
| `Backend` | Interface for the Lowered IR to an object file; impl `LLVM` (LLVM 23 C API, object cache) |
| `Build` | Output of a program: codegen, backend, runtime object and link |
| `Link` | Linker command, link cache, cache trim |
| `Runtime` | Runtime of Seam programs, compiled by the compiler |
| `Target` | Target description and platform selection (`compiler/platforms/`) |
| `Jobs` | Worker pool for `-jobs` |
| `Timing` | Time per compiler phase (`-timings`) |
| `Suite` | Test runner for `tests/run`, `tests/build` and `tests/error` |
| `Fuzz` | Differential fuzzer comparing the VM and LLVM builds |

The driver is `compiler/main.sm`, the build metaprogram `compiler/Build.sm` and the unit tests `compiler/tests/`. The Odin bootstrap compiler (`compiler-bootstrap/`, stages A and B) is removed; the git history keeps it.

## Stage A: Base (Odin) - Done

- [x] Project setup, Thor tasks, tracking allocator in debug builds, per-phase arenas
- [x] Source files, diagnostics, lexer, parser, AST printer, `seam check seam-sketch`
- [x] Core types, single-file checker, Seam IR, lowering, IR verifier, IR interpreter
- [x] LLVM backend (debug line metadata, C runtime) and `seam test-suite`

## Stage B: Language phases 1 to 4 (Odin) - Done

- [x] Infrastructure: out-of-order wait-and-resume checker, golden error tests (`tests/error`), differential fuzzer (`seam fuzz`), Lowered IR (`lir`, `codegen`), LLVM 23 C API backend, CI for Windows x64 and Linux x64
- [x] Phase 1 (Core): modules, `#import`, `#load`, `#scope_file`, types (`switch`, `#if`, `ifx`, `using`, unions, `enum_flags`, `#no_copy`, relative pointers, dynamic arrays, slices, variadics, `Any`, `or_return`, `or_else`, `or_break`, `errdefer`), overloading (procedures and operators), generics, `#force_inline`, `#likely`/`#unlikely`/`#cold`, `#tail`, implicit context (`r13`), `Thread` and atomics, allocators, C interop (`#foreign`, `#c_variadic`, `#export`, `-build-mode dll|lib`, `#c_layout`, `#bits`), Seam ABI and C ABI (Windows x64 and System V), full LLVM debug info
- [x] Phase 2 (Compile-time): `#run`, `#compile_time`, `#assert`, `libffi` `#foreign` calls, `TypeInfo`, typed notes, `#modify`, `#compiles`, `#caller_location`, build metaprograms (`Compiler` module, workspaces, `tests/build`)
- [x] Phase 3 (Interfaces): `.smi` / `.sm`, static binding, instance and type identity, `#where` / `#exists`, `#signature`, `checkAllImplementations`, `Testing` conformance tests, `Prelude` (`Memory`, `Rand`), `OSMemory`, capability interfaces (`Random`, `Clock`, `FileSystem`, `Net`)
- [x] Phase 4 (Metaprogramming): `#insert`, `Code`, `#code`, `#unquote`, `TypedCode`, AST construction and rewrite, `#expand` macros, `#caller_scope`, trailing blocks, `forExpansion`, `SOA` module
- [x] Standard modules (zlib): `Core`, `Utf8`, `Math`, `HashMap` interface (`SwissSWAR`, `BackwardShift`, `LinearTombstone`), `Testing` expectations, `Clock.sleepPrecise`; built-in `print` and `assert` removed
- [x] Compile-time tooling: `-trace-run`, `-profile-run`, `seam expand`, `seam explain-call`, `compilerReadFile`, `compilerListFiles`, `compilerGetEnv`, macro and `#insert` error chains
- [x] Specification (`docs/spec/seam-spec.{md,html,pdf}`), Stage B `seam-sketch/` programs compile and run, naming convention applied
- [x] Compile-speed benchmarks (baseline before self-hosting): run a release build of the Odin compiler over multiple runs and record average compile time (total wall time and per-phase times: lex, parse, check, lower, backend) in `docs/benchmarks.md` (`thor bench gen`, `thor bench`, `tools/bench/run_bench.ps1`, `tools/bench/stdlib_lib.sm`, `tools/gen_bench`):
  - [x] Building the standard library into a library (`stdlib-lib`: 408.9 ms `-O0`, 589.2 ms `-O2`; 145k–150k frontend LOC/s)
  - [x] Compiling `seam-sketch` and larger multi-module projects (`seam-sketch`: 545.0 ms `-O0`, 753.8 ms `-O2`, 527.4 ms `test`; `multi50` 50.6k LOC: 2,071.6 ms; `multi100` 101.1k LOC: 4,168.2 ms; `single-93k` 93.0k LOC: 3,844.0 ms; ~24k total LOC/s and 98k–123k frontend LOC/s at `-O0`)

## Stage C: Self-hosted compiler (Seam) - Done

Goal: rewrite the compiler in Seam using phases 1 to 4 and the standard modules. Stage 2 and stage 3 builds of the Seam compiler write byte-identical `.ll` files, and all tests pass on Windows x64 and Linux x64.

### C.0 Bootstrap freeze, branch and GitHub release

Freeze the Odin compiler as a clean, reproducible bootstrap artifact before writing the Seam compiler in `compiler/`.

- [x] Finish and record the Stage B compile-speed baseline benchmarks
- [x] Move `compiler/` to `compiler-bootstrap/`
  - [x] Update Odin package imports from `seam:compiler/...` to `seam:compiler-bootstrap/...`
  - [x] Update `.thor/tasks.lua`, `AGENTS.md` and helper scripts to point at `compiler-bootstrap/`
  - [x] Verify Windows x64 and Linux x64 (WSL) build, unit tests, `test-suite` and `check seam-sketch`
- [x] Update `.github/workflows/ci.yml` for the bootstrap layout and release
  - [x] Build and test `compiler-bootstrap/` in CI
  - [x] Ensure `windows-x64` and `linux-x64` produce clean release archives (`seam-windows-x64.zip`, `seam-linux-x64.tar.gz`) containing the compiler binary, `runtime/`, `modules/`, `examples/` and license files
  - [x] Check whether the LLVM shared library (`LLVM-C.dll` / `libLLVM-23.so`) is bundled or documented in the release notes (documented in `README.md` and release notes; LLVM 23 is not bundled because `clang` 23 is already required at runtime)
- [x] Create and archive the bootstrap branch and release
  - [x] Create branch `bootstrap-end` at the verified `compiler-bootstrap/` commit and push it
  - [x] Tag the commit (for example `v0.1.0-bootstrap`) and publish the GitHub release with the Linux x64 and Windows x64 binaries
  - [x] Protect or archive `bootstrap-end` as the frozen Odin reference
- [x] Add a CI job for the Seam `compiler/` rewrite
  - [x] Download the bootstrap compiler (or build `compiler-bootstrap/`) in CI
  - [x] Build and test the Seam `compiler/` on `windows-x64` and `linux-x64` as packages are added, keeping `compiler-bootstrap/` green throughout the port

### C.1 Architecture, Seam features and algorithm translation

The rewrite is not a line-by-line syntax copy of Odin. Translate the proven algorithms, edge cases and ABI rules from `compiler-bootstrap/`, but structure the code in idiomatic Seam using phases 1 to 4 and the standard modules.

**Algorithm translation rules**

- Keep the exact semantics, type rules, ABI classifications, IR invariants and diagnostic behavior of `compiler-bootstrap/`.
- Translate core algorithms directly rather than redesigning them from scratch:
  - Out-of-order wait-and-resume dependency solver (`compiler-bootstrap/check/`)
  - Shared-type dependency check (`compiler-bootstrap/check/shared_types.odin`)
  - Overload ranking, polymorph inference and `#modify` handling (`compiler-bootstrap/check/`)
  - C struct, `#bits` bitfield, C ABI and Seam ABI part classification (`compiler-bootstrap/types/`, `compiler-bootstrap/codegen/`)
  - In-place result construction and `defer` / `errdefer` lowering (`compiler-bootstrap/lower/`)
  - Pointer-relocated `#run` result serialization (`compiler-bootstrap/comptime/`)
- Use `tests/run/`, `tests/build/` and `tests/error/` (golden diagnostics) as the compatibility oracle at every step.

**Seam modules and language features to use**

| Area | Seam feature or module | How the compiler uses it |
| --- | --- | --- |
| Build and tests | `Compiler`, `Testing` | `compiler/Build.sm` builds the compiler, collects `@test` unit tests and runs interface conformance tests |
| Memory | `Prelude/Memory` | `VirtualArena` and `Arena` per phase or work unit; `withAllocator` and `withTempMark` macros; `TrackingAllocator` in debug builds |
| Strings and CLI | `Core`, `Strings` | `StringBuilder`, `print`, `tprint`, `assert`, `log`, `CLI` for driver flags, `Strings` for lexing, UTF-8 and string helpers |
| Files and time | `FileSystem`, `Clock` | Pass `FileSystem` and `Clock` as interface parameters (`OS` in the CLI, `Memory` and `Fixed` in unit tests for deterministic tests without disk IO) |
| Tables and maps | `HashMap`, `SOA` | `HashMap` (`SwissSWAR`) for type interning, scopes, symbol tables and caches; `SOA` for hot dense tables (tokens, IR instructions) where it improves layout |
| Backends | `Backend.smi` | Interface with an `LLVM` impl in stage C; stage E adds the `Seam` impl |
| Platforms | `Target`, `platforms/` | One `Target` value and platform folders `platforms/windows/` and `platforms/linux/` (design document, "Targets and platforms") |
| Error handling | `or_return`, `or_else`, `or_break`, `errdefer` | Replace manual `ok` checks and cleanup boilerplate |
| Ownership | `#no_copy`, `move` | Mark owning compiler structs (arenas, checker state, IR modules, VM state) `#no_copy` to prevent accidental copies |
| Hot and cold paths | `#likely`, `#unlikely`, `#cold`, `#tail` | Mark error and diagnostic paths `#cold` / `#unlikely`; use `#tail` for threaded bytecode VM dispatch |
| Boilerplate | `#expand`, `#insert` | Generate repetitive AST, IR and LIR walkers, printers and opcode tables |
| Concurrency | `Thread` | Worker pool, atomics, mutexes and condition variables for `-jobs N` |

**Planned module layout** (`compiler/`, Seam, Apache 2.0)

```
compiler/
  Build.sm                # Build metaprogram: builds seam, runs @test unit tests
  main.sm                 # CLI driver using Core.CLI and Clock timings
  platforms/
    windows/              # Windows target triple, ABI config, runtime, linker
    linux/                # Linux target triple, ABI config, runtime, linker
  modules/
    Source/               # Source files, line tables, spans
    Diag/                 # Diagnostics, source snippets, expansion chains
    Target/               # Target value and platform selection
    Lexer/                # Tokenizer
    Ast/                  # Syntax tree and printer
    Parser/               # Recursive-descent + precedence-climbing parser
    Types/                # Type store, interning, C/Seam layout, bitfields
    Check/                # Loader, out-of-order checker, interfaces, metaprogramming
    IR/                   # Seam IR types, verifier, text printer
    Lower/                # Typed AST to Seam IR, lazy #run lowering
    FFI/                  # #foreign libffi bindings
    VM/                   # Compact register bytecode VM for #run and tests
    Comptime/             # #run host, result serialization, tracing, profiling
    Workspace/            # Build metaprogram workspaces and #compiler procs
    LIR/                  # Lowered IR types, verifier, text printer
    Codegen/              # Seam IR to Lowered IR (Seam ABI, C ABI, checks, traps)
    Runtime/              # Built-in Seam runtime (traps, string compare; replaces runtime/seam_runtime.c)
    Backend/
      Backend.smi         # Backend interface
      LLVM/               # LLVM 23 C API bindings and emitter impl
    Suite/                # Test runner for tests/run, tests/build, tests/error
    Fuzz/                 # Differential fuzzer
```

### C.2 Porting order and milestones

Port in dependency order. Each phase adds `@test` unit tests run by `compiler/Build.sm` and compares its output against `compiler-bootstrap/`.

1. **Setup, source, diagnostics and targets**
   - [x] Create `compiler/Build.sm` and skeleton `compiler/main.sm` (built by `compiler-bootstrap`)
   - [x] Port `Source` (`source/source.odin`) and `Diag` (`diag/diag.odin`) using `FileSystem` and `Core.StringBuilder`
   - [x] Implement `Target` and platform folders `platforms/windows/` and `platforms/linux/` (design document, "Targets and platforms")
   - [x] Unit tests with `FileSystem(impl = "Memory")` and `TrackingAllocator` (zero leaks)

2. **Lexer, AST and parser**
   - [x] Port `Lexer` (`lexer/`, ~800 lines) using `Utf8` and `#likely`/`#unlikely`
   - [x] Port `Ast` (`ast/`, ~1,180 lines) and `Parser` (`parser/`, ~1,760 lines)
   - [x] Wire `seam tokens`, `seam parse` and `seam check <file|dir>` in `main.sm`
   - [x] Milestone: `seam check seam-sketch` passes with zero errors, and `seam tokens` / `seam parse` match `compiler-bootstrap` on the test corpus

3. **Type system and layout**
   - [x] Port `Types` (`types/`, ~990 lines) using `HashMap` for interning
   - [x] Translate C struct layout, `#bits` bitfield layout (Windows x64 and System V), zero-size types and implicit conversion rules
   - [x] Milestone: type layout and bitfield unit tests match `compiler-bootstrap` and `clang`

4. **Semantic checker**
   - [x] Port `Check` (`check/`, ~21,800 lines) in focused files inside `compiler/modules/Check/`:
     - [x] Module resolution, `Prelude` (`Memory`, `Rand`), `#import`, `#load`, `#scope_file` (via `FileSystem` interface)
     - [x] Out-of-order wait-and-resume solver and cycle detection
     - [x] Declarations, constants, folding, range checks, expressions, statements, `or_return`/`or_else`/`or_break`/`errdefer`, `#no_copy`, relative pointers, `using`
     - [x] Procedure and operator overloading, generics (`$T`, polymorphic structs, `#modify`, `#compiles`), `TypeInfo` and typed notes
     - [x] Interfaces (`.smi`/`.sm`), static binding, instance and type identity, `shared_types` dependency check, `#where`/`#exists`, `#signature`, `checkAllImplementations`
     - [x] Metaprogramming hooks: `#run`, `#insert`, `#code`/`#unquote`, `#expand` macros, `#caller_scope`, `forExpansion`, `TypedCode`
     - [x] Compile-time tooling: `seam expand`, `seam explain-call`, expansion-chain diagnostics
   - [x] Milestone: `seam typecheck` matches `compiler-bootstrap` on all `tests/error/` golden diagnostics and `tests/run/` (the diagnostics of all 72 non-`#run` `tests/run/` and all 60 non-`#run` `tests/error/` match `compiler-bootstrap`; `seam typecheck compiler/main.sm` reports only `#run` errors; the 33 `tests/run/` and 12 `tests/error/` tests with `#run` or `#modify` await the VM)

5. **Seam IR and lowering**
   - [x] Port `IR` (`ir/`, ~2,820 lines): module, procedures, slots, blocks, typed registers, data globals with relocations, verifier and text printer
   - [x] Port `Lower` (`lower/`, ~5,440 lines): full lowering, lazy `lowerRun`, in-place result construction, `defer`/`errdefer`, debug scopes and variables (`lowerRun` is tested with the VM)
   - [x] Milestone: `seam ir` passes the IR verifier on all `tests/run/` and `seam-sketch/` (the IR of all non-`#run` `tests/run/` and `seam-sketch/` programs passes the verifier and is identical to `compiler-bootstrap`, except the procedure order in `procedures.sm`; `c_abi.sm` and `c_bits_abi.sm` need their C library; the tests with `#run`, `#insert #run` or `#modify` await the VM)

6. **Bytecode VM, FFI, comptime and workspaces**
   - [x] Port `FFI` (`ffi/`, ~110 lines): `#foreign` binding to `vendor/libffi/`
   - [x] Build the compact register bytecode VM (`VM`, replacing `interp/`):
     - [x] Lazy per-procedure lowering from Seam IR to a flat bytecode array with direct PC-relative branch targets
     - [x] Type-specialized opcodes (by kind and width) with precomputed field byte offsets and element strides
     - [x] Uniform 64-bit register file and per-procedure constant pool
     - [x] Contiguous call stack with a bump frame pointer for registers and slots (real host memory addresses for `#foreign` pointers)
     - [x] Tail-call threaded dispatch using `#tail` (one handler procedure per opcode)
     - [x] Out-of-line PC-indexed debug and span table, read only on traps, `compilerReport` and `-profile-run` (`VM.spanAt`; `-profile-run` comes with `Comptime`)
     - [x] Safepoint step-limit checks on calls and backward branches instead of every instruction
   - [x] Port `Comptime` (`comptime/`, ~2,880 lines): `#run`, result serialization with relocations, `#foreign` via `libffi`, `-trace-run` and `-profile-run`
     - `seam ir` of the Seam compiler gives the same IR as the bootstrap for `tests/run` and `tests/error`, except: `allocator_protocol` and `strings` (the Seam `Lower` folds `.Count` and removes a dead load), `overloading` (warning order), `struct_constants`, `code_nodes`, `insert_code`, `insert_string` and `interface_insert` (the same procedures and strings in another order), and `c_abi`, `c_bits_abi`, `run_ffi` (they need their C library; `run_ffi` is the same with it)
   - [x] Port `Workspace` (`workspace/`, ~880 lines): `Build.sm` workspaces, message loop, `#compiler` procedures, `compilerReadFile`/`compilerListFiles`/`compilerGetEnv`
     - `typecheck`, `expand`, `explain-call` and `ir` run through workspaces; arguments after a lone `-` are `CompileTimeCommandLine`
     - `seam typecheck` of the Seam compiler gives the same output as the bootstrap for `tests/build`, `tests/run` and `tests/error` (paths normalized), except the exceptions of `Comptime`; the write phases (`PreWriteExecutable`, `PostWriteExecutable`) wait for a backend at `Workspace.OutputHook`
   - [x] Milestone: all `#run` tests and `tests/build/` pass in the Seam compiler (`seam test-suite` of the Seam compiler: 108 of 108 `tests/run` and 13 of 13 `tests/build`)

7. **Lowered IR, codegen and LLVM backend**
   - [x] Port `LIR` (`lir/`, ~1,630 lines): types, instructions, verifier and text printer
   - [x] Port `Codegen` (`codegen/`, ~2,510 lines): Seam ABI, C ABI, slots, checks, division and shift traps, atomics, constants with relocations, debug info metadata
     - `seam lir` of the Seam compiler gives the same Lowered IR as the bootstrap for `tests/run` on Windows x64 and Linux x64 (the paths of the `.seam.file` globals normalized), with the C libraries of `c_abi`, `c_bits_abi` and `run_ffi`, except the programs with the IR exceptions of `Comptime` and `procedures` (the procedure order of milestone 5)
   - [x] Define `Backend.smi` interface and implement `Backend/LLVM` (`llvmc/` ~355 lines as `#foreign` LLVM 23 C API bindings + `llvm/` ~3,490 lines)
     - `Backend.smi` has `writeObject` and `moduleText`; `Build` writes Lowered IR, object and link in one hook; `seam build` and `seam run` use it
   - [x] Connect `Backend/LLVM` to `platforms/windows/` and `platforms/linux/` for target triple, data layout, runtime and linking
     - The triple and CPU come from the SDK; a unit test checks that the SDK data layout equals the LLVM one. `Build` compiles `Runtime.runtimeSourceFile` through Check, Lower, Codegen and Backend and caches the object by a hash of the source and the options. `Link` finds clang and links with the SDK linker settings; it starts programs with the `Process` module
   - [x] Milestone: `seam build` and `seam run` pass `tests/run/`, `tests/build/`, `tests/error/` and `seam-sketch/` on Windows x64 and Linux x64
     - `seam test-suite` of the Seam compiler passes 108 of 108 `tests/run` (VM, debug build and release build, with the C libraries), 13 of 13 `tests/build` and 73 of 73 `tests/error` on Windows x64 and on Linux x64. `seam build seam-sketch/Build.sm` gives the same output as the bootstrap; the sketch programs are only type checked, because their modules (`Platform`, `Gfx`) are sketches

8. **Driver, test suite and differential fuzzer**
   - [x] Finish `main.sm` with `Core.CLI` and `Clock` timings (`build`, `run`, `typecheck`, `expand`, `ir`, `lir`, `explain-call`, `test-suite` and `fuzz` parse their flags with `cliParse`; `-timings` reports the phases)
   - [x] Port `Suite` (`suite/`, ~870 lines) and `Fuzz` (`fuzz/`, ~1,650 lines)
     - `Suite` runs the VM and then the debug and release executables of each `tests/run` program. `Fuzz` compares the VM with the debug and release executables; its generator gives the same programs as the bootstrap for the same seed (300 seeds compared). `Process.run` joins standard output and standard error, so the trap check looks for the message in the joined output, and a parse error has the kind `check`
   - [x] Run `seam test-suite` and `seam fuzz` against both `compiler-bootstrap` and the Seam compiler to confirm identical behavior
     - Both compilers pass 108 of 108 `tests/run`, 13 of 13 `tests/build` and 73 of 73 `tests/error`, and 100 of 100 fuzz seeds with the same counts (67 completed, 33 trapped). The Seam compiler also passes the suite and 30 fuzz seeds on Linux x64. The fuzzer found a checker error for `cast` of an `ifx` with `case` arms and a generator error (`#tail` to a procedure with other parameters); both are fixed
   - [x] Compare the buildtime of the compiler written in odin and in seam
     - Windows x64, same machine, time of the whole command: Odin compiler with `odin build -debug` 1.05 s and with `-o:speed` 35.7 s; Seam compiler with `seam build compiler/Build.sm` 7.8 s (debug) and 26.4 s (`release`). The Odin compiler builds the Seam compiler in 8.1 s (debug) and 26.6 s (release), the same as the Seam compiler. The `-o:speed` Odin executable is 3.2 MB and the release Seam executable is 2.3 MB. Compile speed of a small program: `seam typecheck` takes 80 ms (Odin, release) and 108 ms (Seam, release); `seam build` takes 326 ms in both

### C.3 Bootstrap verification (3-stage check)

- [x] Stage 1: `compiler-bootstrap` (Odin) builds `compiler/` -> `build/stage1/seam`
- [x] Stage 2: `stage1` builds `compiler/` -> `build/stage2/seam`
- [x] Stage 3: `stage2` builds `compiler/` -> `build/stage3/seam`
- [x] Stage 2 and stage 3 produce byte-identical `.ll` output (`-keep-ll`) on Windows x64 and Linux x64
- [x] Stage 2 passes `test-suite`, `check seam-sketch`, `fuzz` and debug tracking-allocator leak checks on Windows x64 and Linux x64
  - Windows x64 and Linux x64: `seam.ll` of stage 2 and stage 3 is byte-identical (61 MB on Windows). The executables differ only in the PE timestamp. Stage 2 passes 108 of 108 `tests/run`, 13 of 13 `tests/build` and 73 of 73 `tests/error`, `seam check seam-sketch` and 100 of 100 fuzz seeds, with no leak report of the tracking allocator

### C.4 Self-hosted compiler performance and runtime work

Run these after the 3-stage bootstrap is green so semantic bugs and concurrency bugs stay separate.

- [x] Multi-threaded compilation (using `Thread` and per-work-unit arenas):
  - [x] Worker thread pool with `-jobs N` (defaults to host core count; `-jobs 1` runs single-threaded)
    - `compiler/modules/Jobs`: `Pool`, `Group`, `submit`, `wait`, `forEach`. A job runs with the `HEAP` allocator and takes memory from the arena of its work unit. `-jobs N` above the core count prints a warning. `test-suite` takes `-jobs` too
  - [x] Parallel lexing and parsing per file
    - The checker reads the files that a file `#load`s or `#import`s (and the Prelude) into its source allocator and queues them before it needs them. A job lexes and parses into its own arena and diagnostics; the checker takes the result where it parsed before and appends the diagnostics there. The files stay in the source allocator because the diagnostics of a workspace point to them after its check is freed (unit test `jobsPrefetchDiagnosticsOutliveWorkspace`)
  - [x] Parallel checking of independent procedure bodies
    - When more than one procedure body is ready, `runProcBatch` (`compiler/modules/Check/draft.sm`) checks them as one batch of drafts. A draft reads the state of the check before the batch. It writes into its own output maps, diagnostics and lists, and it writes the expression types into the nodes of its body (`Ast.Node.ExprType`). The type table is behind a lock when a batch runs on more than one thread. The checker thread commits the drafts in the order of the queue: instances of polymorphic procedures (an instance that is already there replaces the instance of the draft), the maps, the flags of the entities, the diagnostics. A draft that waits or that must change shared state (a task, `#run`, a macro, `#insert`, `#interface`, a polymorphic struct) stops, and the checker thread checks that body again at its place in the order. The batches are the same for each number of threads and without a pool
    - Unit tests `jobsCheckKeepsInstances` and `jobsCheckKeepsDiagnostics`. The `.ll` of the compiler itself is byte-identical for `-jobs 1` and 12. `tools/tsan_compiler.sh` gives no report. Check of the compiler with a release compiler: 0.20 s with `-jobs 1` and 0.12 s with `-jobs 12`
  - [x] Parallel lowering to Seam IR
    - `lowerFile` with `Options.Pool`: one copy of `Lowerer` per slot, with its own arena for the procedure bodies (`IR.Module.Arenas`). The registries (procedures, globals, strings, TypeInfo globals, names), the worklist, the arrays of the module and the type table are behind one lock. `canonicalize` (`compiler/modules/Lower/canon.sm`) numbers what the workers added in the order of a walk from the procedure bodies, sets the callees of inline scopes and makes the procedure names unique, also with `-jobs 1`
    - Unit test `jobsLowerKeepsIR`. The `.ll` of the compiler itself is byte-identical for `-jobs 1`, 2, 8 and 12. Self-build with a release compiler: lower 0.21 s with `-jobs 1` and 0.08 s with `-jobs 12`
  - [x] Parallel backend code generation per module or procedure batch
    - Seam IR to Lowered IR: one worker copy of `Gen` per slot, the registries (signatures, ABIs, runtime procedures, cold wrappers, aggregate globals) behind one lock, then `canonicalize` sorts what the workers added
    - Lowered IR to objects: `compiler/modules/Backend/LLVM/split.sm` makes one LLVM module and one object file per batch of procedures (`-part-procs N` sets the least batch size, default 64, 256 for a static library). LLVM does not inline between batches, so a release build and `-jobs 1` keep one module
    - Release builds (`compiler/modules/Backend/LLVM/parts.sm`): the passes run on the whole module, then each batch generates the code of its procedures from a copy of the module. Not with a static library or the thread sanitizer. Unit test `jobsReleaseBatches`. Self-build with `- release`, `-jobs 12`: 29.2 s to 20.2 s (`docs/benchmarks.md`)
    - The debug compiler verifies the Lowered IR of the procedures in batches on the pool (`LIR.verifyOnPool`), with the errors of `LIR.verify` in the same order
  - [x] Deterministic output and diagnostic order: `-jobs 1` and `-jobs N` produce byte-identical `.ll` output and the same diagnostics
    - `-keep-ll` writes the whole module as one text, the same for each `-jobs`. Unit tests `jobsPrefetchKeepsDiagnostics` and `jobsBuildKeepsText`; the `.ll` of the compiler itself is byte-identical for `-jobs 1`, 2 and 8
  - [x] Thread-safety tests under the thread sanitizer (`-sanitize thread` on Linux)
    - `tests/run/jobs_pool.sm` (`// suite: tsan`) and `tools/tsan_compiler.sh` (Thor task `tsan compiler`): the compiler built with the thread sanitizer compiles itself with `-jobs 8 -part-procs 4`, no report
- [x] Compiler self-build in less than 1 s (debug output, `seam build compiler/Build.sm`, release compiler, 148 files):
  - Start: `-jobs 1` 4.0 s, `-jobs 12` 2.1 to 2.7 s. A debug compiler takes 8.8 s with `-jobs 1`. With `-jobs 1`: lex and parse 0.05 s, lower 0.18 s, codegen 0.13 s, llvm emit 0.31 s, llvm obj 1.9 s, link 0.3 s, check and the build metaprogram about 1 s
  - Done: `-jobs 12` 0.95 to 0.99 s without incremental caching (152 files: load/lex/parse 0.03 s, check 0.16 to 0.18 s, lower 0.09 s, `#run` 0.02 s, codegen 0.06 s, llvm 0.35 to 0.39 s, link 0.20 s). LLVM backend skips the `default<O0>` pass pipeline when not optimizing and not sanitizing, declares signatures, procedures and globals lazily per batch, caches debug locations, `DIExpression` nodes and common integer constants, models per-procedure/slot/block costs in `split.sm`, and disposes LLVM batch memory on background threads during linking. `Check/draft.sm` merges the hot per-body maps in parallel and uses atomic work distribution. `Lower` adds per-worker caches for procedures, globals, strings and TypeInfo, batches worklist claims and parallelizes `canonicalize` renumbering. `Codegen` skips unused non-variable slots, omits slot name formatting when `-keep-ll` is off, and skips or parallelizes `canonicalize` renumbering. `Build` and `Workspace` overlap IR, Lowered IR and non-default check teardown with linking and remove temporary object files in parallel; release one-shot `seam build` exits directly after output and timings. Verified with unit tests, `test-suite` (111/111 run, 13/13 build, 74/74 error), debug `TrackingAllocator` (0 leaks), `-jobs 1` vs `-jobs 12` byte-identical `.ll`, `check seam-sketch`, and Linux WSL ThreadSanitizer (0 reports)
  - [x] Multi-threaded self-build: a build of the compiler with `-jobs` above 1 stopped with an access violation after the link. The diagnostics of the workspace pointed to source files in the freed arenas of the parse jobs
  - [x] Correct `-timings` for build metaprograms: the `check` row is negative and the number format does not handle negative values; `#run` includes the phases of the workspaces that it builds, so the phases add up to more than the wall time. Show check and the interpreter time of the metaprogram as separate rows
    - `compiler/modules/Timing`: the driving thread is in one phase at a time (`enter`, `leave`), so a check, lower or backend inside a `#run` counts only once and the rows without indent add up to the total. `#run` is the interpreter; the lowering of `#run` code is in `lower`. Worker threads give their lex and parse times to a `threads` column. `typecheck`, `ir` and `lir` take `-jobs` and print the same rows. Unit test `workspaceTimesNest`
    - Self-build with a release compiler, `-jobs 1`: check 0.36 s, lower 0.61 s (with the lowering of `#run` code), `#run` 0.02 s, backend 2.8 s
  - [x] LLVM object time: find the cost per procedure with LLVM `-time-passes` (FastISel fallbacks to SelectionDAG, CodeView debug info, size of the emitted IR). With `-jobs 12`, llvm obj adds up to 3.6 s of thread time, against 1.9 s on one thread
    - Method: clang 23 on the `-keep-ll` module with `-ftime-report`, `-ftime-trace` and `-Rpass-missed=sdagisel`. Codegen 2.06 s: X86 instruction selection 0.75 s, assembly printer 0.42 s, Live DEBUG_VALUE analysis 0.27 s, fast register allocator 0.16 s, prologue and epilogue 0.08 s, two-address 0.06 s
    - The cost is flat: about 140 µs for each procedure and 2.5 µs for each IR instruction; the 100 most expensive of the 3954 procedures take 20%. The module has 695,000 instructions: 97,000 `alloca`, 165,000 `load`, 99,000 `store`, 41,000 `memcpy` (29,000 of 16 bytes) and 26,000 `zext i1` to `i8` pairs with `trunc i8` to `i1`
    - Debug info costs 0.56 s (27%) and half of the object (11.7 MB to 6.0 MB): CodeView 0.22 s in the assembly printer, and Live DEBUG_VALUE analysis 0.27 s, which finds no `DBG_VALUE` because all variables are frame slots. LLVM has no option to skip the pass
    - FastISel: X86 FastISel does not lower Win64 arguments, so the arguments of each procedure go through SelectionDAG. Other misses: 2197 aggregate returns (`ret { i64, i64 }`), 177 `musttail` calls, `floor`, `ceil` and `trunc` intrinsics, `fptoui`. `coldcc` calls and returns missed too: `#cold` now uses `coldcc` only in optimized builds (llvm obj 2.23 s to 2.13 s)
    - `-jobs`: llvm obj thread time 2.09 s with 2 jobs, 2.81 s with 6 and 3.87 s with 12 on 6 cores with 12 hardware threads. The batches add 9% (6) and 17% (12) to the object size; `.debug$T` grows from 0.45 MB to 2.0 MB because each batch writes its types. Most of the growth is contention on the cores
  - [x] Smaller LLVM IR for debug builds: no `i1` to `i8` round trips before a branch, fewer copies of 16-byte values through temporary slots, aggregate returns that FastISel selects
    - Emitter: a compare, and And, Or and Xor of compares and the constants 0 and 1, stay `i1` for `br`, `select` and other conditions. The `zext` to `i8` is made only for another use. `zext i1` 24,553 to 5,555, `trunc i8` to `i1` 26,047 to 7,503
    - Codegen (`compiler/modules/Codegen/forward.sm`): an aggregate Load or Extract is the address of its source when no instruction can write the source before the last use (a Store into the same slot or global or through an unknown address, a call, an atomic operation). A copy from it that can overlap its destination is at most 4 loads, then the stores. A call result that the next instruction stores into a slot, and a Seam parameter that is only stored into a slot at the start of the body, go into that slot. String constants and zero values are constant parts of a call. `memcpy` 42,180 to 4,954 (16 bytes: 29,731 to 1,655), `alloca` 97,383 to 65,331, executable 5.8 MB to 4.7 MB
    - X86 FastISel selects a return only with one return location, so `ret { i64, i64 }` stays with SelectionDAG; only a change of the Seam ABI removes it. The return of more than one part is in a block of its own, so the other instructions of its block stay with FastISel (clang on the same module: 1 to 2% less time)
    - Self-build with a release compiler, `-jobs 1`: llvm obj 2.02 s to 1.73 s, total 3.40 s to 3.07 s
  - [x] Profile the checker (about 1 s) and remove the hot spots before the parallel checking of procedure bodies
    - `perf` in WSL on a Linux release compiler, with the typecheck of the compiler (`compiler/main.sm` with `DEBUG` and `TESTING`). Hot spots: the scheduler scanned all tasks before each procedure body (it now scans only the parked tasks, in the same order), `Types.procType` and `Types.tuple` searched all interned types (now a hash index), `lowerRun` walked all definitions for the names of procedures (the checker records them now), a `#run` that waited for a body lowered all reachable bodies before each retry (lazy lowering stops at the first unchecked body), scopes made three hash maps each, and failed overload trials formatted their errors (15,000 in this check)
    - Typecheck of the compiler (release, Windows, `-jobs 1`): check 330 ms to 200 ms, lowering of `#run` code 210 ms to 26 ms. Self-build, `-jobs 1`: check 0.36 s to 0.22 s, lower 0.61 s to 0.26 s; `-jobs 12`: total 1.9 s to 1.3 s. The rest of the profile is flat: hash maps of the checker output, lex and parse, and page faults for new arena memory
  - [x] Link time (0.3 s, up to 0.8 s with `-jobs 12`): linker and PDB options
    - Link step 0.33 s with each `-jobs` (0.8 s with `-jobs 12` does not occur again): `clang --version` on each build 0.09 s, the clang driver 0.07 s, `lld-link` 0.17 s. In `lld-link`: PDB 94 ms (symbol merging 46 ms, commit to disk 25 ms), input files 23 ms; 72 ms without `-debug`. 12 objects add 10 ms. `/debug:ghash` and `/threads` do not change the time
    - Link cache (`compiler/modules/Link`): the first link runs `clang --version` and `clang -###` and keeps the linker command in `seam-cache`, with markers for the input objects and the output path. The key is the driver arguments without the inputs and the output, and `PATH`; the size of the linker executable must stay the same. Later links run the linker without clang. Link step 0.33 s to 0.19 s; `test-suite` 104 s to 68 s on Windows
- [x] Remove C runtime and `libc` dependencies where possible (macOS keeps `libSystem` because it has no stable syscall ABI; the compiler binary still links `libLLVM` and `libffi` until stage E replaces them):
  - [x] Replace `runtime/seam_runtime.c` with Seam runtime code in `compiler/modules/Runtime/` (traps, string compare; no C runtime source in the self-hosted compiler)
  - [x] Windows: drop `libc` / CRT from Seam programs (use Win32 system DLLs, with `kernel32` `HeapAlloc` / `HeapReAlloc` / `HeapFree` until the native heap allocator replaces it)
    - Programs without `#library` and without `libc` / `libm` link with `-nostdlib`: `Codegen` adds the entry `mainCRTStartup` (C `main`, then `__seam_exit`), the runtime gives the TLS directory, `_fltused` and the rounding procedures, the functions get `"no-builtins"`, and `Build` caches import libraries of `ntdll.dll` (memory procedures, `__chkstk`) and `ucrtbase.dll` (`fma`, `fmaf`). The Prelude heap uses `HeapAlloc` with an offset header. A hello world is 79 KB and imports `KERNEL32` and `ntdll`
  - Linux keeps `libc` until the native heap allocator exists: see "Native heap allocator"
- [x] Incremental builds via content hashes: object files and `#run` results keyed by input hashes (with declared `#run` inputs; a `#run` with untracked `#foreign` calls is not cached). Design document, "Build cache"
  - Check and lowering run on each build (the checker reads the whole program), so the cache keeps the object files instead of per-module Seam IR
  - Objects (`compiler/modules/Backend/LLVM/cache.sm`): a debug build of a module with 1024 or more procedures has one batch for each source file (`planFiles`). The key hashes the Lowered IR of the batch (procedures, declarations, globals, debug types, line numbers), the options and the LLVM version; a hit needs no LLVM work and the linker reads the object in `seam-cache/objects`. Symbols are stable: globals have the name of their declaration (TypeInfo globals the name of their type), private constants of a batch have no names, a batch declares only the procedures it uses. A compiler with `Verify` compares the bitcode hash on each hit. Unit test `jobsObjectCacheKeepsBatches`
  - `#run` (`compiler/modules/Comptime/cache.sm`): the key hashes the Seam IR, the result type and the compiler executable; the entry keeps the declared inputs with the hash of their values, the result and the output. Not kept: `#foreign` calls, other `Compiler` procedures, `#modify`, results with pointers. `-trace-run` shows "(from the cache)". Unit test `comptimeRunCache`
  - `-no-cache` turns both off. Self-build with a release compiler on Windows: `-jobs 1` 3.3 s without the cache, 1.1 s with all objects from the cache, 1.3 s after a change in one checker file; `-jobs 12` 1.25 s and 0.8 to 0.9 s. `test-suite`: 66 s without the cache, 68 s with an empty cache, 32 s with a full cache
  - The hash of the compiler executable for the `#run` keys (`Link.hashFile`) reads the file in blocks and hashes four lanes of 8 bytes; a `#run` with a pointer result gets no key. With LLVM linked statically the executable has 44 MB. Windows, release compiler, medians: a small program with a `#run` 158 ms to 96 ms (15 runs), self-build with all objects from the cache 1,593 ms to 1,530 ms (9 runs, 2026-12-25)
- [x] Remove old entries of `seam-cache`: a hit sets the modification time of the entry (`Link.useCacheEntry`); once per day (`seam-cache/trim.txt`) a build removes the entries not used for 7 days (`Link.trimCache`); `seam clean-cache` removes the cache. `FileSystem` gives `DirEntry.ModificationTime` and `setModificationTime`. Unit test `cacheTrimRemovesOldEntries`, run tests `fs` and `fs_os`
- [x] Compile-speed benchmarks (after self-hosting): run the same benchmarks with a release build of the stage 2 Seam compiler over multiple runs (both `-jobs 1` and multi-threaded) and compare average compile times (total and per-phase) against the Odin baseline (`docs/benchmarks.md`, "Stage C"; `tools/bench/run_bench.ps1 -Jobs N`):
  - [x] Building the standard library into a library (`stdlib-lib -O0`: Odin 452 ms, Seam 335 ms with `-jobs 1` and 191 ms with `-jobs 12`; `-O2`: 545, 478 and 464 ms)
  - [x] Compiling `seam-sketch` and larger multi-module projects (`seam-sketch -O0`: 357 ms against 144 ms; `multi100`: 3,762 ms against 2,832 ms with `-jobs 1` and 778 ms with `-jobs 12`)
  - [x] Compiling the Seam compiler itself (cold build and incremental build with the content-hash cache) (cold: Odin 4.34 s, Seam 3.10 s with `-jobs 1` and 1.00 s with `-jobs 12`; with the cache: 1.06 s and 0.68 s without a change, 1.12 s and 0.71 s after a change in one file)
  - [x] Heavy `#run` workload comparing the bytecode VM against the Odin IR interpreter (`tools/bench/run_heavy.sm`: `#run` 11,122 ms in the interpreter, 1,012 ms in the VM)

Next steps for the compile time (measured 2026-12-29 on Windows, `docs/benchmarks.md`, "Object batches of release builds and `#run` spaces"):

- [ ] Debug builds of the compiler link LLVM as a DLL; release builds keep the static `LLVM.lib`
  - The link takes 1.1 s of the 2.1 s debug self-build with `-jobs 12`, and 1.0 s of 1.5 s with all objects from the cache. The number of Seam objects does not change it (1 object: 1.09 s)
  - Make a prototype and measure the link first; the gain is not known. It needs an LLVM DLL that exports the C API, next to the debug compiler
- [ ] Release builds run the late LLVM function passes in batches on the threads
  - The passes take 16 s of the 20 s release self-build with `-jobs 12`, on one thread. The late function passes are about 30 percent of the pass time, so the limit of the gain is about 4 s
  - Costs to check: the batches lose alias information of the globals, so the code can be slower, and the code depends on `-jobs`

## Stage D: Swap

- [x] The Seam compiler (`compiler/`) is the only compiler in development
- [x] `compiler-bootstrap/` and `runtime/seam_runtime.c` (used only by it) are removed. The git history keeps them; the branch `bootstrap-end` and the release `v0.1.0-bootstrap` keep an earlier state
- [x] Update CI (`.github/workflows/ci.yml`) so the Seam compiler is the primary build, test and release pipeline
  - Jobs `windows-x64` and `linux-x64`: stage 0 builds stage 1, stage 1 builds stage 2 and stage 2 builds stage 3; the `.ll` of stage 2 and stage 3 must be byte-identical (`-keep-ll`). Stage 2 runs the unit tests (`compiler/Build.sm - test`), `test-suite` and `check examples`, and builds the optimized compiler of the release archive (`seam`, `modules/`, `examples/`, license files). A tag build passes `version=<tag>` to `compiler/Build.sm`, other builds `dev-<commit>`; `seam version` prints it with the host target and the LLVM version
  - The jobs of the ARM64 and macOS ports are removed: the Seam compiler has no target for them (see "Ports: ARM64 and macOS")
- [x] Bootstrap path for new checkouts: a chain of tagged releases (design document, "Bootstrap"). `tools/bootstrap.sh` downloads the latest release into `build/stage0`. The chain starts at `v0.1.1-bootstrap`, the Seam compiler of the last commit with the Odin compiler (its stage 0); `v0.2.0` is the first release that the chain builds

### Compiler bugs found by the UI sketch

- [x] Object cache: cost batches (`planParts`) had no `ProcNeeded`, `GlobalNeeded` and `GlobalDefined`, so `hashModule` failed a bounds check in a cached debug build on threads of a module with 512 to 1023 procedures (`seam run seam-sketch/examples/macros.sm`). With a cache, `planParts` now makes its plans with `makePlans`
- [x] A `for` over a type with a `forExpansion`, inside the `Code` block of an `#expand` macro (`wrap { for list { use(it); } }`), gave "undeclared name 'it'". The backticked names of an expansion now get the hygiene of the code that has the call (`CallSites`), also for other macros in a block
- [x] `p[i]` on a pointer is `(p + i).*`, without a bounds check
- [x] The `#run` cache gave a wrong result for a `#run` of type `Code`: a `Code` value is a handle that is valid only in its check. A result that holds `Code` is not kept
- [x] A module parameter of a type that is not supported (`BACKING := HEAP`) gives an error. A schema that waits for a declaration is read again, not kept
- [x] `c.name` of a `#caller_scope` parameter finds the local declarations of a `Code` block (`wrap { y := 5; show(); }`, where `show` uses `c.y`)

### Compiler bugs found by the analysis

- [x] A global `a, b := f();` runs its initializer; the initializer of a global can call `#compile_time` procedures
- [x] Constants: `f32` precision at each operation, errors for values that do not fit, an exact float in `#insert`, an untyped float without a fraction part converts to an int type
- [x] By-reference arguments: operands of operators are evaluated one time, a swizzle is a value, the wrappers of `#export_instance` and `#plugin` follow the by-reference rules, `#tail` rejects pointers into its frame through spread arrays, slices and defaults
- [x] Macros: `or_return`, `or_break` and `` `return `` in a `Code` block leave the code that they are written in; `` `defer `` runs at each exit and only when the macro reached it; `#insert(break = ...)` also replaces `or_break`; a deferred statement keeps the bounds checks of its `defer`
- [x] Vectors in constant aggregates and in `#run` results; one relocation for a pointer slot that two types reach
- [x] Relative pointers keep their target when a value moves; an offset out of range traps in debug builds and `#run`
- [x] `errdefer` in a macro body: the checker looks at the last result of the macro
- [x] `seam expand` prints the replacement of `or_break`
- [x] Replacements of `#insert` reach the blocks that the body gives to other macros
- [x] `#run` results with relative pointers that are not null
- [x] A float to integer cast out of range at runtime: traps in debug builds and `#run`, saturates in release builds (`llvm.fptosi.sat` / `llvm.fptoui.sat`)
- [x] `#tail` accepts all valid by-reference arguments: an element of a dynamic array (`list[0]`), a field through a relative pointer, an `ifx` between two valid places
- [x] An error in the initializer of a global `a, b := f();` is reported one time, not for each name

### Open after the analysis fixes

Compiler:

- [x] `struct #align(N)` is parsed but has no effect and gives no error. After that, `CBindings` can use it for C types with an alignment attribute
- [x] `.Count` of an array evaluates a dereference or an index (design document, "Array `.Count` and bounds checks"): `p.*.Count` and `a[i].Count` are constants now, so a null `p` gives no error
- [x] `compilerGetCode` of a changed `CodeArrayType` keeps `#simd`: the node has no field for it
- [x] `y: s64;` in an `.smi` file gives no error. Not known if this is intended (decided: compile error in `.smi` files)

Memory:

- [x] `HashMap` tests the result of its allocator: out of memory is a null access now
- [x] `tempRewindUnlessTemp` does not see an arena that has its chunks in `TEMP`: `Font` (`loadFile`, `rasterizeGlyph`, `shape`, `hbShape`) and `convertTTF` free their result with such an arena

Loaders (memory and time for bad files):

- [x] `Model`: many references to one large accessor, image or curve copy it each time. Needs arrays that the scene shares
- [x] `Model`: triangulation of one very large polygon and OBJ files with very many objects can be quadratic (from reading, not measured)
- [x] `Image`: a GIF with many small frames on a large canvas needs the canvas size for each frame. Needs a limit in `LoadOptions`
- [x] `XML`: the lookup of entities and attribute declarations is linear (from reading, not measured)

UI:

- [x] `inspectList`: when the program removes an element of the list, the state of the widgets stays with the index
- [x] `textInput` of a string writes its old text over a value that the program changed while the field has the focus (from reading, not run)

`CBindings`:

- [x] Packed C structs are opaque, because Seam has no directive for them
- [x] A struct that a header uses only through a pointer and never declares is an undeclared name in the output

Tests:

- [ ] The Wayland and X11 code of `Window` has no test in the suite, because it needs a display server

To decide with the user:

- [x] A `#pack` directive for structs (decided: `struct #pack` and `struct #pack(N)`)
- [x] The default of `MaxEntityExpansions` in `XML`: 65536 for each document now, before 4096 for each text node (decided: keep 65536 per document)

### Bugs and gaps found by the examples

- [x] `#export_instance`: the header declares the exported constants with `SEAM_IMPORT` (`__declspec(dllimport)` on Windows, `SEAM_STATIC` for the static library), so a C program links them
- [x] `assert(condition, format, values)` gives the location of its call
- [x] `close(null)` of `Net` does nothing in every impl
- [x] `Math`, `Strings` and `SOA` give no warnings in a program that imports them
- [x] `#char "x"`, `T.[...]` with the count from the elements, implicit `[N] T` to `[] T` (also for a `[] $T` parameter)
- [x] `Process.arguments()`; the compiler driver uses it
- [x] `#export_instance` `header` starts at the build directory; a created workspace finds `modules/` next to its first file; `compilerWorkingDirectory()`
- [x] `OutputPath` and `ImportPath` of `BuildOptions` start at the build directory; `getBuildOptions` gives absolute paths

### New features in the compiler

Stage 0 is the latest release. Tag a release that has these features (`v0.4.0` has all of them), then use them in `compiler/` and `modules/`:

- [x] `OutputPath` and `ImportPath` of `BuildOptions` start at the build directory. `compiler/Build.sm` makes `out=` absolute with `compilerWorkingDirectory()`
- [x] `p[i]` on a pointer instead of `(p + i).*` (about 50 places in `compiler/` and `modules/`)
- [x] `#char "x"` instead of a number with a `// 'x'` comment (about 30 places)
- [x] `T.[...]` without a count instead of `[N] T.[...]` (about 260 places)
- [x] `[N] T` as a `[] T` argument instead of `a[0..<a.Count]` (about 40 places)
- [x] Slice literals (`[] T.[...]`, and `.[...]` where a `[] T` is expected) instead of a local array and `a[0..<N]` (about 210 places in `compiler/`). They need `v0.4.0` or later as stage 0
- [x] `#simd` types and the `Simd` module in the hot loops of the compiler: lexer (identifier and whitespace scans), `Strings` (byte search, compare), hashing in `HashMap` and `Link`, `zeroBytes` and `copyBytes`. Measure each change with the compile-speed benchmarks; keep the scalar code where SIMD is not faster
  - Lexer: the scan to the end of a line comment uses 16-byte vectors: lex time 5 to 7 percent less (typecheck of the compiler and of `single-93k`, median of 25 runs). A vector identifier scan made the lex time of `single-93k` 4 percent more (identifiers are short) and is not used
  - `Strings` byte search and compare: not in the hot paths of the compiler (string `==` is `__seam_str_eq` of the runtime). Scalar
  - `zeroBytes` and `copyBytes` call `RtlZeroMemory` / `memset` and `RtlMoveMemory` / `memmove`, which use vectors. Unchanged
  - Hashing: `wyhash` (`HashMap`) uses 64 x 64 -> 128 bit multiplies, FNV-1a (`Link.hashBytes`) has a dependency from each byte to the next. Neither maps to vector lanes. `Link.hashBytes` hashes the LLVM bitcode of each batch one byte at a time; `wyhash` there is faster, but it changes the cache keys
  - No count-trailing-zeros intrinsic: the lexer finds the first lane of a mask with a de Bruijn multiply (`firstLane`)´

### Improve `#run` speed

Run after the swap, before stage F. Measure with `#run` benchmarks (many small `#run` / `#modify` blocks and heavy compute loops) before and after each change.

Bottlenecks (2026-12-16, `perf` on Linux with a release compiler with debug info, `-jobs 1`, `run-many` and `run-heavy` of `docs/benchmarks.md`):

- `run-many`: `Comptime.evaluate` is 89 percent of the time, `Lower.lowerWorklist` 68 percent. A `#run` that calls only a small procedure lowers about 60 procedures: the default `Context` value refers to `Memory.heapProc`, `Core.defaultLogProc` and `Core.defaultAssertionFailed`, and through them to the heap allocator, the virtual arena, temporary storage and the `Core` formatter (`formatValue`, `formatToBuilder`, `append*`). A `#modify` block without calls lowers 64 procedures. Calls to `tprint` in the blocks do not change the lowering time
- `run-many`: 60 of 100 `lowerRun` calls (10 units) stop at a procedure whose body is not checked. The checker yields, and the next attempt lowers the module again from the start
- `run-many`: memory is 30 to 35 percent. `arenaPush` gets new blocks from the heap (`malloc`, `brk`) 30 percent, `growArray` in `IR.emit` and `IR.cloneArgs` 20 percent (an arena keeps the old array), kernel page faults on new pages 26 percent, `munmap` of the VM reservations and the arena blocks 8 percent. The evaluate arena starts at 64 KiB for each `#run`
- `run-many`: VM start (`VM.init`, bytecode of the called procedures) 3.4 percent, VM execution 5 percent
- `run-heavy`: the VM handlers are 95 percent. `hMov` 20 percent, `hBrIfNot` 8 percent (after a separate compare: `hLeS64`, `hLtS64`, `hEqI`), address and bounds operations (`hFieldAddr`, `hIndexAddr`, `hBoundsCheck`, `hFrameAddr`) 12 percent, aggregate copies (`hLoadAgg`, `hCopy`, `hStoreAgg`) 8 percent. `fnvText` (100,000 `tprint` calls in the VM) is 405 ms of the 1,065 ms

- [x] Add `#run` benchmarks covering both workloads: many small `#run` / `#modify` / `#insert` blocks (startup and lowering bound) and heavy compute `#run` loops (VM execution bound); record baseline numbers in `docs/benchmarks.md` (`run-many`: `tools/gen_bench -run 1000`, 4,000 calls, 3,579 ms, of which lower 2,406 ms and `#run` 632 ms; `run-heavy`: 1,220 ms, of which `#run` 1,090 ms; `tools/bench/run_bench.ps1 -Only run-`)
- [x] Reuse comptime state across `#run` and `#modify` calls in a workspace (`compiler/modules/Comptime/`, `compiler/modules/Lower/`, `compiler/modules/VM/`):
  - [x] Keep one persistent `IR.Module` for each check (`Lower.Session`, in `Comptime.State`) so shared helper procedures (`Core`, `Strings`, `Memory`, `Math`) are lowered to Seam IR once instead of on every `#run`. This includes the about 60 procedures of the default `Context` value. A `#run` inside another one uses a module of its own
  - [x] Keep the `VM.Program` between the `#run` blocks too: one `VM.Machine` for the shared module (`Comptime.State.Machine`). `VM.begin` adds the strings and globals that the module got after the last run. Their addresses do not change, so the bytecode stays valid. A new check (`Lower.Session.Serial`) makes the machine again. A nested `#run` has a machine of its own
  - [x] Do not lower again from the start when a body is not checked: the procedures that an earlier `#run` lowered stay in the module (`Lower.lowerRunIn`). A `#run` that reaches a body that is not checked gets `Missing`, and `Lower.rollback` removes what it added
  - [x] Use one arena for the `#run` memory of the host (`Comptime.State.Scratch`) and rewind it after each `#run`, so its chunks stay committed. The module has its own arena that lives as long as the check
  - [x] Reduce `growArray` copies in `IR.emit` and `IR.cloneArgs`: `IR.reserveBody` reserves the instruction arrays from the size of the body, and a new block has room for 4 instructions
  - [x] The key of the `#run` cache is the IR that the `#run` reaches (`Lower.closureText`), not the whole module
  - [x] Reuse the VM `Stack` and `Data` virtual arenas instead of reserving and releasing `4 GiB` + `64 GiB` of virtual memory per `#run`. Strings, globals, the initial bytes of the globals and the allocations are parts of one reservation, in a fixed address order, so the order of the blocks of a `#run` result does not depend on the OS
  - [x] Keep `#run` isolation by resetting mutable globals from an initial snapshot and keeping read-only string constants in place (`VM.begin`: all globals from `Machine.Initial`; the allocations are rewound; each run resolves its C functions again, so the `#run` record has the C functions that it calls)
  - [x] Replace the linear scan in `VM.regionOf` with binary search over sorted global and string address ranges so result serialization scales with module size
- [x] Reduce per-call frame overhead and bytecode count in `compiler/modules/VM/`:
  - [x] No constants in the frame: a constant is an immediate of the instruction, or `MovImm` puts it into a register once for each block that needs it
  - [x] Zero only the slots that a call can read before a write (`slotsToZero`) instead of the entire frame body
  - [x] Compact frames (`compiler/modules/VM/frame.sm`): registers, temporaries and aggregate values that are not live at the same time share frame offsets. Stack slots keep their bytes, because code can hold their address
  - [x] Fold constant `FieldAddr` and `IndexAddr` offsets into `LoadU8..Load64` and `Store8..Store64`
  - [x] Coalesce redundant slot `Mov` instructions (a value is named in its slot or made in it; a `Mov` of a register to itself is removed), fused compare and branch (`BrLtS64`, `BrLeS64`, `BrEqI`, `BrNeI` and others, also with an immediate) and `AddImm64`, `SubImm64`
- [x] Speed up VM dispatch and hot operations (`compiler/modules/VM/exec.sm`, `machine.sm`):
  - [x] Direct-threaded bytecode: `threadCode` replaces each opcode by the 32-bit distance of its handler from `handlerBase`. It is faster than the table-indexed `#tail` dispatch, and not slower than 64-bit handler pointers in the instruction stream, which need one more word for each instruction (`docs/benchmarks.md`, "Direct-threaded VM dispatch")
  - [x] One read of the address in `hStore8..hStore64`. The slow paths of the hot handlers are `#tail` calls, so the fast paths have no stack frame, and the hot fields of `Machine` are together. `Budget` stays in `Machine`: a VM without the step count is not faster, so a handler argument for it cannot help
  - [x] VM builtins for `copyBytes`, `copyMemory`, `zeroBytes` and `zeroMemory`. There is no `compareBytes` procedure in `Memory`: the string compares (`EqStr`, `NeStr`, `LtStr`, `LeStr`) read 8 bytes at a time
- [x] Profile the `Core` formatter in the VM (`fnvText` in `run-heavy`) and remove the most expensive steps. The formatter runs 361 VM instructions for each `tprint`, before 649 (`docs/benchmarks.md`, "`Core` formatter in the VM"):
  - [x] `builderAppendBytes` and `builderToString` copy with `copyBytes`, which is a VM builtin, not with a byte loop
  - [x] `appendU64` and `appendPointer` write the digits from the end of the buffer and append them in one call, not in one call for each digit
  - [x] A read of one field of a dynamic array in memory (`b.Buffer.Count`) loads the field, not the 40 bytes of the array (`Lower.lowerSelector`)
  - [x] `formatToBuilder` compares a character with an immediate. `readSignedInt` and `readUnsignedInt` test the size 8 first

## Stage F: Language phase 6 and standard modules

Phase 6 and the standard modules run on the LLVM backend first. Stage E adds the Seam backend after the Solver module, and phase 7 follows stage E.

### Native heap allocator (standard modules)

A heap allocator written in Seam, faster than the platform `malloc` and thread safe. It is a standard module, not a language feature. It needs threads and atomics (phase 1) and the `OSMemory` interface (phase 3).

The module is `modules/Heap/` (`HEAP_NATIVE`, `nativeHeapProc`, `heapCollect`, `heapStatistics`; module parameters `CHECKS` and `PURGE_DELAY_MS`). Tests `tests/run/heap_native*.sm` and `tests/build/heap_double_free.sm`; `heap_native_threads.sm` and the stress tests run under the thread sanitizer.

- [x] Size classes for small allocations; one page group per size class with a free list
  - A heap gets 4 MiB segments (aligned, so a block finds its segment from its address) of 64 slices of 64 KiB; slice 0 holds the segment header. 28 classes to 4 KiB: 16-byte steps to 128 bytes, then 4 classes for each power of two; a page of a class is 1 slice. Blocks to 128 KiB are runs of 4 KiB units in pages of 16 slices (span pages), which all these sizes share. A page gives out its free list first, then blocks that were never given out (zero when its slices were not used before). An alignment above 16 rounds the size up to the alignment, so the block of the class is aligned
- [x] One heap per thread: allocation and free from the own thread take no lock (`#thread_local` pointer; the heap is OS memory, so it stays valid after its thread ends)
- [x] Remote free: a free from another thread goes to an atomic list of the owning heap, which collects it at its next allocation
- [x] Large allocations go directly to `OSMemory` reserve and commit (blocks above 128 KiB; a segment of their own, released on `free` from any thread)
- [x] Empty pages return to the OS after a delay; a heap of a finished thread is given to another thread
  - An empty page gives its slices back to its segment when its class has other pages. The slices stay committed for `PURGE_DELAY_MS` (200); the next page event of the heap after the delay retires the empty pages that are alone in their class, decommits the waiting slices and releases the segments without pages. `heapCollect` does this without the delay
  - A thread exit callback (FLS on Windows, a `pthread` key on POSIX) collects the remote frees of the heap, gives its empty memory back and puts the heap on a list under a mutex. A new thread takes a heap from the list before it makes one
- [x] `RESIZE` in place when the size class or the committed pages allow it; `CAPS` reports what the heap supports (`.Free`)
- [x] Works with the tracking allocator (wrapped like every other allocator)
- [x] Tests: free from other threads, double free in debug builds, fragmentation, release of memory to the OS, a stress test under the thread sanitizer
  - `CHECKS = true` marks a free block with a value made from its address and stops the program on a second free, or on a free into a page that is not in use (not for large blocks)
- [x] Benchmarks against the platform `malloc` and `mimalloc` on Windows and Linux: single thread, many threads, producer and consumer threads (`tools/bench/heap_bench.sm`, `docs/benchmarks.md`, "Heap allocators")
  - `HEAP_NATIVE` is faster than the platform heap in each workload on both systems. mimalloc is faster in `producer-consumer` on both systems and in `pairs` on Windows
- [ ] It is the default `context.Allocator` since 2026-12-25 ("The switch"). The open targets are in "Native heap: open targets"
  - [x] Measure: extend `tools/bench/heap_bench.sm` before a change to the allocator
    - Report the median and the spread of 5 runs, not only the fastest run
    - Report the peak committed memory of each workload (`GetProcessMemoryInfo` `PeakPagefileUsage` on Windows, `VmHWM` of `/proc/self/status` on Linux), next to the time
    - Add workloads: `resize` (dynamic arrays that grow with `arrayAdd` to 1 to 100,000 elements), `burst` (all threads allocate 1,000,000 blocks, then free all; shows the release of memory), `cross` (each thread frees random blocks of all other threads), `larson` (threads hand their blocks to the next thread that starts), `aligned` (alignments 32 to 4,096)
    - Add a real workload: a build of the compiler (`compiler/Build.sm`, `-jobs 1` and `-jobs 12`) with `HEAP_NATIVE` as `context.Allocator` against `HEAP`: wall time and peak memory
    - Run Linux on a host without WSL too when one is available; write the host in `docs/benchmarks.md`
    - Done: each run is a child process (median and spread of 5 runs, peak memory of the workload); the new workloads; `heap_bench --measure` and `tools/bench/heap_compiler.sh` for the compiler build. No Linux host without WSL was available: run it when one is. Results in `docs/benchmarks.md`, "Heap allocators": `native` is slower than `platform` in `resize` on Linux; mimalloc is more than 5 percent faster in `pairs`, `producer-consumer`, `resize`, `burst` and `larson`; the peak memory of `native` is far above `platform` in `producer-consumer` and `cross`; the compiler build has the same time (Linux `-jobs 12`: 5 percent slower) and 15 percent more peak memory on Windows
  - [x] Speed: remote free
    - Each page gets its own atomic list of blocks that other threads freed (`ThreadFree`), so the owner does not find the page of each block again. A page with remote frees goes on a list of the heap one time (a flag in the low bits of `ThreadFree`, as in mimalloc's delayed free), so the allocation path still reads one word to know that there is work
    - The owner takes the list of a page when the page has no local free blocks, not at each allocation
    - Target: `producer-consumer` and `cross` at or below mimalloc on both systems
    - Done: `ThreadFree`, `RemotePages` of the heap and `QUEUED`; `FlagOwned` marks a page that is not on `RemotePages`, so only the owner clears the flag and a page is never on the list two times. Both targets are met (`docs/benchmarks.md`, "Remote free for each page"). The thread sanitizer is clean for `tests/run/heap_native_threads.sm` and for `producer-consumer`, `cross`, `larson` and `burst` of the benchmark
  - [x] Speed: fast path of allocation and free
    - Look at the optimized LLVM IR and assembly of `nativeHeapProc` (`-keep-ll`, `llvm-objdump -d`) before a change. Count the loads, branches and calls of `pairs`
    - A table from `(size + 15) / 16` to the size class for sizes to 1,024 bytes; `highestBit` only above. `countLeadingZeros` and `popCount` intrinsics need a language change: propose them in the design document first (they replace `highestBit` and `sliceCount`)
    - `#force_inline` of the fast path into `nativeHeapProc`; the slow path (`pageWithSpace`, `newPage`, `collectRemoteFrees`) stays `#cold` and out of line
    - Free: one test of a segment flag for "own thread, not large, no aligned blocks"; the other cases go to a slow path
    - Zero fill: zero a block from the free list with stores of 16 bytes for blocks to 256 bytes instead of a `memset` call; blocks that were never given out and pages from the OS need no zero fill
    - Windows: measure the cost of the `#thread_local` access (`_tls_index` and the TLS array) in `pairs`. If it is the difference to mimalloc, look at a TLS slot at a fixed offset of the TEB
    - `newPage` commits only the slices that are not committed (`@Speed` in the code); `findSlices` with bit operations instead of a loop over 64 bits
    - Target: `pairs` and `single` at or below mimalloc on both systems
    - Done: `FAST_CLASS` (`#run`) to 1,024 bytes, inline fast paths with `allocateSlow`, `freeSlow` and `pageEvent` as `#cold`, `HeapSegment.OwnerHeap`, `zeroSmall`, `commitSlices` and a `findSlices` with bit operations. Both targets are met (`docs/benchmarks.md`, "Fast path of allocation and free"). Not done: the `countLeadingZeros` and `popCount` intrinsics (a language change that needs a decision of the user; `highestBit` and `sliceCount` are not on the fast path), and the TLS slot at a fixed offset of the TEB (`pairs` on Windows is below mimalloc with `#thread_local`)
  - [x] Speed: large blocks and resize
    - A cache of freed large segments for each thread (a few, at most 64 MiB, released after `PURGE_DELAY_MS`), so `large` does not call the OS for each block
    - Resize of a block of a page to a larger class takes the next page block when it is free; resize of a large block that cannot grow in place uses `mremap` on Linux
    - Done: `ThreadHeap.LargeCache` (`LARGE_CACHE_COUNT`, `LARGE_CACHE_MAX`, `LARGE_ZERO_MAX`), released by `purge`; `HeapStats.LargeCached`; test in `tests/run/heap_native.sm`. `resize` is faster than `platform` on both systems and within 5 percent of mimalloc (`docs/benchmarks.md`, "Cache of large segments"). Not done: the next page block (the blocks of a page have one size, so a larger class is in another page) and `mremap` (no workload grows a large block past its reserved range; the target of `mremap` must keep the segment alignment)
  - [ ] Reliability: hard cases
    - DLL and shared library: a program built with `-build-mode dll` that uses the heap and is unloaded must not leave a thread exit callback that points into the unloaded code (`FlsFree` on `DLL_PROCESS_DETACH`; on Linux a `pthread` key with a destructor in a `dlclose`d library). Test with a `tests/build` program that loads and unloads the library while threads run
    - `fork` on Linux: the mutex of the abandoned heaps and the heap of the child (`pthread_atfork`). Test with the `Process` module
    - Blocks freed in other thread exit callbacks after the heap of the thread was abandoned; allocation after the abandon on the same thread
    - Process exit while other threads allocate
    - No memory: each path returns null and leaves the heap usable (test with a job object memory limit on Windows and `ulimit -v` on Linux)
    - Alignment up to `HEAP_SEGMENT_SIZE / 2`, size 0, sizes at each class border, `resize` to 0 and from null
    - Done: tests `tests/run/heap_native.sm` (class borders, size 0, `resize` to 0 and from null, alignment `HEAP_SEGMENT_SIZE / 2`), `heap_native_late.sm` (exit callbacks after the abandon; `heapExited` and `lateAllocate`, because Windows does not run an FLS callback that is set during the exit), `heap_native_oom.sm` (job object limit and `RLIMIT_AS`; `threadHeapInit` returns null), `heap_native_exit.sm` and `heap_native_fork.sm` (`pthread_atfork`). Open: the DLL and shared library unload. Seam has no procedure that runs at `DLL_PROCESS_DETACH` or from `.fini_array`; that is a language change and needs a decision of the user. In the child of a fork, the heaps of the other threads of the parent are not given to new threads (their blocks stay valid)
    - Done for the DLL and shared library unload, without a language change: a library stays loaded after its first allocation from its own heap (`pinLibrary`: `GetModuleHandleEx` with the pin flag, `RTLD_NODELETE`). Without it, the end of a thread after the unload stopped the program on both systems. Open: a real unload needs the procedure at `DLL_PROCESS_DETACH`
  - [x] Reliability: checks and stress tests
    - `CHECKS` also finds a free of a pointer that the heap did not give out (a map of the segments of the heap) and a double free of a large block (the segment header stays reserved for a time under `CHECKS`)
    - A stress program in `tests/run` with random allocation, resize and free on many threads against a model of the live blocks (each block holds a pattern from its address; a wrong byte is a failure). Run it under `// suite: tsan` and with `CHECKS = true`
    - A long version of the stress program for manual runs (minutes), on Windows and Linux; record the result in `docs/benchmarks.md`
    - Debug builds of the compiler run with `CHECKS = true` when the heap is the default
    - Done: `CHECKS` has a map of all segments (1 bit for each 4 MiB of the 48-bit address space, 8 MiB reserved and committed in pages when a segment needs them), checks the block start of a page block and the offset of a large block, and finds a resize of a freed block. A freed large segment (`SegmentKind.FreedLarge`) keeps its header page: in `LargeCache`, or with `CHECKS` in a quarantine of the last 64 freed large segments. Tests `tests/run/heap_native_checks.sm` (each wrong free in a child process), `heap_native_stress.sm` and `heap_native_stress_checks.sm` (`// suite: tsan`; the program is `tools/bench/heap_stress_body.sm`). The long version is `tools/bench/heap_stress.sm`; results in `docs/benchmarks.md`, "Checks and stress tests". The compiler with `CHECKS = true` in debug builds moves to "The switch": the compiler does not use the native heap before it
  - [ ] Platforms
    - macOS: `posix` `OSMemory`, the `pthread` key of 8 bytes and the clock work without change; test when a macOS host or CI job exists (`docs/plan.md`, "Ports: ARM64 and macOS")
    - ARM64: review each memory order of the remote free and the abandoned heaps for a weak memory model; the cache line of Apple CPUs is 128 bytes (`ThreadHeap.Padding`)
    - Linux without `libc` (item below): `OSMemory` with the `Syscall` module and a thread exit hook in the `Thread` module instead of the `pthread` key
    - Done: `ThreadHeap.Padding` is `CACHE_LINE - 8` bytes (`CACHE_LINE` 128 on macOS ARM64). Review of the memory orders: a remote free publishes `FreeNode.Next` and the block with the release of its `ThreadFree` compare-exchange, and the owner takes the list with an acquire `atomicAnd`; `NextRemote` is written before the release push on `RemotePages` and read after the acquire exchange; the clear of `QUEUED` in `leaveList` is a release, so the read of `NextRemote` by the owner comes before the next write by a remote free; `retirePage` reads `QUEUED` with acquire; the abandoned heaps are under a mutex; `HasAligned` and `OwnerHeap` are relaxed because the block itself goes from the owner to the other thread through a synchronization of the program. No order changes. Open: a test on ARM64 and macOS needs a target for them in the compiler ("Ports: ARM64 and macOS"); Linux without `libc` needs the `libc`-free `Thread` module of the item below
  - [x] Gaps against the exit criteria of the switch (the rest is in "Native heap: open targets"). Measure before and after each change; each change keeps the other workloads at most 5 percent slower than mimalloc and faster than `platform`. Run `tools/bench/heap_stress.sm` for 300 s on both systems after each change to the allocator
    - Peak memory of `cross` (Windows 200 MiB against 25 MiB of `platform`) and `producer-consumer` (87 to 101 MiB against 12 to 14 MiB): the commit size of new pages, the remote frees that wait in `ThreadFree` until the owner allocates in their class, and the retired slices that stay committed for `PURGE_DELAY_MS`
    - Peak memory of the compiler build on Windows (15 to 17 percent above `platform`, `tools/bench/heap_compiler.sh`)
    - `burst`: 11 to 27 percent slower than mimalloc. Profile with `perf` in WSL first
    - Done for the peak memory: on Windows a page commits in steps of 16 KiB (`COMMIT_STEP`, `HeapSegment.SliceCommitted`); on Linux it commits all its slices at once (`COMMIT_PAGE`). Windows peak memory: `cross` 200 to 56 MiB, `producer-consumer` 87 to 19, `threads` 233 to 133; no change of the times and of the Linux peak memory (`docs/benchmarks.md`, "Commit of pages", with the changes that did not help). Open: `cross`, `producer-consumer`, `threads`, `aligned` and `single` (Linux) stay more than 10 percent above `platform` on both systems; the rest is free blocks and empty pages in the pages of each thread and class. `resize` on Windows is 30 percent slower than mimalloc in the runs of this step
    - Done for the compiler build: an arena chunk with its header is `ChunkSize` bytes, so a chunk of 64 KiB fills a size class (before: 64 KiB and 32 bytes in the class of 80 KiB, 120 MiB of the peak). Peak memory of `native` against `platform`: Windows +3 and +1 percent, Linux -2 and -3 percent; same time (`docs/benchmarks.md`, "Arena chunks in the compiler build")
    - Done for `burst`: whole segments committed on Linux (`COMMIT_SEGMENT`), commit steps in proportion to the heap on Windows (`COMMIT_SHARE`), blocks that were never given out in the fast path, `PURGE_DELAY_MS` 200. `burst` against mimalloc: Windows +3 percent, Linux -9 percent (`docs/benchmarks.md`, "Burst: commits and first use of blocks"). Stress tests and the thread sanitizer pass
    - Done for the pages of each thread and class: aligned blocks without padding, span pages for blocks above 4 KiB, small pages from the end of a segment, older span pages first. Windows peak memory: `threads` 141 to 109 MiB, `cross` 55 to 28, `producer-consumer` 21 to 13, `aligned` 25 to 15; Linux: `threads` 130 to 102, `cross` 53 to 25. `cross` and `aligned` are 36 to 44 percent faster on Windows (`docs/benchmarks.md`, "Span pages and aligned blocks"). Stress tests and the thread sanitizer pass
    - Open against the exit criteria: see "Native heap: open targets"
    - Done for `resize`: a resize does not zero the bytes that it copies. `resize` against mimalloc: Windows and Linux +5 percent (medians of 21 runs); in 81 runs on Windows +19 percent (mean). The difference on Windows is in the loop of the benchmark, not in the calls of the allocator (`docs/benchmarks.md`, "Resize: bytes written two times")
  - [x] The switch (decided by the user on 2026-12-25, with the open gaps above against the exit criteria)
    - Done: `Memory.heapProc` calls `nativeHeapProc`, so the VM of an older compiler also maps `HEAP` to machine memory; `HEAP_PLATFORM` is the heap of the OS; debug builds of the compiler use `CHECKS = true`. Tests `tests/run/heap_default.sm` and `tests/build/heap_unload.sm`. Compile time of a hello world on Windows: 129 to 150 ms, `-release` 352 to 509 ms (`docs/benchmarks.md`, "The native heap as `HEAP`")
    - Done: the declarations of a prelude module are checked in every program, so the heap uses only the atomics (`#import "Thread"(ATOMICS_ONLY = true)`), a spin lock and its own clock call. A program can declare a C symbol of the heap with another type ("C interop: declarations of one C symbol")
    - Done in the compiler, for programs with two instances of one module: `MemoryOrder` belongs to its `Thread` instance, and the debug info of inlined procedures has one subprogram for each instance
    - Debug builds of the compiler run with `CHECKS = true` (from "Reliability: checks and stress tests")
    - Exit criteria: on Windows and Linux, `native` is faster than `platform` in each workload and not more than 5 percent slower than mimalloc in any workload; peak memory is not more than 10 percent above `platform`; the compiler build with `HEAP_NATIVE` is not slower; the test suite, the stress tests and the thread sanitizer pass
    - `Memory.HEAP` uses the native heap. The `Memory` module of the prelude then loads `Heap`, `Thread`, `Clock` and `OSMemory` in every program: measure the compile time of a hello world before and after (`docs/benchmarks.md`), and keep the prelude small (the heap can move into `Memory` without the `Thread` procedures that it does not use)
    - The VM: `VM.sm` maps `Memory.heapProc` to `HeapAlloc` (machine memory). The native heap procedure must map to it too, so `#run` never runs the native heap in the VM
    - The compiler source must build with the latest release: the switch changes `modules/`, which the stage 0 compiler builds. Check that stage 1, 2 and 3 build and that the `.ll` of stage 2 and stage 3 are identical (CI)
    - Keep the platform heap as `HEAP_PLATFORM` for C interop (a block that C frees with `free`) and for comparison
    - Update the design document ("Built-in allocators": Heap backing) and the specification text in `tools/spec/content/`
- [ ] Linux: optional `libc`-free mode using direct syscalls (`mmap`, `read`/`write`, `clone`/`futex`, `clock_gettime`, `getrandom`, sockets, `exit_group`) for standalone Seam programs; keep `libc` when linking `#foreign` C libraries or `#plugin` (`dlopen`) (needs the native heap allocator: without `libc` there is no `malloc`)
  - [x] `syscall` intrinsic of the `Syscall` module (design document, "System calls"): Linux x86-64 inline `syscall` with `memory`, `rcx` and `r11` clobbers in both compilers; a compile error on other targets and an error in `#run`. Tests `tests/run/syscall_linux.sm` (`// suite: linux`) and `tests/error/syscall.sm`

### Native heap: open targets

The switch came before these targets were met (decided 2026-12-25). Measure before and after each change (`docs/benchmarks.md`), and run `tools/bench/heap_stress.sm` for 300 s on both systems after a change to the allocator.

- [ ] Peak memory not more than 10 percent above `platform` in each workload
  - Windows: `threads` (+17 percent), `resize` and `larson` (1 to 2 MiB)
  - Linux: `single`, `resize`, `cross`, `larson` and `aligned` (1 to 5 MiB)
- [ ] Time not more than 5 percent above mimalloc in each workload: `resize` (both systems) and `larson` (Linux)
- [ ] Compile time of small programs: the heap adds 21 ms to a debug build and 157 ms to a `-release` build of a hello world on Windows. The time is LLVM work for the same procedures in each program
- [ ] Run `heap_bench` and `heap_compiler.sh` again on both systems with the native heap as `HEAP`; the numbers above are from before the switch
- [ ] A real unload of a library that used its own heap: now the library stays loaded, so a new build of it at the same path is not loaded. Needs a procedure that runs at the unload (`DLL_PROCESS_DETACH`, `.fini_array`), which needs a decision of the user

### C interop: declarations of one C symbol

- [x] The program can declare a C symbol of the prelude with another type; each caller uses the type of its own declaration (design document, "C symbols of the prelude"). Tests `tests/run/c_prelude_symbol.sm` and `tests/error/c_interop.sm`
- [x] The same rule for the other modules: each module has its own types for a C symbol; two declarations in one module must agree (decided 2026-12-28, design document, "C symbols of modules"). Test `tests/run/c_module_symbol.sm`
- [x] Warning `foreign_mismatch` when C passes a parameter or the result of two declarations of one symbol in different ways (`Types.compareCCalls`). Tests `tests/error/c_foreign_mismatch.sm` and `typesCompareCCalls`. It found the type of `pthread_key_t` in `Heap` (`u64` in place of `u32` on Linux)
- [x] `CBindings`: a program with generated bindings of `windows.h`, or of `time.h`, `pthread.h` and `sched.h`, and the standard modules. Test `tests/build/c_bindings_system.sm`
- [x] An `#export` procedure with the name of a C symbol that the prelude declares stays an error (decided 2026-12-28); the message names the prelude and points at the `#export`. Test `checkExportOfPreludeSymbol`
- [ ] After the next release: `Heap`, `Clock` and `Thread` do not need `*void` in place of `*Timespec` (`clock_gettime`, `nanosleep`). v0.4.4 has the rule only for the prelude, and the compiler also imports `Heap` directly, so its Linux build fails with v0.4.4
- [x] `CBindings`: bindings of all of `windows.h` compile, and their layout asserts agree with clang. An array size that is not known does not drop the declarations after it, `offsetof` is a constant expression, and with MSVC `TypeName;` is an anonymous member. Test `tests/build/c_bindings_layout.sm`
- [x] `FileSystem` on Windows: the length of the full path, not of the relative path, decides if a path gets the prefix for long paths. Test `tests/run/fs_os.sm`

### Phase 6: Advanced interfaces

- [x] Wrapper impls and `#forward` (review D): declaration-level forwarding for undeclared constants, type aliases, required/default procs, and present optional procs; shown by `seam expand`
- [x] Generated interfaces (`GameAPI.smi`)
- [x] `#export_instance` and C headers; the generated entry points create a default context on entry
- [x] Runtime plugins: `#plugin "gfx_*.dll"`; disallow `#add_context` in `#plugin` impls

### SIMD

- [x] Portable SIMD vector types: `#simd [N] T` syntax, layout and alignment, lane access and swizzles, arithmetic, bitwise and comparison operations
- [x] Seam IR vector types and instructions; VM support
- [x] Portable `Simd` standard module: shuffles, blends, horizontal reductions, masked load and store, FMA, conversions
- [x] Target intrinsics module (`SimdX86` SSE2, SSE4.1, AVX, AVX2 and FMA, gated with `#if ARCH` / `CPU_FEATURES`, per-procedure `#target_features` and runtime `cpuHasFeature`)
- [x] LLVM backend: vector types, vector instructions and target intrinsics
- [ ] Seam backend (in stage E): XMM/YMM register allocation, SSE/AVX instruction selection and encoding for x86-64 (checked against `llvm-mc --show-encoding`), later ARM64 NEON
- [x] Tests across the VM and LLVM backends (`tests/run/simd.sm`, `tests/run/simd_x86.sm`, `tests/error/simd.sm`; Seam backend tests in stage E)

### More modules

- [x] `Strings` (zlib): search, compare, trim, `cut`, `split` and `splitLines` iteration, `join`, `repeat`, `replaceAll`, ASCII case, integer parsing; `Utf8` moved into `Strings`; the compiler uses it instead of its own string helpers
- [x] Small string optimization (standard modules, zlib; built-in `string` stays a non-owning `{ Data: *u8; Count: s64; }` slice)
  - [x] `SmallString` in `modules/Strings`: 24-byte `#no_copy` owning string with inline storage for up to 23 bytes (bit 7 of byte 23 is `0` and bits `0..6` hold the length, so zero initialization is an empty inline string) and heap spill above 23 bytes (bit 63 of the tagged capacity is `1`; the 16-byte `Allocator` lives in a header before the heap bytes, allocated only on spill). Provide `fromString`, `clone`, `view(*SmallString) -> string`, `len`, `capacity`, `isInline`, `set`, `append`, `appendByte`, `clear`, `reserve`, `shrinkToFit`, `free`, operators (`==`, `<`, `[]`), `forExpansion` and `Core` formatting support
  - [x] `FixedString($N: s64)` in `modules/Strings`: copyable fixed-capacity inline string (`Data: [N] u8` and compact `Count`) with zero heap allocation, for structs, arrays and `SOA`; `fromString` and `append` report whether the bytes fit
  - [x] Small-buffer optimization in `Core.StringBuilder`: inline stack buffer (for example 128 bytes) before spilling to `[..] u8`, so short `print`, `log` and `assert` calls do not allocate; update `tprint` and `aprint` so they never return a view into a stack-local buffer (exact-size copy when inline, or take ownership of the spilled buffer)
  - [x] Tests (`tests/run/small_string.sm`): boundary lengths (0, 1, 22, 23, 24, growth, `shrinkToFit` back to inline), `#no_copy` and `move`, zero-leak checks with `TrackingAllocator`, VM and LLVM parity, and `Core.StringBuilder` inline-to-heap transitions
- [x] Image loading library (like `stb_image`)
  - Standard module `modules/Image` (zlib): pure Seam decoders for PNG (1/2/4/8/16-bit, all color types, `tRNS`, Adam7, chunk CRC-32, zlib Adler-32, Apple `CgBI`, SIMD unfiltering), JPEG (baseline, extended sequential and progressive DCT, Grayscale/YCbCr/RGB/CMYK/YCCK, `DNL`, restart recovery, bilinear/triangle chroma upsampling, SIMD 8x8 IDCT and YCbCr-to-RGB), BMP (1/4/8/16/24/32-bit, `BI_RGB`, `BI_RLE8`, `BI_RLE4`, `BI_BITFIELDS`, top-down and bottom-up), TGA (uncompressed and RLE, color-mapped/truecolor/grayscale), GIF (87a/89a, LZW, interlacing, transparency, `loadGIF` animation frames with disposal and delays), PNM (`P1`..`P7`, 8-bit and 16-bit), QOI, Radiance HDR (uncompressed and adaptive RLE), PSD (8/16-bit, raw and PackBits RLE) and Softimage PIC (uncompressed, pure and mixed RLE); `info`, `load`, `load16`, `loadF32`, `FileSystem` and streaming `IOCallbacks` overloads; channel conversion, vertical flip and encoders (`encodePNG`, `encodeBMP`, `encodeTGA`, `encodeQOI`); test `tests/run/image.sm`, example `examples/14_modules/image.sm`
  - [x] KTX2: the first image of the largest mip level in ETC1S (BasisLZ), UASTC LDR 4x4 and the 8-bit R, RG, RGB, BGR, RGBA and BGRA formats, with zstd (own decoder, all block types, XXH64) and zlib. Equal to the Basis Universal transcoder bit by bit for 255 files: the glTF sample assets, output of the reference encoder, and 98,304 random UASTC blocks of all modes. The zstd decoder is equal to the reference for 756 files. 130,000 damaged files give no trap and no leak. UASTC HDR, XUASTC, XUBC7, ASTC and BC formats are the error `UnsupportedFeature`. Test `tests/run/image_ktx2.sm`
  - [x] WebP: lossy (VP8 key frames, alpha), lossless (VP8L) and the first frame of an animation on a transparent canvas. Equal to `libwebp` bit by bit for 3,217 files: its test images, textures of the glTF sample assets, and output of the reference encoder with random settings. 137,000 damaged files give no trap and no leak, and for 6,000 damaged files both decoders accept the same still images. Lossless decoding takes about 1.2 times and lossy decoding about 2.8 times the time of `libwebp`. Test `tests/run/image_webp.sm`
- [x] 3D object loader for `obj`, `gltf`, `glb`, `fbx`
  - Standard module `modules/Model` (zlib): `load` (memory) and `loadFile` (`FileSystem`) give one `Scene` for all formats: nodes, meshes with one primitive for each material, UV and color sets, tangents, morph targets, skins, animations, materials, textures, embedded and external images (`decodeImage` with the `Image` module), cameras, lights, warnings. `restPose`, `sampleAnimation`, `worldMatrices` and `skinMatrices` give a pose; normals and tangents are computed when they are missing
  - OBJ and MTL: polygons (concave too), lines, points, negative indices, smoothing groups, vertex colors, free-form curves and surfaces, the PBR statements of MTL and the options of the texture maps
  - glTF 2.0 and GLB: data URIs, sparse accessors, all component types, cubic splines, `KHR_materials_*`, `KHR_texture_transform`, `KHR_lights_punctual`, `KHR_mesh_quantization`, `KHR_node_visibility`, `EXT_mesh_gpu_instancing`, `EXT_meshopt_compression` and `KHR_meshopt_compression` (all modes and filters)
  - FBX 6.0 to 7.7, binary and text: axes and units, pivots, rotation orders, inherit types, geometric transforms, skins, blend shapes with in-between shapes, animation curves (all tangent types, extrapolation), animation layers with animated weights, takes, Phong and physical materials of Maya, 3ds Max and Blender, embedded textures, user properties
  - Checked with the glTF sample assets and the `ufbx` test files: world positions, skins and animations against 206 reference exports, and 77,000 damaged files without a trap or a leak. Test `tests/run/model.sm`, example `examples/14_modules/model.sm`
  - [x] glTF: `KHR_draco_mesh_compression` for bitstream 2.2, the version that the extension needs (Edgebreaker with all traversals, sequential, all predictions of that version). Older versions are an error. Equal to the reference decoder bit by bit for 1,218 files: the glTF sample assets, the files of the Draco tests, and files that the reference encoder makes with each compression level. 81,000 damaged files give no trap and no leak
  - [x] glTF: `KHR_animation_pointer` for the materials, texture transforms, cameras, lights, visibility and morph weights that a `Scene` has. `animateProperties` writes the values to the scene, and the glTF writer keeps the channels. Test `tests/run/model_draco.sm`
  - [ ] glTF: decoding of AVIF images. It needs an AV1 still-image decoder in the `Image` module. Not included for now (decided 2026-12-29)
  - [ ] FBX: versions before 6.0, geometry caches, NURBS curves and surfaces, lines, subdivision surfaces, dual quaternion skins (now linear), constraints, layered textures (now the first layer), animation of cameras, lights, visibility and materials
  - [x] Writers for OBJ with MTL, glTF and GLB: `write` (memory) and `writeFile` (`FileSystem`), with warnings for what a format cannot have. A glTF or OBJ scene is the same after it is written and read again: checked field by field with the glTF sample assets and the Draco test files. The Khronos validator reports no errors for the written glTF samples. FBX scenes convert to all three; 3 of the 84 files of that check have a validator error, because the source has normals of length 0, or a textured material on a mesh without UVs. Test `tests/run/model_write.sm`
  - [x] OBJ: free-form curves and surfaces (`curv`, `curv2`, `surf`) of the types `bmatrix`, `bezier`, `bspline`, `cardinal` and `taylor`, rational or not, with `trim`, `hole` and the techniques `ctech` and `stech`. A surface becomes triangles without cracks: checked with a sphere, a torus and trimmed planes of known size, and 25,000 damaged files. Normals are smooth across the edges that two polygons of one smoothing group share, not across a vertex. The old statements `bsp`, `bzp`, `cdc` and `cdp` give a warning. Test `tests/run/model_curves.sm`
  - [x] Tangents that are equal to MikkTSpace: `computeTangents` splits a vertex whose corners have different tangents (mirrored UVs). Equal to `mikktspace.c` bit by bit for 19.7 million corners of the glTF sample assets, the Draco test files and random triangles (mirrored UVs, degenerate triangles, more than two triangles at an edge). Test `tests/run/model_tangents.sm`
- [ ] Format parsers (`json`, `xml`)
  - [x] `JSON` (zlib): RFC 8259 parser and writer, JSON5 and JSON with comments, JSON Lines (`parseNext`), arena-backed tree, streaming `for JSON.events(text)` and `Writer`, JSON Pointer (RFC 6901), JSON Patch (RFC 6902), JSON Merge Patch (RFC 7396), canonical form (RFC 8785), and struct mapping with `encode`, `decode` and the notes `@json`, `@jsonRequired`, `@jsonSkip`. Floats are correctly rounded in both directions (`Strings.parseF64`, `formatF64`, `formatF32`). The 318 files of JSONTestSuite pass; test `tests/run/json.sm`, example `examples/14_modules/json.sm`
  - [x] `JSON`: JSONPath (RFC 9535; `query`, `compilePath`, normalized paths; the 753 tests of the compliance suite pass), JSON Schema 2020-12, 2019-09, draft 7 and draft 6 (`compileSchema`, `validate`, `validateErrors`; all tests of the official suite pass that are not in its `format` and `optional` parts), `makePatch`, `HashMap` fields with `makeMapType`, field defaults for new array elements, pointer targets and map values (with `TypeInfoStruct.Default`), UTF-16 input. Test `tests/run/json_query.sm`
  - [x] `JSON` Schema: `idn-hostname` and Punycode in `hostname` (UTS 46 mapping, IDNA2008 and Bidi rules, tables from `tools/gen_unicode`), exact comparison of numbers with any number of digits, lookahead, lookbehind and back references in `pattern` with a limit of steps. Checked with the official suite with its `format` and `optional` parts (open: `contentMediaType` and `contentEncoding` of draft 7 as assertions, C1 control characters in `idn-email`), with `IdnaTestV2.txt` and `NormalizationTest.txt` of Unicode 16, and with 240,000 random pairs of numbers. Test `tests/run/json_schema.sm`
  - [x] `INI` (zlib): `for INI.entries(text)` with sections, comments, quoted texts and an error for each bad line; `find`, `parseBool`, `writeSection` and `writePair`; test `tests/run/ini.sm`, example `examples/14_modules/ini.sm`
  - [x] `XML` (zlib): XML 1.0 (Fifth Edition) and Namespaces in XML 1.0 parser and writer; UTF-8 and UTF-16 BOM, EOL normalization, internal DTD subset (`ENTITY`, `ATTLIST`, `ELEMENT`, `NOTATION`), entity expansion with cycle and size limits, arena-backed DOM, streaming `for XML.events(text)`, `parseFile` and `Writer`; test `tests/run/xml.sm`, example `examples/14_modules/xml.sm`
- [x] Data-only font format (with a tool to convert `ttf` into this format)
  - Standard module `modules/Font` (zlib): flat little-endian `.smf` binary format (metrics, sorted range-compressed `CmapRange` table, `Glyph` metrics, `Contour` and explicit `Line`/`Quad` `Edge` outlines with no hinting bytecode or compound indirections, sorted `KernPair` table, flattened GSUB `SingleSub` / `LigatureSub` / `MultipleSub` tables, flattened GPOS mark-to-base and mark-to-mark `AnchorEntry` tables, and optional raw `GSUB` / `GPOS` / `GDEF` slices); `load`, `loadFile` (`FileSystem`), `encode`, `glyphForCodepoint`, `hasCodepoint`, `kerning`, `shape` (`[] ShapedGlyph` with zero C dependencies), optional runtime HarfBuzz bridge (`hbLoadLibrary`, `hbCreateFont` via `hb_face_create_for_tables` + `hb_font_funcs_t`, `hbShape`), `measureText`, analytic antialiased rasterizer (`rasterizeGlyph`), exact cubic-root SDF generator (`rasterizeGlyphSDF`), and `AtlasPacker`; test `tests/run/font.sm`, example `examples/14_modules/font.sm`
  - Converter tool `tools/ttf2smf/main.sm` (Apache 2.0): pure Seam TrueType (`.ttf` and `.ttc`) parser for `head`, `maxp`, `hhea`, `hmtx`, `loca`, `glyf` (simple and recursive compound glyphs with 2x2 transforms and matched-point attachment), `cmap` (formats 0, 4, 6, 12), `OS/2`, `post`, `name`, `kern` (format 0), `GSUB` (Single, Multiple, Ligature, Extension) and `GPOS` (PairPos formats 1 and 2, Mark-to-Base, Mark-to-Mark, Extension); supports codepoint subsetting (`--range`, `--ascii`, `--latin`), collection face selection (`--index`), `--no-shaping`, `--raw-ot` (embed raw `GSUB`/`GPOS`/`GDEF` for HarfBuzz) and `--info`
- [ ] Vulkan, DirectX, OpenGL, Metal bindings
  - [x] Standard module `modules/Vulkan` (full Vulkan 1.4.350 C API + Vulkan Video bindings generated from Khronos `vk.xml` and `video.xml` by `tools/gen_vulkan/main.sm`, cross-platform dynamic loader `loadLibrary` / `loadGlobalProcs` / `loadInstanceProcs` / `loadDeviceProcs`, default `sType` values, `#c_layout` bitfields, 32/64-bit `enum_flags`), test `tests/run/vulkan.sm`, example `examples/14_modules/vulkan.sm`
  - [x] Standard module `modules/OpenGL` (OpenGL 1.0 to 4.6 + ARB/KHR/EXT bindings generated from Khronos `gl.xml` by `tools/gen_opengl/main.sm`: 2,523 constants, 1,434 commands, cross-platform dynamic loader `loadLibrary` / `getProcAddress` / `loadProcs` / `loadProcsC`), test `tests/run/opengl.sm`, example `examples/14_modules/opengl.sm`
  - [x] Standard module `modules/DirectX` (DXGI 1.6, D3DCommon, D3D12 + Debug Layer, D3D11.4 + Debug Layer, and D3DCompiler bindings generated from Windows SDK `CINTERFACE` headers by `tools/gen_directx/main.sm` with `CBindings`: 1,315 declarations, 221 COM interface GUIDs, COM reference-counting helpers, runtime DLL loaders `loadDXGI` / `loadD3D12` / `loadD3D11` / `loadD3DCompiler`), test `tests/run/directx.sm`, example `examples/14_modules/directx.sm`
  - [ ] Metal bindings
- [x] low level windowing lib
  - Standard module `modules/Window` (`Window.smi` interface with `OS` impl for Win32, Wayland and X11 via `dlopen`, and `Headless` impl for tests; `Scancode` + `Key` + `LogicalChar` + `TextInput`, `forExpansion` event loop, `#optional` native handle and software blit procs), test `tests/run/window.sm`, example `examples/14_modules/window.sm`
- [x] retained mode ui lib with some metaprogramming and macro tricks to make it more imgui
  - Standard module `modules/UI` (zlib): retained nodes behind an immediate mode API, `uiState`, `uiList` keys, flexbox layout, style states, transitions, themes, floating nodes, focus with keyboard and gamepad, drag-and-drop, text with spans, wrap and an editor with undo and IME
  - `edit` and `inspect` make the widgets from the fields and their notes, also for arrays, colors and nested structs
  - Tools: menus, command palette, toasts, docking with detached windows, tables, virtual lists and grids, node graph, curve editor, timeline, plots, flame graph, color picker; settings as `INI` text
  - Games: `tr` with pseudo-localization, subtitles, key hints, radial menu, world markers, map view
  - `buildBatch` makes vertices, shapes and draw calls for a GPU; the GLSL of the shaders is in `modules/UI/batch.sm`
  - Tests `tests/run/ui.sm`, `tests/run/ui_features.sm`, `tests/run/ui_editor.sm`; examples `examples/15_programs/ui.sm` and `examples/15_programs/ui_editor.sm` (a window with the Vulkan renderer)
  - [x] A Vulkan 1.3 renderer for the batches, as example modules: `examples/15_programs/modules/VulkanApp` (device, swapchain, buffers, textures, pipelines) and `VulkanUI` (draws a batch); `tools/shaders.sm` compiles the shaders
  - [x] A font host: glyph atlas, shaping and font fallback behind `UIHost` (`modules/UI/font_host.sm`): multi-page R8 glyph atlas in analytic alpha (`ShapeKind.Glyph`) and SDF (`ShapeKind.GlyphSDF`) modes with dirty-rect tracking and dynamic page creation, `.smf` loading and OpenType GSUB/GPOS shaping through `Font`, per-face and global fallback chains, `UIHost` callbacks (`fontHostAttach` via `UIHost.FontData`, keeping `UserData` free) with ligature cluster caret interpolation, and `fontHostGlyphProc` for `buildBatch`; test `tests/run/ui_font_bidi.sm`
  - [x] The full Unicode bidirectional algorithm (`modules/UI/bidi.sm`, Unicode 16.0.0 tables in `modules/UI/bidi_table.sm` from `tools/gen_bidi/main.sm`): UAX #9 paragraph direction (P2-P3), explicit embeddings, overrides and isolates up to depth 125 (X1-X8), isolating run sequences (X9-X10), weak types (W1-W7), BD16 paired brackets and neutrals (N0-N2), implicit levels (I1-I2), line reset (L1), visual reordering (L2) and glyph mirroring (L4); all 91,707 cases of `BidiCharacterTest.txt` pass; wired into `modules/UI/text.sm` and `FontHost`; test `tests/run/ui_font_bidi.sm`
- [ ] Regular expression library
  - [x] `Regex` (zlib): ECMA-262 syntax with Unicode general categories, groups and named groups, lazy quantifiers, `IgnoreCase` (ASCII), `MultiLine`, `DotAll` and the I-Regexp syntax (RFC 9485); `isMatch`, `matchesAll`, `find`, `captures`, `for Regex.matches(*r, text)`, `replaceAll`, `escape`. A search takes linear time: SIMD search for the first bytes, an automaton over UTF-8 bytes that is made during the search, and a simulation of all threads for the groups. Checked against Python `re` with 8,761 random expressions. Test `tests/run/regex.sm`, example `examples/14_modules/regex.sm`
  - [x] Backtracking mode (`Options.Backtrack`): lookahead, lookbehind, back references, atomic groups and possessive quantifiers. `Options.StepLimit` ends a search, and `StepLimitReached` tells it. An expression without these parts stays in linear time
  - [x] Faster groups: a one-pass table for expressions where the next byte tells the way, and bounded backtracking for short matches. 2 to 5 times faster than before in a benchmark with 4 MB of text
  - [x] Search for up to 48 texts at the same time (`fox|dog|cat`), and for a text that each match has (`\w+@\w+`)
  - [x] Unicode 16: `IgnoreCase` for all letters, `\p` with scripts and script extensions, `UnicodeWords` for `\w` and `\b`, class set operations and `\q{}` (`UnicodeSets`). The tables come from `tools/gen_unicode/main.sm`
  - [x] `#run Regex.precompile(...)` compiles an expression at compile time, with a compile error for a wrong expression; `fromProgram` makes a `Regex` from it
  - Checked against Node.js 22: 4,220 sets (all scripts, categories and case folds) and random expressions, where all engines also give the same result. The differences to ECMA-262 are in `modules/Regex/Regex.sm`
  - [x] `\p` with all binary properties of ECMA-262 (`Emoji`, `ID_Start`) and, with `UnicodeSets`, the properties of strings (`RGI_Emoji`). The texts of a class share the code of equal starts and equal ends, so `\p{RGI_Emoji}` has 1,067 operations. Checked against Node.js 22 with 3,730 expressions

### Shaders in Seam (standard modules)

- [x] `Shader` standard module (`zlib`, `modules/Shader/`): write vertex, fragment, compute and mesh shaders in Seam with `TypedCode`, structs and typed notes (`@location`, `@binding`, `@builtin`, `@workgroupSize`)
- [x] Shader subset validation at compile time: reject recursion, dynamic allocation, raw pointers, `context` use and unsupported host calls with errors at the shader code (`tests/error/shader.sm`)
- [x] Emitters from `TypedCode` and `TypeInfo` for SPIR-V (Vulkan), HLSL/DXIL (D3D12), MSL (Metal) and GLSL (OpenGL). `modules/ShaderDXC/` makes DXIL with `dxc`
- [x] Host and shader struct layout checks (`std140`, `std430` and push constants)
- [x] Integration with `#compile_time` `Gfx.compileShader`: the test interface `ShaderGfx` has impls for Vulkan, D3D12, Metal and OpenGL (`tests/run/shader_gfx.sm`)
- [x] Tests: validate generated SPIR-V, DXIL and GLSL outputs with `spirv-val`, `dxc` and `glslangValidator` (`tests/run/shader_tools.sm`; a tool that is not installed is skipped) and `Gfx` conformance tests
- [ ] Validate the MSL output with the Metal compiler of Apple, which needs macOS

### Solver (standard modules)

- [x] `Solver` standard module (`zlib`): dense and sparse numerical solvers (`f32`, `f64`), built on `Math` and `Simd` (`modules/Solver/`)
- [x] Direct linear solvers and factorizations: LU with partial pivoting, Cholesky (`LL^T`, `LDL^T`), QR, SVD and linear least squares (`modules/Solver/direct.sm`)
- [x] Iterative linear solvers: Conjugate Gradient (CG), BiCGSTAB and GMRES with preconditioners (Jacobi, incomplete LU) (`modules/Solver/iterative.sm`)
- [x] Eigenvalue solvers and nonlinear solvers (Newton, Gauss-Newton, Levenberg-Marquardt) (`modules/Solver/eigen.sm`, `modules/Solver/nonlinear.sm`)
- [x] Sparse matrix storage (CSR, CSC) with sparse direct and iterative solves (`modules/Solver/sparse.sm`)
- [x] Memory rules: procedures that allocate take `allocator := context.Allocator`; repeated solves accept caller-provided workspace buffers with no hidden allocations
- [x] Tests: residual checks, singular and ill-conditioned matrices, non-square systems, and comparison against reference results (`tests/run/solver.sm`, `examples/14_modules/solver.sm`)

## Stage E: Seam backend

Goal: the compiler builds itself with the Seam backend (x86-64 first). All tests (phases 1 to 4, 6 and SIMD) pass on both backends.

- [ ] The Seam backend reads the Lowered IR (design document, "IR layers"), ported to Seam in stage C
- [ ] `Seam` impl of `Backend.smi`, structured with shared codegen, object and debug writers and per-architecture target encoders (x86-64 in stage E; ARM64 and others later)
- [ ] Instruction selection, block layout from branch weights and `#cold` (likely path falls through, unlikely blocks at the end), and a simple register allocator from Lowered IR
- [ ] x86-64 encoder; bytes checked against `llvm-mc --show-encoding`
- [ ] COFF objects (Windows) and ELF objects (Linux); checked with `llvm-objdump` and `llvm-readobj`
- [ ] Line info, then locals and types: CodeView (`.debug$S`, `.debug$T`) and DWARF
- [ ] Unwind info: `.pdata` / `.xdata` and `.eh_frame`
- [ ] Assembly text output for reading and diffs against the LLVM path
- [ ] Link with `link.exe`, `lld-link` or `ld`
- [ ] Differential fuzzing compares the VM, the LLVM build and the Seam backend

Long term (after stage E, toward replacing LLVM as the only backend):

- [ ] ARM64 target encoder (AArch64) and Mach-O object writer; other architectures as needed
- [ ] Optimization passes and release-grade register allocation so the Seam backend covers release builds and removes the LLVM dependency
- [ ] Optional baseline JIT for hot `#run` procedures reusing the Seam backend encoders (x86-64, later ARM64), keeping all `#run` safety checks and safepoint limits, with the bytecode VM as the portable default and fallback
- [ ] Own linker in the Seam compiler, so `seam build` needs no `link.exe`, `lld-link` or `ld`:
  - [ ] Link one Seam object and the runtime object into a PE/COFF executable (Windows) and an ELF executable (Linux), with imports from system DLLs and shared libraries (`kernel32`, `libc`); check with `llvm-readobj` and run the output
  - [ ] Multiple objects, static libraries (`.lib`, `.a`), DLL and `.so` output, PDB and DWARF pass-through
  - [ ] Mach-O executables when the Mach-O object writer exists
- [ ] Replace `libffi` for `#run` `#foreign` calls with a native Seam ABI call thunk built on the Seam backend encoders, removing the last C library dependency from the compiler binary on Windows and Linux once LLVM is removed

## Stage F (phase 7): Ecosystem

- [x] C header parser: `CBindings` standard module (`modules/CBindings/`, zlib) with layout asserts
  - [x] Core IR (`ir.sm`): `Unit`, `Decl` (struct, union, enum, typedef, proc, constant, var), `CType`, `Field`, `EnumItem`, `Param`, `Target`, `ParseOptions`, `EmitOptions`
  - [x] C11 lexer and preprocessor (`lexer.sm`, `preproc.sm`): comments, line splicing, `#define` (object and function-like macros), `#undef`, `#if`/`#ifdef`/`#ifndef`/`#elif`/`#else`/`#endif`, `#include` with built-in standard C header stubs (`stdint.h`, `stddef.h`, `stdbool.h`, `stdarg.h`), `#pragma pack`, macro constant capture
  - [x] C declaration parser (`parser.sm`): primitives, qualifiers, pointers, arrays, `#c_layout` structs and unions, anonymous aggregates, `#bits N` bitfields, enums with constant expressions, typedefs, function prototypes, `#c_variadic`, `#c_call` function pointers, `__declspec` and `__attribute__`
  - [x] Transform passes (`transform.sm`): glob `filter` (by symbol name and source header), `stripPrefix`, `applySeamNaming` (preserves `CName`), `markEnumFlags`, `markOpaque`, visitor callback
  - [x] Seam emitter (`emit.sm`): `#library`/`#system_library`, dynamic loader table mode, `#c_layout`, `#bits N`, `#foreign`, `#c_variadic`, `#c_call`, `enum`/`enum_flags`, constants, layout `#assert sizeOf`/`offsetOf`, and `emitPlatformDispatcher` (`#if OS` loader for per-OS files)
  - [x] Inline `#insert #run CBindings.cBindings(...)` entry point using `compilerReadFile`
  - [x] Optional `PreprocessWithClang` backend in `Build.sm` / generator mode (`verify.sm`: runs `clang -E` for headers that include heavy OS SDK headers)
  - [x] C compiler layout oracle (`verify.sm`): emits a C probe (`sizeof`/`offsetof` for every non-bitfield field), runs the target C compiler (`clang`), and attaches ground-truth `StructLayout` data to `Unit` before emission
  - [x] `Build.sm` integration (`build.sm`, like `Testing`): `BindingSpec`, `generateBindings`, `bindingsUpToDate`, writing per-OS files and one `#if OS` dispatcher file when the build script chooses
  - [x] Tests (`tests/run/c_bindings.sm` and `tests/build/c_bindings_build.sm`, including `PreprocessWithClang` + layout-verified real C SDK headers on Windows and Linux)
- [ ] Formatter (`seam fmt`, `--expand-signatures`)
- [ ] LSP server (`seam lsp` in the compiler binary, `compiler/modules/LSP/`, Apache 2.0)
  - [x] Phase 1 (transport, sync and diagnostics): binary `readStdin` in `Core`; JSON-RPC 2.0 over stdio (`Content-Length` framing) using `JSON`; `initialize`/`shutdown`/`exit`/`$/cancelRequest`; UTF-8 and UTF-16 position encoding; document store (`didOpen`, `didChange`, `didSave`, `didClose`) and overlay `FileSystem` impl passed to `Check`; `Check.Options.ForLSP` to keep all parsed files, lexical scopes, interface/impl schemas and doc comments; safe `#run` policy (run pure `#run` in the VM with step limits and the `#run` cache, block `#foreign` calls and build output hooks by default with an opt-in config setting); project root resolution (`Build.sm`, `#load` owner, sibling `.smi`); `publishDiagnostics` with expansion chains as `relatedInformation`; in-memory unit tests with `FileSystem(impl = "Memory")` and zero-leak `TrackingAllocator` checks
  - [x] Phase 2 (navigation and inspection): `hover` (resolved type, constant value, doc comment, struct field offset/size/bitfield, expanded `#signature`, interface contract info); `definition` (variables, overloads, polymorphs, `using` fields, `#import`, `impl = "..."`, `#load`, `#signature`); `typeDefinition`; `implementation` (`.smi` to `.sm` impls and `#forward` wrappers, `.sm` impl proc to `.smi`); `references`, `documentHighlight`, `documentSymbol` and `workspace/symbol`
  - [ ] Phase 3 (completions, hints, tokens and rename): scope-aware `completion` (locals, imports, builtins, `#` directives, `@` notes, dot-completion for fields/`using`/modules/slices/swizzles/enums, string completions for `#import`/`impl =`/`#load`, auto-import edits); `signatureHelp` (active parameter, overloads, defaults, named args); `inlayHint` (inferred `:=` types, inline `#signature` types, call parameter names); `semanticTokens/full`; `rename` and `prepareRename` across files including `.smi` and `.sm` impls
  - [ ] Phase 4 (code actions and Seam refactorings):
    - [ ] `#import`: add missing `#import` or aliased `Mod :: #import "Mod"`, convert between bare and aliased imports, remove unused `#import`, organize `#import`/`#load` directives
    - [ ] `#load`: add `#load` for symbols in unloaded sibling `.sm` files, create missing `#load` file, extract declarations to a new `#load` file
    - [ ] `#signature`: expand `#signature` to the full checked signature from `.smi`, collapse a matching signature to `#signature`, file-level expand/collapse all
    - [ ] Interfaces: create new interface impl (`.sm` or folder with `#impl`, opaque types, required constants and procs), create `#forward` wrapper impl, implement missing required interface members, override `#default` or implement `#optional` proc
    - [ ] Language quick-fixes: fill missing `if #complete` / switch enum cases, wrap `#no_copy` errors with `move(...)`, populate struct literal fields, fix unused variables, preview `#insert`/`#expand`/`#forward` expansion
  - [ ] Phase 5 (recovery, speed and editors): parser error recovery (`;`, `}`, top-level `::`); re-check latency tuning on `compiler/main.sm`; VS Code extension (TextMate grammar + `seam lsp` client) and Neovim/Helix/Zed setup docs
- [ ] Debugger support (RAD plugin as well)
- [ ] Documentation generator tool written in Seam: builds `html` and `pdf` from Markdown sources, with Seam syntax highlighting and checked code examples. `tools/spec` is a first form: the specification as Seam code, written as Markdown and HTML with Seam syntax highlighting; the PDF comes from `tools/build_spec.mjs`
- [ ] User documentation (`md`, `html`, `pdf`): language guide, interfaces, metaprogramming, standard modules, CLI and build reference
- [ ] Tutorial (`html`): step-by-step guide to Seam
- [ ] Agent reference (`md` / `llms.txt`): compact single-file guide with syntax tables, type and interface rules, standard library signatures, and differences from Jai, Odin and C, with checked snippets
- [ ] Build ecosystem

### Linux binary compatibility

Linux binaries that link against the host `glibc` fail on distributions with an older `glibc`. Static linking of `glibc` or `musl` breaks `dlopen` of system libraries (Vulkan, Wayland, X11, audio, `#plugin`). Seam separates standalone binaries from system-integrated binaries and links `glibc` against an old baseline ABI (relaxation approach, without runtime containers).

- [ ] Linker defaults in `compiler/platforms/linux/linux.sm` and `compiler/modules/Link/`:
  - [ ] Pass `-static-libgcc` and `-Wl,--as-needed` so executables do not depend on `libgcc_s.so.1` or unused shared libraries
  - [ ] Move baseline math helpers (`floor`, `ceil`, `trunc`, `round`) into `Runtime` on Linux as on Windows so programs without math calls do not link `libm.so.6` (`GLIBC_2.29` symbols)
  - [ ] Check `readelf -V` on `seam` and example executables in CI to catch unintended `GLIBC_2.3x` symbol requirements
- [ ] Two Linux linking modes:
  - [ ] Standalone (`NoCRuntime`): direct syscalls (`Syscall`) and the native heap (`modules/Heap`) with no `libc` and no dynamic linker, for programs with no `#foreign` C libraries and no `#plugin` / `dlopen` (depends on the Linux `libc`-free mode in Stage F)
  - [ ] System-integrated: dynamically link `libc.so.6` against an old baseline `glibc` ABI for programs that use `dlopen`, `Window`, `Vulkan`, `#plugin` or `#foreign` C libraries; statically link non-system `#library` archives and load system libraries via `dlopen`
- [ ] Target `glibc` baseline without a host chroot:
  - [ ] Add `Sysroot` and baseline `GlibcVersion` options to `Target` / `BuildOptions` and pass `--sysroot` in `Link`
  - [ ] Ship minimal ELF ABI stub libraries (or version scripts) for a baseline `glibc` (for example `2.17` or `2.28`) so `seam build` on any Linux host binds symbols such as `dlopen`, `dlsym` and `pthread_create` to pre-2.34 versions instead of host `GLIBC_2.34+`
  - [ ] In Stage E's own ELF linker, embed the baseline `glibc` symbol-version table directly so cross-distro Linux builds need no external sysroot or `clang`
- [ ] Minimize `glibc` symbol exposure in standard modules:
  - [ ] Use `Syscall` in Linux `OSMemory`, `FileSystem`, `Clock`, `Random`, `Net` and `Process` instead of newer `glibc` wrappers (`getrandom`, `statx`, `close_range`, versioned `fstat`)
  - [ ] Restrict `glibc` calls in standard modules to operations that coordinate with the dynamic linker or C libraries (`dlopen` / `dlsym`, `pthread` TLS/threads for C interop, `HEAP_PLATFORM`)
  - [ ] Keep the rule that all hardware and desktop APIs (`Vulkan`, `Window`, audio, GPU drivers) load through `dlopen` rather than direct linking
- [ ] Linux release packages (`.github/workflows/ci.yml`):
  - [ ] Build `seam-linux-x64.tar.gz` in an older Linux base container (for example Debian 11/12 or Ubuntu 22.04 with LLVM 23) or with the baseline `glibc` sysroot/stubs instead of directly on `ubuntu-24.04` (`glibc 2.39`), with `libffi` and `libgcc` statically linked
  - [ ] After Stage E replaces LLVM and `libffi`, ship the Linux `seam` compiler as a standalone `libc`-free binary

## Ports: ARM64 and macOS

Targets: Linux ARM64, macOS ARM64, macOS x64 and Windows ARM64. The LLVM backend covers all of them first. The Seam backend starts with x86-64 in stage E and adds ARM64 and other targets later.

The Odin compiler had CI jobs for these targets that could fail. The Seam compiler has only the targets Windows x64 and Linux x64 (`compiler/modules/Target`, `compiler/platforms/`), so CI has no job for them now. When all items of a target are done, add a required job for it to `.github/workflows/ci.yml`.

- [ ] Seam compiler: `Target` and platform folder for each target, and a stage 0 for the host of the target (a cross build from x64 or a release archive)

### ARM64 (Linux and macOS)

- [ ] LLVM target of the host: initialize AArch64 in addition to X86 and create the target machine for the host CPU
- [ ] Link the LLVM C API on Linux ARM64 (`apt.llvm.org`) and macOS ARM64 (Homebrew) in CI (the Odin compiler did this; `.github/scripts/setup-llvm.sh` still has the steps)
- [ ] Design document, "Seam ABI": register rules for AArch64, with the context register; then Seam ABI codegen
- [ ] Calling conventions that the AArch64 backend of LLVM rejects (`unsupported calling convention`: `cold_calls.sm`, `generics.sm`, `procedures.sm`, `tail_calls.sm`); check `#cold` and `#tail`
- [ ] `cpuRelax` emits `llvm.x86.sse2.pause` (`atomics.sm`)
- [ ] C calling conventions in codegen: AAPCS64 and the Apple variant (`c_abi.sm`, `c_bits_abi.sm`, `c_foreign.sm`, `run_ffi.sm`)
- [ ] C bitfield layout on AArch64 against the layouts of `clang`
- [ ] Update x86-64-only ABI tests (`context_dedicated_register`, `branch_weights_cold_and_force_inline_ir`)
- [ ] Linux ARM64: size of the mutex in `Thread/posix.sm`

### macOS

- [ ] Names of the C runtime and of dynamic libraries (`run_ffi.sm` and library tests)
- [ ] `Thread/posix.sm`: `gettid` does not exist (undefined symbol `_gettid`); layout and initial value of the mutex and the condition
- [ ] `Memory/posix.sm`: `mmap` flags, page size of 16 KiB on ARM64, zero pages after a decommit (`virtual_arena.sm`)
- [ ] `os_constant.sm` has no expected name for `.MacOS`
- [ ] Debug info: break and step in `lldb`
- [ ] macOS x64: LLVM 23.1.4 has no release for it, and Homebrew has no x86-64 macOS bottle of LLVM 23. Get an x86-64 LLVM, or remove the target
- [ ] `libffi` for macOS ARM64 is built without call frame information (`.github/libffi/build.sh`); a newer `libffi` release can remove this

### Windows ARM64

- [ ] Native build of the compiler (the Odin compiler ran under x64 emulation)
- [ ] `LLVM.lib` for ARM64 and the Windows ARM64 C calling convention (`libffi` is in `vendor/libffi/windows-arm64/`)

### Platform folders and release packages

- [ ] `platforms/macos/`
- [ ] Build option for platform folders outside the repository (consoles)
- [x] Release packages: LLVM is statically linked into the compiler binary (done for Windows x64 and Linux x64: `README.md`)

## Open questions

Language questions are in the design document ("Open"). They must be decided with the user before the phase that needs them. All stage F questions are decided; only the final language name and file extensions remain open.
