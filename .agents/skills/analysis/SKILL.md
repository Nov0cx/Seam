---
name: analysis
description: >-
  Audits the full Seam repository with parallel agents: soundness holes and miscompiles, bugs,
  performance, missing features, style, tests, and differences between the design document and the
  compiler. Verifies the findings and writes them to ANALYSIS.md. Use when asked for a repository
  analysis, audit or health check, or to refresh an existing ANALYSIS.md.
---

# Analysis

The product is `ANALYSIS.md` at the repository root. Git ignores it. It is a living document: a later run updates it.

**Report only.** Do not edit a file of the repository during an analysis, except `ANALYSIS.md`. If a fix is clear, name it in the finding. Repro programs go to the scratchpad directory.

Do the phases in order. Only phase 2 uses agents.

## Phase 0: First run or refresh

If `ANALYSIS.md` is absent, this is a first run. Go to phase 1.

If it exists, read it and copy it to the scratchpad before the first edit. Its markers:

- **[V]**: the author of the document read the cited lines again.
- **[R]**: a repro program showed the fault. The item contains the program or its smallest part.
- **(old)**: an item, or the open rest of an item, from an earlier run. An item without this marker is from the latest run.

The document contains only open items. Give each item to the agent that owns its file for a re-check. Then:

- Remove an item when its fix is verified (phase 3), or when its code does not exist now.
- If only a part is fixed, keep the open rest with its current lines and mark it **(old)**.
- Keep an item that was not checked, mark it **(old)** and name it in the methodology.
- Start the numbers of each list again, and correct the references to them.

## Phase 1: Recon

Do this yourself. The agents get the results.

1. Record the branch, `HEAD`, `git log --oneline -15` and `git status --short`. On a refresh, also record the number of commits since the last run. The user edits the repository at the same time, so uncommitted changes are normal. The analysis reads the working tree. Do not stash, reset or stage files.
2. Count the files and lines of each folder in the shares of phase 2. A folder or file that no share names is new: add it to a share in this skill. This correction is the one exception to "report only".
3. Split a share that has more than approximately 12,000 lines to read in full.
4. Search `compiler/`, `modules/` and `tools/` for `@Incomplete`, `@Investigate`, `@Bug`, `@Speed`, `TODO` and `FIXME`.
5. List the unchecked items of `docs/plan.md` and the "Open" items of the design document. The agents must not report these as new findings.
6. Run the baseline. Use a separate output directory so that `build/stage1` of the user stays:

```bash
build/stage0/seam.exe build compiler/Build.sm - out=build/analysis
build/stage0/seam.exe build compiler/Build.sm - test out=build/analysis/tests
build/analysis/seam.exe test-suite
build/analysis/seam.exe check examples
build/analysis/seam.exe fuzz -count 100 -save <scratchpad>/fuzz
```

Use a new `-seed` for each run and record it. If `build/stage0` is absent, run `bash tools/bootstrap.sh` first. Record the failures, each `leaked allocation` line and each `skipping the builds of executables` line. A failure is a finding; it does not stop the analysis. If the compiler does not build, use `build/stage1/seam.exe` or `build/stage0/seam.exe` for the repros and say so in the report.

Run the `wsl-linux-test` skill only when the user asks for it. If you do not run it, say in the methodology that Linux findings are from reading only.

## Phase 2: Parallel agents

Use 22 agents with `subagent_type: general-purpose` in two waves: shares 1 to 10, then 11 to 22. Send all Agent calls of a wave in one message. Do not write the document before all agents have reported.

Keep the shares the same in each run, because this makes two analyses comparable. If an agent stops at the usage limit, continue it with `SendMessage` after the reset. Do not start a second agent for the same share.

Paths of shares 1 to 9 are below `compiler/modules/` unless they start with `compiler/`. Paths of shares 10 to 15, 21 and 22 are below `modules/`.

### Wave one

1. **Frontend**: `Source`, `Diag`, `Lexer`, `Ast`, `Parser`.
   Hangs, crashes and stack overflow on bad or truncated input. Error recovery that hides errors. Wrong spans, also with CRLF and tabs. Literal ranges and escapes. Precedence. Syntax that is different from the design document. `Ast` clone and printer lose no node or field.
