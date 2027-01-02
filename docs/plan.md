# Seam compiler: implementation plan

## Overview

This plan lists done and open work for the Seam compiler, in order. `Seam Language Design.md` is the specification and records all language decisions ("Decided" and "Open"). When this plan and the design document disagree, the design document is correct.

- Each stage uses only earlier stages. Do not start a later stage before the earlier one is complete.
- Before a test is written, list realistic inputs and usages. Test only cases that can break.
- Update the checklist in the same commit when a step is done.
- Benchmark numbers live in `docs/benchmarks.md`.

```
 .sm / .smi ──► lexer ──► parser ──► checker ──► lowering ──► Seam IR ──┬──► VM (#run, tests)
                                        ▲                               ├──► codegen ──► Lowered IR ──► LLVM backend (C API) ──► .obj ──► clang (link) ──► exe
                                        └──── #run results, #insert ◄───┘                 (Seam backend: stage E)
```

## Completed stages (A to D)

### Stage A: Base (Odin) - Done

- [x] Project setup, Thor tasks, tracking allocator, per-phase arenas
- [x] Source files, diagnostics, lexer, parser, AST printer
- [x] Core types, checker, Seam IR, lowering, IR verifier, IR interpreter
- [x] LLVM backend, C runtime, `seam test-suite`

### Stage B: Language phases 1 to 4 (Odin) - Done

- [x] Out-of-order wait-and-resume checker, golden error tests (`tests/error`), differential fuzzer (`seam fuzz`), Lowered IR (`LIR`, `Codegen`), LLVM 23 C API backend, CI for Windows x64 and Linux x64
- [x] Phase 1 (Core): modules, types, overloading, generics, implicit context (`r13`), `Thread` and atomics, allocators, C interop (`#foreign`, `#c_variadic`, `#export`, `-build-mode dll|lib`, `#c_layout`, `#bits`), Seam and C ABIs (Windows x64, System V), LLVM debug info
- [x] Phase 2 (Compile-time): `#run`, `#compile_time`, `#assert`, `libffi` `#foreign` calls, `TypeInfo`, typed notes, `#modify`, `#compiles`, `#caller_location`, build metaprograms (`Compiler`, workspaces, `tests/build`)
- [x] Phase 3 (Interfaces): `.smi`/`.sm`, static binding, instance and type identity, `#where`/`#exists`, `#signature`, `checkAllImplementations`, `Testing` conformance tests, `Prelude` (`Memory`, `Rand`), `OSMemory`, capability interfaces (`Random`, `Clock`, `FileSystem`, `Net`)
- [x] Phase 4 (Metaprogramming): `#insert`, `Code`, `#code`, `#unquote`, `TypedCode`, AST construction and rewrite, `#expand` macros, `#caller_scope`, trailing blocks, `forExpansion`, `SOA`
- [x] Standard modules (`Core`, `Math`, `HashMap`, `Testing`), compile-time tooling (`-trace-run`, `-profile-run`, `seam expand`, `seam explain-call`), specification (`docs/spec/`), Odin baseline benchmarks (`docs/benchmarks.md`)

### Stage C: Self-hosted compiler (Seam) - Done

- [x] Bootstrap freeze: `bootstrap-end` branch and `v0.1.0-bootstrap` release
- [x] Compiler ported to Seam (`compiler/`): `Source`, `Diag`, `Target`, `platforms/` (Windows, Linux), `Lexer`, `Ast`, `Parser`, `Types`, `Check`, `IR`, `Lower`, `FFI`, register bytecode `VM` with `#tail` dispatch, `Comptime`, `Workspace`, `LIR`, `Codegen`, `Backend.smi` (`LLVM` impl), `Runtime`, `Link`, `Suite`, `Fuzz`
- [x] 3-stage bootstrap check: stage 2 and stage 3 produce byte-identical `.ll` on Windows x64 and Linux x64; unit tests, `test-suite`, `fuzz` and leak checks pass
- [x] Multi-threaded compilation (`-jobs N`): parallel lex/parse, procedure body checking, lowering, codegen and LLVM object batches; deterministic `.ll` and diagnostics; clean under Linux ThreadSanitizer
- [x] Self-build under 1 s (debug output, release compiler, `-jobs 12`), content-hash object and `#run` cache (`seam-cache`, `seam clean-cache`), link cache, Seam `Runtime` replacing `runtime/seam_runtime.c`, CRT-free Windows programs (`-nostdlib`), post-self-hosting benchmarks (`docs/benchmarks.md`)
- [ ] Release builds: run late LLVM function passes in batches on worker threads (check alias-info impact and `-jobs` determinism)

