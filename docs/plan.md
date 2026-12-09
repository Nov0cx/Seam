# Seam compiler: implementation plan

Nov 30, 2026 · @Niklas

## Overview

This plan lists the work to build the Seam compiler, in order, with the work that is done. `Seam Language Design.md` is the specification. This plan does not change the language. When the plan and the design document do not agree, the design document is correct.

- Each stage uses only earlier stages. Do not start a later stage before the earlier one is complete.
- Before a test is written, list realistic inputs and usages. Test only cases that can break.
- When a step is done, set its checkbox in the same commit.
- Long-term compile speed target: 1 million lines of code per second. No stage must meet it, now or soon, and it is not shown that it is possible. The compile-speed benchmarks (stage B and stage C) show the distance to it.

**Decisions taken** (from the design document, "Decided")

| Topic | Decision |
| --- | --- |
| Bootstrap compiler | Odin. Implements language phases 1 to 4 |
| Self-hosting | The compiler moves to Seam after phase 4; the Odin compiler is then frozen |
| Intermediate form | Seam IR: basic blocks, typed virtual registers, locals in stack slots, no phi nodes |
| `#run` | Runs only in the IR interpreter, never in a backend |
| Backends | LLVM through the LLVM C API (bootstrap, release, targets not yet in the Seam backend); Seam backend written only in the Seam compiler (x86-64 first, then ARM64 and other targets; long-term goal: become the only backend) |
| LLVM | Pinned to LLVM 23 (major version 23); the LLVM C API linked as a shared library; LLVM tools are test oracles |
| Format strings | `%` for each value; `\%` becomes ASCII `0x10` (DLE) in string literals and writes `%` in format strings |
| Array `.count` | Compile-time constant when the base has no side effects; otherwise evaluates the base and returns `s64` |
| Bounds checks | Checked in debug builds and the interpreter; omitted in release builds; `#no_bounds_check` opt-out |
| Shifts | Constant count checked at compile time; runtime count `< 0` or `>= bits` traps in debug and interpreter, masked with `count & (bits - 1)` in release |
| Integer division | Division or remainder by zero traps in all builds and the interpreter; signed `min / -1` wraps to `min` and `min % -1` gives `0` |
| Branch and cold hints | `#likely` / `#unlikely` before an `if` condition or `case` label; `#cold` on procedures (error with `#force_inline`); cold calls and compiler error paths mark branches unlikely; optimization hints only, ignored by the interpreter |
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
| Interfaces as capabilities | Standard library convention: pass `Fs`, `Clock`, `Random` and `Net` as interface parameters; no new syntax |
| Conformance tests | `@test` procedures with one instance parameter `$G: X`; the `Testing` module collects them in the build metaprogram and runs each once per instance that the build file gives (usually from `implementationsOf`) |
| Hot reload | `#dynamic` plugin impls support `reload(.Entry, path)` between `unselect()` and `select()`, with host-owned state and `#creates` leak checks |
| Optional procs under `#dynamic` (review C) | Calling an optional proc outside `if Gfx.has(.proc)` or a linked `#required_if` flag is a compile error; runtime crash remains a safety net |
| `#forward` (review D) | Declaration-level forwarding only: generates constants, type aliases, required/default procs, and optional procs present in `inner`; wrapper declarations always win; `seam expand` shows the result |
| Signature repetition (review E) | Allow both full checked signatures and shorthand `name :: #signature { ... }` in impls; `seam fmt --expand-signatures` converts between them |
| Interpreter `#foreign` calls | Uses `libffi` to call C functions from `#run` |
| Impl initialization | No `#init` / `#deinit` hooks; impls initialize explicitly through interface procs |
| Generation handles | None built in; `#creates` / `#destroys` object counts handle lifecycle checks |
| Partial types | None. Interfaces have shared and opaque types; create procs return `*T` and take `allocator := context.Allocator` |
| IR layers | Seam IR holds language semantics; the Lowered IR holds the code generation decisions and is what both backends read, in both compilers |
| Targets and platforms | One `Target` value; one folder per platform; LLVM knows nothing of the SDK |
| Compile-time tooling | `seam build -trace-run`, `seam build -profile-run`, `seam expand`, `seam explain-call` |
| `#run` determinism | Declared inputs are recorded; `#foreign` calls are untracked and prevent caching |

**Pipeline**

```
 .sm / .smi ──► lexer ──► parser ──► checker ──► lowering ──► Seam IR ──┬──► IR interpreter (#run, tests)
                                        ▲                               ├──► codegen ──► Lowered IR ──► LLVM backend (C API) ──► .obj ──► clang (link) ──► exe
                                        └──── #run results, #insert ◄───┘                 (Seam backend: Seam compiler only)
```

**Packages** (`compiler/`, Odin, Apache 2.0)

| Package | Role | State |
| --- | --- | --- |
| `source` | Source files, spans, line and column | Done |
| `diag` | Diagnostics with source location | Done |
| `lexer` | Tokens for the full draft syntax | Done |
| `ast` | Syntax tree and printer | Done |
| `parser` | Parser for the full draft syntax | Done |
| `types` | Types, interning, layout, implicit conversions | Core types done |
| `check` | Names, types, constants | Core subset of one file |
| `ir` | Seam IR definition and text printer | Done for the core subset |
| `lower` | Checked tree to Seam IR | Core subset |
| `interp` | IR interpreter | Done for the core subset |
| `lir` | Lowered IR definition, verifier and text printer | Done |
| `codegen` | Seam IR to Lowered IR for one target: ABI parts, slots, expansions | Done for the core subset |
| `llvm` | LLVM backend: builds the module through the C API, writes the object, links with `clang` | Done for the core subset; reads the Lowered IR |
| `llvmc` | Binding of the LLVM C API functions that `llvm` uses | Done |
| `suite` | Test runner for `tests/run` and `tests/error` | Done |
| `fuzz` | Differential fuzzer comparing the interpreter and LLVM builds on generated programs | Done |
| `main` | Driver: `seam <command>` | `tokens`, `parse`, `check`, `typecheck`, `ir`, `lir`, `run`, `build`, `test-suite`, `fuzz` |

## Stage A: Base (Odin)

Goal: a small program runs in the interpreter and as an LLVM build, with the same output. The LLVM build can be debugged with line info.

- [x] Project setup
  - [x] `compiler/` with one package per part, collection `seam`
  - [x] Thor tasks: build, build release, test, check sketches, fmt (`.thor/tasks.lua`)
  - [x] Thor plugin: Seam syntax highlighting
  - [x] Debug builds use a tracking allocator; the driver reports leaks at exit
  - [x] README: build, run and test
- [x] Source files and diagnostics
  - [x] `Source_File` with line table; `Span` as a byte range
  - [x] Errors with file, line, column, source line and caret
- [x] Lexer
  - [x] All tokens of the draft syntax: directives, notes, raw strings (`#string`), ranges `..<` / `..=`, backticks
  - [x] `seam tokens <file>`
  - [x] Tests