2. **Check, declarations and solver**: `Check/` files `Check`, `decl`, `loader`, `scheduler`, `draft`, `prefetch`, `path`, `run`, `notes`.
   Wait-and-resume: deadlocks, missed cycles, false cycles, work that runs twice after a resume. Results and diagnostics that depend on the order or on `-jobs`. Data shared between the parallel body checks. `#load`, `#scope_file` and `#module_parameters`. Struct layout and `#bits`.
3. **Check, expressions and statements**: `Check/` files `expr`, `stmt`, `const`, `overload`, `simd`, `atomic`, `tail`, `cold`, `warnings`.
   Invalid code that is accepted. Valid code that is rejected. Overload ranking and ambiguity. Constant folding, overflow and range checks. `#no_copy` and `move`. Missing return paths. False warnings.
4. **Check, generics, interfaces and metaprogramming**: `Check/` files `generics`, `interface`, `interface_info`, `shared_types`, `implementations`, `export_instance`, `plugin`, `insert`, `expand`, `expand_print`, `modify`, `explain`.
   The type rules for interfaces: instance identity of opaque types, shared types identical across instances, no implicit conversion between instances. Look for each path that breaks them: aliases, polymorphic arguments, `#insert`, `#forward`, `typeInfo`, casts. `#where` gates. Name collisions of stable instance names. Macro hygiene and scopes. Limits of recursive instantiation. `expand` output that does not parse or changes the meaning.
5. **Types and lowering**: `Types`, `Lower`.
   Seam and C layout, bitfields, 128-bit integers, float parsing. Order of evaluation, and expressions that are evaluated twice or not at all. `defer` and `errdefer` on each exit path. Copies that alias. Sign and width of conversions.
6. **IR and VM**: `IR`, `VM`.
   Rules that the verifier does not check. Results of the VM that are different from LLVM: integer width, shifts, division, float conversion, SIMD, traps, uninitialized memory. Memory safety of the VM. Superinstructions and register reuse. No LLVM or target machine type in the IR.
7. **Compile time and build**: `Comptime`, `FFI`, `Workspace`, `Build`, `Jobs`, `Timing`.
   Stale `#run` results: each input must be in the cache key. Serialization of pointers, slices, unions and cycles. Signatures of `#foreign` calls. Races and lost wakeups in the pool. The message loop with more than one workspace.
8. **Code generation**: `LIR`, `Codegen`, `Backend`, `Target`, `compiler/platforms/`.
   Seam ABI. C ABI of Win64 and System V: struct classification, `byval`, `sret`, variadic calls, small structs. Checks and traps in debug and release builds. LLVM attributes and flags (`nsw`, `noalias`, `inbounds`, alignment) that the program does not guarantee. Atomic memory order. Debug information. Keys of the object cache. Splits into batches.
9. **Runtime and driver**: `Runtime`, `Link`, `Suite`, `Fuzz`, `Update`, `compiler/main.sm`, `compiler/main_tsan.sm`, `compiler/Build.sm`.
   Startup and exit. `seam update`: hash check, partial replacement, failure in the middle. Keys, trim and concurrent use of the link cache. Paths with spaces and quotes. Arguments that are ignored without an error, exit codes and help text. Failures that the suite does not report. Constructs that the fuzzer does not generate.
10. **Base modules**: `Prelude`, `Heap`, `OSMemory`, `Thread`, `Core`, `HashMap`, `SOA`, `Strings`, `Simd`, `SimdX86`, `Syscall`.
    Heap: corruption, free from another thread, thread exit, reuse of pages, alignment, size overflow, out of memory. Allocator protocol. Memory order. `HashMap` with removed entries and bad hashes. Format and float round trips. UTF-8.

### Wave two

11. **System modules**: `FileSystem`, `Clock`, `Random`, `Net`, `Process`, `Window`, `Testing`, `Compiler`.
    Same behavior on Windows and POSIX. Ignored OS errors, partial reads and writes, `EINTR`, long and Unicode paths, leaked handles, quotes of process arguments, pipe deadlocks. `Headless` agrees with `Window.smi`. `Compiler` agrees with `compiler/modules/Workspace`.
12. **Text formats and bindings**: `JSON`, `XML`, `INI`, `CBindings`.
    Bad input, recursion depth, entity expansion, numbers, escapes and surrogates, round trips. C declarations that get a wrong size, calling convention or name.
13. **Image**: `Image`.
    Image files are untrusted: overflow of width times height, chunk and box lengths, palette, Huffman and entropy decoder indices, very large output.