### Stage D: Swap - Done

- [x] `compiler-bootstrap/` and `runtime/seam_runtime.c` removed; Seam compiler is the only compiler in development
- [x] CI (`.github/workflows/ci.yml`) runs 3-stage bootstrap, unit tests, `test-suite`, `tools/test_driver.sh`, `check examples`, `tools/test_examples.sh`, `tools/check_generated.sh`, `fuzz` and release archives on `windows-x64` and `linux-x64`; bootstrap chain uses tagged releases (`tools/bootstrap.sh`)
- [x] Compiler and standard modules updated to use `p[i]`, `#char`, `T.[...]`, implicit `[N] T` to `[] T`, slice literals, and SIMD line-comment scanning
- [x] `#run` speed work: persistent `IR.Module` and `VM.Machine` per check, reused VM virtual arenas, compact frames, fused compare-and-branch, direct-threaded dispatch, VM memory builtins, faster `Core` formatter (`docs/benchmarks.md`)

## Stage F: Language phase 6 and standard modules

Phase 6 and the standard modules run on the LLVM backend first. Stage E adds the Seam backend, and phase 7 follows stage E.

### Native heap allocator

- [x] `modules/Heap` (`HEAP_NATIVE`, `CHECKS`, `PURGE_DELAY_MS`): per-thread heaps, size classes and span pages, per-page atomic remote frees, large-block cache, delayed page purge, thread-exit handoff, `RESIZE`, `TrackingAllocator` compatibility, stress tests and ThreadSanitizer checks
- [x] Default `context.Allocator` (`Memory.HEAP` calls `nativeHeapProc`; `HEAP_PLATFORM` kept for C interop; debug compiler builds use `CHECKS = true`)
- [ ] Open targets (`docs/benchmarks.md`; run `tools/bench/heap_stress.sm` for 300 s on both systems after any change):
  - [ ] Peak memory within 10 percent of `platform` in each workload (Windows: `threads`, `resize`, `larson`; Linux: `single`, `resize`, `cross`, `larson`, `aligned`)
  - [ ] Time within 5 percent of `mimalloc` in each workload (`resize` on both systems, `larson` on Linux)
  - [ ] Compile time of small programs (the heap adds 21 ms debug and 157 ms release to hello world on Windows)
  - [ ] Re-run `heap_bench` and `heap_compiler.sh` on both systems with the native heap as `HEAP` (and on a non-WSL Linux host when available)
  - [ ] Real unload of a DLL or shared library that used its own heap (currently pinned; needs a `DLL_PROCESS_DETACH` / `.fini_array` hook, open design decision)
  - [ ] Test on ARM64 and macOS when those targets exist ("Ports: ARM64 and macOS")
- [ ] Linux: optional `libc`-free mode using direct syscalls for standalone programs (keep `libc` when linking `#foreign` libraries or `#plugin`)
  - [x] `syscall` intrinsic in `Syscall` (Linux x86-64)
  - [ ] `libc`-free `OSMemory` and `Thread` (with a thread exit hook for `Heap`)

### C interop: declarations of one C symbol

- [x] Per-module C symbol declarations (`foreign_mismatch` warning on ABI mismatch, prelude `#export` conflict error), `CBindings` layout verification on `windows.h` and POSIX headers, Windows long-path handling in `FileSystem`
- [ ] After the next release: remove `*void` workarounds for `*Timespec` (`clock_gettime`, `nanosleep`) in `Heap`, `Clock` and `Thread`

### Phase 6: Advanced interfaces

- [x] Wrapper impls and `#forward` (declaration-level forwarding, shown by `seam expand`)
- [x] Generated interfaces (`GameAPI.smi`)
- [x] `#export_instance` and C headers (entry points create a default context)
- [x] Runtime plugins: `#plugin "gfx_*.dll"` (disallow `#add_context` in `#plugin` impls)

### SIMD

- [x] Portable `#simd [N] T` types, Seam IR and VM support, `Simd` standard module, `SimdX86` intrinsics (`#target_features`, `cpuHasFeature`), LLVM backend, tests (`tests/run/simd*.sm`, `tests/error/simd.sm`)
- [ ] Seam backend (in stage E): XMM/YMM register allocation, SSE/AVX instruction selection and encoding for x86-64 (checked against `llvm-mc --show-encoding`), later ARM64 NEON