- [x] Parser
  - [x] Full draft syntax: declarations, procedures, structs, enums, unions, `for` forms, `ifx`, `#if`, `switch`, directives, notes, `#code`, `#insert`, interfaces and impls
  - [x] Operator precedence as in the design document
  - [x] `#force_inline` on a procedure and at a call site
  - [x] Syntax tree printer; `seam parse <file>`
  - [x] `seam check <file|dir>` parses all `.sm` and `.smi` files below a directory
  - [x] Tests, and a corpus test: `seam-sketch/` parses without errors
- [x] Types
  - [x] Core types: integers, floats, `bool`, `string`, `void`, pointers, arrays, slices, structs, enums, procedure types, tuples, untyped constants
  - [x] Interning of composite types; nominal structs and enums
  - [x] C struct layout; zero-size types
  - [x] Implicit conversions: integer widening of the same sign, `f32` to `f64`, `null`, `*T` to `*void`
  - [x] Tests
- [x] Checker: core subset of one file
  - [x] Declarations in any order at file scope; cycle errors
  - [x] Constants: untyped constants, folding, range checks, casts that wrap
  - [x] Expressions: operators, calls with default arguments, multiple results, fields, index, `.count` / `.data`, compound literals, `cast`, `xx`, `ifx`, pointer arithmetic
  - [x] Statements: declarations, assignment and op-assignment, `if`, all `for` forms, `return`, `defer`, `break`, `continue`
  - [x] No closures: a procedure cannot use the locals around it
  - [x] Built-in `print(format, values)` with a constant format
  - [x] Every construct outside the subset gives "not supported yet"
  - [x] `seam typecheck <file>`; tests
- [x] Seam IR
  - [x] Module, procedures, slots, blocks, typed registers, terminators, source span per instruction
  - [x] Separate signed, unsigned and float operations
  - [x] `zero` value; `print` instruction (temporary, until `print` is a module procedure)
  - [x] Text printer; test
- [x] Lowering: checked tree to Seam IR
  - [x] Globals, procedures (also nested, with unique names), parameters in slots
  - [x] Expressions, implicit conversions, casts, `&&` / `||` / `ifx` with branches
  - [x] Addresses of fields and elements; a value that is not in memory is copied to a slot at the root
  - [x] All `for` forms; an inclusive range stops at the type maximum
  - [x] `defer` at scope end, `break`, `continue`, `return`; results are computed before the deferred code
  - [x] `print` with a constant format splits into one instruction per part
  - [x] `seam ir <file>`; tests
- [x] IR verifier
  - [x] Every block ends with exactly one terminator; no instruction after it
  - [x] Each register is written once and used only in blocks its block dominates
  - [x] Operand types agree with the instruction type; `Store` and `Load` types agree with the slot
  - [x] Run after lowering in debug builds and in all tests
- [x] IR interpreter (`compiler/interp`)
  - [x] Memory model: slots, globals and strings live in real host memory with the layout from `types`, so pointers are real addresses (needed later for `#foreign` calls from `#run`)
  - [x] Frames: a register array per call; parameters are the first registers
  - [x] All instructions: arithmetic with wrap at the type width, conversions, compares, `Load` / `Store` of aggregates, `Field_Addr`, `Index_Addr`, `Extract`, `Call` (direct and through a procedure value), `Print`
  - [x] Runtime errors with the source location of the instruction: division by zero, call depth limit
  - [x] `seam run <file>`: check, lower, interpret `main` (now builds through LLVM; see phase 2)
  - [x] Tests
- [x] LLVM backend (`compiler/llvm`)
  - [x] Pin the LLVM version (see open issues); find `clang` on `PATH` or from a flag
  - [x] Types: integers, floats, pointers (opaque `ptr`), arrays, structs with explicit padding, string and slice as `{ ptr, i64 }`, tuples as literal structs
  - [x] One `alloca` per slot in the entry block; instructions map one to one; `zero` is `zeroinitializer`
  - [x] Globals and string constants (`private unnamed_addr constant`)
  - [x] Entry point: the generated C `main` calls Seam `main`
  - [x] Runtime support: `print` of each type through a small C runtime (`runtime/`, zlib), compiled once by clang and cached
  - [x] Debug metadata: `DICompileUnit`, `DIFile`, `DISubprogram`, `DILocation` per instruction. Locals and types follow in stage B
  - [x] `seam build <file> -o <exe>`: write `.ll`, run clang (`-O0` debug, `-O2` release), link
  - [x] Check: break in a debugger (RemedyBG / Visual Studio on Windows, gdb or lldb on Linux) at a source line and step
- [x] Test runner
  - [x] `tests/run/*.sm`: programs with the expected output in a comment block at the end of the file
  - [x] Each program runs in the interpreter and as an LLVM build; both outputs must equal the expected output
  - [x] `tests/error/*.sm`: programs with expected diagnostics (`// error: line N`), for the checker
  - [x] An Odin test package or `seam test-suite` runs both; a Thor task runs it
  - [x] When clang is missing, the LLVM half is skipped with a message, not failed

### Stage A open issues

- [x] LLVM version: pick the version to pin (the installed clang is the candidate) and record it in "Decided".
- [x] `a.count` on an array is a constant, so in `mk().b.count` the call `mk()` is never evaluated. Decide if the expression must still run.
- [x] Bounds checks for array, slice and string index are not emitted. Decide the rule (always, debug only, `#no_bounds_check`) before stage B code depends on it.
- [x] Shift by a count at or above the bit width has no defined result in the IR. Decide: mask the count, or a runtime error in debug builds.
- [x] Integer division by zero and signed overflow of `min / -1`: define the result for both the interpreter and LLVM, so the two agree.
- [x] `print` is a built-in and an IR instruction. It moves to a module procedure with the `Core` module (Standard modules, after phase 3).

### Compiler memory

| Data | Allocator | Freed |
| --- | --- | --- |
| Source text, diagnostics | Growing virtual arena per run (`main.odin`) | End of run |
| Tokens and syntax tree | One arena per file | After the file is checked (or end of run when later phases need it) |
| Checker results, types | One arena per compilation | End of run |
| Seam IR | One arena per module | After the backend wrote it, or end of `#run` use |
| Scratch | `context.temp_allocator` | Before it leaves its scope |

- [x] Procedures that return allocated memory take `allocator := context.Allocator` last
- [x] Tracking allocator in debug builds; a leak is a bug
- [x] Per-phase arenas in the driver when more than one phase runs (`run`, `build`)

## Stage B: Language phases 1 to 4 (Odin)

Goal: the `seam-sketch/` files that use only phases 1 to 4 compile, and their tests pass. Each feature goes through all parts: parser (done for the full syntax), checker, lowering, interpreter, LLVM backend, tests in `tests/run` and `tests/error`.

### Compiler infrastructure and testing

