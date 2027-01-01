# Seam

A systems programming language with Jai/Odin syntax, Jai metaprogramming and one new feature: interface files (`.smi`) with implementations (`.sm`) that are bound statically at the import.

Read `Seam Language Design.md` before any work. It is the specification. All syntax in it is a draft.

## Current state

- The compiler is written in Seam and is in `compiler/`: `main.sm` (driver), `Build.sm` (build metaprogram), `modules/` (one module per phase: `Lexer`, `Parser`, `Check`, `Lower`, `IR`, `VM`, `Comptime`, `Codegen`, `LIR`, `Backend` with the `LLVM` impl, `Link`, `Workspace`, `Runtime`, `Suite`, `Fuzz` and others), `platforms/` (Windows x64, Linux x64) and `tests/` (unit tests). It implements language phases 1 to 4. The Odin bootstrap compiler is removed; the git history keeps it.
- Bootstrap (design document, "Bootstrap"): `bash tools/bootstrap.sh` downloads the latest release into `build/stage0`. `build/stage0/seam build compiler/Build.sm` builds the compiler into `build/stage1`. `- test` builds and runs the unit tests, `- release` builds an optimized compiler, `- out=<dir>` sets the output directory. The compiler source must build with the latest release: use a new feature in `compiler/` only after a release has it. The Thor tasks in `.thor/tasks.lua` run these.
- `seam tokens <file>`, `seam parse <file>`, `seam check <file|dir>` (parse only), `seam typecheck <file>`, `seam ir <file>`, `seam lir <file>`, `seam run <file>` (builds through LLVM and runs the executable) and `seam build <file> -o <path>` (`-build-mode dll|lib` for a shared or static library). Arguments after a lone `-` are `CompileTimeCommandLine` of the build metaprogram. `compiler/modules/Workspace` runs the workspaces and the `#compiler` procedures of the `Compiler` module (`modules/Compiler/Compiler.sm`). Every program loads the modules in `modules/Prelude/` (`Memory`, `Rand`). The capability interfaces `FileSystem`, `Clock`, `Random` and `Net`, and `OSMemory`, are in `modules/`. The VM runs only `#run` code and the test suite. `seam test-suite` runs `tests/run`, `tests/build` (build metaprograms) and `tests/error`. `seam check examples` must report no errors.
- `examples/` has example programs for each language feature and standard module, one folder per category (`examples/README.md`). Each runs with `seam run examples/<category>/<file>.sm` from the repository root.
- The roadmap has seven phases (design document, "Roadmap"). Each phase uses only earlier phases. Do not start work on a feature of a later phase before the earlier phases are complete.
- The compiler stages (design document, "Compiler stages") set the order of compiler work: Odin compiler for phases 1 to 4, then the self-hosted Seam compiler, then the swap (done) and `#run` speed work, then phase 6 and the standard modules through Solver, then the Seam backend (stage E), then phase 7.

## Layout

- `Seam Language Design.md`: the specification, roadmap, compiler architecture, review proposals, decisions and open questions.
- `docs/plan.md`: the implementation plan with done and open work. Update the checklist when a step is done.
- `examples/<NN_category>/`: example programs. A category with its own modules has them in `examples/<NN_category>/modules/<Name>/`: `<Name>.smi` is the interface, `<Impl>.sm` or `<Impl>/<Impl>.sm` is an implementation, and the impl name is the file or folder name. `examples/10_build/` has a build metaprogram.
- `tools/spec/`: the specification. The text is in `tools/spec/content/`; `seam run tools/spec/main.sm` writes `docs/spec/seam-spec.md` and `.html`, and `tools/build_spec.mjs` the PDF. Do not edit the files in `docs/spec/`.

## Design rules

- The design document is the source of truth. When an example and the document do not agree, the document is correct. Update the example, or propose a change to the document.
- A syntax or semantics change goes into the document first, then into the examples. Update every example that uses the changed construct.
- Record each decision in the "Decided" table. Close the item in "Open" when it is decided. Do not decide an open question without the user.
- Protect the type rules for interfaces: instance identity for opaque types, shared types identical across instances, no implicit conversions between instances.
- No hidden allocations or costs. No classes, no per-object vtables, no general runtime polymorphism.
- Goal: no undefined behavior (UB). Every runtime operation must have defined behavior (trap in debug builds and `#run`, or defined wrapping/saturating/clamping semantics in release builds; never rely on LLVM `poison` or UB).
- Seam code follows the table in "Naming" in the design document. This applies to built-in names, standard modules, examples, tests and Seam code in test strings:
  - CamelCase: types, modules, struct and union members, enum members, generic parameters, module and implementation files.
  - camelCase: procedures, variables, parameters, `@` notes.
  - UPPER_SNAKE_CASE: constants. lower_snake_case: `#` directives.
  - Acronyms stay in upper case (`GPUBuffer`). OS impl names (`win32`, `posix`), units (`KiB`) and C names keep their spelling.