### Standard modules

- [x] `Strings` (`modules/Strings`): string helpers, UTF-8, `SmallString`, `FixedString`; `Core.StringBuilder` small-buffer optimization
- [x] `Bits` (`modules/Bits`): `leadingZeros`, `trailingZeros`, `popCount`
- [x] `Image` (`modules/Image`): PNG, JPEG, BMP, TGA, GIF, PNM, QOI, HDR, PSD, PIC, KTX2 (with zstd), WebP, AVIF (AV1 still images); encoders (`PNG`, `BMP`, `TGA`, `QOI`)
- [ ] `Model` (`modules/Model`): OBJ/MTL (with free-form curves/surfaces), glTF 2.0/GLB (with Draco and `KHR_animation_pointer`), FBX 6.0 to 7.7, OBJ/glTF/GLB writers, MikkTSpace tangents
  - [x] glTF: AVIF image decoding (`modules/Image/avif.sm`, `av1*.sm`)
  - [ ] FBX: versions before 6.0, geometry caches, NURBS curves and surfaces, lines, subdivision surfaces, dual quaternion skins, constraints, layered textures, animation of cameras, lights, visibility and materials
- [x] Format parsers:
  - [x] `JSON` (`modules/JSON`: RFC 8259, JSON5, JSON Lines, streaming, Pointer/Patch/Merge Patch, canonical form, struct mapping, JSONPath, JSON Schema with Unicode 16 IDNA), `INI` (`modules/INI`), `XML` (`modules/XML`: XML 1.0 + Namespaces)
  - [x] `JSON` Schema: `contentMediaType` and `contentEncoding` of draft 7 as assertions (`SchemaOptions.AssertContent`: base64 and JSON), C1 control characters in `idn-email`
- [x] `Font` (`modules/Font`) and `tools/ttf2smf`: `.smf` binary format, shaping, optional HarfBuzz bridge, analytic and SDF rasterizer, `AtlasPacker`
- [ ] Graphics API bindings:
  - [x] `Vulkan` (`modules/Vulkan`), `OpenGL` (`modules/OpenGL`), `DirectX` (`modules/DirectX`)
  - [ ] Metal bindings
- [ ] `Window` (`modules/Window`): `Window.smi` with `OS` (Win32, Wayland, X11) and `Headless` impls
  - [ ] Suite tests for Wayland and X11 (needs a display server)
- [x] `UI` (`modules/UI`): retained immediate-mode UI, flexbox, themes, editor, tools, Vulkan example renderer, `FontHost`, Unicode 16 Bidi
- [x] `Regex` (`modules/Regex`): linear-time engine, backtracking mode, Unicode 16 properties and sets, `#run Regex.precompile`
- [ ] `Shader` (`modules/Shader`, `modules/ShaderDXC`): `TypedCode` shaders, compile-time subset validation, SPIR-V/HLSL/DXIL/MSL/GLSL emitters, layout checks, `Gfx` integration, validation with `spirv-val`/`dxc`/`glslangValidator`
  - [ ] Validate MSL output with the Apple Metal compiler (needs macOS)
- [x] `Solver` (`modules/Solver`): dense and sparse (`CSR`, `CSC`) direct, iterative, eigenvalue and nonlinear solvers (`f32`, `f64`)

## Stage E: Seam backend

Goal: the compiler builds itself with the Seam backend (x86-64 first). All tests (phases 1 to 4, 6 and SIMD) pass on both backends.

- [ ] `Seam` impl of `Backend.smi` reading Lowered IR, with shared codegen/object/debug writers and per-architecture encoders (x86-64 first)
- [ ] Instruction selection, block layout from branch weights and `#cold`, and a simple register allocator
- [ ] x86-64 encoder; bytes checked against `llvm-mc --show-encoding`
- [ ] COFF (Windows) and ELF (Linux) object writers; checked with `llvm-objdump` and `llvm-readobj`
- [ ] Debug info (CodeView `.debug$S`/`.debug$T` and DWARF) and unwind info (`.pdata`/`.xdata` and `.eh_frame`)
- [ ] Assembly text output for diffs against the LLVM path
- [ ] Link with `link.exe`, `lld-link` or `ld`
- [ ] Differential fuzzing comparing the VM, LLVM backend and Seam backend

Long term (after stage E, toward replacing LLVM as the only backend):