- [x] Out-of-order checker (wait and resume): allow a procedure or declaration to pause on an unresolved name and resume later (Jai-style), supporting `#insert`, generated interfaces, the build message loop, and later multi-threaded compilation
- [x] Golden tests for error messages: compare full diagnostic output against golden files in `tests/error` so error messages stay stable as the checker changes
- [x] Differential fuzzing: generate random valid Seam programs and compare output between the interpreter and the LLVM build (any difference is a bug because traps are defined) (`compiler/fuzz`, `seam fuzz`)

### Lowered IR

The code generation decisions move from `llvm/emit.odin` into the Lowered IR (design document, "IR layers" and "Lowered IR"). The `define` and `declare` lines of the LLVM ABI tests must not change.

- [x] `lir`: types, values, instructions, procedures, globals; verifier and text printer; tests
- [x] The Seam ABI and C ABI classification moves from `llvm/seam_abi.odin` and `llvm/c_abi.odin` to `codegen`, with no change in behavior
- [x] `codegen`: slots, aggregate registers as slots, field and element addresses as byte offsets, `copy` and `fill`
- [x] `codegen`: Seam and C conventions, hidden result pointers, context, `#cold` wrappers, tail calls, entry point, linkage
- [x] `codegen`: checks, division and shift traps, string compare, `print` and atomics expanded
- [x] `codegen`: globals and constants as bytes with relocations, default context, scopes and variables for debug info
- [x] The LLVM backend reads only the Lowered IR; the old paths are removed
- [x] `seam lir <file>`; the unit tests of `lir` and `codegen` run in Thor and CI

### CI and ports

- [x] GitHub Actions (`.github/workflows/ci.yml`): build, unit tests, test suite, sketch check and a package for six targets; a tag `v*` makes a release of the targets that pass
- [x] `libffi` for Windows, Linux and macOS, x64 and ARM64 (`vendor/libffi/`)
- [x] Windows x64 and Linux x64 pass (required jobs). Windows ARM64 passes with the x64 compiler under emulation

### ARM64 and macOS

Targets: Linux ARM64, macOS ARM64, macOS x64 and Windows ARM64. The LLVM backend covers all of them first. The Seam backend starts with x86-64 in stage E and adds ARM64 and other targets later.

Their CI jobs may fail. When all items of a target are done, set `required: true` for its job in `.github/workflows/ci.yml`. The failures named in the items are from the last run before the backend moved to the LLVM C API.

ARM64 (Linux and macOS)

- [ ] LLVM target of the host: `llvm/target.odin` and `llvmc` initialize only the X86 target and create the machine for the CPU `x86-64`
- [x] Link the LLVM C API on Linux ARM64 and macOS ARM64 in CI. Linux ARM64 links the packages of apt.llvm.org, macOS ARM64 the formula of Homebrew
- [ ] Design document, "Seam ABI": register rules for AArch64, with the context register; then `llvm/seam_abi.odin`
- [ ] Calling conventions that the AArch64 backend of LLVM rejects (`unsupported calling convention`: `cold_calls.sm`, `generics.sm`, `procedures.sm`, `tail_calls.sm`); check `#cold` and `#tail`
- [ ] `cpuRelax` emits `llvm.x86.sse2.pause` (`atomics.sm`)
- [ ] C calling conventions in `llvm/c_abi.odin`: AAPCS64 and the Apple variant (`c_abi.sm`, `c_bits_abi.sm`, `c_foreign.sm`, `run_ffi.sm`)
- [ ] C bitfield layout on AArch64 against the layouts of `clang` (`types/types_test.odin`)
- [ ] `context_dedicated_register` and `branch_weights_cold_and_force_inline_ir` in `llvm/llvm_test.odin` expect x86-64
- [ ] Linux ARM64: size of the mutex in `Thread/posix.sm`

macOS

- [ ] Names of the C runtime and of dynamic libraries (`comptime/foreign.odin`, `check/check.odin`, `suite/suite.odin`, the library tests in `llvm/llvm_test.odin`) (`run_ffi.sm`)
- [ ] `Thread/posix.sm`: `gettid` does not exist (undefined symbol `_gettid`); layout and initial value of the mutex and the condition
- [ ] `Memory/posix.sm`: `mmap` flags, page size of 16 KiB on ARM64, zero pages after a decommit (`virtual_arena.sm`)
- [ ] `os_constant.sm` has no expected name for `.MacOS`
- [ ] Debug info: break and step in lldb
- [ ] macOS x64: LLVM 23.1.4 has no release for it, and Homebrew has no x86-64 macOS bottle of LLVM 23. The cross-built compiler cannot link an ARM64 `libLLVM.dylib`, and `clang` produces ARM64 code. Get an x86-64 LLVM, or remove the target
- [ ] `libffi` for macOS ARM64 is built without call frame information (`.github/libffi/build.sh`); a newer libffi release can remove this

Windows ARM64

- [x] The x64 compiler passes under emulation (CI)
- [ ] Native build: Odin has no `windows_arm64` target
- [ ] After that: `LLVM-C.lib` for ARM64 and the Windows ARM64 C calling convention (`libffi` is in `vendor/libffi/windows-arm64/`)

Platform folders (self-hosted compiler)

- [ ] `platforms/macos`
- [ ] A build option for platform folders outside the repository (consoles)

Release packages

- [ ] The compiler needs the LLVM shared library at run time. Put it into the package, or document the LLVM install as a requirement, for each target

### Phase 1: Core

- [x] Modules and files
  - [x] Module search paths: `modules/` next to the program, the standard modules, `-module-path`
  - [x] `#import "X"`, `X :: #import "X"`, `#load "file.sm"`, `#scope_file`
  - [x] One checker over many files; declarations in any order across files
  - [x] Module parameters `#import "X"(P = v)` (constants only in this phase)
- [x] Types and declarations
  - [x] `switch` with `case`, `#complete` for enums
  - [x] `#if` at file scope and in procedures (constant conditions)
  - [x] `ifx a else b`
  - [x] `using` on struct fields and parameters
  - [x] Unions, `enum_flags`
  - [x] Struct field default values
  - [x] `#type` and `#type,distinct`
  - [x] `#no_copy` structs and `move(x)` (review A)
  - [x] Jai-style relative pointers (`~T`, `~s16 T`) for data files loaded with one read and no pointer fixups
  - [x] Dynamic arrays `[..] T`, slicing `a[i..<j]`
  - [x] String compare
  - [x] Named arguments and spread `f(..args)`
  - [x] Variadic parameters `..T` and `..Any`; `Any` and a minimal `TypeInfo` for printing
  - [x] `sizeOf`, `alignOf`, `offsetOf`
  - [x] Explicit error handling: lexer, parser, checker and lowering for `or_return`, `or_else`, `or_break` and `errdefer`
- [x] Procedures
  - [x] Procedure values and procedure types as parameters
  - [x] `#force_inline` (procedure and call site)
  - [x] Branch and cold hints: parser (`#likely` / `#unlikely` on `if` conditions and `case` labels, `#cold` on procedures), checker (`#force_inline` + `#cold` error, cold call propagation to calling branches), Seam IR (`br_if` weight and procedure `cold` flag, automatic cold weights on bounds-check, div-by-zero, shift and assert traps), LLVM (`!prof` `branch_weights` `2000`/`1` and `cold` attribute), ignored by the interpreter
  - [x] Bounds checks (rule from stage A open issues)