14. **Model**: `Model`.
    Model files are untrusted: indices, counts, offsets, strides, buffer views, cycles in the node graph, decompression size, external paths. Same axis, winding and skinning results for each format.
15. **UI**: `UI`.
    ID collisions in loops, lifetime of retained state, input that two widgets use, focus and drag state after a widget disappears, text editing with UTF-8, allocations and full traversals per frame.
16. **Graphics bindings, tools and CI**: `modules/Vulkan`, `modules/OpenGL`, `modules/DirectX`, `tools/` without `tools/spec/`, `.github/`, `.thor/`, `.agents/`.
    Read `Vulkan.sm`, `OpenGL.sm`, `DirectX.sm`, `com.sm`, `tools/gen_vulkan/`, `tools/gen_opengl/` and `tools/gen_directx/` in full. The other files of these modules are generated: examine samples of each construct (bitfields, unions, function pointers, platform types), and report a fault at the generator. Bootstrap, release and CI steps: errors that do not stop the job, versions that are not pinned, cache keys. Commands in the skills, hooks and tasks that do not exist now.
17. **Tests**: `tests/`, `compiler/tests/`.
    Compiler errors, language features, standard modules and `#where` gates without a test. Tests that repeat another test, compare nothing or cannot fail. Golden files with wrong text. Suite markers that skip a program on all CI hosts. Use searches for coverage; reading each test in full is not necessary.
18. **Specification and documentation**: `Seam Language Design.md`, `docs/plan.md`, `docs/benchmarks.md`, `tools/spec/`, `README.md`, `AGENTS.md`.
    Compare each claim about the current compiler with the code. Report rules that the compiler does not apply, compiler behavior that the document does not describe, contradictions between two documents, decisions that are still in "Open", and checkboxes with a wrong state. Cite both sides. Compare `docs/spec/seam-spec.md` with its sources, but do not edit it.
19. **Examples**: `examples/`.
    Language features and standard modules without an example. Members that are not declared, wrong `#where` gates, comments with wrong output, programs that `examples/README.md` does not list. Run each console program. Do not start programs that open a window or wait for input. For a program that you do not start, use `typecheck`.
20. **Language server**: `compiler/modules/LSP`.
    Bad and truncated messages. UTF-16 positions, CRLF. Edits that change the meaning or lose text (rename, move, extract, inline). Memory and threads of a check that is replaced. Stale snapshots. URIs with spaces and drive letters.
21. **Text and shader modules**: `Regex`, `Shader`, `ShaderDXC`, `Sort`, `Bits`.
    Regex: limits, captures, empty matches, UTF-8, the same result in each engine and in `#run`. Shader: the four outputs agree with the Seam semantics, layouts, reserved names, rejected constructs. Sort: bad comparison procedures, stability, worst case.
22. **Font, math and solver**: `Font`, `Math`, `Solver`.
    Font files are untrusted: table offsets, counts and glyph recursion, also in `tools/ttf2smf/`. Math: conventions that do not agree (handedness, row and column order), zero length, NaN, projection matrices. Solver: singular and empty input, wrong dimensions, convergence flags, aliased output.

`vendor/`, `build/`, `assets/` and `files/` are out of scope.

### Brief template

Fill in the parts in brackets:

> Audit share [number and name] of the Seam repository at [root]. Read `AGENTS.md` first, then these sections of `Seam Language Design.md`: [sections]. The design document is the specification. Read each line of these files: [file list with line counts]. [The exceptions of the share.]
>
> Examine these points first: [text of the share]. Also examine these points in all files:
> - **Memory**: a procedure that returns allocated memory has `allocator := context.Allocator` as its last parameter. The allocator agrees with the lifetime of the data. Temporary memory does not outlive its scope. No leaks on error paths. No hidden allocation.
> - **Errors**: no ignored failure. Each compiler error has a source location and a clear message, and points at the user code.
> - **Performance**: more than linear work, repeated lookups, copies of large structs, allocations and locks on hot paths. The compile speed target is 1 million lines per second.
> - **Rules**: names, comments and conditions agree with `AGENTS.md`. No own version of a standard module procedure. Dependencies between modules agree with the design document. The license category is correct.
>
> A finding needs evidence: you read the code and can cite `path/file.sm:line`, and you can give the input, state or sequence that causes the fault. If you cannot give it, drop the finding. Do not make a finding from a name or a comment only.
>
> Severity:
> - **High**: a miscompile, a soundness hole (invalid code that is accepted and breaks a type or interface rule), memory corruption, data loss, a data race with a wrong result, or a crash or hang on input that a user can write.
> - **Medium**: wrong behavior on a reachable path, valid code that is rejected, a leak, an ignored failure, or an error message at the wrong place.
> - **Low**: a fault that is not reachable now, or a small inconsistency. Say what keeps it unreachable.
>
> Reproduce each High and Medium finding that a small program can show. The compiler is `[compiler path]`. Do not build another compiler. Write only below `[scratchpad]/share[number]/`.
> - Accepted or rejected code: `typecheck <file>`.
> - Wrong results: put the program in `[scratchpad]/share[number]/run/<name>.sm`, with the correct output in a `/* expected ... */` comment at the end of the file (example: `tests/run/bool_casts.sm`). `test-suite [scratchpad]/share[number]` runs it in the VM, as a debug build and as a release build. It stops at the first one that fails: `interp` (VM), `llvm-debug` or `llvm-release`. If `interp` fails, also use `run <file>` and `run -release <file>` to see if LLVM gives the same result.
> - Set a time limit of 60 seconds for each command. Do not make a program that uses much memory or disk space.
> - Read `ir` and `lir` output to find the phase that causes a wrong result.
>
> A fault that you cannot reproduce with a program is still a finding when the code shows it. Say `not reproduced` and why.
>
> These items are known. Do not report them: [open plan items and open questions for the share]. A feature of a later roadmap phase is not a missing feature.
>
> [Refresh only] Read the items of `ANALYSIS.md` for your files. Do not report them as new. Re-check these open items and say for each if it still occurs, with the current lines: [items].
>
> Return a flat list. For each finding: category (`soundness`, `bug`, `missing`, `document`, `performance`, `style`, `test`), severity for `soundness` and `bug`, `file:line`, one sentence for the fault, one sentence for the trigger, and the repro path with its actual output. The limits are 12 for `soundness` and `bug` together, 8 for `performance` and 8 for `style`. Rank and cut. Do not fill the list with weak items. End with the files that you read in full and the files that you did not. Do not change a file of the repository. Do not start other agents.

Shares 17, 18 and 19 have no limit for `test`, `document` and `missing`.

## Phase 3: Verify

An agent report is input, not a conclusion.

- Read the cited lines of each High and Medium finding. Mark it **[V]**. Drop a finding that is not correct and lower a severity that is too high.
- Run the repro program of each High finding again. Mark it **[R]** only if you saw the wrong result yourself. Make sure that the design document gives the result that the repro expects. If the document does not define the result, it is a question for the user, not a bug.
- For a performance finding on a hot path, find the callers. Do not give a speed value that was not measured.
- Merge findings with one cause. A fault that a caller and a callee show is one item.
- If an agent did not read a file in full, start one agent for these files, or list them as thin coverage.
- On a refresh, remove an item only after you or its agent read the corrected code, ran its repro without the fault, or found a regression test that passes. A commit message is not sufficient.

## Phase 4: Write ANALYSIS.md

Use this structure. On a refresh, replace the document, but first make sure that the user did not change it after the copy of phase 0:

```
# Seam Repository Analysis
*Generated <date> at <commit>, <clean tree | N changed files>.*
<what the document covers, and the markers>

## 1. State of the repository        <- folder table, recent work, baseline results
## 2. Miscompiles and soundness holes
## 3. Bugs                           <- counts, then ### High, ### Medium, ### Low
## 4. Missing or incomplete features <- known from the plan, then found by the audit
## 5. Differences between the design document, compiler, specification and examples
## 6. Performance
## 7. Style
## 8. Tests                          <- gaps, then redundant tests
## 9. Methodology                    <- per run: shares, seed, what was verified, thin coverage
```

- Each finding has a `file:line` and a trigger. A finding with **[R]** has its repro.
- Section 5 cites both sides. The design document is correct when an example does not agree with it. Do not decide an open question; list it for the user.
- Write in ASD-STE100 Simplified Technical English, without em dashes, as UTF-8 with LF.

## Report

The user does not see the agent reports. In the answer, give:

- the number of open findings per severity
- the two or three findings that are most important
- the number of items that were removed as fixed, and the most important of them
- the baseline failures and the steps that were not run
- the shares with thin coverage

Refer to `ANALYSIS.md` for the other findings.