- [ ] ARM64 target encoder (AArch64) and Mach-O object writer; other architectures as needed
- [ ] Optimization passes and release-grade register allocation so the Seam backend covers release builds and removes the LLVM dependency
- [ ] Optional baseline JIT for hot `#run` procedures reusing the Seam backend encoders (keeping all `#run` safety checks and safepoint limits, with the VM as portable default)
- [ ] Own linker in the Seam compiler (no `link.exe`, `lld-link` or `ld`):
  - [ ] Link one Seam object and runtime into PE/COFF (Windows) and ELF (Linux) with system imports; verify with `llvm-readobj`
  - [ ] Multiple objects, static libraries (`.lib`, `.a`), DLL and `.so` output, PDB and DWARF pass-through
  - [ ] Mach-O executables when the Mach-O object writer exists
- [ ] Replace `libffi` for `#run` `#foreign` calls with a native Seam ABI call thunk built on the Seam backend encoders

## Stage F (phase 7): Ecosystem

- [x] `CBindings` (`modules/CBindings`): C11 preprocessor and parser, transforms, Seam emitter, `#insert #run` mode, `clang -E` and layout oracle, `Build.sm` integration
- [ ] Formatter (`seam fmt`, `--expand-signatures`)
- [ ] LSP server (`seam lsp`, `compiler/modules/LSP/`):
  - [x] Phase 1: JSON-RPC 2.0 over stdio, document store, overlay `FileSystem`, `ForLSP` check mode, safe `#run` policy, `publishDiagnostics`
  - [x] Phase 2: `hover`, `definition`, `typeDefinition`, `implementation`, `references`, `documentHighlight`, `documentSymbol`, `workspace/symbol`
  - [x] Phase 3 (completions, hints, tokens and rename): scope-aware `completion`, `signatureHelp`, `inlayHint`, `semanticTokens/full`, cross-file `rename` and `prepareRename` (including `.smi`/`.sm` impls)
  - [x] Phase 4 (code actions and Seam refactorings):
    - [x] `#import`: add missing or aliased import, convert bare/aliased, remove unused, organize `#import`/`#load`
    - [x] `#load`: add `#load` for sibling `.sm` symbols, create missing file, extract declarations to a new `#load` file
    - [x] `#signature`: expand/collapse single or file-wide `#signature`
    - [x] Interfaces: create new impl or `#forward` wrapper, implement missing required members, override `#default` or implement `#optional` procs
    - [x] Quick-fixes: missing `if #complete` / switch cases, wrap `#no_copy` with `move(...)`, populate struct literal fields, unused variables, preview `#insert`/`#expand`/`#forward` expansion
  - [x] Call hierarchy, `foldingRange`, `selectionRange`, `documentLink`, `semanticTokens` range and delta, call snippets, `didChangeWatchedFiles`, tags of unused code, `workspace/symbol` for all files of the workspace
  - [x] Refactorings: extract a variable, extract a procedure, inline a variable
  - [ ] Phase 5 (recovery and speed): parser error recovery (`;`, `}`, top-level `::`), re-check latency tuning
  - [ ] Editors: VS Code extension (client for `seam lsp`, grammar), then setup docs for Neovim, Helix and Zed
  - [ ] `textDocument/formatting` and `rangeFormatting` with the formatter of `seam fmt` (needs the formatter)
  - [ ] `codeLens`: run `main`, run a `@test` procedure, number of impls of an interface (needs the VS Code extension for the run commands)
- [x] `seam update` (`compiler/modules/Update`): download with `curl`, SHA-256 check, `tar`, replacement with restore on a failure; `-check`
- [ ] Debugger support (including RAD plugin)
- [ ] Documentation generator in Seam (`html` and `pdf` from Markdown, with Seam syntax highlighting and checked examples; `tools/spec` is a first form)
- [ ] User documentation (`md`, `html`, `pdf`), tutorial (`html`), and agent reference (`md` / `llms.txt`)
- [ ] Build ecosystem

### Linux binary compatibility

- [ ] Linker defaults (`compiler/platforms/linux/linux.sm`, `compiler/modules/Link/`):
  - [ ] Pass `-static-libgcc` and `-Wl,--as-needed`
  - [ ] Move baseline math helpers (`floor`, `ceil`, `trunc`, `round`) into `Runtime` on Linux so programs without math calls do not link `libm.so.6`
  - [ ] Check `readelf -V` on `seam` and example executables in CI to catch unintended `GLIBC_2.3x` symbols