- [x] Generics
  - [x] Polymorphic procedures `$T`, inferred at the call site, one instance per distinct `T`
  - [x] Polymorphic structs `TypedBuffer($T)`
  - [x] Instance cache and stable instance names for the IR and debug info
- [x] Overloading
  - [x] Procedure overloading: overload sets in scopes and across imports; duplicate signature errors
  - [x] Overload resolution: positional, named, default, variadic and polymorphic arguments; exact over conversion and concrete over polymorphic ranking; ambiguity errors
  - [x] Overloaded procedure values: selection from expected type and `#procedure_of_call`; unique IR names
  - [x] Operator overloading syntax: `operator` keyword in lexer; `operator <op> ::` (`[]`, `[]=`, `*[]`) and `#symmetric` in parser and AST
  - [x] Operator overloading semantics and lowering: user-defined operand check, `#symmetric`, `!=` from `==`, compound assignment (`*T` or fallback to binary op), subscript read/write/address, lowering to calls with unique IR names
- [x] Implicit context
  - [x] `Context` struct and hidden context pointer on every Seam procedure in a dedicated register (`r13` on x86-64, LLVM `swiftself`)
  - [x] `push_context`, `#add_context`
  - [x] `#c_call` procedures have no context
- [x] Threads and atomics (design document, "Threads and atomics")
  - [x] Built-in constant `OS` and type `OperatingSystem`
  - [x] `Thread` module: create, join, sleep, current thread; Windows threads and pthreads behind one API
  - [x] A new thread starts from a copy of the parent's context with its own `ThreadIndex` (its temp storage comes with the Allocators step)
  - [x] Thread-local variables (`#thread_local`); LLVM `thread_local`
  - [x] Atomics as `#intrinsic` procedures of the `Thread` module, with `MemoryOrder`: load, store, exchange, compare-exchange (strong and weak), add, sub, and, or, xor, nand, min, max, increment and decrement wrap, fences, `cpuRelax`; LLVM `atomicrmw`, `cmpxchg`, `fence`
  - [x] Mutex, condition variable, semaphore, once
  - [x] Interpreter: threads in `#run` are an error until there is a reason to support them
  - [x] Tests: data race tests with a thread sanitizer build (`-fsanitize=thread` through clang; Linux only, `-sanitize thread`, suite markers `tsan` and `tsan-race`)
  - [x] Procedures that allocate follow the allocator parameter rule (see "Standard modules"): the `Thread` module allocates nothing
- [x] Allocators
  - [x] `Allocator`, `AllocatorMode`, `AllocatorProc` as in the design document; `Caps` with `AllocatorCaps` (built-in types)
  - [x] Struct and array constants: a compound literal of constants is a constant (`HEAP :: Allocator.{ heapProc, null };`)
  - [x] `Memory` module (`modules/Memory/Memory.sm`) loaded into every program; the protocol types move from the compiler into it; only used procedures are lowered
  - [x] `caps(a)`, `alloc`, `resize`, `free`, `new`, `newArray` in the `Memory` module; `#add_context` field `Allocator`
  - [x] `#run`: `context.Allocator` of the compile-time context allocates in the interpreter (`@Incomplete` in `interp.machine_call`); also for programs that the interpreter runs
  - [x] Heap allocator (default `context.Allocator`): wraps the C `malloc` / `realloc` / `free`. A native heap follows after the swap (stage F)
  - [x] Arena with mark / rewind
  - [x] Virtual arena. Phase 1 calls the OS directly; phase 3 moves it behind the `OSMemory` interface
  - [x] Per-thread temp storage (`#add_context` field `TemporaryStorage`), `TEMP`, `resetTemporaryStorage`, `tempMark`, `tempRewind`; `threadStart` gives the new thread its own temp storage
  - [x] Tracking allocator with `#caller_location`
  - [x] `tempCString` (moved from C interop: needs temp storage)
  - [x] Procedures that allocate follow the allocator parameter rule (see "Standard modules")
- [x] C interop
  - [x] `#library`, `#system_library`, `#foreign` (with symbol rename); interpreter calls are a runtime error; `// suite: llvm-only` tests
  - [x] `#c_variadic` with C default promotions
  - [x] `#export "name"`
  - [x] Library output: `seam build -build-mode dll|lib` writes a shared or static library with the `#export` procs
  - [x] LLVM: C calling convention and struct passing rules for Windows x64 and System V; C helper files for run tests
  - [x] `#c_layout`, `#bits N` with the target C bitfield layout
- [x] Debug info: locals, parameters and types in LLVM debug metadata. Also globals, lexical scopes and procedure types. Debug builds only. Seam IR keeps the scopes and the declaration of each variable; `llvm/debug.odin` writes the metadata
  - [x] `context` (including `push_context`) and the members that a `using` parameter brings in are variables (`Debug_Var` with byte offsets and dereference steps)
  - [x] A `#force_inline` body has variables and inline records (`inlinedAt`) in the caller
  - [x] Types and their fields have declaration file and line

### Phase 1 open issues

