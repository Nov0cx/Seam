# Seam

A systems programming language with Jai/Odin syntax, Jai metaprogramming and one new feature: interface files (`.smi`) with implementations (`.sm`) that are bound at the import, statically or at runtime.

Read `Seam Language Design.md` before any work. It is the specification. All syntax in it is a draft.

## Current state

- The Odin bootstrap compiler is in `compiler/`. It has a lexer and a parser for the full draft syntax, and a type checker (`compiler/check`) for a core subset of one file (no imports, no generics, no directives). Constructs outside the subset get a "not supported yet" error. `compiler/ir` defines, verifies and prints Seam IR. `compiler/lower` lowers a checked file to Seam IR. `compiler/lir` defines, verifies and prints the Lowered IR. `compiler/codegen` lowers Seam IR to the Lowered IR for one target: calling conventions, slots, checks and runtime calls. `compiler/interp` interprets Seam IR. `compiler/comptime` runs `#run` code in the interpreter and copies its results. `compiler/ffi` is the libffi binding for `#foreign` calls from the interpreter. `compiler/llvmc` is the binding of the LLVM 23 C API (`vendor/llvm/`). `compiler/llvm` builds the LLVM module through it, runs the passes and writes the object in the process, and links with `clang` and `runtime/seam_runtime.c`.
- Build: `odin build compiler -collection:seam=. -out:build/seam.exe -debug`. Test: `odin test compiler/lexer -collection:seam=.` and the same for `compiler/parser`, `compiler/types`, `compiler/check`, `compiler/ir`, `compiler/lower`, `compiler/lir`, `compiler/codegen`, `compiler/interp`, `compiler/llvm` and `compiler/ffi`. The Thor tasks in `.thor/tasks.lua` run these.
- `seam tokens <file>`, `seam parse <file>`, `seam check <file|dir>` (parse only), `seam typecheck <file>`, `seam ir <file>`, `seam lir <file>`, `seam run <file>` (builds through LLVM and runs the executable) and `seam build <file> -o <path>` (`-build-mode dll|lib` for a shared or static library). Arguments after a lone `-` are `CompileTimeCommandLine` of the build metaprogram. `compiler/workspace` runs the workspaces and the `#compiler` procedures of the `Compiler` module (`modules/Compiler/Compiler.sm`). Every program loads the modules in `modules/Prelude/` (`Memory`, `Rand`). The capability interfaces `Fs`, `Clock`, `Random` and `Net`, and `OSMemory`, are in `modules/`. The interpreter runs only `#run` code and the test suite. `seam test-suite` runs `tests/run`, `tests/build` (build metaprograms) and `tests/error`. `seam check seam-sketch` must report no errors.
- `seam-sketch/` is example Seam code that shows the design in use. Nothing compiles or runs it.
- The roadmap has seven phases (design document, "Roadmap"). Each phase uses only earlier phases. Do not start work on a feature of a later phase before the earlier phases are complete.
- The compiler stages (design document, "Compiler stages") set the order of compiler work: Odin compiler for phases 1 to 4, then the self-hosted Seam compiler, then the Seam backend, then phases 5 to 7.

## Layout

- `Seam Language Design.md`: the specification, roadmap, compiler architecture, review proposals, decisions and open questions.
- `docs/plan.md`: the implementation plan with done and open work. Update the checklist when a step is done.
- `seam-sketch/Build.sm`: build metaprogram (Jai style message loop, `.InterfaceInstance` messages, `@test` collection).
- `seam-sketch/modules/<Name>/`: one module per folder. `<Name>.smi` is the interface. `<Impl>.sm` or `<Impl>/<Impl>.sm` is an implementation. The impl name is the file or folder name.
- `seam-sketch/src/`: user programs (`main.sm` static binding, `main_dynamic.sm` `#dynamic` binding).
- `seam-sketch/examples/`: one file per language feature (allocators, C interop, code trees, macros, meta).
- `seam-sketch/tests/`, `seam-sketch/tools/`: test and tool programs written in Seam.

## Design rules

- The design document is the source of truth. When a sketch and the document do not agree, the document is correct. Update the sketch, or propose a change to the document.
- A syntax or semantics change goes into the document first, then into the sketches. Update every sketch file that uses the changed construct.
- Record each decision in the "Decided" table. Close the item in "Open" when it is decided. Do not decide an open question without the user.
- Protect the type rules for interfaces: instance identity for opaque types, shared types identical across instances, no implicit conversions between instances.
- No hidden allocations or costs. No classes, no per-object vtables, no general runtime polymorphism.
- Static and `#dynamic` binding use the same user code. A feature that breaks this needs a reason in the document.
- Seam code follows the table in "Naming" in the design document. This applies to built-in names, standard modules, sketches, tests and Seam code in Odin test strings:
  - CamelCase: types, modules, struct and union members, enum members, generic parameters, module and implementation files.
  - camelCase: procedures, variables, parameters, `@` notes.
  - UPPER_SNAKE_CASE: constants. lower_snake_case: `#` directives.
  - Acronyms stay in upper case (`GPUBuffer`). OS impl names (`win32`, `posix`), units (`KiB`) and C names keep their spelling.