- [ ] Two Linux linking modes:
  - [ ] Standalone (`NoCRuntime`): direct syscalls (`Syscall`) and native heap (`Heap`) with no `libc` or dynamic linker
  - [ ] System-integrated: dynamically link `libc.so.6` against an old baseline `glibc` ABI; statically link non-system `#library` archives and load system libraries via `dlopen`
- [ ] Target `glibc` baseline without a host chroot:
  - [ ] Add `Sysroot` and `GlibcVersion` options to `Target` / `BuildOptions` and pass `--sysroot` in `Link`
  - [ ] Ship minimal ELF ABI stub libraries (or version scripts) for a baseline `glibc` (for example `2.17` or `2.28`)
  - [ ] Embed the baseline `glibc` symbol-version table in Stage E's own ELF linker
- [ ] Minimize `glibc` symbol exposure in standard modules:
  - [ ] Use `Syscall` in Linux `OSMemory`, `FileSystem`, `Clock`, `Random`, `Net` and `Process` instead of newer `glibc` wrappers
  - [ ] Restrict `glibc` calls to `dlopen`/`dlsym`, `pthread` TLS/threads for C interop, and `HEAP_PLATFORM`
  - [ ] Keep all hardware and desktop APIs (`Vulkan`, `Window`, audio, GPU drivers) loaded via `dlopen`
- [ ] Linux release packages (`.github/workflows/ci.yml`):
  - [ ] Build `seam-linux-x64.tar.gz` against an older `glibc` baseline (older base container or baseline stubs) with `libffi` and `libgcc` statically linked
  - [ ] After Stage E replaces LLVM and `libffi`, ship the Linux `seam` compiler as a standalone `libc`-free binary

## Ports: ARM64 and macOS

Targets: Linux ARM64, macOS ARM64, macOS x64 and Windows ARM64. LLVM covers them first; the Seam backend adds ARM64 later. Add a required CI job to `.github/workflows/ci.yml` when all items of a target are done.

- [ ] `Target` and platform folder for each target, plus a stage 0 binary for the target host

### ARM64 (Linux and macOS)

- [ ] Initialize AArch64 in LLVM alongside X86 and create the target machine for the host CPU
- [ ] Link LLVM C API on Linux ARM64 (`apt.llvm.org`) and macOS ARM64 (Homebrew) in CI
- [ ] Design document ("Seam ABI"): register rules and context register for AArch64; Seam ABI codegen
- [ ] Fix calling conventions rejected by LLVM AArch64 (`#cold`, `#tail`)
- [ ] Replace `llvm.x86.sse2.pause` in `cpuRelax` on AArch64
- [ ] C calling conventions (AAPCS64 and Apple variant) and C bitfield layout against `clang`
- [ ] Update x86-64-only ABI tests (`context_dedicated_register`, `branch_weights_cold_and_force_inline_ir`)
- [ ] Linux ARM64: size of the mutex in `Thread/posix.sm`

### macOS

- [ ] C runtime and dynamic library names (`run_ffi.sm` and library tests)
- [ ] `Thread/posix.sm`: replace `gettid`; mutex and condition layout and initial values
- [ ] `Memory/posix.sm`: `mmap` flags, 16 KiB page size on ARM64, zero pages after decommit (`virtual_arena.sm`)
- [ ] `os_constant.sm`: add `.MacOS`
- [ ] Debug info: break and step in `lldb`
- [ ] macOS x64: provide LLVM 23 x86-64 or drop the target
- [ ] Update `libffi` for macOS ARM64 to restore call frame information

### Windows ARM64

- [ ] Native build of the compiler
- [ ] `LLVM.lib` for ARM64 and Windows ARM64 C calling convention (`libffi` is in `vendor/libffi/windows-arm64/`)

### Platform folders and release packages

- [ ] `platforms/macos/`
- [ ] Build option for platform folders outside the repository (consoles)
- [x] Release packages: LLVM statically linked into the compiler binary (done for Windows x64 and Linux x64)

## Open questions

Language questions are in `Seam Language Design.md` ("Open"). All stage F questions are decided; only the final language name and file extensions remain open.

## Gaps