- [x] `Context` has `ThreadIndex` and the `Memory` fields `Allocator`, `TemporaryStorage` and `AllocLocation`. The `Core` step (Standard modules, after phase 3) adds `Logger` and `AssertionFailed` (design document, "The context").
- [x] Dynamic arrays allocate through their `Allocator` field (`growArray` and `freeArray` in the `Memory` module), not through the C runtime. An unset allocator becomes `context.Allocator` at the first growth.
- [x] `#run` of code that uses a constant with a type error panics in lowering (`slot s0 has invalid type`): `BAD :: cast(*void) true;` used in a procedure that a `#run` calls. Fix: a body that names a failed declaration fails, so the `#run` does not start.
- [x] A procedure type with parameters in a declaration does not parse: `f: (s32) #c_call = p;` parses `(s32)` as a parenthesized expression. `f: () #c_call` and `#type (code: s32) #c_call` work.
- [x] `main :: () #c_call` is reported only by `seam run` and `seam build` (interpreter and LLVM entry checks), not by the checker.
- [x] `#add_context` after `Context` is laid out is an error: a module imported only inside a procedure body, or source injected by the stall hook. Decision: keep the error; `#add_context` must come from top-level code or top-level imports discovered before `Context` is laid out.
- [x] `#c_call` procedures use the default LLVM calling convention without the C struct passing rules (`@Incomplete` in `llvm/emit.odin`). Done with "LLVM: C calling convention and struct passing rules" in C interop.
- [x] Seam ABI: write the register rules for Seam procedures in the design document (arguments, results, hidden pointers, context register) for Windows x64 and System V. The LLVM emitter splits structs into registers itself instead of passing LLVM aggregates, so the ABI does not depend on how LLVM lowers aggregates. The Seam backend and `#dynamic` libraries follow the same rules. `#c_call` procs keep the C rules
- [x] Seam ABI: a struct parameter larger than 16 bytes is passed as a read-only pointer to the caller's value. The callee copies it only when it writes to the parameter or takes its address. A change to the value through another pointer during the call is visible to the callee
- [x] Seam ABI: a result larger than 16 bytes is written through a hidden pointer to its destination (the variable of `x := f()`, the result of the caller for `return f()`), with no temporary copy
- [x] Seam ABI bug (from the by-reference result step): a declaration `x := f()` or `x := T.{...}` writes into the slot of `x` during the call or while it builds the literal. In a loop, the slot of `x` is the storage of the previous iteration, so a pointer saved from it (`seen = *x;`) reads the new, partly written value: `x := T.{i, seen.A, 0}` gives `seen.A == x.A`. Before, the value was built in a temporary. Use the variable as the destination only when its address is not taken in the procedure, else a temporary. Add this condition to "Seam ABI" and "Seam IR" in the design document. A test in `tests/run` with a loop and a saved pointer
- [x] LLVM backend: build the module through the LLVM C API instead of writing `.ll` text and compiling it with `clang`. An Odin binding for the C API functions that the emitter uses, linked against `LLVM-C.lib` / `LLVM-C.dll` on Windows and `libLLVM-23.so` on Linux. Optimize with `LLVMRunPasses` (`default<O0>`, `default<O2>`) and write the object with `LLVMTargetMachineEmitToFile`. `clang` still compiles the runtime and links. `-keep-ll` prints the module; the emitter tests read the printed module. Measure against the text path with the generated benchmark (93k lines: `clang` 4.4 s at `-O0`, of which about 1.5 to 2 s read the 37 MB `.ll` text). Result (`thor bench`, 92,982 lines, compiler built with `-o:speed`): debug build 5.4 s to 2.8 s (backend 4.7 s to 2.1 s: emit 0.24 s, passes 0.02 s, object 1.5 s, link 0.28 s); release build 123 s to 118.5 s (the `default<O2>` passes on the large `main` take 104 s)
- [x] Seam ABI: the LLVM emitter splits values of up to 16 bytes into 8-byte INTEGER and SSE parts and passes and returns them as scalars, as in "Seam ABI". Today it passes LLVM aggregates (a `{f32, f32, f32}` goes into XMM0, XMM1 and XMM2, not two parts) and returns more than one result as an LLVM aggregate. Results use only RAX, RDX, XMM0 and XMM1; the other results go through hidden pointers. Today LLVM returns three `s64` results in RAX, RDX and RCX, and puts the third `f32` of three `f32` results and the last two fields of a `{f32, f32, f32, f32}` result on the x87 stack (Windows). Copy aggregates with `memcpy` or field by field, not with aggregate `load` / `store`, so `-O0` code generation does not fall back from FastISel to SelectionDAG
- [x] Seam ABI: `#cold` procs use `coldcc` (preserve_most), so their callers keep values in registers across the call
- [x] `#tail` on a call: a guaranteed tail call (LLVM `musttail` with the Seam convention, frame reuse in the interpreter); an error when the call cannot be a tail call. Not with `#cold`: LLVM restores the argument registers of a `coldcc` `musttail` call

### Phase 2: Compile-time

- [x] `#run expr` and `#run -> T { }` in the interpreter
  - [x] `seam run` builds an executable with LLVM and runs it; the interpreter runs only `#run` code and the test suite
  - [x] Seam IR: data globals (bytes and relocations) in the verifier, printer, interpreter and LLVM backend
  - [x] Interpreter machine: run a procedure, read its result, query memory regions; limits: step count and memory, with an error at the `#run` location
  - [x] Procedure body state in the checker; lazy lowering of only the reachable procedures and globals (`lower_run`)
  - [x] Checker: `#run expr`, `#run -> T { }`, `#run { }`, file-scope `#run f();`; wait for callee bodies; cycles are errors
  - [x] Results become constants or global data; pointers inside results are written as relocated data
  - [x] Global variables with initializers that are not constant run through `#run`
  - [x] `libffi` in `vendor/libffi/` and an Odin binding
  - [x] `#foreign` calls from the interpreter via `libffi`; symbols from dynamic libraries
  - [x] `#run` code gets a compile-time context whose allocators belong to the interpreter (a copy of the default context; dynamic arrays allocate in the interpreter; `context.Allocator` follows in the Allocators step)
- [x] `#compile_time` procedures; `#assert`
- [x] Reflection: full `TypeInfo`, `typeInfo(T)`
- [x] Typed notes `@name(args)` with constant arguments, readable through `typeInfo`
- [x] `#modify` on polymorph parameters: reject with a message, or rewrite
- [x] `#compiles(expr)`
- [x] `#caller_location`; errors from `#run` code point at the user code
- [x] Build metaprogram: `Build.sm`, workspaces, message loop, `addBuildString`
  - [x] `#compiler` procedures and the `Compiler_Call` IR op; the interpreter calls the host for them
  - [x] Checker session API: `begin`, `step` (`Typechecked`, `Idle`, `Done`), `add_file`, `add_string`, `finish`
  - [x] `Compiler` module (`modules/Compiler/Compiler.sm`): workspaces, build options, messages
  - [x] Workspace host (`compiler/workspace`): `compilerWaitForMessage` steps the workspace; `TypeInfo` and notes are written into the metaprogram
  - [x] Driver: `seam build Build.sm - args` gives `CompileTimeCommandLine`; workspaces without intercept compile after the default workspace
  - [x] Tests: `tests/build/*.sm`

### Phase 3: Interfaces

- [x] Module folders: `<Name>.smi` interface; impls by file or folder name
- [x] `#interface Name(params)`; parameters visible to the interface and every impl
  - [x] Interface-typed parameters (`P: Platform`, impl parameter `inner: Gfx`): with `#interface "X"` as a value
- [x] Member kinds: shared type, opaque type, required constant, required proc, `#default` proc, `#optional` with `#required_if`, `#compile_time` proc
  - [x] `X :: T;` is a required constant; a shared alias is `X :: #type T;`
  - [x] Opaque types: code outside the impl uses only pointers (selectors, `.*`, literals, `sizeOf`, values, polymorphic type arguments)
  - [x] Overloaded interface procedures; required constants of struct or array type
- [x] `#implements Interface, "name"`; name matches the file or folder; impl parameters
- [x] Exact signature check of each required member; `#signature` shorthand (review E); sealed impls
- [x] `#where` gates; `#exists`
- [x] Static binding at the import: `impl = "x"` or a build constant
  - [ ] `#dynamic` binding (a later phase)