- Example code must be correct under the current design and must run: only declared members, correct `#where` gates.

## Compiler

- Seam compiler: frontend, Seam IR, VM for `#run`, LLVM backend through the LLVM C API. Read "Compiler architecture" first.
- The Seam backend (multi-target machine-code backend: x86-64 first, then ARM64 and others; COFF/ELF/Mach-O, CodeView/DWARF, unwind info; long-term goal to become the only backend) comes in stage E.
- Seam IR has no LLVM or target machine types.
- `#run` executes only in the VM. It never depends on a backend.
- Use LLVM tools as test oracles: `llvm-mc --show-encoding` for encoder bytes, `llvm-objdump` and `llvm-readobj` for objects.
- One pinned LLVM version. The LLVM backend links the LLVM C API statically from `vendor/llvm/` (Git LFS): `LLVM.lib` on Windows, `libLLVM.a` on Linux and macOS.

### Memory

- Procedures that return allocated memory take `allocator := context.Allocator` as the last parameter.
- Pick the allocator from the lifetime of the data. One arena per compiler phase or per work unit. Temporary memory never outlives its scope.
- Debug builds use a tracking allocator. A leak is a bug.

### Code style

- Use the standard modules (`modules/`) when they give the necessary function. Do not write your own version.
- In chained conditions, put the fast and likely condition first.
- Do not be overprotective.
- 4 spaces indent.
- Format the Odin tools (`tools/`) with Thor: `thor fmt -w <file or dir>`. The settings are in `.thor/odin-formatter.lua`.
- Comments are short and precise. Describe only the current state of the code. No storytelling.
- Use `@Tag` comments for todo items: `@Incomplete`, `@Investigate`, `@Bug`, `@Speed`. Add more tags when necessary. Do not use `@Tag` in documentation comments.
- Every compiler error has a source location and a clear message. Errors that come from user code point at the user code (`#caller_location`).
- No section comments

## License

- Compiler source (`compiler/`) and compiler tools: Apache License 2.0 (`LICENSE`). The runtime module (`compiler/modules/Runtime`) is zlib, because each program contains it.
- Everything else (standard modules, examples, docs): zlib (`LICENSE-ZLIB`).
- Third-party code in `vendor/` keeps its own license, in a `LICENSE` file next to it (`vendor/libffi/`: MIT).
- Put new files in the correct category. Do not copy code from one category into the other without the user.

## Tests

Before a test is written, list realistic inputs and usages. Test only cases that can break. No tests for trivial code.

### CI

`.github/workflows/ci.yml` runs on each push to `master` and on pull requests. The `windows-x64` and `linux-x64` jobs build stage 1 with the latest release, then stage 2 and stage 3; the `.ll` of stage 2 and stage 3 must be identical. Stage 2 runs the unit tests, `test-suite` and `check examples`. Both jobs must pass. The ARM64 and macOS ports have no job yet (`docs/plan.md`, "Ports: ARM64 and macOS"). The LLVM version is in `.github/scripts/setup-llvm.sh`; the Linux jobs install LLVM 23 from apt.llvm.org, so their patch version follows the packages. A tag `v*` makes a release with the optimized compiler.

### Linux (WSL)

- The host is Windows. Linux behavior (System V calling convention, System V bitfield layout, `.a` / `.so` libraries, `-l` names) is tested in the WSL distribution `Ubuntu-24.04`. It has clang 23 as the Windows side.
- Run a command in the repository: `wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- <command>`.
- Build to `build/linux/` so the Windows build stays: `bash tools/bootstrap.sh build/linux/stage0` once, then `./build/linux/stage0/seam build compiler/Build.sm - out=build/linux`. Then run the unit tests (`- test out=build/linux/tests`) and `./build/linux/seam test-suite`.
- Run the Linux tests after a change to the C ABI, the struct or bitfield layout, library lookup, linking, the runtime, the `Thread` module or atomics.
- Windows and Linux run the address sanitizer: `seam build -sanitize address`, and the suite markers `// suite: asan` (no report) and `// suite: asan-error` (the report contains the expected output).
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

## Gaps

- Always add encountered gaps to the plan file (short and precise) in A section at the end named `## Gaps`. Also report in Chat.