- LSP: "Extract to a procedure" is not offered in templates, macros and `#signature` procedures, for a selection with a `return` or a `break` of an outer loop, or when a type has no name in the file (a polymorphic struct from `x := f()`).
- LSP: "Move to a new file" is not offered when a variable must get a new name and an `#insert` string that is not a literal at the `#insert` uses it (a variable has no alias), or when an operator that cannot be exported has a parameter without a name or of a `#no_copy` type.
- `Image` AVIF: images with layers that use inter prediction give `UnsupportedFeature`. The decoder uses one thread.
- Structs: `X = 5;` does not set the default of a field that `using` promotes. Write `Field.X = 5;`.
- `Core`: `builderInit` on a `StringBuilder` that is in use keeps the old text.
- `Font`: `shape` stops the multiple substitutions at 64 glyphs for each character (at least 16384), without a message.
- Names of imports: no error when an overload set gets a member from an `#if`, `#insert` or `#import` after the directive itself used the set. The use keeps the overload that it selected.
- Linux: `#run` cannot pass a `#pack` struct to C by value when a `#bits` field of it crosses its storage unit, or when another field is not aligned. It gives an error.
- Globals: in a cycle of initializers, only `*name` is an address constant. `*name[0]`, `*name.Field`, `*Module.name`, or a `#run` call in the same initializer, gives "depends on itself".
- Relative pointers: a literal in an `ifx`, in a `return` of an inlined body or in `a, b = .{...}, .{...};` is built on the stack, so a `~T` in it traps when its target is a global or on the heap. Only `x = .{...};` builds it in the destination.
- `bool`: `b == true` is false for a byte that is not 0 or 1, but `if b` is true.
- `#run` cache: a hit writes all standard output and then all error output. The order between the two is lost.
- Tests: no test runs the HLSL, MSL or GLSL of `Shader` on a device. Only the SPIR-V of a compute shader runs (`tests/run/shader_values.sm`), and no tool checks the MSL.
- Tests: about 87 error texts of `Check` have no test. Most are behind an error of the parser, or need a file that cannot be read.
- Fuzz: the values of a float to integer cast out of the range are compared only as a trap. The saturation of a release build has only unit tests.
- Interfaces: a comparison in `#required_if` of a `.smi` (`#required_if N == 1`) gives "cannot convert untyped int to Type" two times. Only a name works.
- LSP: a change in an open module checks the other open programs only at the next save, and only those that show diagnostics. When two programs have diagnostics for one file, the client shows those of the last check.
- LSP: constants from `addBuildString` and declarations from the build metaprogram are not known. A `#load` from a sibling directory does not give the owner of a file. An impl whose interface parameter has only impls with required parameters is not checked.
- LSP: the hover of a procedure with an unknown parameter type shows `invalid`, not the source text.
- `Window` on Wayland: `setCursor` has no effect, `setSize` changes only the stored size, and there is no `KeyRepeat` without libxkbcommon.
- `Window` on Linux: `Key` is `.None` for Enter and the navigation keys of the number pad. X11 uses the first layout group for `Key` and `LogicalChar`, and has no dead keys, compose or IME.
- `XML`: the writer does not check names, so a name can add markup. A CR in CDATA, a comment or an instruction is read back as LF. A `%name;` that comes from `&#37;` in an entity value stays as text.
- `JSON`: a failed `compileSchema` can add a dynamic anchor to a resource of an earlier schema (a `$ref` into an unknown keyword that has a `$dynamicAnchor`). Not reproduced.
- `CBindings`: a macro call with a preprocessor directive in its arguments is not expanded (message). A `preserve_most` procedure is not in the output.
- `Shader`: the list of reserved words of MSL is not checked with a compiler.
- `Model`: `computeTangents` on a primitive without indices goes out of bounds when it splits a vertex. An image that the glTF writer converts to PNG keeps its `mimeType`. An OBJ `-bm` strength that is not finite is written. Not reproduced.
- `Testing`: `runAllTests` cannot be added to a workspace that does not import `Core`.
- `Memory`: `Arena` and `VirtualArena` resize the last block in place without a check of a larger alignment. Not reproduced.
- macOS: `MADV_DONTNEED` does not guarantee zero pages, so `decommit` in `OSMemory` needs another method.
- Tests: `tests/run/fs_os.sm` uses a fixed directory, so two suites at the same time on one machine fail.
- Tests: `tests/run/heap_native_fork.sm` failed one time on a busy Linux machine and not in 140 repeats. The cause is not known.
- CI: `tools/check_generated.sh` permits DirectX declarations that only the SDK of the machine has, so it does not find a generator bug that only adds lines. The bindings are from SDK 10.0.26100.8249; the CI has a later revision.