- [x] Instance identity: interface, impl and all arguments; `#distinct`
- [x] Type identity: shared types one per interface; opaque types one per instance; no implicit conversion between instances
- [x] `#interface "X"` as a value and as a constraint `$G: Gfx`
- [x] Polymorphic members (static binding)
- [x] `#creates` / `#destroys` / `#borrows` directives: syntax and compiler checks (review B)
- [x] `typeInfo(#interface "X")` and `typeInfo(instance)`
- [x] `.InterfaceInstance` build message; `checkAllImplementations(w)`
- [x] Conformance tests per interface: `@test` procedures generic over `$G: Interface` run against every impl whose `#where` passes on the host
  - [x] `.Typechecked` sends polymorphic procedures with `Polymorphic` and `InstanceParameters`
  - [x] Imports inside check-only impls are check-only (no messages, libraries or code)
  - [x] `implementationsOf(inst)` in the `Compiler` module
  - [x] `Testing` module (`modules/Testing/Testing.sm`): `testingAddInstance`, `testingHandleMessage`, generated `runAllTests`
  - [x] Sketch: `Build.sm` and `tests/gfx_tests.sm` use `Testing`
- [x] Prelude modules (design document, "Prelude modules")
  - [x] Design: `modules/Prelude/`, `Rand`, capability interface APIs, `OSMemory` `RESERVE_GRANULE` in the design document
  - [x] `modules/Memory/` moves to `modules/Prelude/Memory/`; the compiler loads every prelude module, `Memory` first
  - [x] Imports inside a prelude module look only in the standard modules directory; their modules are implicit (lazy lowering, no `.Typechecked` and `.InterfaceInstance` messages, no unused warnings)
- [x] Virtual arena moves behind `OSMemory` (`win32.sm`, `posix.sm`)
- [x] Capability interfaces in standard modules (design document, "Capability interfaces")
  - [x] `Random` (`OS`, `Fixed`) and the prelude module `Rand` with `context.RandomState`; `threadStart` gives a deterministic child a jump of the parent's state
  - [x] `Clock` (`OS`, `Fixed`)
  - [x] `Fs` (`OS`, `Memory`)
  - [x] `Net` (`OS`, `Memory`)
  - [x] Conformance tests with `Testing` over the impls of each interface (`tests/build`)
  - [x] Sketch: `modules/Prelude/Memory`; `Platform.smi` without `readEntireFile` and `nowSeconds`; `GameAPI` uses the `Net` procedures

### Phase 3 open issues

- [x] A call of a polymorphic interface procedure inside its impl that is checked before the interface member is resolved does not run the `#modify` of the interface: the call resolves the interface member first (`resolve_impl_template_member`)
- [x] Overloaded polymorphic interface procedures: the impl gives each overload with its parameter types
- [x] `#modify` on a procedure with an instance parameter `$G: X`: `G` is the instance in the block, not assignable
- [x] Shared types after a `#load` or a bare `#import`: the instance decides the names that the interface file does not declare (`name_depends`, `check/shared_types.odin`)
- [x] A type mismatch between two instances names each instance by its import constant (`*G.Handle` to `*G2.Handle`) with a note at each import
- [x] `TypeInfoInterface`: procedure `Notes`, declarations inside a top-level `#if` with `IsConditional`, `IsRequired` from the checked value (`complete_interface_info`)
- [x] `checkAllImplementations`: errors in the interface file of a check-only instance are kept, with a note at the impl
- [x] A polymorphic procedure instance that only check-only code makes from a procedure of the program is check-only and not lowered (`Proc_Info.check_only`)
- [x] The `Testing` runner prints the import arguments when an impl has more than one instance: `name(impl = "Memory", CAPACITY = 16, L = Log)`
- [x] Run the Linux (WSL) unit tests and suite for the Phase 3 interface work

### Phase 4: Metaprogramming

- [x] `#insert "string"` (parsed in place) and `#insert code`
- [x] `Code` values: `#code expr`, `#code { }`, `#unquote(x)`, `#unquote(..list)`, with hygiene
- [x] `compilerGetNodes`, `codeRewrite` (with and without data), `makeIdent`, `makeCall`, `makeProcedure`, `makeBlock`
- [x] `TypedCode` parameters
- [x] Macros: `#expand`, hygiene, backtick names, `` `defer ``, `` `return ``
  - [x] Code parameters of overloaded `#expand` procedures (`@Incomplete` in `quote_macro_args`)
- [x] Macro `#caller_scope` parameter: implicit call-site binding, explicit forwarding across nested `#expand` macros, multiple `#caller_scope` parameters, direct `c.name` lookup
- [x] Trailing blocks for a last `body: Code` parameter
- [x] `withAllocator`, `withTempMark` and `pushAllocator` macros in the `Memory` module (moved from the Allocators step)
- [x] `#insert(name = code) body`, `#insert(break = break)`
- [x] `forExpansion` with `*`, `<` and `<=COND`
- [x] `#insert` in `.smi` files, declarations only; generation before impl checks. The shared type test decides the names of inserted code in the instance, as for `#load`
- [x] `SOA` standard library module built with `#insert` and reflection (not a built-in language feature)
- [x] `seam expand <file>`: the program after `#insert`, macros and generated interfaces; also for `.smi` files
- [x] give errors at expaned location and at original in the program (see compile time tooling)

### Standard modules (zlib, after phase 4)

Rule for all Seam modules in this repository, also the phase 1 `Thread` module and allocators: a procedure that allocates memory takes `allocator := context.Allocator` as its last parameter. Do not add an overload without the allocator. A `#c_call` export, which has no context, takes the allocator as a normal parameter.

- [x] `Core`: `print`, `tprint`, `StringBuilder`, `assert`, `log` with `%` formats, `CLI` using reflection on struct
- [x] `Utf8`: UTF-8 decode, encode, validation, codepoint count and codepoint iteration
- [x] `print` built-in and the IR `Print` instruction are removed
- [x] `Math`: scalar math, vectors (`Vec2`/`Vec3`/`Vec4`, `f64`, `s32`), column-major matrices (`Mat2`/`Mat3`/`Mat4` with transforms and projections), complex numbers (`Complex`/`Complexd`), and quaternions (`Quat`/`Quatd`)
- [x] `HashMap` interface (`modules/HashMap/HashMap.smi` with `SwissSWAR`, `BackwardShift` and `LinearTombstone` impls, pointer-based opaque handle)
- [x] Improved `Testing` module: expectation helpers (`expect`, `expectEq`, `expectNe`, `expectLt`, `expectLe`, `expectGt`, `expectGe`, `expectFail`) with file/line and value output, plus `void`-returning `@test` procedures alongside `bool`-returning tests
- [x] Precise sleep: `Clock.sleepPrecise` (`OS` uses `CreateWaitableTimerExW` / `clock_nanosleep` with a spin-wait tail; `Fixed` advances virtual time)

Open issues:

- [x] `assert` built-in and IR `Assert_Check` instruction are removed; `assert` lives in the `Core` module.

### Compile-time tooling

Design document, "Compile-time tooling". It comes with phase 4 and does not block phase 3.

- [x] `seam build -trace-run`: location, reason, inputs and untracked `#foreign` calls of each `#run`
- [x] `seam build -profile-run`: time and peak memory of each compile-time block
- [x] `seam explain-call <file> <name>`
- [x] `compilerReadFile`, `compilerListFiles`, `compilerGetEnv` in the `Compiler` module; the build records the declared inputs
- [x] Errors in generated code show the chain of `#insert` and macro invocations