- Sketch code must be correct under the current design: only declared members, correct `#where` gates, `#creates` / `#destroys` on interface procs that create or destroy objects.

## Compiler (when it starts)

- Bootstrap compiler in Odin: frontend, Seam IR, IR interpreter for `#run`, LLVM backend through the LLVM C API. Read "Compiler architecture" first.
- The Seam backend (multi-target machine-code backend: x86-64 first, then ARM64 and others; COFF/ELF/Mach-O, CodeView/DWARF, unwind info; long-term goal to become the only backend) is written only in the self-hosted Seam compiler, after the swap. Do not add it to the Odin compiler.
- Seam IR has no LLVM or target machine types.
- `#run` executes only in the interpreter. It never depends on a backend.
- Use LLVM tools as test oracles: `llvm-mc --show-encoding` for encoder bytes, `llvm-objdump` and `llvm-readobj` for objects.
- One pinned LLVM version. The LLVM backend links the LLVM C API as a shared library: `LLVM-C.dll` / `LLVM-C.lib` on Windows, `libLLVM-23.so` on Linux.

### Memory

- Procs that return allocated memory take `allocator := context.allocator` as the last parameter.
- Pick the allocator from the lifetime of the data. One arena per compiler phase or per work unit. `context.temp_allocator` memory never outlives its scope.
- Debug builds use a tracking allocator. A leak is a bug.

### Code style

- Use Odin core and vendor library code when it gives the necessary function. Do not write your own version.
- In chained conditions, put the fast and likely condition first.
- Do not be overprotective.
- 4 spaces indent.
- Format Odin with Thor: `thor fmt -w <file or dir>`. The settings are in `.thor/odin-formatter.lua`.
- Comments are short and precise. Describe only the current state of the code. No storytelling.
- Use `@Tag` comments for todo items: `@Incomplete`, `@Investigate`, `@Bug`, `@Speed`. Add more tags when necessary. Do not use `@Tag` in documentation comments.
- Every compiler error has a source location and a clear message. Errors that come from user code point at the user code (`#caller_location`).
- No section comments

## License

- Compiler source (Odin) and compiler tools: Apache License 2.0 (`LICENSE`).
- Everything else (runtime, standard modules, examples, `seam-sketch/`, docs): zlib (`LICENSE-ZLIB`).
- Third-party code in `vendor/` keeps its own license, in a `LICENSE` file next to it (`vendor/libffi/`: MIT).
- Put new files in the correct category. Do not copy code from one category into the other without the user.

## Tests

Before a test is written, list realistic inputs and usages. Test only cases that can break. No tests for trivial code.

### CI

`.github/workflows/ci.yml` runs on each push to `master` and on pull requests. The `windows-x64` and `linux-x64` jobs must pass. The other targets may fail (`docs/plan.md`, "ARM64 and macOS"). The Odin and LLVM versions are in `.github/scripts/`. The Linux jobs install LLVM 23 from apt.llvm.org and the macOS jobs from Homebrew, so their patch version follows the packages. A tag `v*` makes a release.

### Linux (WSL)

- The host is Windows. Linux behavior (System V calling convention, System V bitfield layout, `.a` / `.so` libraries, `-l` names) is tested in the WSL distribution `Ubuntu-24.04`. It has the same Odin nightly and clang 23 as the Windows side.
- Run a command in the repository: `wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- <command>`.
- Build to `build/linux/` so the Windows build stays: `odin build compiler -collection:seam=. -out:build/linux/seam -debug`. Then run the unit tests and `./build/linux/seam test-suite`.
- Run the Linux tests after a change to the C ABI, the struct or bitfield layout, library lookup, linking, the runtime, the `Thread` module or atomics.
- Only Linux runs the thread sanitizer: `seam build -sanitize thread`, and the suite markers `// suite: tsan` (no report) and `// suite: tsan-race` (a race report).

## English

- Use ASD-STE100 Simplified Technical English.
- Do not use em dashes.
- Do not use adjectives that are not necessary.
- Do not over-document. Write a guide only after its feature works.

## Git

- Work on `master`. Do not create branches.
- Do not add Claude or any agent as a co-author. No `Co-Authored-By` line.
- Commit in small, logical chunks with short and precise messages.