### Stage B done when

- [x] Language specification (`md`, `html`, `pdf`) (`docs/spec/seam-spec.{md,html,pdf}`, built by `tools/build_spec.mjs`)
- [x] These sketch files compile and run: `src/main.sm`, `examples/allocators.sm`, `examples/c_interop.sm`, `examples/meta.sm`, `examples/macros.sm`, `examples/code_ast.sm`, `modules/*` used by them, `tests/gfx_tests.sm`, `tools/render_diff.sm`, `Build.sm`. (`src/main_dynamic.sm` needs phase 5.)
- [x] All `tests/run` programs give the same output in the interpreter and the LLVM build.
- [x] Naming convention (design document, "Naming") applied to built-ins, module file lookup, tests, examples, sketches and documents
- [ ] Compile-speed benchmarks (baseline before self-hosting): run a release build of the Odin compiler over multiple runs and record average compile time (total wall time and per-phase times: lex, parse, check, lower, backend) for:
  - [ ] Building the standard library into a library
  - [ ] Compiling `seam-sketch` and larger multi-module projects

## Stage C: Self-hosted compiler (Seam)

Goal: stage 2 and stage 3 builds of the compiler write identical `.ll` files. All tests pass.

- [ ] Port in the same order as stage A: source and diagnostics, lexer, parser, types, checker, lowering, IR, interpreter, LLVM backend, driver
- [ ] Use phases 1 to 4 only
- [ ] The backend is an interface: `Backend.smi` with an `LLVM` impl
- [ ] `Target` value and platform folders `platforms/windows` and `platforms/linux` (design document, "Targets and platforms")
- [ ] Port the compile-time tooling
- [ ] Allocators: one arena per compiler phase or work unit; tracking allocator in debug builds
- [ ] Multi-threaded compilation (using the `Thread` module and per-work-unit arenas):
  - [ ] Worker thread pool with `-jobs N` (defaults to host core count; `-jobs 1` runs single-threaded)
  - [ ] Parallel file reading, lexing and parsing per file
  - [ ] Parallel checking of independent procedure bodies and parallel lowering to Seam IR
  - [ ] Parallel backend code generation per module or procedure batch
  - [ ] Deterministic output and diagnostic order: `-jobs 1` and `-jobs N` produce byte-identical `.ll` output and the same diagnostics
  - [ ] Thread-safety tests under the thread sanitizer (`-fsanitize=thread`)
- [ ] Faster interpreter (compact register bytecode VM):
  - [ ] Lazy per-procedure lowering from Seam IR to a flat bytecode array with direct PC branch targets
  - [ ] Type-specialized opcodes (by kind and width) with precomputed field byte offsets and element strides
  - [ ] Uniform 64-bit register file and per-procedure constant pool (no `ir.Value` union switching or aggregate `Reg_Value` structs)
  - [ ] Contiguous call stack with a bump frame pointer for registers and slots (no per-call arena allocations)
  - [ ] Tail-call threaded dispatch using `#tail` (one handler procedure per opcode)
  - [ ] Out-of-line PC-indexed debug and span table, read only on traps, `compilerReport` and `-profile-run`
  - [ ] Safepoint step-limit checks on calls and backward branches instead of every instruction
- [ ] Remove C runtime and `libc` dependencies where possible (macOS keeps `libSystem` because it has no stable syscall ABI; the compiler binary still links `libLLVM` and `libffi` until stage E replaces them):
  - [ ] Replace `runtime/seam_runtime.c` with Seam runtime code (traps, string compare, memory helpers, program entry points)
  - [ ] Windows: drop `libc` / CRT from Seam programs (use Win32 system DLLs, with `kernel32` `HeapAlloc` / `HeapReAlloc` / `HeapFree` until the native heap allocator replaces it)
  - [ ] Linux: optional `libc`-free mode using direct syscalls (`mmap`, `read`/`write`, `clone`/`futex`, `clock_gettime`, `getrandom`, sockets, `exit_group`) for standalone Seam programs; keep `libc` when linking `#foreign` C libraries or `#plugin` (`dlopen`)
- [ ] Incremental builds via content hashes: cache per-module Seam IR and `#run` results keyed by input hashes (with the declared `#run` inputs; a `#run` with untracked `#foreign` calls is not cached)
- [ ] The test suite runs against both compilers during the port
- [ ] Bootstrap check: Odin compiler builds stage 1; stage 1 builds stage 2; stage 2 builds stage 3; stage 2 and stage 3 `.ll` are byte-identical
- [ ] Compile-speed benchmarks (after self-hosting): run the same benchmarks with a release build of the stage 2 Seam compiler over multiple runs (both `-jobs 1` and multi-threaded) and compare average compile times (total and per-phase) against the Odin baseline:
  - [ ] Building the standard library into a library
  - [ ] Compiling `seam-sketch` and larger multi-module projects
  - [ ] Compiling the Seam compiler itself (cold build and incremental build with the content-hash cache)
  - [ ] Heavy `#run` workload comparing the bytecode VM against the Odin IR interpreter

## Stage D: Swap

- [ ] The Seam compiler is the only compiler in development
- [ ] The Odin compiler is frozen; it gets only fixes that the bootstrap needs
- [ ] Decide the bootstrap path for new checkouts (design document, Open: chain of tagged versions or a checked-in `.ll` build)

## Stage E: Seam backend (Seam compiler only)

Goal: the compiler builds itself with the Seam backend (x86-64 first). All tests pass on both backends.

- [ ] The Seam backend reads the Lowered IR (design document, "IR layers"), ported to Seam in stage C
- [ ] `Seam` impl of `Backend.smi`, structured with shared codegen, object and debug writers and per-architecture target encoders (x86-64 in stage E; ARM64 and others later)
- [ ] Instruction selection, block layout from branch weights and `#cold` (likely path falls through, unlikely blocks at the end), and a simple register allocator from Lowered IR
- [ ] x86-64 encoder; bytes checked against `llvm-mc --show-encoding`
- [ ] COFF objects (Windows) and ELF objects (Linux); checked with `llvm-objdump` and `llvm-readobj`
- [ ] Line info, then locals and types: CodeView (`.debug$S`, `.debug$T`) and DWARF
- [ ] Unwind info: `.pdata` / `.xdata` and `.eh_frame`
- [ ] Assembly text output for reading and diffs against the LLVM path
- [ ] Link with link.exe, lld-link or ld
- [ ] Differential fuzzing compares the interpreter, the LLVM build and the Seam backend

Long term (after stage E, toward replacing LLVM as the only backend):

- [ ] ARM64 target encoder (AArch64) and Mach-O object writer; other architectures as needed
- [ ] Optimization passes and release-grade register allocation so the Seam backend covers release builds and removes the LLVM dependency
- [ ] Optional baseline JIT for hot `#run` procedures reusing the Seam backend encoders (x86-64, later ARM64), keeping all `#run` safety checks and safepoint limits, with the bytecode VM as the portable default and fallback
- [ ] Replace `libffi` for `#run` `#foreign` calls with a native Seam ABI call thunk built on the Seam backend encoders, removing the last C library dependency from the compiler binary on Windows and Linux once LLVM is removed

## Stage F: Language phases 5 to 7 (Seam compiler)

Each feature is tested on both backends.

### Native heap allocator (standard modules)

A heap allocator written in Seam, faster than the platform `malloc` and thread safe. It is a standard module, not a language feature. It needs threads and atomics (phase 1) and the `OSMemory` interface (phase 3).

- [ ] Size classes for small allocations; one page group per size class with a free list
- [ ] One heap per thread: allocation and free from the own thread take no lock
- [ ] Remote free: a free from another thread goes to an atomic list of the owning heap, which collects it at its next allocation
- [ ] Large allocations go directly to `OSMemory` reserve and commit
- [ ] Empty pages return to the OS after a delay; a heap of a finished thread is given to another thread
- [ ] `RESIZE` in place when the size class or the committed pages allow it; `CAPS` reports what the heap supports
- [ ] Works with the tracking allocator (wrapped like every other allocator)
- [ ] Tests: free from other threads, double free in debug builds, fragmentation, release of memory to the OS, a stress test under the thread sanitizer
- [ ] Benchmarks against the platform `malloc` and mimalloc on Windows and Linux: single thread, many threads, producer and consumer threads
- [ ] It becomes the default `context.Allocator` only when the benchmarks show it is faster on both platforms

### Phase 5: Dynamic interfaces

- [ ] `#dynamic .[...]` binding; dispatch tables
- [ ] Generated API: `Impl`, `available()`, `select()`, `selected()`, `unselect()`, `has(.proc)`, `impl(.X)`
- [ ] Select rules: crash with a message for calls before `select()`, double `select()`, leaks at `unselect()` (crash paths marked cold automatically)
- [ ] Impl constants as runtime values; `#if` on them is an error
- [ ] `#compile_time` procs once per listed impl
- [ ] Live-object counts from `#creates` / `#destroys`; `#probe`, `#on_unselect`
- [ ] Optional procs under `#dynamic` (review C): require `if Gfx.has(.proc)` or linked `#required_if` guard at compile time; runtime crash as safety net
- [ ] Disallow `#add_context` in `#dynamic` interface impls

### Phase 6: Advanced interfaces

- [ ] Wrapper impls and `#forward` (review D): declaration-level forwarding for undeclared constants, type aliases, required/default procs, and present optional procs; shown by `seam expand`
- [ ] Generated interfaces (`GameAPI.smi`)
- [ ] `#export_instance` and C headers; the generated entry points create a default context on entry
- [ ] Runtime plugins: `#plugin "gfx_*.dll"`; disallow `#add_context` in `#plugin` impls
- [ ] Hot reload for `#dynamic` plugin impls: `reload(.Entry, "path.dll")` between `unselect()` (with `#creates` leak check) and `select()`, preserving host-owned state

### SIMD

- [ ] Portable SIMD vector types: syntax (see open questions), layout and alignment, lane access and swizzles, arithmetic, bitwise and comparison operations
- [ ] Seam IR vector types and instructions; interpreter support
- [ ] Portable `Simd` standard module: shuffles, blends, horizontal reductions, masked load and store, FMA, conversions
- [ ] Target intrinsics module (`x86_64` SSE2, SSE4.1, AVX, AVX2 and FMA, gated with `#if`)
- [ ] LLVM backend: vector types, vector instructions and target intrinsics
- [ ] Seam backend: XMM/YMM register allocation, SSE/AVX instruction selection and encoding for x86-64 (checked against `llvm-mc --show-encoding`), later ARM64 NEON
- [ ] Tests across the interpreter, LLVM and Seam backends

### More modules

- [ ] image loading libary (like stdimg)
- [ ] 3D Object loader for obj, glft, glb, fbx
- [ ] Format parser (json, ini, xml)
- [ ] Data only font format (also tool to convert ttf into this format)

### Shaders in Seam (standard modules)

- [ ] `Shader` standard module (`zlib`): write vertex, fragment, compute and mesh shaders in Seam with `TypedCode`, structs and typed notes (`@location`, `@binding`, `@builtin`, `@workgroupSize`)
- [ ] Shader subset validation at compile time: reject recursion, dynamic allocation, raw pointers, `context` use and unsupported host calls with errors at `#caller_location`
- [ ] Emitters from `TypedCode` and `TypeInfo` for SPIR-V (Vulkan), HLSL/DXIL (D3D12), MSL (Metal) and GLSL (OpenGL)
- [ ] Host and shader struct layout checks (`std140`, `std430` and push constants)
- [ ] Integration with `#compile_time` `Gfx.compileShader` for static and `#dynamic` bindings
- [ ] Tests: validate generated SPIR-V, DXIL, MSL and GLSL outputs with target shader tools and `Gfx` conformance tests

### Solver (standard modules)

- [ ] `Solver` standard module (`zlib`): dense and sparse numerical solvers (`f32`, `f64`), built on `Math` and `Simd`
- [ ] Direct linear solvers and factorizations: LU with partial pivoting, Cholesky (`LL^T`, `LDL^T`), QR, SVD and linear least squares
- [ ] Iterative linear solvers: Conjugate Gradient (CG), BiCGSTAB and GMRES with preconditioners (Jacobi, incomplete LU)
- [ ] Eigenvalue solvers and nonlinear solvers (Newton, Gauss-Newton, Levenberg-Marquardt)
- [ ] Sparse matrix storage (CSR, CSC) with sparse direct and iterative solves
- [ ] Memory rules: procedures that allocate take `allocator := context.Allocator`; repeated solves accept caller-provided workspace buffers with no hidden allocations
- [ ] Tests: residual checks, singular and ill-conditioned matrices, non-square systems, and comparison against reference results

### Phase 7: Ecosystem

- [ ] C header parser: `cBindings` with layout asserts
- [ ] Formatter (`seam fmt`, `--expand-signatures`)
- [ ] LSP server: diagnostics, hover, go-to-definition, completions, interface/impl navigation
- [ ] Debugger support
- [ ] Documentation generator tool written in Seam: builds `html` and `pdf` from Markdown sources, with Seam syntax highlighting and checked code examples
- [ ] User documentation (`md`, `html`, `pdf`): language guide, interfaces, metaprogramming, standard modules, CLI and build reference
- [ ] Tutorial (`html`): step-by-step guide to Seam
- [ ] Agent reference (`md` / `llms.txt`): compact single-file guide with syntax tables, type and interface rules, standard library signatures, and differences from Jai, Odin and C, with checked snippets
- [ ] Build ecosystem

## Open questions

Language questions are in the design document ("Open"). They must be decided with the user before the phase that needs them:

| Question | Needed before |
| --- | --- |
| Bootstrap after the swap | Stage D |
| SIMD syntax | Stage F |
