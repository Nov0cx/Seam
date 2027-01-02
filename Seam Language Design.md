# Seam Language Design

Nov 30, 2026 · @Niklas

## Overview

Seam is a systems programming language with Jai/Odin-style syntax, Jai's metaprogramming and module system, and one new idea: **interface files**. An interface file (`.smi`) declares types, constants and procedures; one or more implementation files (`.sm`) provide them. Which implementation is used is chosen at the import at compile time (zero cost).

The point is to make platform layers, renderer backends and similar seams first-class: checked by the compiler, swappable per build, and invisible to user code.

**Goals**

- Platform and API-specific code behind a checked contract, with no `#if OS` scattered through user code
- Zero overhead for compile-time binding: direct calls, real struct layouts
- Full compile-time metaprogramming that also understands interfaces
- First-class C interop
- Fast compilation. The long-term target is 1 million lines of code per second. It is a direction, not a requirement: no stage must meet it, now or soon, and it is not shown that it is possible

**Non-goals**

- Runtime polymorphism as a general object system (no classes, no per-object vtables)
- Hiding allocations or costs from the programmer

**Influences:** Jai (syntax, `#run`, `#insert`, macros, build metaprogram, module parameters), Odin (simplicity, C interop), OCaml (`.ml`/`.mli` split), ML functors (instantiable modules).

Seam is a working name. All syntax in this document is a draft.

## Roadmap

Seam is built in seven phases. Each phase only depends on earlier ones, so every phase ends with a usable language.

| Phase | Features |
| --- | --- |
| 1. Core | Types, procedures, overloading, structs, pointers, arrays, generics, basic modules, implicit context, threads and atomics, allocators (heap, arena, virtual arena, temp), C interop |
| 2. Compile-time | `#run`, reflection, `#modify`, compile-time evaluation, typed notes, `#compiles` |
| 3. Interfaces | `.smi`, `.sm`, static binding, instance identity, interface parameters |
| 4. Metaprogramming | `#insert`, syntax trees, typed code, macros |
| 6. Advanced interfaces | Wrappers, `#forward`, generated interfaces, runtime plugins |
| 7. Ecosystem | C header parser, SIMD, shader module, tooling, debugger, formatter, documentation, package and build ecosystem |

Typed notes and `#compiles` sit in phase 2 because phase 3 already relies on them: `#where` and the interface tests use them.

### Compiler stages

The language phases say what Seam has. The compiler stages say which compiler implements them and in which order. The Odin compiler implements phases 1 to 4. Then the compiler moves to Seam. The Seam backend and phases 6 and 7 are written only in the Seam compiler, so no work is done two times.

| Stage | Compiler | Work | Done when |
| --- | --- | --- | --- |
| A. Base | Odin | Lexer, parser, diagnostics, Seam IR, IR interpreter, LLVM backend (LLVM C API, with debug metadata), test runner | A small program runs in the interpreter and as an LLVM build, with the same output. The LLVM build can be debugged with line info. |
| B. Phases 1 to 4 | Odin | Language phases 1 to 4 | The example programs that use only phases 1 to 4 compile and their tests pass |
| C. Self-hosted compiler | Seam | Frontend, Seam IR, interpreter (bytecode VM), Lowered IR, LLVM backend, written in Seam with phases 1 to 4 only | Stage 2 and stage 3 builds of the compiler write identical `.ll` files. All tests pass. |
| D. Swap | Seam | The Seam compiler becomes the only compiler. The Odin compiler is removed from the repository (see "Bootstrap"). CI builds, tests and releases the Seam compiler. Improve `#run` speed in the VM and comptime host. | New compiler work goes into the Seam compiler only |
| F. Phase 6, standard modules | Seam | Native heap allocator, language phase 6, SIMD, Shaders and Solver modules | Each feature passes on the LLVM backend |
| E. Seam backend | Seam | Multi-target backend framework, x86-64 encoder first, COFF and ELF objects, CodeView and DWARF, unwind info | The compiler builds itself with the Seam backend (x86-64). All tests (phases 1 to 4, 6 and SIMD) pass on both backends. Encoder bytes agree with `llvm-mc --show-encoding`. |
| F (Phase 7). Ecosystem | Seam | Language phase 7 (C header parser, formatter, LSP, debugger, docs, build ecosystem) | Phase 7 features pass on both backends |

**Notes**

- The IR interpreter comes in stage A, before stage B needs it for `#run`. It is also the first test oracle for the LLVM backend.
- Until the Seam backend exists, debug builds use the LLVM backend at `-O0`. The LLVM backend writes debug metadata from stage A, so the bootstrap compiler output can be debugged.
- Stage E (the Seam backend) comes after the Solver module and before phase 7. Until stage E, phase 6 and the standard modules run on the LLVM backend, and stage E tests all of them on both backends.
- The self-hosted compiler declares its backend as an interface (`Backend.smi`) with an `LLVM` impl. Stage E adds the `Seam` impl. The compiler is then a user of its own main feature.
- Long term, the Seam backend adds ARM64, other targets and optimization passes, with the goal to replace LLVM and become the only backend.

### Bootstrap

After the swap, a chain of tagged releases builds the compiler. There is no Odin compiler and no generated compiler source in the repository.

- Each release (tag `v*`) contains the Seam compiler of its commit: stage 0 builds stage 1, stage 1 builds stage 2, and stage 2 builds the optimized compiler of the release.
- Stage 0 is the latest release (`tools/bootstrap.sh`). CI and new checkouts download it and build `compiler/` with it.
- `compiler/` and the modules that it imports build with the latest release. A compiler change that uses a new language feature or a new `Compiler` module procedure in the compiler source has two steps: add the feature, tag a release. Then the compiler source can use the feature.
- The chain starts at `v0.1.1-bootstrap`: the Seam compiler of the last commit with the Odin compiler, which was its stage 0. The git history keeps the Odin compiler (`compiler-bootstrap/`), and the branch `bootstrap-end` and the release `v0.1.0-bootstrap` keep an earlier state of it.

## Compiler architecture

The bootstrap compiler was written in Odin. The self-hosted compiler that replaced it is written in Seam (see "Compiler stages" and "Bootstrap"). In both, the frontend lowers to a Seam-specific intermediate representation (Seam IR). That IR has three consumers: an interpreter for `#run`, the Seam backend, and an LLVM backend that builds LLVM IR through the LLVM C API. The backends read it through the Lowered IR (see "IR layers"). The bootstrap compiler had only the interpreter and the LLVM backend. The Seam backend is written after the swap, in the self-hosted compiler.

&#91;embedded content: compiler pipeline · one IR, three consumers\]

The interpreter's results flow back into the frontend, which is how #insert and #modify shape the program before either backend sees it.

| Part | Role | Notes |
| --- | --- | --- |
| Frontend | Parse, resolve, typecheck, bind interfaces | Also drives the build metaprogram and its message loop |
| Seam IR | The one format that the interpreter reads and that the Lowered IR is made from | No LLVM or target machine types in it; designed to be easy to interpret |
| Lowered IR | The format that both backends read | Machine types, ABI parts, expanded checks; target-specific |
| Interpreter | `#run`, `#compile_time` procs, `#insert` generators, `#modify` | A register bytecode VM: lowers each procedure from Seam IR to bytecode on its first use; calls into C for `#foreign` procs via `libffi` |
| Seam backend | Fast debug builds first; all targets and release builds long term | Self-hosted compiler only. Multi-target machine-code backend (x86-64 first, then ARM64 and other architectures). Encodes machine code itself and writes object files (COFF, ELF, Mach-O) with debug info and unwind tables; the system linker (link.exe, lld-link or ld) links them and builds the PDB. Long-term goal: become the only backend |
| LLVM backend | Bootstrap, optimized release builds, and targets not yet in the Seam backend | Builds the module in memory through the LLVM C API and writes the object file in the compiler process; one pinned LLVM version, statically linked from `vendor/llvm/` (`LLVM.lib` on Windows, `libLLVM.a` on Linux and macOS); `clang` links the program; `-keep-ll` writes the module as `.ll` text |

**Consequences of this choice**

- The Seam backend supports multiple targets over the shared Lowered IR and shared object and debug writers. Stage E implements x86-64 first; ARM64 and other architectures follow as target encoders inside the Seam backend. Until the Seam backend covers a target or release optimizations, LLVM handles it. The long-term goal is for the Seam backend to replace LLVM and become the only backend.
- The Seam backend writes its own object files and debug info: COFF with CodeView sections (.debug$S, .debug$T) on Windows, ELF with DWARF on Linux, and Mach-O with DWARF on macOS when that target is added. Line info comes first; locals and types follow. It also writes unwind info (.pdata / .xdata on Windows, .eh\_frame on Linux), which debuggers, profilers and crash handlers need to walk the stack.
- `#run` never depends on a backend: it runs in the interpreter, so compile-time code behaves the same whichever backend builds the program.
- LLVM's tools stay as test oracles: the encoder's bytes are checked against llvm-mc --show-encoding, and objects are checked with llvm-objdump and llvm-readobj. The backend can also print its output as assembly text for reading and diffing against the LLVM path.

**Limits**

The compiler stops code that has no end with an error at the code that passes the limit.

| Limit | Detail |
| --- | --- |
| Nesting | 1024 levels of expressions and statements in one file. Each operator of a chain, such as `a + b + c`, each postfix operator, such as `a.b.c`, and each `else if` of a chain is one level. With inserted code and macro bodies the sum is 2048 levels |
| Imports | A module that imports itself with other arguments: 64 levels, and 1024 recursive imports in a program |
| Instances | Recursive instances of polymorphic procedures and structs: 64 levels, and 1024 instances of one procedure or struct that its own instances make |
| `#insert` | Inserted code that inserts other code: 64 levels, and 4096 directives with more than 4 levels |
| Macros | 64 nested `#expand` calls (see "Macros") |

### Seam IR

- A module holds procedures, globals and string constants.
- A procedure holds stack slots, basic blocks and a `cold` flag. Each local variable and parameter has a stack slot. Code reads and writes it with `load` and `store`.
- An instruction writes at most one typed virtual register. Each register is written by one instruction only. There are no phi nodes: a register can be used in the blocks that its block dominates, and a value that comes from more than one path goes through a stack slot.
- The last instruction of a block is a terminator: `br`, `br_if` (with a branch weight: `likely`, `unlikely` or `none`), `ret` or `unreachable`.
- Each instruction has a source location for line info.
- Types are Seam types. Signed and unsigned operations are separate instructions where the result is different (`div`, `rem`, `shr`, compares, int to float).
- `zero` is the zero value of every type, also of structs and arrays.
- A parameter of a procedure that is not `#c_call` is by reference when it is larger than 16 bytes or is an aggregate that contains relative pointers: the caller passes the address of the value, and the parameter register is that address. The procedure only reads through it. When the body writes to the parameter or takes its address, the entry block copies the value into the slot of the parameter.
- A result of a procedure that is not `#c_call` is by reference when it is larger than 16 bytes, is an aggregate that contains relative pointers, or its parts do not fit in the free result registers (see "Seam ABI"): the caller passes the address of the destination as a hidden parameter after the context, and the procedure writes the result through it. `ret` and the result of `call` hold only the other results. The destination is the variable of `x := f()`, a field of a compound literal, or the destination of the caller for `return f()`. Other uses get a temporary.
- A declaration `x := f()` or `x := T.{...}` builds the value in the slot of `x` only when the procedure does not take the address of `x`: it only loads and stores `x` and its fields and elements, and passes their addresses only as by-reference arguments or result destinations. Else the value is built in a temporary and copied to `x`, because a pointer from an earlier loop iteration can read the slot while the value is built. A literal that contains relative pointers is always built in the slot of `x`, after its elements are evaluated.
- A procedure that is not `#c_call` has a hidden last parameter: a pointer to the current `Context`. A call to such a procedure passes the context pointer as its last argument. The module holds the default context as a global; the entry point copies it and passes the copy to `main`.

The interpreter lowers this form to bytecode. The backends read the Lowered IR that is made from it.

### IR layers

```
AST -> typed AST -> Seam IR -> Lowered IR -> backend
```

| Layer | Holds | Read by |
| --- | --- | --- |
| Seam IR | Language semantics | Interpreter, lowering for code generation |
| Lowered IR | Code generation decisions: aggregate decomposition, calling convention lowering, register classes, ABI result handling, stack layout, intrinsic expansion | LLVM backend, Seam backend |

- The frontend makes no code generation decisions.
- Seam IR keeps stack slots with explicit `load` and `store`. LLVM `mem2reg` makes SSA.
- The Lowered IR is in both compilers. The backends read only the Lowered IR, so the LLVM and Seam backends use the same ABI split and the same expansions.
- The rules for by-reference parameters, by-reference results and the context pointer stay in Seam IR (see "Seam IR"). They are language semantics: the interpreter uses them, and aliasing and in-place construction depend on them.
- The Lowered IR is target-specific. One pass makes it from Seam IR for one `Target` and one build mode (debug or release).

### Lowered IR

- Types are machine types: `iN` (N is a multiple of 8 from 8 to 64, for parts such as `i24`), `f32`, `f64`, `ptr` and typed vector types (`v4f32`, `v4i32`, `v16i8`, `v8f32`, and other power-of-2 SIMD vectors). There are no aggregate types.
- A procedure holds stack slots, basic blocks and scalar registers. A slot has a size and an alignment, and for debug info a link to its Seam type. A register of an aggregate type in Seam IR is a slot in Lowered IR. The size and alignment of a slot are final. The backend assigns the offsets.
- `load` and `store` move one machine type. `ptr_add` adds a constant offset and an index times a scale to an address. Struct fields, array elements and bitfield storage units are byte offsets. `copy` and `fill` copy and set memory (`memcpy` and `memset`).
- A procedure has a convention (`seam`, `seam_cold` or `c`) and a linkage (internal, export, foreign or DLL export). Its parameters and results are lists of parts (see "Seam ABI" and "C interop"). Each part has a machine type and attributes: `sret`, `byval(size, align)`, `signext`, `zeroext`, `noalias`, `readonly` and `context`.
- A call passes parts and receives parts. A variadic C argument has a mark.
- Checks, the traps of division and shifts and string compares are expanded into compares, branches, `trap` and runtime calls. Checks that the build mode omits are not in the Lowered IR.
- Globals, strings and constant aggregates are bytes with relocations.
- Each instruction keeps its source location and scope. Variables keep their Seam types for debug info.

The LLVM backend translates each instruction directly. It writes one `alloca` for each slot; LLVM `mem2reg` makes SSA from it. It copies memory with `memcpy` and `memset` and reads fields with scalar loads, never with an aggregate `load` or `store`, so `-O0` code generation stays in FastISel.

### Targets and platforms

A target is one value that the backends read:

```
Target :: struct {
    Architecture:      Architecture;
    OperatingSystem:   OperatingSystem;
    ABI:               ABI;
    ObjectFormat:      ObjectFormat;
    CallingConvention: CallingConvention;
    SDK:               *TargetSDK;
}
```

```
source -> Seam IR -> target-independent lowering -> target-specific lowering (Lowered IR)
       -> LLVM IR -> LLVM code generation -> objects -> platform linker -> packaging
```

Each platform has one folder (`platforms/windows/`, `platforms/linux/`, `platforms/macos/`) that provides:

- target triple and data layout
- ABI configuration
- runtime and system libraries
- linker configuration
- entry point
- packaging

LLVM gets the triple, the data layout and the code. It knows nothing of the platform SDK. Consoles (Xbox, PlayStation, Switch) have closed SDKs: their platform folders are not in this repository, and a build option gives their path. A platform folder is part of the toolchain. It is not the `Platform` interface of a program.

### Seam ABI

The Seam ABI is the calling convention of every procedure that is not `#c_call`: direct calls, calls through procedure values, and interface procedures. The LLVM backend and the Seam backend use the same rules, so their objects link together. `#c_call` and `#foreign` procedures keep the C rules of the target (see "C interop"). The interpreter does not use the Seam ABI.

The LLVM backend does not pass LLVM aggregates to Seam procedures. It splits each value into its parts and passes them as scalars, so the ABI does not depend on how LLVM lowers aggregates. An INTEGER part is an LLVM integer up to its last data byte (`i64`, `i24`). An SSE part is `float` when it holds one `f32`, else `double`, also for two `f32` (Windows x64 passes a `<2 x float>` vector through memory). The results are one LLVM struct of their parts, or one scalar.

**Parts.** The layout of a value is divided into 8-byte parts. A value of 1 to 16 bytes has one or two parts.

| Rule | Detail |
| --- | --- |
| Class | A part that holds only `f32` and `f64` bytes (of any struct field, array element or union member) is SSE. Every other part is INTEGER. Padding bytes do not change the class |
| Scalars | Integers, `bool`, enums and pointers are one INTEGER part. A `~T` is passed as the pointer to its target. `f32` and `f64` are one SSE part. `string`, slices and `Any` are two INTEGER parts |
| SIMD vectors | A `#simd [N] T` vector up to 16 bytes (128-bit `XMM`) is passed and returned in vector registers when the target calling convention supports it; wider vectors (32-byte and 64-byte) use the large-value rule (read-only pointer parameter, hidden destination pointer result). Procedures with `#target_features` keep the baseline ABI of the build so baseline callers can call them without an ABI mismatch |
| Size 0 | A zero-size value has no parts and uses no register and no stack |
| Upper bits | In a register or a stack slot, the bits above the size of the part are undefined. The callee does not read them |
| Large values | A value larger than 16 bytes, or an aggregate that contains relative pointers, is not split. It is passed as a pointer (one INTEGER part) |

**Parameters.**

- Parameters are assigned from left to right, one part at a time. A part goes into the next free register of its class. When no register of its class is free, the part goes on the stack. A value can have one part in a register and one part on the stack.
- Each stack part uses one 8-byte slot. Stack slots are in parameter order, from the lowest address.
- A large value (see "Parts") is passed as a read-only pointer to the value of the caller. The callee copies the value only when it writes to the parameter or takes its address. A change to the value through another pointer during the call is visible to the callee. The caller takes the address when it evaluates the argument, not when it makes the call: in `f(x, g())`, a change that `g` makes to `x` is visible to `f`. An inlined call (`#force_inline`) is the exception: the parameter is a copy of the argument, so a change through another pointer during the call is not visible.
- `..T` parameters are a slice: two INTEGER parts.

**Results.**

- A procedure can return two INTEGER parts (RAX, then RDX) and two SSE parts (XMM0, then XMM1). The parts of the results are assigned from left to right.
- A result that is a large value, or whose parts do not fit in the free result registers, is written through a hidden pointer to its destination: the variable of `x := f()`, or the result destination of the caller for `return f()`. There is no temporary copy. When the destination can be read during the call, the caller passes a temporary: for an assignment to an existing variable, and for `x := f()` when the procedure takes the address of `x` (see "Seam IR").
- The hidden result pointers are the first parameters, in result order, before the declared parameters. The callee does not return the pointer in RAX.

**Context.** The context pointer is not a parameter in the order above. It is in R13 on entry and R13 is callee-saved, so the caller does not reload it after a call (LLVM `swiftself`).

**Registers.**

| | Windows x64 | System V (Linux) |
| --- | --- | --- |
| Argument registers | Four positional slots: RCX/XMM0, RDX/XMM1, R8/XMM2, R9/XMM3. Each part uses the next slot: the integer register of the slot for INTEGER, the XMM register for SSE | INTEGER: RDI, RSI, RDX, RCX, R8, R9. SSE: XMM0 to XMM7. Separate counters for the two classes |
| Result registers | RAX, RDX; XMM0, XMM1 | RAX, RDX; XMM0, XMM1 |
| Context | R13 | R13 |
| Callee-saved | RBX, RBP, RDI, RSI, R12 to R15, XMM6 to XMM15 | RBX, RBP, R12 to R15 |
| Stack | 16-byte aligned at the call. The caller reserves 32 bytes of shadow space above the return address; stack parts start after it | 16-byte aligned at the call. Stack parts start at the return address + 8. 128-byte red zone |

**Cold procedures.** In an optimized build, a `#cold` procedure uses LLVM `coldcc` (`preserve_most`): it saves more registers than the table shows, so its callers keep their values in registers across the call. A debug build keeps the default convention: its callers keep no values in registers across a call, and LLVM FastISel does not select `coldcc` calls. A `#cold` procedure with a float or vector result, or with more than one result part, keeps the default convention, because `coldcc` restores their registers. The argument and result rules do not change. A procedure type does not record `#cold`, so a call through a procedure value uses the default convention: when a `#cold` procedure is used as a value, the value is a wrapper with the default convention that calls it. `#c_call` and `#export` procedures keep the C convention, also with `#cold`.

### Build cache

The compiler keeps object files, linker commands and `#run` results in a cache directory (`seam-cache` in the temporary directory). The key of an entry is a hash of all inputs of the step, so a hit gives the same output as a build without the cache. `-no-cache` turns the cache off. Check and lowering run on each build: the checker reads the whole program, and `#run` and `#insert` can use any module.

| Entry | Key | Kept when |
| --- | --- | --- |
| Object file | The Lowered IR that the backend reads for the object file: the procedures that it defines, the declarations of the procedures and globals that it uses, the debug types and line numbers, the target, the build options and the LLVM version | Always |
| Linker command | The arguments of the clang driver without the input objects and the output path, `PATH` and the size of the linker executable | The driver gives a command with the input objects in one run |
| `#run` result | The Seam IR of the `#run` with the layout of its types, its result type and the contents of the compiler executable. The entry keeps the declared inputs (see "Compile-time tooling") with a hash of their values. A hit needs the same values | No `#foreign` call, no `Compiler` procedure other than the declared inputs, not `#modify`, and the result is a scalar, a string or memory without pointers and without `Code` |

- A debug build of a module with 1024 or more procedures makes one object file for each source file. A change in a file builds again the object file of that file, and the object files that use a changed declaration.
- Symbols do not depend on the order of the procedures and globals: a global has the name of its declaration (a TypeInfo global the name of its type), with a suffix only when the name is used again. The constants of an object file have no names.
- A compiler with verification (each debug build of the compiler) also builds the LLVM module on a hit and compares the hash of its bitcode with the hash in the entry. A difference is an error: the key misses an input.
- A hit sets the modification time of the entry to the current time. At most once per day (the time is in `seam-cache/trim.txt`), a build that uses the cache removes the entries that no build used for 7 days. A removed entry is a miss for the next build.
- `seam clean-cache` removes the cache directory.

## Naming

The compiler does not enforce these names. All code in this repository and all built-in names use them.

| Item | Style | Example |
| --- | --- | --- |
| Structs, unions, enums, distinct and alias types, interfaces, modules, import names | CamelCase | `ArenaChunk`, `TypeInfo`, `OSMemory`, `RBig` |
| Struct and union members, tagged union variants, `#add_context` fields | CamelCase | `ChunkSize`, `s.Count`, `context.ThreadIndex` |
| Enum members, also `OS` values and message kinds | CamelCase | `.Allocate`, `.Windows`, `.InterfaceInstance` |
| Procedures, procedure aliases, variables, parameters, named results | camelCase | `arenaInit`, `sizeOf`, `itIndex`, `new` |
| Value constants, also local ones, and value module parameters | UPPER\_SNAKE\_CASE | `PAGE_SIZE`, `HEAP`, `TEMP` |
| Units | As written | `KiB`, `MiB`, `GiB` |
| `#` directives | lower\_snake\_case | `#caller_location` |
| `@` notes and note arguments | camelCase | `@rateLimit(perSecond = 2)` |
| Generic parameters, variables and parameters of type `Type`, interface instance parameters | CamelCase | `$T`, `ElemType`, `P`, `Inner` |
| Module folders, module files, interface files and implementation files | CamelCase | `OSMemory/OSMemory.smi`, `Gfx/Vulkan/Vulkan.sm`, `Module.sm` |
| Implementation names that name an OS | As written | `win32`, `posix`, `linux_x11` |
| All other implementation names | CamelCase | `"Vulkan"`, `"D3D12"`, `"Null"` |
| Programs, tests, examples and files for `#load` | lower\_snake\_case | `error_handling.sm`, `vk_memory.sm` |
| Build metaprogram file | CamelCase | `Build.sm` |
| `#foreign` symbols and declarations that mirror an external C library | The C spelling | `VirtualAlloc`, `ma_device_config` |

- Acronyms stay in upper case: `GPUBuffer`, `RGBA8Unorm`, `loadGPUData`. An acronym at the start of a camelCase name is in lower case: `gpuBuffer`.
- Primitive types (`s32`, `f32`, `string`, ...), keywords, `context`, `it` and `main` are as written.

## Syntax and module system

Syntax and modules follow Jai. Declarations use `::` for constants and `:=` for variables; directives start with `#`.

```
Vertex :: struct { Pos: [3] f32; Color: [4] f32; }

add :: (a: s32, b: s32) -> s32 { return a + b; }

main :: () {
    x := 5;
    defer print("bye\n");
}
```

| Construct | Meaning |
| --- | --- |
| `#import "X"` | Import module X into this scope |
| `X :: #import "X"` | Import into a named namespace |
| `#import "X"(P = v)` | Pass module parameters, as in Jai |
| `#module_parameters(P := v)` | Declare module parameters in a module entry file |
| `#load "file.sm"` | Pull another file into the current module |
| `#run expr` | Execute at compile time |
| `#scope_file` | Following declarations are file-private |
| `#scope_export` | Following declarations are exported (default) |

An exported procedure cannot return a `#scope_file` named type (`struct`, `union`, `enum`, `enum_flags` or `#type,distinct`), directly or inside a pointer, relative pointer, array, slice, dynamic array, procedure type or polymorphic struct argument. A `#scope_file` procedure can return `#scope_file` types. An exported procedure can return a `#scope_file` procedure as a value when its signature contains no `#scope_file` types. The rule includes `#foreign` and polymorphic procedures; a polymorphic procedure can return a `#scope_file` type that the caller gives as a type argument.

**Operator precedence.** The levels follow Odin. Binary operators are left-associative. Operands of binary operators, calls, indexing and slicing are evaluated left to right.

| Level | Operators |
| --- | --- |
| 1 (highest) | Postfix: call `f(x)`, index `a[i]`, member `a.b`, dereference `p.*`, literal `T.{}` / `T.[]`, `or_return`, `or_break` |
| 2 | Unary: `-` `!` `~` (bitwise not), `*` (address of, pointer type), `xx`, `cast(T)` |
| 3 | `*` `/` `%` `&` `<<` `>>` |
| 4 | `+` `-` `\|` `^` (bitwise xor) |
| 5 | `==` `!=` `<` `<=` `>` `>=` |
| 6 | `&&` |
| 7 | `\|\|` |
| 8 | `or_else` |
| 9 (lowest) | `..<` `..=` (range) |

`ifx` and `#if ... then ... else` take everything to their right, so they have the lowest precedence.

**Semicolons.** Statements end with `;`. A block `}` does not need a trailing `;`, except when it is part of a declaration or expression statement (such as `x := #run -> int { return 1; };`). Top-level `struct`, `union`, `enum`, `enum_flags` and procedure definitions do not need `;` after `}`.

**Switch (`if x ==`).** Multi-way branching uses `if expr == { case a; ... case b, c; ... case; ... }`. Each `case` does not fall through; `case;` is the default branch. `if #complete expr == { ... }` checks at compile time that every member of an `enum` is covered (no default `case;` needed). A value that no member has, for example from `cast(E) n`, stops the program in all builds. A constant cast to an `enum` without a member of that value is a compile error, and a `case` names the member: `case cast(E) 1;` is an error when a member has the value 1.

**`using`, `#align` and `#pack`.** `using field: T;` in a struct promotes the fields of `field` into the enclosing struct. It gives no implicit conversion to `T` or `*T`: write `x.field` or `*x.field`. `using expr;` in a block brings the fields of a struct value, or the members of an enum, into the local scope. `S :: struct #align(N) { ... }` sets the minimum alignment of a struct to `N` (a power of two). `S :: struct #pack { ... }` sets the maximum field alignment to 1 (no padding). `S :: struct #pack(N) { ... }` sets the maximum field alignment to `N` (a power of two). When both `#pack` and `#align(N)` appear, `#pack` limits each field alignment and `#align(N)` sets the minimum alignment of the struct. The address of a field that can be below the alignment of its type is a compile error, also as a slice or as the place of a `for *`. Reads and writes of the field are valid, and a field that goes to a procedure by reference is copied to an aligned place first.

**Defaults of nested fields.** `Field.Name = value;` in a struct body sets the default of a field of the struct field `Field`, which is declared above it. The path can have more names (`Field.Inner.Name`). It starts with the name of the field, not with its type:

```
A :: struct { X: s32; }

B :: struct {
    Other: A;
    Other.X = 5;
}
```

The value must be a constant, as for each field default. An array or struct that a `#run` gives is a constant here, except when it has relative pointers. The other fields keep the defaults of their type. A field that has its own default (`Other: A = .{ X = 1 };`) cannot have such an assignment. A literal for the field (`B.{ Other = .{} }`) replaces these defaults.

**Loops.** `for` is the only loop keyword. There is no `while`.

| Form | Meaning |
| --- | --- |
| `for i: 0..<n { }` | `i` from 0 to n - 1. `..<` excludes the end |
| `for i: 1..=n { }` | `i` from 1 to n. `..=` includes the end |
| `for 0..<n { }` | The same with the counter named `it` |
| `for items { }` | Each element as `it`, its index as `itIndex` |
| `for x, i: items { }` | Named element and index |
| `for * items { }` | `it` is a pointer to the element |
| `for < items { }` | Reverse order |
| `for <=COND items { }` | Reverse order when the constant `COND` is true. For `forExpansion` macros that forward their flags. After `COND`, a `(`, `[` or `.[` with a space before it starts the items |
| `for cond { }` | `cond` is a `bool`: loop while it is true. Other types are not tested for zero: write `for p != null { }` |

A range always includes its start. It must use `..<` or `..=`; `a..b` is an error. A lone `..` only spreads arguments (`f(..args)`), marks variadic parameters (`args: ..Any`) and dynamic arrays (`[..] T`).

**Other forms**

| Form | Meaning |
| --- | --- |
| `ifx c then a else b` | `a` if `c` is true, else `b`. With a constant `c` and two types, it is the type `a` or `b` |
| `ifx a else b` | `a` if `a` is not zero, null or empty, else `b` |
| `#type,distinct T` | A new type with the layout of `T`. No implicit conversion to or from `T` |
| `#insert(name = code) body` | Inserts `body` and replaces each statement `name;` in it with `code`. `#insert(break = break) body` makes a `break` in `body` leave the loop of the macro. `break = code` also replaces the exit of `or_break`: on a failure of the operand `code` runs, and when `code` does not leave the body, the value of the operand is used. The replacement also goes into the blocks that `body` gives to other macros; there, the replacements of these macros come first |
| `f :: (...) #force_inline { }` | Every direct call to `f` is inlined, also in debug builds. `f` keeps procedure semantics: arguments are evaluated once and its names stay inside it, unlike an `#expand` macro. A recursive call or a call through a procedure pointer stays a normal call |
| `#force_inline f(x)` | Inlines this one call, with the same rules. The procedure needs no directive |
| `return #tail f(x);` | A guaranteed tail call: `f` uses the stack frame of the caller (see "Tail calls") |
| `#no_bounds_check` | Disables runtime bounds checks on a procedure (`f :: (...) #no_bounds_check { }`) or before a statement or block (`#no_bounds_check { ... }`) |
| `#no_warnings` | Suppresses compiler warnings on a procedure (`f :: (...) #no_warnings { }`), before a statement, declaration or block (`#no_warnings { ... }`), or for the rest of a file (`#no_warnings;`). Optional string arguments name specific warnings (`#no_warnings("unused_var", "shadow")`) |
| `S :: struct #no_copy { }` | Struct cannot be copied implicitly. Moving requires `move(x)`, which leaves `x` zeroed. Passing by pointer is unrestricted. An array of such structs converts to a slice without `move`: the slice is a view |
| `#thread_local` | Thread-local global variable (`x: int #thread_local;`) |

**Tail calls.** `return #tail f(args);` is a guaranteed tail call: `f` takes the place of the caller on the stack, so a recursion through `#tail` calls does not grow the stack. The LLVM backend writes `musttail`; the interpreter reuses the frame. It is a compile error at the call when:

- the call is not the whole value of a `return`;
- the caller or `f` is `#c_call` or `#force_inline`, or `f` is an `#expand` macro;
- the parameters and results of the caller and of `f` do not cross the call in the same registers and stack slots (see "Seam ABI"): the same parts, by-reference parameters and by-reference results;
- the caller or `f` is `#cold`: LLVM does not make a correct `musttail` call with `coldcc`, which restores the argument registers after the arguments are set. A `#cold` procedure as a value has the default convention, so a call through a procedure value is allowed;
- a `defer` of the caller is pending, or the call is inside `push_context`;
- the results of `f` do not have the result types of the caller;
- an argument points into the frame of the caller without a `*` in the code: a by-reference argument (a value larger than 16 bytes) that is not a global variable, a value through a pointer or relative pointer, a by-reference parameter of the caller that the caller does not assign and of which it does not take the address, or an `ifx` between two such values; the default value of a by-reference parameter; a value converted to `Any`; a fixed array converted to a slice; a slice literal; a slice or `.Data` of a fixed array that is not a global variable or a value through a pointer; variadic arguments that are not a spread slice. The same rules are for the elements of a spread array, for the default value of a parameter, and for the parts of an `ifx` or a compound literal.

A pointer to a local variable of the caller is not valid in `f`, as in C.

**Procedures are definitions. There are no closures.** A procedure literal such as `(n: *CodeNode) -> *CodeNode { ... }` is the only way to write an anonymous procedure, and it cannot use the local variables of the procedure around it. There is no short lambda syntax.

- A callback that needs state takes it as an explicit parameter, as `Allocator` does with `Data: *void`. A polymorphic `data: *$T` keeps it typed.
- Where other languages use a lambda inline, Seam uses an `#expand` macro with a `Code` parameter (see "Macros"). The block is pasted at the call site, so it can use the caller's variables, and nothing is allocated:

```
retry(3) {                         // retry :: (times: int, body: Code) #expand
    if connect(address)  break;    // `address` is a local of the caller
}
```

**Procedure overloading.** Multiple procedures with the same name in a scope or across imported modules form an overload set. Duplicate parameter signatures in the same scope are a compile error. At a call site, the compiler matches visible overloads against the arguments (positional, named, defaults, variadics and polymorphs). Exact type matches beat implicit conversions, and concrete procedures beat polymorphic ones. If no single overload wins, it is a compile error.

- The set contains all visible procedures with the name at one lookup level: the procedures of a block, or of the file, the module and the imported modules together. An inner block hides the procedures of the outer scopes. A name that is not a procedure keeps the normal rules: the module hides the imports, and the same name from two imports is ambiguous. This is also true for a declaration that an `#if`, `#insert` or `#import` of the module makes: a use of the name waits for it. When the condition or the text of that directive itself needs the name, the use is a compile error, because the name has two meanings.
- Ranking: the candidate with the lowest conversion cost wins. An exact type, and an untyped constant to its default type, cost 0. An untyped constant to another type of the same kind (`1` to `s32`) costs 1. Any other implicit conversion costs more. Concrete over polymorphic only decides between candidates with the same cost, so `f(1)` selects `f :: (x: $T)` before `f :: (x: float)`.
- Overloads get IR names from their parameter types (`f$s64`, `operatorAdd$Vec2$Vec2`). When an overloaded name is used as a procedure value, the expected type selects the overload, or `#procedure_of_call f(args)` selects the overload that the call would pick without calling `f`. Two overloads with the expected type (from two modules) are ambiguous.

**Operator overloading.** User-defined types (structs, unions, enums and `#type,distinct` types) can overload operators with `operator <op> :: (params) -> Return { ... }`. At least one operand must be a user-defined type; built-in operators on core types cannot be redefined. Operators keep their precedence and participate in overload resolution and polymorphism.

```
operator +  :: (a: Vec2, b: Vec2) -> Vec2 { return .{ a.X + b.X, a.Y + b.Y }; }
operator *  :: (v: Vec2, s: float) -> Vec2 #symmetric { return .{ v.X * s, v.Y * s }; }
operator += :: (a: *Vec2, b: Vec2) { a.X += b.X; a.Y += b.Y; }
operator == :: (a: Vec2, b: Vec2) -> bool { return a.X == b.X && a.Y == b.Y; }
```

- Overloadable operators: binary `+` `-` `*` `/` `%` `&` `|` `^` `<<` `>>`; unary `-` `~`; comparisons `==` `<` `<=` `>` `>=`; compound assignment `+=` `-=` `*=` `/=` `%=` `&=` `|=` `^=` `<<=` `>>=`; subscript `[]`, `[]=` and `*[]`.
- `operator ==` returns `bool` and provides `!=` as `!(a == b)`; `operator !=` is not declared separately.
- `#symmetric` on a binary operator matches both `(A, B)` and `(B, A)` with one definition.
- Compound assignment takes `*T` as its first parameter. If `operator +=` is not defined, `a += b` falls back to `a = a + b` when `operator +` is defined.
- `operator []` reads an element (`(a: T, i: I)`), `operator []=` writes an element (`(a: *T, i: I, v: V)`), and `operator *[]` returns `*Elem` (`(a: *T, i: I)`, used for `*a[i]`, and also for reads and writes when `[]` / `[]=` are not defined). `a[i] op= v` uses `*[]`, else `[]` and `[]=`.
- When an operand has a user-defined type, the visible operator overloads are tried first. If no overload matches, the built-in operator applies (for example on enums and distinct integers).
- `=`, `&&` and `||` cannot be overloaded.
- The visible overloads are those in the scope of the expression and the exported ones of the modules that declare the operand types. So `a + b` works with a named import of the module of `a`. The overloads from both places form one set; an operator found in both places counts once. A type of an interface instance gives only the operators that the interface declares.

**Operators by name.** `operator +` is also a name in an expression. When two modules declare an operator with the same parameter types, `a + b` is ambiguous and an error. A call by name selects the operators of one module:

```
N :: #import "Num";
E :: #import "NumExtra";

c := N.operator +(a, b);
E.operator +=(*a, b);
d := N.operator -(a);
e := operator +(a, b);          // an operator of this module
v := N.operator [](grid, i);
```

- Each operator that can be declared has a name, also `[]`, `[]=` and `*[]`. The call is a normal procedure call: the arguments have the declared types and order. `#symmetric`, the `!=` from `operator ==` and the `+=` from `operator +` are only for the operator syntax.
- `N.operator +` finds only the exported operators of `N`. `operator +` without a module name finds only the operators of the module it is in, not those of its imports.
- There is no built-in operator behind a name: without a declaration it is an error.
- An operator name is a value, as each procedure name: `less := N.operator <;`.

**Branch and cold hints.** `#likely`, `#unlikely` and `#cold` are optimization hints. They never change program behavior, and the interpreter ignores them.

```
if #unlikely !ok {
    logError("load failed: %", path);
    return null, false;
}

if #likely index < cache.Count  return cache[index];

if event == {
    case .MouseMove;             handleMove(event);
    case #unlikely .DeviceLost;  recoverDevice();
}

reportFatal :: (msg: string, loc := #caller_location) #cold { ... }

if err  reportFatal("bad header");   // unlikely branch, no hint needed
```

- `#likely` and `#unlikely` go before an `if` condition or a `case` label. `#cold` goes on a procedure.
- `#force_inline` and `#cold` together are a compile error.
- A branch that always calls a `#cold` procedure counts as unlikely.
- Compiler-made error paths are cold automatically: bounds-check traps, division-by-zero traps, shift traps, and failed asserts.
- In Seam IR, `br_if` stores a branch weight (`likely`, `unlikely` or `none`) and a procedure stores a `cold` flag. LLVM writes `!prof !{!"branch_weights", i32 2000, i32 1}` metadata and the `cold` function attribute. The Seam backend orders blocks so likely paths fall through and unlikely blocks sit at the end of the procedure.

**Error handling.** Seam has no exceptions. Procedures return multiple values, typically with a trailing `bool` or error value. Four forms remove error-check boilerplate:

- `or_return`: checks the trailing error value of a call; on error, returns that error from the enclosing procedure.
- `or_else`: gives a fallback value when a call fails (`v := parse(s) or_else 0;`).
- `or_break`: breaks out of the enclosing loop when a call fails.
- `errdefer`: like `defer`, but runs on scope exit only when the enclosing procedure returns an error.

**Warnings.** Each compiler warning carries a `lower_snake_case` name in brackets (`[unused_var]`). `-Werror` turns warnings into errors and `-no-warnings` suppresses all warnings. In code, `#no_warnings` suppresses all warnings and `#no_warnings("name", ...)` suppresses named warnings:

- Before a statement, declaration or block: `#no_warnings { ... }`, `#no_warnings("self_assign") a = a;`.
- On a procedure definition: `f :: (x: s32) #no_warnings("unused_param") { ... }`.
- At file scope for the rest of the file: `#no_warnings;` or `#no_warnings("unused_private");`.

| Name | Meaning |
| --- | --- |
| `unused_expr` | Unused expression statement (with `=` / `<op>=` hints when the left side is assignable) or unused `sizeOf`, `alignOf`, `offsetOf` or `typeInfo` call |
| `reversed_assign` | `=` followed immediately by `-` with space after `-` (`a =- b;`) |
| `self_assign` | Pure assignable expression assigned to itself (`a = a;`) |
| `identical_operands` | Identical pure operands on both sides of a non-constant binary operator (skips float `==` and `!=`) |
| `duplicate_branch` | Repeated pure condition in an `if` / `else if` chain, or identical pure branches in `ifx` |
| `precedence` | Unparenthesized `+` or `-` mixed with `<<`, `>>`, `&`, `\|` or `^` |
| `unreachable` | Statement after `return`, `break`, `continue` or an exhaustive terminating `if` / `switch`. Code after an `#if` is unreachable only when each branch ends the flow |
| `unsigned_compare` | Unsigned integer compared with `0` (`< 0`, `>= 0`, `<= 0` and reversed forms); skipped in generic instantiations |
| `constant_condition` | Runtime `if` with a constant `bool` condition (suggests `#if`); skipped in generic instantiations and `for true` |
| `unused_var` | Local variable that is never read, or assigned and never read (excludes `_` and implicit `it` / `itIndex`) |
| `unused_const` | Local constant declared inside a procedure and never referenced |
| `unused_param` | Procedure parameter never read (excludes `_`, `#c_call`, `#export`, `#foreign`, `#compiler`, interface impls and procedures used as values) |
| `unused_import` | Named or bare `#import` with no referenced symbols (excludes modules with `#add_context`) |
| `unused_private` | File-private (`#scope_file`) procedure, variable, constant or type never referenced |
| `shadow` | Local variable in an inner block with the same name as a local variable or parameter in the same procedure |
| `redundant_cast` | `cast(T) x` when `x` already has type `T` (skipped in generic instantiations and when the cast supplies an expected type) |
| `c_layout_union` | `#c_layout` on a `union` (a union already has the C layout) |
| `case_collision` | Two declarations in the same scope whose names differ only in casing (`print` and `Print`) |
| `foreign_mismatch` | Two `#foreign` declarations of one C symbol in different modules with a parameter or a result that C passes in different ways |

**Files**

| Extension | Contains |
| --- | --- |
| `.sm` | Ordinary source and implementations |
| `.smi` | Interface files |

**Module layout.** A module folder holds its interface and its implementations. Implementations are found by file name: `Null.sm` is impl `"Null"`, and a folder `Vulkan/` with `Vulkan.sm` inside is impl `"Vulkan"` (for multi-file impls).

```
modules/Gfx/
    Gfx.smi          interface
    Null.sm          impl "Null"
    Trace.sm         impl "Trace" (wrapper)
    Vulkan/
        Vulkan.sm    impl "Vulkan", #loads the rest of the folder
        vk_memory.sm
```

## Core types

| Type | Meaning |
| --- | --- |
| `s8` `s16` `s32` `s64` | Signed integers |
| `u8` `u16` `u32` `u64` | Unsigned integers |
| `int` | The same type as `s64` |
| `f32` `f64` | Floating point |
| `float` | The same type as `f32` |
| `bool` | `true` or `false`, 1 byte |
| `string` | Immutable byte slice `{ Data: *u8; Count: s64; }`. Not zero terminated |
| `void` | No value. `sizeOf(void)` is 0 |
| `*T` | Pointer to `T`. `null` is the zero value |
| `~T` / `~s16 T` | Jai-style relative pointer stored as a signed offset (`s32` by default) from its own address, for data files loaded with one read and no pointer fixups |
| `[N] T` | Fixed array of `N` elements, stored inline |
| `[] T` | Slice: `struct { Data: *T; Count: s64; }` |

**Relative pointers.** A `~T` has a meaning only at its address in memory. When a program copies a `~T` value to another address (assignment, `for`, parameter, result, `arrayAdd`), the compiler encodes the offset again, so the copy has the same target. In a copy of a struct or an array, a relative pointer into the copied value points to the same place in the copy, and the others keep their target. The same is true for the elements of a `[..] T` that grows. The compiler does not know the active member of a union, so a copy of a union keeps its bytes, as `copyBytes` does. A target that is not in the range of the offset type from the address of the `~T` is an error of the program: the store or the copy traps in debug builds and in the interpreter, also with `#no_bounds_check`. A release build does not check it. A variable of type `~T` whose address the program does not use has no such limit. A `#c_call` procedure cannot have a parameter or result that is or contains a `~T`.

**Constants.** A literal is an untyped constant: untyped int, float, bool or string. An untyped constant converts implicitly to every type that holds its value. The compiler checks the range: `x: u8 = 300;` is an error. An untyped float converts to an int type only when it has no fraction part. A constant expression of untyped operands stays untyped. When nothing gives a type, an untyped constant gets its default type: `int`, `float`, `bool` or `string`.

**Struct and array constants.** A compound literal whose elements are all constants (constant values, procedure names, `null` and other such literals) is a constant: `HEAP :: Allocator.{ heapProc, null };`. Such a constant can be a parameter default, a field default and an `#add_context` default. Each use is a new value of the type; its address cannot be taken. `for * ARR` over an array constant, and a write through a slice of it (`ARR[0..<1][0] = 9`), are compile errors. The data of a constant is in read-only memory, as a string literal: a write through a stored slice or a pointer is an error in the interpreter and traps in a debug build; an optimized build can drop the write. The memory that a pointer or slice in a `#run` result points to can be written.

**Array literals.** In `T.[a, b, c]`, `T` is the type of the literal when it is an array, `#simd` or slice type: `[4] s32.[1, 2]` (the other elements are zero), `[] string.["a", "b"]`. Any other `T` is the element type, and the count comes from the elements: `string.["a", "b"]` is `[2] string.["a", "b"]`. The elements of a slice literal are in a hidden local of the enclosing block, as for an array that converts to a slice. In a constant and in a constant initializer of a global they are static data.

**Implicit conversions.** Only these conversions are implicit:

- A smaller integer to a larger integer of the same sign: `u8` to `u32`, `s16` to `s64`.
- `f32` to `f64`.
- `null` to every pointer type.
- `*T` to `*void`. The other direction needs a cast.
- `[..] T` to `[] T`.
- `[N] T` to `[] T`. The slice points at the array. An array that is not stored in a variable, field or element (a literal or a call result) is first stored in a hidden local of the enclosing block.

All other conversions need `cast(T) x` or `xx x`. `xx` casts to the type that the context expects. Between signed and unsigned types, or to a smaller type, there is no implicit conversion.

**Procedure pointers.** `cast(*void) f` gives the address of the procedure `f`, and `cast(F) p` makes a value of the procedure type `F` from a `*void`, for example from `GetProcAddress` or `dlsym`. A procedure type casts to no other pointer type, to no integer and to no other procedure type: a change of the procedure type needs two casts. In `#run` code, `p` must be null or the address of a procedure of the program. A call through a procedure value traps in debug builds and in the interpreter when the procedure has another type than the procedure value (a `#type,distinct` type counts as its base type). Compiled debug builds compare a hash of the two types, which a debug build writes before the code of each Seam procedure. For `#c_call` types the hash holds the layout of the parameters and results, and all pointers are equal: a plugin and its host can have different names for one type. Debug builds cannot check a procedure without this data: one of a C library or of a release build. They also do not check a `#c_call` procedure in the first 16 bytes of a memory page, because the memory before foreign code can be not mapped. A release build does not check the call: the caller passes the arguments by the ABI of the type of the value, and the callee reads the registers and the stack by the ABI of its own type.

**Zero-size types.** A struct without fields has size 0 and alignment 1. `void` and an array of a zero-size type also have size 0. A field of a zero-size type adds no bytes to its struct.

**Zero initialization.** A variable without a value is zero: a local `x: T;`, a global `g: T;`, the fields and elements that a compound literal does not give, a slice literal without elements (its `Data` is null), and `#add_context` fields without a default. Struct field defaults are written after the zero. Every byte is zero, also the padding. A declaration in a loop is zero again on each iteration. There is no syntax for a variable without initialization.

**Array `.Count` and bounds checks.** On a fixed array `[N] T`, `a.Count` is a compile-time constant (`N`) when `a` has no side effects (such as a variable or struct field chain). When `a` can have side effects (such as a call, dereference or index), `a` is evaluated and `a.Count` returns `N` as `s64`. Indexing an array, slice or string checks `0 <= i && i < count` at runtime in debug builds and in the interpreter, and traps on failure. Release builds omit bounds checks. `#no_bounds_check` disables bounds checks for a procedure, block or statement also in debug builds and in the interpreter.

**Pointer index.** On a pointer `p: *T`, `p[i]` is `(p + i).*`: a variable that can be read, written and used with `*`. `p[lo..<hi]` is a slice. A pointer has no count, so neither has a bounds check. `*void` cannot be indexed. A pointer can point outside its array, before the first or after the last element. Only a load or store through it must be inside.

**Strings.** A `string` is immutable. Indexing `s[i]` returns a `u8` value; `s[i] = b`, `*s[i]` and `for * s` are compile errors. The fields `s.Data` and `s.Count` are read-only values; assigning to them or taking their address is a compile error. String literals live in read-only memory, and writing to string literal memory through a pointer traps in the interpreter and in compiled builds. Ordinary code builds strings with `StringBuilder`. At low-level boundaries, `cast(string) bytes` converts `[] u8` or `[..] u8` to `string` without copying (from a pointer and length, slice first: `cast(string) ptr[0..<count]`), and `cast([] u8) s` views the bytes of a `string` as `[] u8`. Slicing `s[lo..<hi]` returns a `string`.

**Characters.** There is no character literal. `#char "x"` is the Unicode codepoint of a string literal with exactly one character, as an untyped int constant: `#char "a"` is 97, `#char "\t"` is 9, `#char "€"` is 8364. It converts to every integer type that holds the value (`b: u8 = #char "a";`).

**Integer arithmetic, division, shifts and float casts.** Signed and unsigned addition, subtraction, multiplication and negation wrap at the type width. Integer division and remainder by zero trap with a runtime error in both debug and release builds and in the interpreter. Signed `min / -1` wraps to `min` and `min % -1` gives `0` in all builds and in the interpreter. A constant shift count outside `0..<bits` is a compile error. At runtime, a shift count less than `0` or at or above the bit width traps in debug builds and in the interpreter; release builds mask the shift count with `count & (bits - 1)`. A constant float-to-integer cast out of range or from NaN is a compile error; at runtime, an out-of-range or NaN float-to-integer cast traps in debug builds and in the interpreter, and saturates (clamps to the target min/max, NaN to 0) in release builds.

**Formatting.** `print`, `tprint` and the other procedures with a format parameter (`log`, `assert`, ...) take a format string and values. Each `%` in the format is replaced by the next value, written in the default format of its type. To write a literal `%` in a format string, escape it as `\%`. In a quoted string literal, `\%` becomes ASCII `0x10` (DLE), and format procedures write `0x10` as `%`. Two `%` in a row (`%%`) are two placeholders. In a raw string (`#string`), escapes do not run; pass `"%"` as a value instead. A procedure with `@format` (or `@format(paramIndex)`) has its constant format string checked at compile time so the number of `%` matches the number of values.

```
print("% of % files, 100\%\n", done, total);
```

**Target constants.** The built-in constants describe the compilation target (not the compiler host, also in `#run` code):

- `OS`: target operating system, of built-in type `OperatingSystem :: enum { Windows; Linux; MacOS; }`.
- `ARCH`: target CPU architecture, of built-in type `Architecture :: enum { X86_64; ARM64; }`.
- `CPU_FEATURES`: baseline target CPU features set by the build flags (`-cpu`, `-features`), of built-in type `CpuFeature :: enum_flags u64 { SSE2; SSE4_1; AVX; AVX2; FMA; NEON; }`.
- `SANITIZE_ADDRESS`: `true` in a build with `-sanitize address`, of type `bool`. `HEAP` and the `Heap` module then give blocks of the C heap, which the address sanitizer checks. The arenas poison their bytes that are in no block.

Code selects platform or target code with `#if OS == .Windows`, `#if ARCH == .X86_64` and `#if (CPU_FEATURES & .AVX2) != 0`.

## Interface files

An interface file declares everything user code may touch; implementations are sealed behind it. It starts with `#interface Name(params);`. Parameters work like Jai module parameters and are visible to both the interface and every impl.

```
#interface Gfx(P: #interface "Platform", DEBUG_LABELS := false, MAX_VERTEX_STREAMS := 4);
```

**Member kinds**

| Kind | Written in the interface | Impl must | User code |
| --- | --- | --- | --- |
| Shared type | Full definition | Nothing | Full access; same type across all instances |
| Opaque type | `Device :: struct #opaque;` | Define the whole struct | Pointer only |
| Required constant | `MAX_FRAMES :: u32;` | Give a value | Constant at compile time (static binding) |
| Required proc | Signature, no body | Provide a body with an exact match | Call |
| Default proc | Body marked `#default` | May override | Call |
| Optional proc | `#optional`, optionally `#required_if FLAG` | May omit (must provide if FLAG) | Must guard with `#if #exists(...)` |
| Compile-time proc | `#compile_time` | Provide a body | Only inside `#run` |

```
Buffer :: struct #opaque;

createBuffer  :: (device: *Device, size: u64, usage: BufferUsage, allocator := context.Allocator) -> *Buffer;
destroyBuffer :: (device: *Device, buffer: *Buffer);
bufferSize    :: (buffer: *Buffer) -> u64;

#if DEBUG_LABELS  setBufferLabel :: (buffer: *Buffer, label: string);   // params can shape members

createTypedBuffer :: (device: *Device, data: [] $T, allocator := context.Allocator) -> TypedBuffer(T) #default { ... }

drawMeshTasks :: (frame: *Frame, x: u32, y: u32, z: u32) #optional #required_if SUPPORTS_MESH_SHADERS;

compileShader :: (source: string, stage: ShaderStage) -> ShaderBlob #compile_time;
compileShader :: (shader: ShaderModule, entry: string) -> ShaderBlob #compile_time;   // a shader in Seam (module Shader)
```

**Resources.** A resource such as a buffer is an opaque type. The create proc returns `*T` and takes `allocator := context.Allocator`. The impl keeps the allocator in the object, so the destroy proc takes none. User code reads public data of a resource through interface procs.

**Constants and aliases.** In an interface, `X :: T;` with a type `T` that is not a `struct`, `enum`, `enum_flags` or `union` literal is a required constant of type `T`. A shared type alias is written `X :: #type T;`. A constant with a value (`MAX_LAYERS :: 8;`) is a shared constant: the impl does not declare it. A required constant can have a struct or array type (`ORIGIN :: Point;`); the impl constant then has exactly that type, without conversion.

**Overloaded procedures.** An interface can declare several procedures with one name and different parameter types. The impl gives each one with the same type. Other impl procedures with the name are private to the impl. `#signature` is not allowed for a name with more than one procedure, in the interface or in the impl.

**Rules**

- Default procs may only use interface members, never impl internals.
- An impl cannot declare a shared member (type, alias or constant) of its interface.
- Compile-time procs let each impl bring its own toolchain: `#run Gfx.compileShader(...)` produces SPIR-V, DXIL or MSL depending on the bound impl.
- Interface files may use `#insert`, but only to produce declarations (see Metaprogramming).

**Dependencies between interfaces are explicit.** An interface that needs another one takes it as a parameter. There is no implicit "the program's Platform".

**Interface parameters.** A parameter whose type is an interface (`P: Platform`, `Net: #interface "Net"`) takes an instance of that interface. It has no default value. In the interface and its impls, the parameter is the instance: `P.Window`, `P.openWindow(...)`, `#exists(P.x)`. `==` and `!=` on two instances are constant: true when they are the same instance. An interface cannot take an instance of itself, also not through other interfaces. An impl parameter can have the type of its own interface by name (`inner: Gfx`).

```
Plat :: #import "Platform"(impl = "win32");
Gfx  :: #import "Gfx"(impl = "Vulkan", P = Plat);
```

**Interfaces as capabilities.** Standard library modules expose OS services (`FileSystem`, `Clock`, `Random`, `Net`) as interfaces passed as interface parameters instead of calling the OS directly. Tests can bind a memory file system and a fixed clock, replays and lockstep netcode stay deterministic, and modules without `Net` cannot reach the network. This is a standard library convention and needs no new syntax.

### Capability interfaces

The standard modules `Random`, `Clock`, `FileSystem` and `Net` are interfaces. A program loads one only with an `#import` and binds an impl there. A module that needs one takes it as an interface parameter. Every impl name is the same on each OS: `OS` is a folder impl (`FileSystem/OS/OS.sm`) that loads `windows.sm` or `posix.sm`, so user code does not select by OS. The test impls (`Fixed`, `Memory`) do not call the OS and give the same results on each run.

| Interface | Impls | Test impl behavior |
| --- | --- | --- |
| `Random` | `OS` (`BCryptGenRandom`, `getentropy`), `Fixed(SEED: u64 = 0)` | A SplitMix64 stream from `SEED` |
| `Clock` | `OS` (`QueryPerformanceCounter`, `GetSystemTimePreciseAsFileTime`, `Sleep`, `CreateWaitableTimerExW`; `clock_gettime`, `nanosleep`, `clock_nanosleep`), `Fixed(START: s64 = 0)` | `now()` is `START` plus the sum of all `sleep` and `sleepPrecise` calls; both return at once |
| `FileSystem` | `OS`, `Memory` | Files and directories in memory, empty at the start |
| `Net` | `OS` (Winsock2, BSD sockets), `Memory` | Sockets in the process; a connect needs a listener at the address; no OS calls |

```
// modules/Random/Random.smi: entropy
#interface Random;
fill    :: (bytes: [] u8) -> bool;
nextU64 :: () -> u64 #default;            // from fill

// modules/Clock/Clock.smi
#interface Clock;
now          :: () -> s64;                // monotonic, nanoseconds
wallClock    :: () -> s64;                // nanoseconds since 1970-01-01 UTC
sleep        :: (nanoseconds: s64);       // coarse OS sleep
sleepPrecise :: (nanoseconds: s64);       // high-resolution timer and spin-wait tail

// modules/FileSystem/FileSystem.smi: paths are UTF-8 with '/' separators
#interface FileSystem;
File     :: struct #opaque;
FsError  :: enum u8 { None; NotFound; Exists; AccessDenied; IsDirectory; NotDirectory; NotEmpty; Other; }
OpenMode :: enum_flags u8 { Read; Write; Create; Truncate; Append; }
DirEntry :: struct { Name: string; IsDirectory: bool; Size: s64; ModificationTime: s64; }   // nanoseconds since 1970-01-01 UTC

open            :: (path: string, mode: OpenMode, allocator := context.Allocator) -> *File, FsError;
close           :: (f: *File);
read            :: (f: *File, buffer: [] u8) -> s64, FsError;
write           :: (f: *File, data: [] u8) -> s64, FsError;
seek            :: (f: *File, offset: s64) -> FsError;
size            :: (f: *File) -> s64;
exists          :: (path: string) -> bool, isDirectory: bool;
remove          :: (path: string) -> FsError;   // a file or an empty directory
makeDirectory   :: (path: string) -> FsError;
listDirectory   :: (path: string, allocator := context.Allocator) -> [] DirEntry, FsError;
setModificationTime :: (path: string, time: s64) -> FsError;   // nanoseconds since 1970-01-01 UTC
readEntireFile  :: (path: string, allocator := context.Allocator) -> [] u8, FsError #default;
writeEntireFile :: (path: string, data: [] u8) -> FsError #default;

// modules/Net/Net.smi
#interface Net;
Socket   :: struct #opaque;
NetError :: enum u8 { None; WouldBlock; Refused; Closed; AddressInUse; NotFound; Other; }
Address  :: struct { Ip: [16] u8; IsIPv6: bool; Port: u16; }   // IPv4 in the first 4 bytes

resolve      :: (host: string, port: u16) -> Address, NetError;
tcpConnect   :: (to: Address, allocator := context.Allocator) -> *Socket, NetError;
tcpListen    :: (at: Address, backlog: s32 = 16, allocator := context.Allocator) -> *Socket, NetError;
tcpAccept    :: (listener: *Socket, allocator := context.Allocator) -> *Socket, NetError;
udpOpen      :: (at: Address, allocator := context.Allocator) -> *Socket, NetError;
close        :: (s: *Socket);
send         :: (s: *Socket, data: [] u8) -> s64, NetError;
receive      :: (s: *Socket, buffer: [] u8) -> s64, NetError;   // 0 and .Closed at the end of a stream
sendTo       :: (s: *Socket, to: Address, data: [] u8) -> s64, NetError;
receiveFrom  :: (s: *Socket, buffer: [] u8) -> s64, Address, NetError;
setBlocking  :: (s: *Socket, blocking: bool) -> NetError;      // sockets block at the start
localAddress :: (s: *Socket) -> Address;
```

```
Files  :: #import "FileSystem"(impl = "OS");             // the program binds the OS
Loader :: #import "Loader"(impl = "Text", F = Files);   // Loader.smi: #interface Loader(F: #interface "FileSystem");
```

A test binds `FileSystem(impl = "Memory")` and `Clock(impl = "Fixed")` and runs the same module code. A `Memory` file system that returns an allocated `File` keeps the allocator in it, as for every resource.

Other standard modules in `modules/` include `Process` (child processes, command-line arguments and environment), `Window` (cross-platform OS windowing with `OS` and `Headless` impls), `Image` (decoders and encoders for PNG, JPEG, BMP, TGA, GIF, PNM, QOI, HDR, PSD, PIC), `Model` (loader for OBJ, glTF/GLB and FBX 3D scenes, writer for OBJ and glTF/GLB), `JSON`, `XML`, `INI`, `Regex` (linear-time regular expressions, with an optional backtracking mode), `Font` (`.smf` font format, shaping and rasterization), `UI` (retained-mode immediate-API UI), `Math`, `Strings`, `HashMap`, `SOA`, `CBindings`, `Vulkan`, `OpenGL` and `DirectX`.

## Implementations

An implementation file starts with `#implements Interface, "name";`, where the name must match its file or folder name. It defines every required member with exactly the interface's signatures. Anything else in the file is private: users cannot reach impl fields or helper procs, and there is no escape hatch.

```
#implements Gfx, "Vulkan";
#where OS == .Windows || OS == .Linux;          // compile-time gate
#where #exists(P.vulkanCreateSurface);          // requirement on the Platform instance

#import "Vulkan";                               // private to this impl

IMPL_NAME             :: "Vulkan";
SUPPORTS_MESH_SHADERS :: true;

Device :: struct { Instance: VkInstance; Logical: VkDevice; /* ... */ }
Buffer :: struct { Handle: VkBuffer; Allocation: VkAllocation; HostAllocator: Allocator; }

createBuffer :: (device: *Device, size: u64, usage: BufferUsage, allocator := context.Allocator) -> *Buffer { ... }
```

**Directives**

| Directive | Purpose |
| --- | --- |
| `#where cond` | Compile error if bound where cond is false (OS, required hooks on dependencies) |
| `#forward inner` | Wrapper impls: copy constants and alias types from another instance |

**`#exists(name)`** is a constant `bool`: true when `name` (an identifier or a selector such as `P.vulkanCreateSurface`) names a declaration. An optional proc that the bound impl omits does not exist.

**Impl parameters.** An impl can take its own parameters, including another instance of the same interface. The import passes them by name together with the interface parameters: `#import "Gfx"(impl = "Trace", inner = Real)`. An impl parameter cannot have the name of an interface parameter. This allows generic wrapper impls:

```
#implements Gfx, "Trace"(inner: Gfx);
#where inner.P == P;
#forward inner;
#insert #run generateWrappers(typeInfo(#interface "Gfx"));   // one logging wrapper per proc
```

Impls may also satisfy procs directly with foreign C symbols (see C interop).

## Binding

An interface is bound statically at the import through the implicit `impl` parameter.

```
// static: direct calls, zero cost
Gfx :: #import "Gfx"(impl = "Vulkan", P = Platform);

// chosen by the build (RENDERER comes from Build.sm via addBuildString)
Gfx :: #import "Gfx"(impl = RENDERER, P = Platform);
```

- Calls are direct and inlinable.
- Impl constants are compile-time constants (`#if` works).
- Optional procs are guarded with `#if #exists(...)`.
- `#compile_time` procs run once for the bound impl.
- `#add_context` is allowed in static impls (disallowed in `#plugin` impls).

## Multiple instances and type identity

An interface can be imported several times, with different impls or parameters, the same way a Jai module can be loaded more than once. Each import is its own namespace.

```
Ref  :: #import "Gfx"(impl = "Null",   P = Platform);
Real :: #import "Gfx"(impl = "Vulkan", P = Platform, DEBUG_LABELS = true);
```

**Type identity**

| Type | Identity | Example |
| --- | --- | --- |
| Shared types | One per interface; one per instance when the declaration depends on the instance | `Ref.Color == Real.Color` |
| Opaque types | One per instance | `Ref.Buffer != Real.Buffer` |
| Polymorphic types over instance types | One per instance | `Ref.TypedBuffer(V) != Real.TypedBuffer(V)` |

Passing a `Ref.Buffer` to a `Real` proc is a compile error, so objects from different backends cannot be mixed by accident.

**Shared types that depend on the instance.** A shared type depends on the instance when its declaration names an interface parameter, `impl`, an opaque type, a required constant, a procedure or another shared type that depends on the instance, or when it is declared inside an `#if`. A name that the interface file does not declare (after a `#load` or a bare `#import`) counts when it is a declaration of a `#load` file that depends on the instance in the same way, or a name of a module that a bare `#import` with arguments that name the parameters brings. Names of other modules do not count. An `#insert` in the declaration counts when its operand or the inserted code names such a name. A declaration that a top-level `#insert` makes counts also when the operand of that `#insert` does. An `#insert` whose operand is not a literal, inside an `#if` of a struct or a procedure body, always counts. Such a type is one per instance, as an opaque type is. The test is on the names in the declaration, so a shared type that uses a parameter is one per instance also when two instances give the parameter the same value.

**Generic over instances.** `#interface "Gfx"` names the interface itself. Used as a constraint, `$G: Gfx` accepts any instance and is instantiated once per instance:

```
Gfx :: #interface "Gfx";

run :: ($G: Gfx, device: *G.Device, buf: *G.TypedBuffer($T), color: Gfx.Color) {
    frame := G.beginFrame(device);
    G.clear(frame, color);
    G.drawTyped(frame, buf);
    G.endFrame(device, frame);
}
```

The argument of `$G` is an instance: an import constant, an interface parameter or another instance parameter. The call gives it explicitly (`run(Real, device, buf, color)`); it is not inferred from the other arguments. In the procedure, `G` is the instance: `G.Device`, `G.beginFrame(...)`, `#exists(G.drawMeshTasks)`, `G == H`. An instance-independent shared type or shared constant can also be named directly through the interface definition (`Gfx.Color`). Two calls with the same instance share one procedure instance. In a `#modify` block, `G` is the instance as in the procedure: the block can read it (`#exists(G.extra)`, `G.COUNT`, `G == H`) but cannot assign to it.

**Principles to protect.** The type system around interfaces is the part of the design to protect most.

- Instance-specific identity for opaque types prevents a subtle class of bugs: passing a resource from one backend into another.
- Shared types stay identical across instances, so plain data such as `Color` needs no conversion.
- There are no implicit conversions between instances, ever.
- `$G: Gfx` constraints give abstraction over backends without inheritance, classes or a trait system.

**What counts as the same instance.** An instance is identified by its interface, its impl and every argument. Two imports with identical arguments are the same instance, even in different files. Otherwise every file that imports `Gfx` would get its own incompatible `Gfx.Buffer`, and passing a buffer between two files of one program would fail to compile. To get a separate instance with the same arguments on purpose, mark the import: `#import "Gfx"(impl = "Vulkan", P = Plat) #distinct`.

## Generics

Generics are Jai polymorphs: `$T` introduces a type parameter that is inferred at the call site, and each distinct `T` gets its own instance. `#modify` runs compile-time code on the parameters, either to reject them with a message or to rewrite them.

```
lerp :: (a: $T, b: T, t: float) -> T
#modify {
    if (cast(*TypeInfo) T).Type == .Float  return true;
    return false, tprint("lerp: % has no * float / + operators", T);
}
{ return a * (1 - t) + b * t; }

// rewrite: f32 is computed in f64, so both share one instance
dot :: (a: $T, b: T) -> T
#modify { if T == f32  T = f64; return true; }
{ return a * b; }
```

**Procedures and lists of types as parameters**

```
system :: ($run: (world: *World, item: *$T)) -> SystemProc {
    wrap :: (world: *World, data: *void) { run(world, cast(*T) data); };
    return wrap;
}

sizes :: ($types: [] Type) -> [types.Count] s64 { ... }
```

- The argument of `$f: (A) -> B` is a procedure constant: a declared procedure, a module member, a procedure literal, an overload that the type selects, or `#procedure_of_call`. A procedure variable, `null`, a polymorphic procedure and an `#expand` procedure are compile errors.
- There is one instance for each procedure. In the body, `f` is the procedure, so `f(x)` is a direct call.
- The argument of `$types: [] Type` is a constant list: a literal `.[A, B]`, a `#run` with the result type `[] Type` or `[N] Type`, or a constant with one of these. A null `Type` in the list is a compile error. Two lists are equal when they have the same types in the same order.
- In a constant list of types, `types.Count` is a constant and `types[N]` with a constant `N` is a type: `x: types[0]`. An index out of range is a compile error.

**`#modify` rules**

- `#modify { ... }` goes after the result types of a polymorphic procedure. A procedure that is not polymorphic cannot have it.
- The block runs in the interpreter after the polymorph parameters are inferred at a call, and before the instance is made. It follows the `#run` rules.
- In the block, each polymorph name is a variable: `$T` is a `Type`, `$N: int` is an `int`. It starts with the inferred value. An instance parameter `$G: X` is the instance, not a variable. A procedure and a `[] Type` are constants, not variables.
- The block returns `bool` or `bool, string`. `false` rejects the call: a compile error at the call, with the message if there is one.
- An assignment to a polymorph name rewrites it. The instance is made with the values at the end of the block, and two calls that give the same values share one instance. The arguments then convert to the rewritten parameter types as at any call.
- In an overload set, a candidate that `#modify` rejects does not match. So two polymorphic procedures with the same parameter types can overload when one of them has `#modify`; a call that both accept is ambiguous. `#compiles` also runs `#modify`.
- The block runs once for each distinct set of inferred values.

**Generics in interfaces**

- Polymorphic structs (`TypedBuffer($T)`) are shared by the interface.
- Required polymorphic procs: each impl is instantiated per `T`. The impl gives the same polymorph names in the same order, the same parameter and result names and types, and the same default values. `#signature` copies the signature.
- The `#modify` of the interface procedure is the `#modify` of the impl procedure. An impl procedure cannot have its own `#modify`.
- An impl can override a polymorphic `#default` procedure with a polymorphic procedure of the same signature.
- A polymorphic opaque type (`Cell :: struct($T: Type) #opaque;`) is given by a polymorphic struct or union of the impl with the same parameters. Each of its instances is opaque and one per instance of the interface.
- An overloaded polymorphic interface procedure: the impl gives each overload as a polymorphic procedure with the parameter types of that overload. Other impl procedures with the name are private to the impl. Two polymorphic overloads of the interface with the same parameter types are an error, also when their `#modify` blocks differ.
- Instance parameters (`$G: Gfx`) instantiate once per interface instance.

```
// required polymorphic proc with an inherited constraint
setPushConstants :: (frame: *Frame, value: $T)
    #modify { return (cast(*TypeInfo) T).RuntimeSize <= 128, "push constants max 128 bytes"; };
```

## Context and allocators

Every Seam procedure receives an implicit `context`, as in Jai and Odin. It carries the allocator, the temp allocator, the logger and other per-thread state. Code that allocates uses `context.Allocator` unless told otherwise, so the caller decides where memory comes from without threading an allocator through every call.

### The context

```
Context :: struct {
    Allocator:          Allocator;            // default for new, newArray, arrayAdd, ...
    TemporaryStorage:   *TemporaryStorage;    // per-thread temp arena
    RandomState:        *RandomState;         // per-thread random numbers
    Logger:             Logger;
    AssertionFailed:    AssertionProc;
    ThreadIndex:        u32;
    // + fields added with #add_context
}
```

The compiler declares only `ThreadIndex`. The other fields come from `#add_context` in modules: `Allocator` and `TemporaryStorage` from the `Memory` module (see "The allocator protocol"), `RandomState` from the `Rand` module (see "Prelude modules"), `Logger` and `AssertionFailed` from the `Core` module.

| Rule | Detail |
| --- | --- |
| Passing | A hidden pointer parameter on every Seam procedure in a dedicated callee-saved register (`r13` on x86-64, via LLVM `swiftself`), so it does not use an argument register and is not copied |
| Scope | `push_context c { ... }` swaps the whole context for a block; `pushAllocator(a)` swaps just the allocator |
| Extension | `#add_context Name: T = default;` in any module adds a field, as in Jai |
| Threads | A new thread starts from a copy of the parent's context with its own temp storage and random state |
| C | `#c_call` procs have no context; callbacks from C restore one with `push_context` |
| Exported instances | Entry points made by `#export_instance` create a default context on entry, so C callers need nothing extra |
| Compile time | `#run` code gets a compile-time context: a copy of the default context, whose allocators belong to the interpreter |
| Writes | `context.X = v` writes through the pointer, so the caller and later callees see it. Code that changes a field for a scope restores it with `defer` |
| `push_context` operand | An addressable operand becomes the context itself: no copy, and writes in the block change the operand. Any other value is copied into a temporary first |
| `#add_context` defaults | The default must be a constant. Without a default the field is zero. Field names are unique, also against the built-in fields |
| `#add_context` scope | Must come from top-level code or top-level imports discovered before `Context` is laid out. `#add_context` from a procedure-body import, from source injected after layout, or in a `#plugin` interface impl is a compile error |

```
loadLevel :: (path: string) -> Level {
    // everything allocated in here, by any callee, goes into the level arena
    withAllocator(arenaAllocator(*levelArena)) {
        return parseLevel(path);
    }
}
```

### The allocator protocol

An allocator is a value: a procedure plus a data pointer. That makes it different from an interface instance, which is chosen per import, not per value. Several arenas of the same kind live side by side.

```
AllocatorMode :: enum u8 {
    Allocate;    // new block of `size`, zeroed
    Resize;      // grow or shrink oldMemory from oldSize to size (can move)
    Free;        // give back oldMemory
    FreeAll;     // give back everything this allocator gave out
    Mark;        // return a mark (cast to *void)
    Rewind;      // free everything allocated after the mark in oldMemory
    Caps;        // return AllocatorCaps (cast to *void)
}

AllocatorCaps :: enum_flags u8 {
    Free;             // individual Free
    FreeAll;
    MarkRewind;
    StableAddresses;  // Resize never moves blocks
}

AllocatorProc :: #type (mode: AllocatorMode, size: s64, oldSize: s64,
                         oldMemory: *void, alignment: s64, data: *void) -> *void;

Allocator :: struct { Proc: AllocatorProc; Data: *void; }
```

These four types are declared in the `Memory` module (`modules/Prelude/Memory/Memory.sm`), together with the context fields, the allocators below and `alloc`, `free`, `new` and `newArray`. The compiler loads `Memory` into every program: its names are visible in every file without an import, and a declaration of the same name in the program hides them. `Caps` reports what an allocator supports, so code can check instead of assuming. A `.Caps` call ignores the other arguments and returns the flags as `cast(*void) cast(u64) caps`.

**Dynamic arrays.** A `[..] T` has the fields `Data: *T`, `Count: s64`, `Allocated: s64` and `Allocator: Allocator`, in this order (40 bytes, the layout of `RawArray` in the `Memory` module). It allocates only through its `Allocator`. When the field is not set, the first growth sets it to `context.Allocator`, so later growth and `arrayFree` use the same allocator when the context changes. `arrayAdd` and `arrayReserve` grow the array with `growArray` and a `Resize` call; `arrayFree` gives the block back with `freeArray` and keeps the allocator. These built-ins need a context.

```
w.Entities.Allocator = virtualArenaAllocator(*w.Storage);   // before the first growth
arrayAdd(*w.Entities, e);                                    // grows in the virtual arena
```

### Built-in allocators

| Allocator | Backing | Free one | Free all | Addresses stable | Use |
| --- | --- | --- | --- | --- | --- |
| Heap (`HEAP`) | Native heap (`Heap` module) on `OSMemory` | Yes | No | Yes | Default `context.Allocator` |
| Platform heap (`HEAP_PLATFORM`) | OS heap / malloc | Yes | No | Yes | Blocks that C code frees with `free` (Linux and macOS) |
| Arena | Fixed buffer or growing chunks | No | Yes, plus mark / rewind | Yes | Per-level, per-request, per-phase data |
| Virtual arena | One reserved address range, pages committed on demand | No | Yes, plus mark / rewind | Yes, never moves | Big or unbounded data with one lifetime |
| Temp | Per-thread virtual arena | No | Yes, `resetTemporaryStorage()` | Until reset | Scratch data for one frame or one call |
| Tracking | Wraps another allocator | As the wrapped one | As the wrapped one | As the wrapped one | Debug: leaks and double frees with call sites |

**Heap.** `HEAP` is the native heap of the `Heap` module (`modules/Heap/Heap.sm`): thread safe, with one heap for each thread, so an allocation and a free on the own thread take no lock. A block of `HEAP` can be freed on any thread. C code cannot free it: a block that goes to C `free` comes from `HEAP_PLATFORM`. The heap of `HEAP` is an instance of the module that belongs to the prelude; `#import "Heap"` gives a separate instance. A shared library has a heap of its own and stays loaded after its first allocation from it, because its threads call an exit callback in the library. In `#run`, the VM gives the memory.

**Arena**

```
arena: Arena;
arenaInit(*arena, chunkSize = 1 * MiB, backing = context.Allocator);   // grows in chunks
defer arenaFree(*arena);

withAllocator(arenaAllocator(*arena)) {
    mark := arenaMark(*arena);
    tokens := tokenize(src);           // into the arena
    ast    := parse(tokens);
    arenaRewind(*arena, mark);        // drop both at once
}
```

**Virtual arena.** It reserves a large address range up front and commits memory page by page as it grows. Nothing is ever copied or moved, so pointers into it stay valid for its whole life, and growth needs no chunk list.

```
va: VirtualArena;
virtualArenaInit(*va, reserve = 64 * GiB, commitStep = 64 * KiB);   // reserves, commits nothing yet
defer virtualArenaRelease(*va);

entities := newArray(1_000_000, Entity, allocator = virtualArenaAllocator(*va));
// only the touched pages are committed; the array never moves
```

The page operations come from an interface, so the virtual arena is itself an example of Seam's interfaces:

```
// modules/OSMemory/OSMemory.smi
#interface OSMemory;
PAGE_SIZE       :: u64;   // commit granularity
RESERVE_GRANULE :: u64;   // reserve granularity: 64 KiB on Windows, PAGE_SIZE on POSIX
reserve  :: (size: u64) -> *void;
commit   :: (base: *void, size: u64) -> bool;
decommit :: (base: *void, size: u64);
release  :: (base: *void, size: u64);
// impls: win32.sm (VirtualAlloc / VirtualFree), posix.sm (mmap / mprotect / munmap)
```

The `Memory` module binds it with `#import "OSMemory"(impl = #if OS == .Windows then "win32" else "posix")` in its own file scope.

**Temp allocator.** Each thread's context points at its own temp storage, a virtual arena. `TEMP` is an `Allocator` constant for it. The program resets it at a point it chooses, typically once per frame. The storage of a thread is a `#thread_local` variable of the `Memory` module: the first temp allocation of the thread reserves its address range and sets `context.TemporaryStorage`. A thread that the `Thread` module started releases it when its procedure returns. `tempMark()` and `tempRewind(mark)` are the procedures under `withTempMark`. A procedure that uses temp storage and returns memory of a parameter `allocator` calls `tempRewindUnlessTemp(mark, allocator)`: it does not rewind when `allocator` is `TEMP`, because the result is then after the mark.

```
for running {
    label := tprint("fps: %", fps);           // temp
    path  := tempCString(fileName);           // temp
    drawFrame();
    resetTemporaryStorage();                // everything from this frame is gone
}

// scoped: allocate freely, rewind at the end of the block
withTempMark {
    big := newArray(100_000, u8, allocator = TEMP);
    process(big);
}                                            // rewound here, earlier temp data survives
```

**Tracking allocator.** It wraps any allocator and records each allocation with its `#caller_location`: `alloc`, `resize`, `free`, `new` and `newArray` write their location into `context.AllocLocation`, a field that the `Memory` module adds. Its list has a lock, so threads can share it when they can share the wrapped allocator: the heap, not an arena. Debug builds can install it as the default for the whole program.

### Prelude modules

The compiler loads each module in `modules/Prelude/` into every program, without an import: `Memory` first, then the others by name. Program declarations hide their names. Only the procedures that the program uses are compiled, and their declarations give no `.Typechecked` messages. An import inside a prelude module looks only in the standard modules directory, so a module of the program with the same name does not replace it. The interface instances that a prelude module binds give no `.InterfaceInstance` messages.

| Module | Contents |
| --- | --- |
| `Memory` | Allocator protocol and allocators (see "The allocator protocol") |
| `Rand` | Per-thread random numbers in the context |

**Rand.** `context.RandomState` points at a `#thread_local` xoshiro256** state of the thread. It is null until the first use. Without `randomSeed`, the first use seeds the state from OS entropy: `Rand` binds `Random(impl = "OS")` in its own file scope. `randomSeed(seed)` sets the state of the thread from `seed` and makes it deterministic. A thread that the `Thread` module starts from a deterministic parent gets a jump of the parent's state (the parent continues after the jump), so the program gives the same numbers on each run. Else the new thread seeds from OS entropy at its first use.

```
RandomState :: struct { S: [4] u64; Seeded: bool; Deterministic: bool; }
#add_context RandomState: *RandomState;

randomSeed  :: (seed: u64);
randomU64   :: () -> u64;
randomRange :: (lo: s64, hi: s64) -> s64;    // lo ..< hi
randomF64   :: () -> f64;                    // [0, 1)
```

## Threads and atomics

Threads, atomics, locks and the other synchronization types are in the `Thread` module. The atomics are `#intrinsic` procedures: the module declares them and the compiler implements them. The rest of the module calls the OS (Win32 threads, pthreads).

### Atomics

Each atomic procedure takes a pointer to the value and a memory order of the type `MemoryOrder` of the `Thread` module. An order parameter must be a constant. The order defaults to `.SeqCst`; the failure order of a compare-exchange has its own default (see the rules below).

```
MemoryOrder :: enum u8 { Relaxed; Acquire; Release; AcqRel; SeqCst; }

atomicAdd :: (p: *$T, value: T, order: MemoryOrder = .SeqCst) -> T #intrinsic;
```

| Procedure | Result | Operation |
| --- | --- | --- |
| `atomicLoad(p, order)` | `T` | Load |
| `atomicStore(p, v, order)` | | Store |
| `atomicExchange(p, v, order)` | Old value | Store `v` |
| `atomicCompareExchange(p, expected, desired, success, failure)` | Old value, `bool` | Store `desired` if the value is `expected`; the `bool` is true when it stored |
| `atomicCompareExchangeWeak(p, expected, desired, success, failure)` | Old value, `bool` | The same, but it can fail when the value is `expected`. For retry loops |
| `atomicAdd`, `atomicSub(p, v, order)` | Old value | Integer add and subtract wrap; float add and subtract |
| `atomicAnd`, `atomicOr`, `atomicXor`, `atomicNand(p, v, order)` | Old value | Bitwise operation |
| `atomicMin`, `atomicMax(p, v, order)` | Old value | Signed or unsigned compare from the type; float compare on floats |
| `atomicIncrementWrap(p, limit, order)` | Old value | `ifx old >= limit then 0 else old + 1`, unsigned |
| `atomicDecrementWrap(p, limit, order)` | Old value | `ifx old == 0 \|\| old > limit then limit else old - 1`, unsigned |
| `atomicFence(order)` | | Memory fence between threads |
| `atomicSignalFence(order)` | | Fence between a thread and a signal handler on the same thread (compiler barrier) |
| `cpuRelax()` | | Hint in a spin-wait loop (`pause` on x86-64) |

| Rule | Detail |
| --- | --- |
| Types | Integers, enums, pointers, `bool`, `f32` and `f64`. `p` is `*T`; `v`, `expected`, `desired` and `limit` convert to `T` |
| Operations per type | `bool`: load, store, exchange, compare-exchange. Floats: these and add, sub, min, max. Pointers: these and add, sub (in bytes, `v` is `s64`), min, max. Bitwise operations and the wrap operations: integers and enums only (wrap: unsigned only) |
| Alignment | `p` must be aligned to the size of `T`. The atomic procedures do not check it |
| Load order | Not `.Release` or `.AcqRel` |
| Store order | Not `.Acquire` or `.AcqRel` |
| Failure order | Not `.Release` or `.AcqRel`. Without a failure order, it is the success order with `.Release` as `.Relaxed` and `.AcqRel` as `.Acquire` |
| Fence order | Not `.Relaxed` |
| Interpreter | Runs the operations as plain memory operations, because `#run` code has one thread |

```
counter: s64;
old := atomicAdd(*counter, 1);

value, swapped := atomicCompareExchange(*state, State.Idle, State.Busy, .AcqRel, .Acquire);
```

### Threads

```
#import "Thread";

ThreadProc :: #type (data: *void);

worker :: (data: *void) {
    count := cast(*s64) data;
    atomicAdd(count, 1);
}

main :: () {
    count: s64;
    threads: [4] Thread;
    for * threads  threadStart(it, worker, *count);
    for * threads  threadJoin(it);
}
```

| Procedure or type | Detail |
| --- | --- |
| `Thread` | One thread. The caller owns it. It must not move between `threadStart` and `threadJoin`, because it holds the start data and the context of the new thread |
| `threadStart(t, proc, data, stackSize := 0) -> bool` | Starts `proc(data)` on a new thread. `stackSize` is in bytes; `0` is the default of the OS. False when the OS cannot start it |
| `threadJoin(t)` | Waits until the thread ends and frees its OS handle |
| `sleepMilliseconds(ms)` | Stops the current thread for at least `ms` milliseconds |
| `currentThreadId() -> u64` | The OS id of the current thread |
| `Mutex` | `mutexInit`, `mutexDestroy`, `mutexLock`, `mutexUnlock`, `mutexTryLock -> bool`. Not recursive |
| `Condition` | `conditionInit`, `conditionDestroy`, `conditionWait(c, m)`, `conditionSignal`, `conditionBroadcast`. A wait can wake without a signal: test the condition in a loop |
| `Semaphore` | `semaphoreInit(s, count)`, `semaphoreDestroy`, `semaphoreWait`, `semaphorePost(s, n := 1)` |
| `Once` | `once(o, proc, data)` calls `proc(data)` one time, also when many threads call it at the same time. The others wait until it returns |

| Rule | Detail |
| --- | --- |
| Context | `threadStart` copies the context of the caller into the `Thread`. The new thread uses this copy, so writes in one thread do not change the context of the other |
| `ThreadIndex` | The main thread has `0`. Each started thread gets the next free number |
| Allocation | The `Thread` module allocates no memory |
| `#thread_local` | Only on global variables. Each thread has its own copy, which starts with the initializer of the global |
| `#run` | Starting a thread in `#run` code is an error |
| Phase 1 | The module selects the OS code with `#if OS == ...` and calls the OS with `#foreign` |

## System calls

The `Syscall` module declares `syscall`, an `#intrinsic` procedure that calls the kernel directly, without `libc`. A program without `libc` (the Linux `libc`-free mode) uses it for memory, files, threads, time, random numbers and sockets.

```
#import "Syscall";

SYS_WRITE :: 1; // Linux x86-64

main :: () {
    text := "hello\n";
    result := syscall(SYS_WRITE, 1, text.Data, text.Count);
    if result < 0  return; // -result is the errno value
}
```

| Rule | Detail |
| --- | --- |
| Declaration | `syscall :: (number: s64, args: ..s64) -> s64 #intrinsic;` |
| Arguments | The number and 0 to 6 arguments. Each is an integer, an enum or a pointer: integers and enums extend to 64 bits by the sign of their type, pointers become their address. A constant must fit in `s64` |
| Result | The value of the kernel in the result register, as `s64`. On Linux, a value from -4095 to -1 is `-errno` |
| Targets | Linux x86-64: the `syscall` instruction with the number in `rax` and the arguments in `rdi`, `rsi`, `rdx`, `r10`, `r8`, `r9`; `rcx` and `r11` are clobbered. A call on another target is a compile error. Windows has no stable system call numbers: Windows code calls system DLLs |
| Memory | The kernel can read and write all memory: the compiler does not move loads or stores of memory over the call |
| `#run` | A `syscall` in `#run` code is an error when it runs |
| Value | `syscall` is not a procedure value |
| Numbers | The module gives no numbers. The OS code of each module declares the numbers it uses as constants |

## Bit counts

The `Bits` module declares three `#intrinsic` procedures for each integer type. They work in `#run` and at runtime.

```
leadingZeros  :: (x: $T) -> s64 #intrinsic;
trailingZeros :: (x: $T) -> s64 #intrinsic;
popCount      :: (x: $T) -> s64 #intrinsic;
```

`leadingZeros` and `trailingZeros` of 0 give the width of `T` in bits. A signed value counts the bits of its two's complement. An untyped constant has the type `s64`.

## SIMD

Seam provides portable SIMD vector types in the language, a portable `Simd` standard module, and architecture-specific intrinsic modules gated by `#if ARCH` and CPU feature checks.

### Vector types

```
a := #simd [4] f32.{ 1.0, 2.0, 3.0, 4.0 };
b := a * 2.0 + #simd [4] f32.{ 0.5, 0.5, 0.5, 0.5 };
mask := b > 4.0;                       // #simd [4] u32 (0xFFFF_FFFF or 0 per lane)
c := Simd.select(mask, b, a);
```

| Rule | Detail |
| --- | --- |
| Syntax | `#simd [N] T`, where `N` is a compile-time constant power of 2 (`N >= 2`) and `T` is a numeric scalar (`s8`, `s16`, `s32`, `s64`, `u8`, `u16`, `u32`, `u64`, `f32`, `f64`). Total size is at most 64 bytes (512 bits) |
| Layout and alignment | `sizeOf(#simd [N] T) == N * sizeOf(T)` and `alignOf(#simd [N] T) == sizeOf(#simd [N] T)` (16-byte vectors align to 16, 32-byte to 32, 64-byte to 64). Zero-initialized by default, like all other types |
| Construction | Compound literal `#simd [N] T.{ e0, e1, ... }` (omitted lanes are zero). Explicit broadcast via `cast(#simd [N] T) x` or `Simd.splat(x)` |
| Lane access | `v[i]` reads or writes lane `i` (bounds-checked in debug builds and `#run`; respects `#no_bounds_check`). Taking the address of a lane (`*v[i]`) is a compile error |
| Swizzles | For `N <= 4`, uppercase `X`, `Y`, `Z`, `W` (or `R`, `G`, `B`, `A`; do not mix sets in one swizzle). Single lane (`v.X`) has type `T` and is assignable (no `*v.X`). Multi-lane swizzles (`v.XY`, `v.ZW`, `v.ZYXW`, `v.XXXX`) must have a power-of-2 length (`2` or `4`) and return `#simd [M] T`; they are assignable only when no lane repeats |
| Arithmetic | Elementwise `+`, `-`, `*`, `/`, unary `-`, and `%` (integers). Same wrap and trap rules as scalar arithmetic |
| Bitwise and shifts | Integers only: elementwise `&`, `|`, `^`, `~`, `<<`, `>>`. Shifts accept a vector count (`#simd [N] T`) or a scalar integer count, with the same debug trap and release mask rules as scalar shifts |
| Comparisons | Elementwise `==`, `!=`, `<`, `<=`, `>`, `>=` return a mask vector `#simd [N] U`, where `U` is the unsigned integer of the same bit width as `T` (`u8`, `u16`, `u32` or `u64`). Each lane is all-1s (`~0`) for true and `0` for false. Using a mask vector directly as an `if` or `for` condition is a compile error; use `Simd.all(m)` or `Simd.any(m)` |
| Scalar broadcast | An untyped constant broadcasts implicitly in binary operations (`v * 2.0`, `v == 0`). A typed scalar variable requires an explicit broadcast (`Simd.splat(s)` or `cast(#simd [N] T) s`) |
| Interpreter (`#run`) | All portable vector operations and `Simd` intrinsics execute lane-by-lane in the VM with identical semantics |

### Portable `Simd` module

The `Simd` standard module (`modules/Simd/`) declares portable `#intrinsic` operations on `#simd [N] T` types:

- Construction and memory: `splat`, `fromArray`, `toArray`, `loadUnaligned`, `storeUnaligned`, `maskedLoad`, `maskedStore`.
- Rearrangement: `shuffle(a, b, $indices)` (constant lane indices), `swizzle(a, $indices)`, `select(mask, a, b)`.
- Reductions and masks: `reduceAdd`, `reduceMul`, `reduceMin`, `reduceMax`, `reduceAnd`, `reduceOr`, `reduceXor`, `any(mask) -> bool`, `all(mask) -> bool`, `extractMask(mask) -> u64`.
- Elementwise math and conversions: `min`, `max`, `abs`, `sqrt`, `floor`, `ceil`, `trunc`, `round`, `fma`, `clamp`, `addSat`, `subSat`, `castLanes($T, v)`, `bitcast($T, v)`.
- Float rules, the same in `#run` and compiled code: `reduceAdd` and `reduceMul` go from lane 0 up in the lane type. In `min`, `max`, `clamp`, `reduceMin` and `reduceMax`, a NaN operand gives the other operand. `min(a, b)` and `max(a, b)` give `b` when the operands are equal (`0.0` and `-0.0`). `reduceMin` and `reduceMax` combine the low half of the lanes with the high half until one lane is left.
- Runtime feature query: `cpuHasFeature(feature: CpuFeature) -> bool` (checks hardware support via `cpuid`/`xgetbv` on x86-64, cached once; returns `(CPU_FEATURES & feature) == feature && feature != 0` in `#run`).

### Target intrinsics and CPU feature gating

Architecture-specific intrinsics live in target modules (`SimdX86` for x86-64 SSE2, SSE4.1, AVX, AVX2 and FMA; later `SimdARM64` for NEON). They operate directly on `#simd [N] T` types (with aliases `M128`, `M128i`, `M128d`, `M256`, `M256i`, `M256d`) so portable SIMD code and target intrinsics mix without casts.

```
#import "Simd";
#if ARCH == .X86_64  #import "SimdX86";

dotAvx2 :: (a: *f32, b: *f32, count: s64) -> f32 #target_features("avx2", "fma") {
    // AVX2 and FMA intrinsics are valid in this procedure body.
    ...
}

dot :: (a: *f32, b: *f32, count: s64) -> f32 {
    #if ARCH == .X86_64 {
        if Simd.cpuHasFeature(.AVX2) && Simd.cpuHasFeature(.FMA) {
            return dotAvx2(a, b, count);
        }
    }
    return dotPortable(a, b, count);
}
```

| Rule | Detail |
| --- | --- |
| Compile-time gating | `#if ARCH == .X86_64` and `#if (CPU_FEATURES & .AVX2) != 0` select target code from the build flags (`-cpu`, `-features`) |
| Per-procedure features | `#target_features("avx2", "fma")` enables those target features for code generation and intrinsics inside that procedure while keeping the baseline Seam ABI of the build for runtime dispatch |
| Feature check | Calling an intrinsic whose required feature is neither in `CPU_FEATURES` nor in the enclosing `#target_features` is a compile error |
| Results | An intrinsic of `SimdX86` gives the result of its instruction. `slliEpi32` and `srliEpi32` with a count above 31 give 0, `sraiEpi32` gives the sign bit in all bits. `minPs`, `maxPs` and their `Pd` and 256-bit forms give the second operand when an operand is NaN or the operands are equal |
| Disabled features | `-features -avx` switches off AVX and the features that need it (AVX2, FMA), also when `-cpu` has them. The list is read from left to right. SSE2 cannot be switched off |
| `#run` | Calling a target-specific intrinsic in `#run` code is an error when it runs |

## Metaprogramming

Any Seam code can run at compile time, and its results can become data, declarations or whole procedures. The base is Jai's model; the additions are typed notes, code built as syntax trees, and interface awareness.

**Building blocks**

| Feature | Purpose |
| --- | --- |
| `#run expr` | Execute at compile time; result is baked into the binary |
| `#insert "string"` | Paste source text, parsed in place |
| `#insert code` | Paste a `Code` value (syntax tree) |
| `typeInfo(T)` | Full reflection, including notes |
| `@note(args)` | Typed notes on declarations and fields; args are constant expressions |
| `#modify` | Run code on polymorph parameters |
| `#compile_time` | Procs that may only run inside the compiler |
| `#compiler` | `#compile_time` procs that the compiler implements; only in the `Compiler` module |
| `#intrinsic` | Procs without a body that the compiler implements as instructions; only in `Thread` (atomics), `Math` (`intrinsicSqrt`, `intrinsicFloor`, `intrinsicCeil`, `intrinsicTrunc`, `intrinsicRound`, `intrinsicFabs`, `intrinsicFma`), `Bits` (`leadingZeros`, `trailingZeros`, `popCount`), `Syscall` (`syscall`), `Simd` and target SIMD modules (`SimdX86`) |
| `#compiles(expr)` | True if `expr` typechecks; for tests and `#assert` |
| `#caller_location` | Source location of the caller; used for errors that point at the user's code |
| `#caller_scope` | Parameter type on an `#expand` macro that exposes a caller's lexical scope as `c.name` |

```
CRC32_TABLE :: #run -> [256] u32 { ... };

Light :: struct {
    Color:     Vector3 @color @save;
    Intensity: float   @range(0, 100) @save;
    Dirty:     bool;                         // no @save: transient
}

save    :: (b: *StringBuilder, value: $T)  { #insert #run generateSave(T); }
inspect :: (value: *$T)                    { #insert #run generateInspector(T); }
```

**`#run` rules**

| Rule | Detail |
| --- | --- |
| Forms | `#run expr` and `#run -> T { ... }` give a value. `#run { ... }` and `#run f();` at file scope or in a procedure body run only for their effects |
| Scope | `#run` code sees the declarations around it, but not the locals of the enclosing procedure (no closures) |
| Interpreter | Each `#run` runs in a new interpreter. Globals start at their initializers. No state is kept from one `#run` to the next |
| Order | The compiler runs a `#run` when every procedure it can reach is checked. There is no order between two `#run`s that do not depend on each other |
| Constant results | Integers, floats, `bool`, enums and `string` become constants. They can be used where a constant is necessary, for example an array size |
| Data results | Any other result becomes read-only global data. A constant with such a result is a value, not a constant expression |
| Pointers in results | The compiler copies the memory a result points to, by type: `*T` copies one `T`, a slice or `string` copies `count` elements. Memory reached twice is copied once, so sharing and cycles stay. A pointer to a global points to the program global. A procedure value points to the procedure |
| Result errors | A pointer into the `#run` stack, a pointer to memory the interpreter does not own, `*void`, `Any` and `[..] T` in a result are errors at the `#run` |
| Limits | A step limit and a memory limit stop a `#run`. The error is at the `#run` |
| Globals | A global variable whose initializer is not constant runs that initializer as an implicit `#run`. The program starts with the result as the initial value. An initializer with only constants and `*global` can use the address of its own global, or of one in a cycle, when that global has a written type: `head: Node = .{ *head, 1 };` |
| Output | `print` in `#run` writes to the output of the compiler |

**`#compile_time` procedures.** `#compile_time` goes after the return type: `f :: (x: int) -> int #compile_time { ... }`. Only `#run` code (including `#assert` conditions and global initializers that run as an implicit `#run`) and the bodies of other `#compile_time` procs can call or refer to such a proc. Any other use is a compile error at the use. The backend never gets a `#compile_time` proc, and a `#run` result that holds one as a procedure value is an error. `#compile_time` cannot go together with `#export`, `#foreign` or `#c_call`.

**`#assert`.** `#assert cond;` or `#assert cond, "message";`, at file scope or in a procedure body. The condition must be a `bool`. It runs at compile time as an implicit `#run`, so it can call procedures, and it follows the `#run` scope rule. The message must be a constant string. A false condition is a compile error at the `#assert` that shows the message. An `#assert` has no runtime cost.

**Reflection.** `typeInfo(T)` gives a `*TypeInfo` for any type `T`. Cast it to the struct for its tag. The pointer for a type is the same everywhere: in `#run`, at runtime, in `Any.Type` and in `#run` results. All `TypeInfo` data is read-only. The `TypeInfo` of an opaque type shows its fields.

```
TypeInfoTag :: enum u32 { Void; Integer; Float; Bool; String; Pointer; RelativePointer;
                            Procedure; Struct; Union; Array; Enum; Distinct; Any; Type; Simd; }

TypeInfo                   :: struct { Type: TypeInfoTag; RuntimeSize: s64; }
TypeInfoInteger            :: struct { using Info: TypeInfo; Signed: bool; }
TypeInfoPointer            :: struct { using Info: TypeInfo; PointerTo: *TypeInfo; }
TypeInfoRelativePointer    :: struct { using Info: TypeInfo; PointerTo: *TypeInfo; OffsetType: *TypeInfoInteger; }
TypeInfoProcedure          :: struct { using Info: TypeInfo; ArgumentTypes: [] *TypeInfo; ReturnTypes: [] *TypeInfo;
                                       IsVariadic: bool; IsCCall: bool; IsCVariadic: bool; }
TypeInfoStruct             :: struct { using Info: TypeInfo; Name: string; Members: [] TypeInfoStructMember; Notes: [] Note;
                                       Default: *void; }  // also UNION
TypeInfoStructMember       :: struct { Name: string; Type: *TypeInfo; Offset: s64; BitOffset: s64; BitSize: s64;
                                       IsUsing: bool; Notes: [] Note; }
TypeInfoEnum             :: struct { using Info: TypeInfo; Name: string; InternalType: *TypeInfoInteger;
                                       Names: [] string; Values: [] s64; IsFlags: bool; Notes: [] Note; MemberNotes: [] [] Note; }
TypeInfoArray              :: struct { using Info: TypeInfo; ElementType: *TypeInfo; ArrayCount: s64; IsDynamic: bool; }  // ArrayCount -1: slice or [..]
TypeInfoDistinct           :: struct { using Info: TypeInfo; Name: string; BaseType: *TypeInfo; Notes: [] Note; }
TypeInfoSimd               :: struct { using Info: TypeInfo; ElementType: *TypeInfo; LaneCount: s64; }
```

`Float`, `Bool`, `String`, `Void`, `Any` and `Type` use `TypeInfo` only. `BitSize` is 0 for a field that is not a bitfield. `TypeInfoStruct.Default` points to read-only memory with the value that a variable of the type starts with. It is null when that value is zero, and for the types of another workspace.

**`Type` values.** `Type` is a value type, as in Jai. A value of type `Type` is the `*TypeInfo` of the type, so `cast(*TypeInfo) T` has no cost and gives the same pointer as `typeInfo(T)`. A type name used where a value is expected, such as `t: Type = s32;` or `T == f32`, gives a `Type` value. `Type` values can be stored in variables, fields and results, compared with `==` and `!=`, and cast to `*TypeInfo`. `cast(Type)` of a `*TypeInfo` gives the `Type` back. A comparison of two type names is a constant. Other operators are errors. A `#run` with a `Type` result gives a type: `Handle :: #run pickHandleType();`. A `$T: Type` parameter stays a compile-time type.

**`#caller_location`.** `#caller_location` has the built-in type `SourceCodeLocation`. As the default value of a parameter, it is evaluated at the call, so it gives the location of the call. In a `#force_inline` procedure, it gives the location of the outermost call that is not inlined. A call that an `#expand` macro makes gives the location of the macro call. A call in `Code` that the caller gives to the macro (a trailing block) is code of the caller, so it gives its own location, also when the macro gives the `Code` to another macro. Anywhere else, it gives the location of the directive.

```
SourceCodeLocation :: struct { FullyPathedFilename: string; LineNumber: s64; CharacterNumber: s64; }
```

**`compilerReport`.** `compilerReport(message: string, loc := #caller_location)` is a built-in `#compile_time` procedure. It adds a compile error with `message` at `loc` and stops the `#run` that called it. A `#compile_time` procedure that takes `loc := #caller_location` and gives it to `compilerReport` reports its errors at the user code.

**`#compiles(expr)`.** A constant `bool`: `true` when `expr` type checks without errors. The check is the same as an overload trial: no instances are made and no `#run` executes, but `#modify` blocks run. Errors in `expr` are not reported.

**Notes.** A note is `@name` or `@name(args)`. It goes after a declaration, a struct or union field, an enum member or a procedure type. Notes are not declared. Each argument is a constant expression, positional or `name = value`. An untyped constant gets its default type. `typeInfo` gives the notes of struct and union fields, enum members, and struct, union, enum and distinct declarations.

```
Note     :: struct { Name: string; Args: [] NoteArg; }
NoteArg  :: struct { Name: string; Value: Any; }   // name is empty for a positional argument
```

**Code as syntax trees.** `Code` values can be read, built and changed, not just pasted as strings.

| Tool | Purpose |
| --- | --- |
| `#code expr` / `#code { ... }` | Quasi-quote: produces a `Code` value |
| `#unquote(x)` | Inside `#code`: splice a `Code`, constant, `Type` or identifier |
| `#unquote(..list)` | Splice a list |
| `compilerGetNodes(code)` | Read the tree |
| `compilerGetCode(node)` | The `Code` of a node |
| `codeRewrite(code, visitor)` | Return a new `Code` with nodes replaced. `codeRewrite(code, data, visitor)` also passes `data` to the visitor |
| `makeIdent`, `makeLiteral`, `makeCall`, `makeProcedure`, `makeBlock` | Build nodes directly |
| `TypedCode` parameter | Typechecked in the caller's scope first, so nodes carry `.Type` |

Identifiers in a quasi-quote resolve where the `#code` is written, unless backticked to resolve at the insertion site (Jai macro hygiene).

**`Code` and `#insert` rules**

| Rule | Detail |
| --- | --- |
| Compile time only | `Code` is a built-in type. Its values exist only in `#compile_time` procedures, `#run` code, constants, `#insert` operands and the parameters of `#expand` macros. Any other use is an error at the use. A `#run` can give a `Code` result. `Code` inside a data result is an error |
| Constant | A `#code` without `#unquote` is a constant. A `#code` with `#unquote` is allowed only in compile-time code |
| `#insert` operand | A constant `string` or `Code`, usually `#run f()` |
| Position | In a procedure body the statements go into the current scope. At file scope the code can contain only what file scope allows. In an expression the code must be one expression |
| `#unquote(x)` | A `Code` or a `*CodeNode` splices its tree. An integer, float, `bool` or `string` value becomes a literal. A `Type` becomes the type. `#unquote(..list)` with a `[] Code` splices each element into a list of statements, arguments or enum members. In a declaration name or after `.`, the `Code` must be one identifier. `#unquote` outside `#code` is an error |
| Hygiene | A name without backtick in inserted `Code` resolves first among the declarations of the same insertion, then in the scope of its `#code`. A declaration without backtick is visible only to the code of the same insertion. A backticked name resolves, and a backticked declaration is declared, at the insertion site |
| Locals | A `#code` cannot use the local variables of the procedure or macro around it, or the implicit `it` and `itIndex` of a `for` around it or around the `#insert` (no closures). Use `#unquote` to splice their values, or a backticked name for a variable at the insertion site. The code of a macro argument can use the local variables at the call |
| Strings | `#insert "string"` has no hygiene: all names resolve at the insertion site |

```
makeChecked :: (body: TypedCode) -> Code #compile_time {
    return codeRewrite(body, (n: *CodeNode) -> *CodeNode #compile_time {
        if n.Kind != .Binary  return n;
        op := cast(*CodeBinaryOperator) n;
        if !isInteger(op.Type) || op.OperatorType != .Add  return n;
        return compilerGetNodes(#code addChecked(#unquote(op.Left), #unquote(op.Right), `loc));
    });
}
```

**Code nodes.** `compilerGetNodes(code)` gives the tree of a `Code` value as `CodeNode` structs of the `Compiler` module. There is one struct for each kind of syntax node, with the parts of that node. Cast a `*CodeNode` to the struct for its `Kind`.

```
CodeNodeKind :: enum u32 { Ident; Literal; Unary; Binary; Paren; Call; FieldValue; Spread; Index; Selector; Deref;
                           OrBranch; OrElse; ImplicitSelector; CompoundLiteral; Cast; Ifx; Switch; Procedure;
                           ProcedureType; StructType; EnumType; ArrayType; RelativePointerType; VariadicType;
                           Poly; Directive; Block; ExpressionStatement; Declaration; Assign; If; CaseClause;
                           For; Return; Defer; Branch; Using; PushContext; Backtick; Field; Note; TypeReference; }

CodeOperator :: enum u32 { None; Add; Subtract; Multiply; Divide; Modulo; BitAnd; BitOr; BitXor; ShiftLeft; ShiftRight;
                           Equal; NotEqual; Less; LessEqual; Greater; GreaterEqual; LogicalAnd; LogicalOr;
                           Negate; Not; BitNot; AddressOf; Autocast; Backtick; Range; RangeExclusive; RangeInclusive;
                           OrReturn; OrBreak; Assign; AddAssign; SubtractAssign; MultiplyAssign; DivideAssign;
                           ModuloAssign; BitAndAssign; BitOrAssign; BitXorAssign; ShiftLeftAssign; ShiftRightAssign; }
LiteralKind  :: enum u32 { Integer; Float; String; Bool; Null; }
BranchHint   :: enum u32 { None; Likely; Unlikely; }

CodeNode :: struct { Kind: CodeNodeKind; Location: SourceCodeLocation;
                     Type: Type; }                       // null except in TypedCode
CodeIdent               :: struct { using Base: CodeNode; Name: string; Backtick: bool; }
CodeLiteral             :: struct { using Base: CodeNode; LiteralKind: LiteralKind; Text: string; }  // Text: the source text
CodeUnaryOperator       :: struct { using Base: CodeNode; OperatorType: CodeOperator; Expression: *CodeNode; }
CodeBinaryOperator      :: struct { using Base: CodeNode; OperatorType: CodeOperator; Left: *CodeNode; Right: *CodeNode; }
CodeParen               :: struct { using Base: CodeNode; Expression: *CodeNode; }
CodeCall                :: struct { using Base: CodeNode; Procedure: *CodeNode; Arguments: [] *CodeNode;
                                    TrailingBlock: *CodeBlock; }
CodeFieldValue          :: struct { using Base: CodeNode; Name: *CodeNode; Value: *CodeNode; }    // name = value
CodeSpread              :: struct { using Base: CodeNode; Expression: *CodeNode; }                // ..x
CodeIndex               :: struct { using Base: CodeNode; Expression: *CodeNode; Index: *CodeNode; }
CodeSelector            :: struct { using Base: CodeNode; Expression: *CodeNode; Field: *CodeNode; }
CodeDeref               :: struct { using Base: CodeNode; Expression: *CodeNode; }                // p.*
CodeOrBranch            :: struct { using Base: CodeNode; OperatorType: CodeOperator; Expression: *CodeNode; }
CodeOrElse              :: struct { using Base: CodeNode; Expression: *CodeNode; Fallback: *CodeNode; }
CodeImplicitSelector    :: struct { using Base: CodeNode; Name: *CodeIdent; }                     // .NAME
CodeCompoundLiteral     :: struct { using Base: CodeNode; TypeExpression: *CodeNode; Elements: [] *CodeNode; IsArray: bool; }
CodeCast                :: struct { using Base: CodeNode; TypeExpression: *CodeNode; Expression: *CodeNode; }
CodeIfx                 :: struct { using Base: CodeNode; Condition: *CodeNode; Then: *CodeNode; Else: *CodeNode;
                                    IsStatic: bool; Hint: BranchHint; }
CodeSwitch              :: struct { using Base: CodeNode; Subject: *CodeNode; Cases: [] *CodeCaseClause; IsComplete: bool; }
CodeProcedure           :: struct { using Base: CodeNode; Header: *CodeProcedureType; Block: *CodeBlock; }
CodeProcedureType       :: struct { using Base: CodeNode; Parameters: [] *CodeField; Results: [] *CodeField;
                                    Directives: [] *CodeDirective; Notes: [] *CodeNote; }
CodeStructType          :: struct { using Base: CodeNode; IsUnion: bool; PolymorphicParameters: [] *CodeField;
                                    Directives: [] *CodeDirective; Members: [] *CodeNode; HasBody: bool; }
CodeEnumType            :: struct { using Base: CodeNode; IsFlags: bool; Backing: *CodeNode; Members: [] *CodeNode; }
CodeArrayType           :: struct { using Base: CodeNode; Count: *CodeNode; IsDynamic: bool; IsSimd: bool; Element: *CodeNode; }
CodeRelativePointerType :: struct { using Base: CodeNode; OffsetType: *CodeNode; Element: *CodeNode; }
CodeVariadicType        :: struct { using Base: CodeNode; Element: *CodeNode; }
CodePoly                :: struct { using Base: CodeNode; Name: *CodeIdent; }                     // $T
CodeDirective           :: struct { using Base: CodeNode; Name: string; Target: *CodeNode; Arguments: [] *CodeNode;
                                    Parameters: [] *CodeField; Operand: *CodeNode; Block: *CodeBlock;
                                    Result: *CodeNode; Flag: bool; }
CodeBlock               :: struct { using Base: CodeNode; Statements: [] *CodeNode; }
CodeExpressionStatement :: struct { using Base: CodeNode; Expression: *CodeNode; }
CodeDeclaration         :: struct { using Base: CodeNode; Names: [] *CodeNode; TypeExpression: *CodeNode;
                                    Values: [] *CodeNode; IsConstant: bool; Directives: [] *CodeDirective;
                                    Notes: [] *CodeNote; }
CodeAssign              :: struct { using Base: CodeNode; OperatorType: CodeOperator; Left: [] *CodeNode; Right: [] *CodeNode; }
CodeIf                  :: struct { using Base: CodeNode; Condition: *CodeNode; Then: *CodeNode; Else: *CodeNode;
                                    IsStatic: bool; Hint: BranchHint; }
CodeCaseClause          :: struct { using Base: CodeNode; Values: [] *CodeNode; Statements: [] *CodeNode; Hint: BranchHint; }
CodeFor                 :: struct { using Base: CodeNode; Names: [] *CodeIdent; ByPointer: bool; Reverse: bool;
                                    ReverseIf: *CodeNode; Iterator: *CodeNode; Body: *CodeNode; }
CodeReturn              :: struct { using Base: CodeNode; Results: [] *CodeNode; }
CodeDefer               :: struct { using Base: CodeNode; Statement: *CodeNode; IsErrdefer: bool; }
CodeBranch              :: struct { using Base: CodeNode; IsContinue: bool; }                     // break, continue
CodeUsing               :: struct { using Base: CodeNode; Statement: *CodeNode; }
CodePushContext         :: struct { using Base: CodeNode; Expression: *CodeNode; Block: *CodeBlock; }
CodeBacktick            :: struct { using Base: CodeNode; Statement: *CodeNode; }                 // `defer, `return
CodeField               :: struct { using Base: CodeNode; Name: *CodeIdent; IsPolymorphic: bool; IsUsing: bool;
                                    TypeExpression: *CodeNode; DefaultValue: *CodeNode; }
CodeNote                :: struct { using Base: CodeNode; Name: string; Arguments: [] *CodeNode; }
CodeTypeReference       :: struct { using Base: CodeNode; Referenced: Type; }                     // a spliced Type
```

A `for` range such as `0..<n` is a `CodeBinaryOperator` with `RangeExclusive` (`..=` is `RangeInclusive`, `..` is `Range`). A `switch` is a `CodeIf` with a `CodeSwitch` condition.

| Procedure (all `#compile_time`, `Compiler` module) | Purpose |
| --- | --- |
| `compilerGetNodes(code: Code) -> *CodeNode` | The tree of `code`. Its memory belongs to the `#run`. A `Code` of a block gives a `CodeBlock` |
| `compilerGetCode(node: *CodeNode) -> Code` | The `Code` of a node and its children |
| `codeNodeChildren(node: *CodeNode) -> [] **CodeNode` | The addresses of the child pointers of a node: its node fields (also the null ones), then the elements of its lists. `codeRewrite` uses it |
| `codeRewrite(code: Code, visitor: (*CodeNode) -> *CodeNode) -> Code` | Calls `visitor` for each node, children first, and gives the `Code` of the result. When the visitor returns its argument, the node stays |
| `codeRewrite(code: Code, data: *$T, visitor: (*CodeNode, *T) -> *CodeNode) -> Code` | The same; the visitor also gets `data` |
| `makeIdent(name: string) -> Code` | A name. It resolves at the insertion site, as a backticked name |
| `makeLiteral(value) -> Code` | A literal of an integer, float, `bool` or `string` value |
| `makeCall(procedure: Code, arguments: [] Code) -> Code` | A call |
| `makeBlock(statements: [] Code) -> Code` | A block. An expression becomes an expression statement. At file scope, an `#insert` of it puts the statements at the insertion |
| `makeProcedure(parameters: [] Code, results: [] Code, body: Code) -> Code` | A procedure literal. Each parameter is a declaration `name: T` or `name := value`; each result is a type |
| `makeProcedure(signature: string, body: Code) -> Code` | A procedure literal with the header `signature`, such as `SignatureText` of an interface procedure. The text is parsed where the code is inserted, so its names resolve there |

- A visitor makes new nodes with `#code` or a `make` procedure and `compilerGetNodes`, or changes the nodes it gets. A changed node and its parents become new code. A node that is not changed keeps its hygiene: its names resolve as in the `Code` it came from.
- A null node, a node that `compilerGetNodes` did not make in this `#run`, and a node of the wrong kind in a part (a statement where an expression must be) are errors at the call.

**`TypedCode`.** `TypedCode` is a built-in type with the same rules as `Code`. It converts implicitly to `Code`. A `TypedCode` parameter of an `#expand` macro is type checked in the caller's scope at the call, before the macro expands. Errors in it are errors at the call. No `#run` executes and no instances are made in this check. Each node that has a value has its type in `Type`, also in the bodies of the procedures that the code declares. An `#insert` of the code, changed or not, checks it again where it is inserted.

**Interfaces in metaprogramming**

- `typeInfo(#interface "Gfx")` gives a `*TypeInfoInterface`: parameters, procs (with kind: required, default, optional, compile-time, and notes), constants, types and the impls found by file name. The list comes from the interface file: proc signatures and constant texts are source text, and the declarations inside a top-level `#if` are listed with `IsConditional`. The notes of the procs and which constants are required (a value that is a type) come from the first instance, so the interface must be imported with an impl.
- `typeInfo(instance)` gives a `*TypeInfoInterfaceInstance`. It adds what the import and the bound impl decided: impl name, arguments and the values of the required constants.

```
InterfaceProcedureKind     :: enum u32 { Required; Default; Optional; CompileTime; }
TypeInfoInterfaceParameter :: struct { Name: string; Type: *TypeInfo;          // null for an instance parameter
                                       InterfaceName: string; }                // the interface of an instance parameter
TypeInfoInterfaceProcedure :: struct { Name: string; Kind: InterfaceProcedureKind;
                                       SignatureText: string;                  // parsed again where it is inserted, so it names
                                       ParameterNames: [] string;              // the types of the scope there (a wrapper impl)
                                       Notes: [] Note; IsConditional: bool; }  // IsConditional: inside a top-level #if
TypeInfoInterfaceConstant  :: struct { Name: string; IsRequired: bool; Text: string;  // the text after '::'
                                       IsConditional: bool; }
TypeInfoInterfaceType      :: struct { Name: string; IsOpaque: bool; IsConditional: bool; }
TypeInfoInterface          :: struct { Name: string; Parameters: [] TypeInfoInterfaceParameter;
                                       Procedures: [] TypeInfoInterfaceProcedure; Constants: [] TypeInfoInterfaceConstant;
                                       Types: [] TypeInfoInterfaceType; Implementations: [] string; }
TypeInfoInterfaceArgument  :: struct { Name: string; Value: string; }    // printed value; an instance gives 'Interface.Impl'
TypeInfoInterfaceValue     :: struct { Name: string; Value: Any; }
TypeInfoInterfaceInstance  :: struct { Interface: *TypeInfoInterface; ImplName: string;
                                       Arguments: [] TypeInfoInterfaceArgument;      // interface and impl parameters
                                       Constants: [] TypeInfoInterfaceValue; }       // the required constants
```

These are built-in types. They are not `TypeInfo` values: an interface and an instance are not types.
- `#compile_time` interface procs let each impl bring its own toolchain, such as shader compilers.
- Generated wrapper impls (`Trace.sm`) are built from interface type info.

**Generated interfaces.** An `.smi` may use `#insert`, limited to declarations. Generation runs before any impl is checked, and `seam expand file.smi` prints the expanded interface. Example: one spec struct produces the interface, a call-ID enum and the network impl.

```
// Spec.sm
APISpec :: struct {
    Spawn:   (kind: EntityKind, pos: Vector3) -> EntityID;
    GetPos:  (id: EntityID) -> Vector3             @cached(frames = 1);
    SetPos:  (id: EntityID, pos: Vector3)          @unreliable;
}

// GameAPI.smi
#interface GameAPI(Net: #interface "Net");
#load "Spec.sm";
#insert #run interfaceFromSpec(APISpec);
#insert #run callIDEnum(APISpec);
```

**Build metaprogram.** `Build.sm` configures workspaces and runs the compiler's message loop, as in Jai. It is a normal program: its `#run` code calls the procedures of the `Compiler` module. Uses: build policies (no `Null` renderer in release), a summary of bound impls, collecting `@test` procs and rewriting procs marked `@hot`.

- **Workspaces.** A workspace is one compilation with its own build options, modules and output. The file given to `seam build` or `seam run` is the default workspace. `compilerCreateWorkspace(name)` makes a new workspace with a copy of the options of the default workspace. `addBuildFile(path, w)` and `addBuildString(text, w)` add source to the root module of `w`. Each file and each string gets its own file scope. A relative path starts at the directory of the file of the default workspace.
- **Paths.** The build directory is the directory of the file of the default workspace. A relative path of `addBuildFile`, `compilerReadFile`, `compilerListFiles`, `#export_instance ... header = "..."` and `OutputPath` and `ImportPath` of `BuildOptions` starts there. `getBuildOptions` gives absolute paths. `-o` and `-module-path` of the command line start at the current directory; `compilerWorkingDirectory()` gives it as an absolute path.
- **Modules of a workspace.** The default workspace looks for modules in `modules/` next to its file. A created workspace looks in `modules/` next to its first `addBuildFile` file, or next to the build file when it has no file. Other module folders go into `ImportPath`.
- **Command line.** `seam build Build.sm - renderer=Null trace`: the arguments after a lone `-` are `CompileTimeCommandLine` in the build options of every workspace.
- **Output.** The default workspace writes its output, as any program, unless its `#run` calls `setBuildOptionsDc(.{DoOutput = false})`. A created workspace writes the output that its `OutputType` gives. `setBuildOptions` after the workspace started to compile is an error.
- **Message loop.** `compilerBeginIntercept(w)` sends the messages of `w` to the metaprogram. `compilerWaitForMessage()` gives the next message. An intercepted workspace compiles only inside `compilerWaitForMessage`, so the metaprogram and the workspace never run at the same time. A message and the data it points to are valid until the next wait. `compilerEndIntercept(w)` stops the messages.
- **Order.** A workspace that is not intercepted, or that is not complete when the default workspace is checked, compiles after the default workspace is checked.
- **`.Typechecked`.** Sent for the top-level declarations of all modules of the workspace, after each is checked. A procedure is sent when its header is checked. `Type` is the declared type for a type declaration, and the type of the value for the other kinds. A polymorphic procedure is sent when its header is checked, with `Polymorphic` true, `Type` null and in `InstanceParameters` the interface names of its instance parameters (`$G: X`) in order. The instances of a polymorphic procedure are not sent.
- **`.Phase`.** `TypecheckedAllWeCan` is sent each time the workspace has no work that can continue and has made progress since the last one. Code added before the next wait can declare the names that the workspace waits for. When no code is added, each name that is still missing is an error. `PreWriteExecutable` and `PostWriteExecutable` come before and after the output is written, with its file name.
- **`.Complete`.** The last message of a workspace. `Failed` is true when the workspace has errors.
- **`Type` values.** A primitive type gives the same `Type` as `typeInfo(T)` in the metaprogram. The other types of a workspace get their own `TypeInfo` in the interpreter of the metaprogram, so they are not equal to a type of the metaprogram.
- **Errors.** An unknown workspace, source added to a workspace that is complete, and a wait without an intercepted workspace that is not complete are compile errors at the call.
- **`#compiler`.** The procedures of the `Compiler` module that the compiler implements have no body and end with `#compile_time #compiler`. `#compiler` is allowed only in the `Compiler` module. A `#compiler` procedure cannot be a procedure value.

```
// Compiler module (types)
Workspace                 :: #type,distinct s64;
CURRENT_WORKSPACE         :: cast(Workspace) 0;
BuildOutputType           :: enum u32 { Executable; DynamicLibrary; StaticLibrary; NoOutput; }
OptimizationLevel         :: enum u32 { Debug; Optimized; }
BuildOptions              :: struct { OutputType: BuildOutputType; OutputExecutableName: string;  // no extension
                                      OutputPath: string; Optimization: OptimizationLevel;
                                      ImportPath: [] string; CompileTimeCommandLine: [] string; }
BuildOptionsDuringCompile :: struct { DoOutput := true; }

MessageKind               :: enum u32 { Typechecked; Phase; Complete; InterfaceInstance; }
Message                   :: struct { Kind: MessageKind; Workspace: Workspace; }
DeclarationKind           :: enum u32 { Procedure; Type; Constant; Variable; }
TypecheckedDeclaration    :: struct { Name: string; Kind: DeclarationKind; Polymorphic: bool; Type: Type;
                                      Location: SourceCodeLocation; Notes: [] Note;
                                      InstanceParameters: [] string; Code: Code; }  // interface names of '$G: X' parameters, and syntax tree
MessageTypechecked        :: struct { using Base: Message; Declarations: [] TypecheckedDeclaration; }
CompilePhase              :: enum u32 { TypecheckedAllWeCan; PreWriteExecutable; PostWriteExecutable; }
MessagePhase              :: struct { using Base: Message; Phase: CompilePhase; ExecutableName: string; }
MessageComplete           :: struct { using Base: Message; Failed: bool; }
InterfaceArgument         :: struct { Name: string; Value: string; }   // the value as text; an instance gives 'Interface.Impl'
MessageInterfaceInstance  :: struct { using Base: Message; InterfaceName: string; ImplName: string;
                                      Arguments: [] InterfaceArgument;  // interface parameters, then impl parameters
                                      Location: SourceCodeLocation; }   // the import
```

| Procedure | Purpose |
| --- | --- |
| `compilerCreateWorkspace(name := "") -> Workspace` | New workspace |
| `getCurrentWorkspace() -> Workspace` | The workspace of the running `#run` |
| `getBuildOptions(w := CURRENT_WORKSPACE) -> BuildOptions` | Options of `w`; `CURRENT_WORKSPACE` is the workspace of the running `#run` |
| `setBuildOptions(opts, w)` | Options of a created workspace, before it compiles |
| `setBuildOptionsDc(opts: BuildOptionsDuringCompile)` | Options of the current workspace |
| `setOptimization(opts: *BuildOptions, level)` | Sets `opts.Optimization` |
| `addBuildFile(path, w)`, `addBuildString(text, w)` | Add source to `w` |
| `compilerBeginIntercept(w)`, `compilerEndIntercept(w)` | Start and stop the messages of `w` |
| `compilerWaitForMessage() -> *Message` | The next message |
| `hasNote(notes: [] Note, name) -> bool` | True when a note has the name |
| `compilerWorkingDirectory() -> string` | The absolute path of the current directory of the compiler |
| `checkAllImplementations(w)` | Typechecks every impl of the interfaces that `w` imports |
| `implementationsOf(inst: *MessageInterfaceInstance) -> [] string` | The impls of the interface of `inst` that can be bound with its arguments on this host |

- **`.InterfaceInstance`.** Sent once per interface instance, when the import makes it, before the `.Typechecked` messages of its declarations. Two imports with the same arguments are one instance and give one message; a `#distinct` import gives its own. `ImplName` holds the impl name.
- **`checkAllImplementations(w)`.** Typechecks every impl of the interfaces that `w` imports, also the impls that it does not import, so that CI finds impls that no longer compile. After `w` is checked, each impl of the interface folder is checked once for each instance with other arguments: with the interface arguments of the instance and the default values of its own parameters. An impl with a parameter without a default value (a wrapper such as `Trace(inner: Gfx)`) is not checked. An impl whose `#where` is false is not checked and gives no error: it does not build on this host. The errors are errors of `w`; an error in the interface file that only an impl causes has a note at that impl. These impls give no messages and no code. Call it before `w` compiles (as `setBuildOptions`) or from code that `w` runs.
- **`implementationsOf(inst)`.** The sorted names of the impls of the interface folder of `inst` whose `#where` is true with the interface arguments of `inst` and the default values of the impl parameters, as for `checkAllImplementations`. An impl with a parameter without a default value is not in the list. The bound impl of `inst` is in the list when its `#where` is true. The workspace of `inst` compiles during the call to find the `#where` results; the messages that it makes come at the next waits. The impls that the call checks give no messages and no code, and their errors are not errors of the workspace, except errors in a `#where` and in the `#implements` line. `inst` must be the `.InterfaceInstance` message that the last `compilerWaitForMessage` returned. Another argument is an error at the call.

`TypecheckedDeclaration.Code` holds the `Code` of each top-level declaration.

**Conformance tests per interface.** A test is a procedure with the note `@test` that returns `bool` or `void`. A conformance test has one instance parameter: it is written once against a generic instance and runs for each impl. The compiler has no test command. The standard module `Testing` is a metaprogram for the build file and provides runtime expectation helpers (`expect`, `expectEq`, `expectNe`, `expectLt`, `expectLe`, `expectGt`, `expectGe`, `expectFail`): it collects the tests from the `.Typechecked` messages, and the build file gives it the instances to test, usually one per name from `implementationsOf`. At the first `TypecheckedAllWeCan`, `Testing` adds `runAllTests :: () -> s64` to the workspace. It calls each test without an instance parameter once and each conformance test once for each instance of its interface, prints `test name(Impl)... ok` or `FAIL` (followed by any recorded expectation failures with file and line), and returns the count of failed tests. When an impl has more than one instance of the interface, the parentheses hold the import arguments instead (`test pushPop(impl = "Memory", CAPACITY = 16)... ok`). A parameter that is not the instance parameter needs a default value or must be variadic; else `Testing` reports a compile error at the test. A test must be in the files and strings of the workspace. This complements `checkAllImplementations` by checking that impls behave the same, not only that they compile.

```
// gfx_tests.sm
roundtrip :: ($G: #interface "Gfx") -> bool @test {
    device, ok := G.createDevice(null);
    if !ok  return false;
    defer G.destroyDevice(device);
    buf := G.createBuffer(device, 16, .Vertex);
    defer G.destroyBuffer(device, buf);
    return G.bufferSize(buf) == 16;
}

// Build.sm, in the message loop
case .InterfaceInstance;
    inst := cast(*MessageInterfaceInstance) msg;
    if inst.InterfaceName == "Gfx"
        for implementationsOf(inst)
            testingAddInstance(*tests, w, "Gfx", it, tprint("#import \"Gfx\"(impl = \"%\", P = Plat)", it));
```

| Procedure of `Testing` | Purpose |
| --- | --- |
| `testingAddInstance(t: *Testing, w, interfaceName, implName, importText)` | Adds the import `importText` to `w` under a new name; conformance tests of `interfaceName` run with it. The same `importText` again does nothing |
| `testingHandleMessage(t: *Testing, w, msg: *Message)` | Collects `@test` procedures of `w`; adds `runAllTests` at the first `TypecheckedAllWeCan` |

**Library features via `#insert` and `TypedCode`.** Struct-of-arrays (`SOA`) is a standard library generator built with `#insert` and reflection, not a built-in language feature. A shader module reads `TypedCode` and `TypeInfo` at compile time to emit SPIR-V, HLSL/DXIL, MSL and GLSL from Seam procedures and structs.

**Shaders in Seam.** The `Shader` module has the macro `shaderModule`, whose block declares the structs and procedures of the shaders. It gives a `ShaderModule`, which is plain data, and `emitSPIRV`, `emitHLSL`, `emitMSL` and `emitGLSL` write one entry procedure of it. `ShaderDXC` runs `dxc` on the HLSL to make DXIL. An impl of a graphics interface calls the emitter of its API in `compileShader`.

```
lit :: () -> ShaderModule #compile_time {
    return shaderModule {
        VertexIn  :: struct { Position: Vec3 @location(0); }
        VertexOut :: struct { Position: Vec4 @builtin(Builtin.Position); }
        Resources :: struct { Camera: Camera @uniform @binding(0); }   // Camera is a struct of the program

        vertexMain :: (input: VertexIn, res: Resources) -> VertexOut @vertex {
            return .{ res.Camera.ViewProjection * vec4(input.Position, 1) };
        }
    };
}
LIT_VERTEX :: #run emitSPIRV(lit(), "vertexMain").Words;
```

- Shader code uses the vectors, matrices and procedures of `Math`. The program and its shaders share structs and constants.
- Recursion, allocation, pointers, `context` and calls of other host procedures are errors at the shader code.
- A struct of `@uniform` must have the `std140` layout on the host, and one of `@storage` or `@pushConstant` the `std430` layout. A difference is an error with the padding that is missing.
- Integers and floats have 32 bits. `shaderModule(.Int64)` and `shaderModule(.Float64)` allow the 64-bit types.

### Compile-time tooling

| Tool | Behavior |
| --- | --- |
| `seam build -trace-run` | For each `#run`: its location, why it ran (constant, `#assert`, global initializer, `#insert`, `#modify`, build metaprogram), its inputs and its untracked `#foreign` calls |
| `seam build -profile-run` | Time and peak memory of each compile-time block |
| `seam expand <file>` | Prints a human-readable diagnostic view of the program after `#insert`, macros, generated interfaces and `#forward` (not guaranteed to be re-parseable Seam). An `or_break` that a `break = code` of an `#insert` replaces has the code in a comment. A macro call that is a value, or whose expansion has a `return`, a backtick statement or a `#caller_scope` parameter, stays a call with the expansion in a comment |
| `seam explain-call <file> <name>` | For each call of `name`: the candidates, the inferred polymorph parameters, the result and message of each `#modify`, why a candidate was rejected and why the winner was selected |

```
seam explain-call src/main.sm lerp

main.sm:12:10  lerp(1, 2, 0.5)
  lerp :: (a: $T, b: T, t: float)          T = s64
      #modify: false, "lerp: s64 has no * float / + operators"
      rejected by #modify
  lerp :: (a: s64, b: s64, t: float)       selected: the only candidate that matches
```

**Determinism.** The same sources and the same declared inputs give the same result.

- The declared inputs are `CompileTimeCommandLine` and the results of the `Compiler` procedures `compilerReadFile`, `compilerListFiles` and `compilerGetEnv`. The build records them.
- `#foreign` calls in `#run` stay allowed. They are untracked: the trace shows them, and the result of a `#run` that makes one is not cached.

**Errors in generated code.** The error shows the location in the generated code and the chain of `#insert` and macro invocations that made it.

## Macros

Macros are Jai macros: `#expand` procs are inlined at the call site and are hygienic. A backtick (`` `name ``) reaches into the caller's scope on purpose: to declare variables there, `defer` until the caller's scope ends, or `return` from the caller.

```
profileScope :: (name := "", loc := #caller_location) #expand {
    __start := getTime();
    `defer recordZone(ifx name else #procedure_name(-1), getTime() - __start, loc);
}

readOrReturn :: (path: string) #expand {
    `data, `err := Files.readEntireFile(path);   // Files :: #import "FileSystem"(impl = "OS");
    if `err != .None { logError("couldn't read %: %", path, `err); `return; }
}
```

**Macro rules**

| Rule | Detail |
| --- | --- |
| Expansion | Each call of an `#expand` procedure puts a copy of its body at the call. The copy is type checked there, so polymorphic and instance parameters are bound for each call |
| Parameters | A parameter that is not `Code` or `TypedCode` is evaluated once, in order, at the call, as for a procedure. A `Code` parameter gets the argument as code, not evaluated: its names resolve at the call. In the body it is a constant, so `#insert body` and `#run f(body)` can use it |
| Hygiene | A name without backtick in the body resolves in the scope of the macro declaration. A declaration without backtick is local to the expansion. The same is true for the operators and the `forExpansion` that code in the body uses: they come from the scope of the macro declaration and from the modules of the operand types, not from the scope of the caller. A bare `#import` in the body is visible only in the body |
| Backtick | `` `name `` resolves in the caller's scope. `` `name := v `` declares `name` in the caller's scope. A backtick outside an `#expand` body is an error. This includes a backtick statement in a `Code` block that is written in a procedure |
| Results | A macro with results is an expression. `return x` leaves the macro with the value `x` |
| `` `return `` | Returns from the caller, with the result types of the caller. When the caller is a macro, it leaves that macro. The deferred statements of the macro and of the caller run |
| `` `defer `` | Runs when the caller's scope ends, not when the macro ends. It must be a statement of the macro body, not inside a block or a branch. It runs only when the macro reached it: not after a `return` of the macro before it, and not when the macro call is in an operand that did not run, as in `c && m()`, `ifx c then m() else x` or `f() or_else m()` |
| `errdefer` | Without backtick it belongs to the macro: the last result of the macro decides (`false`, or a value that is not zero). For a return that also leaves the caller, as `` `return `` or a `return` in a `Code` block, the results of that return decide. The last result of the macro must be a `bool` or an error type; for a macro without results this applies to the code that has the call |
| Nesting | A macro can call macros. More than 64 nested expansions is an error at the call, with the chain of calls |
| Restrictions | An `#expand` procedure is not a procedure value. It cannot have `#c_call`, `#foreign`, `#export` or `#compile_time` |
| Errors | An error in an expansion points at the macro code, with a note at the call |

**Caller scope (`#caller_scope`).** A macro parameter of type `#caller_scope` exposes a caller's lexical scope through member access (`c.name`), alongside backtick escapes. When the call omits an argument for a `#caller_scope` parameter, the compiler binds it to the immediate caller's scope at the call site. A macro can also forward its own `#caller_scope` parameter as an argument to another `#expand` macro.

```
outer :: (c1: #caller_scope) #expand {
    local := 100;
    nested(c1);
}

nested :: (c1: #caller_scope, c2: #caller_scope) #expand {
    c1.value += 1;        // updates `value` in `main` (forwarded from `outer`)
    c2.local += 1;        // updates `local` in `outer` (implicit immediate caller)
}

main :: () {
    value := 10;
    outer();              // updates `value` in `main` to 11
}
```

- `c.name` resolves `name` directly in the scope bound to `c`, for reading, assigning or taking its address (`*c.value`). There is no implicit chaining across outer macros: each `#caller_scope` parameter looks up only in its own bound scope (for a macro caller, the scopes of its expansion and its declaration scope; for a normal procedure caller, its full lexical scope, file scope included). For a call in a `Code` block, `c.name` resolves as `name` written in the block.
- An `#expand` macro can declare any number of `#caller_scope` parameters. Passing a `#caller_scope` parameter to another `#expand` macro binds the callee's parameter to that same scope; omitting an argument binds the callee's parameter to the immediate caller's scope.
- `#caller_scope` is allowed only as the type of a parameter on an `#expand` macro, and cannot have a default value. It is compile-time only: `c` can only be used as `c.name` or passed to a `#caller_scope` parameter, and cannot be stored in a variable or used with `sizeOf`.

**Custom iteration.** A `forExpansion` macro makes any type iterable, including `*` (by pointer), `<` (reverse) and custom statements such as `remove`:

```
forExpansion :: (set: *SparseSet($T), body: Code, flags: ForFlags) #expand {
    for i: 0..<set.Dense.Count {
        `it       := *set.Dense[i];
        `itIndex  := set.Entities[i];
        #insert(remove = { removeAt(set, i); }) body;
    }
}
```

A `for` statement looks up `forExpansion` in the scope of the loop. It also looks in the exported declarations of the module that declares the type of the loop value (after one `*`), so `for part: Strings.split(s, ",")` works with a named import. The overloads from both places form one set; a procedure found in both places counts once. A `#scope_file` `forExpansion` is found only by the scope lookup.

**Trailing blocks.** If a macro's last parameter is `body: Code` or `body: TypedCode`, it can be called with a block after the parentheses. Parentheses can be dropped when there are no other arguments. This is the syntax for allocator blocks and similar scoped constructs. A `(` or `[` on a line after the `}` starts the next statement.

```
withAllocator(arenaAllocator(arena)) {
    names := newArray(64, string);    // allocated in the arena
}

unroll { for i: 0..<4  r += a[i] * b[i]; }

checkedMath {
    for items  sum += it.Price * it.Count;
}
```

**Macros and interfaces.** A macro can take an instance parameter:

```
frameScope :: ($G: GfxI, device: *G.Device) #expand {
    `frame := G.beginFrame(device);
    `defer G.endFrame(device, `frame);
}
```

## C interop

C interop follows Jai: libraries are declared with `#library` / `#system_library`, functions with `#foreign`. Plain structs use the C layout by default. Seam adds header-driven bindings and ways to connect C to interfaces.

```
STB_IMAGE :: #library "vendor/stb_image";
LIBC      :: #system_library "libc";

stbi_load :: (filename: *u8, x: *s32, y: *s32, ch: *s32, desired: s32) -> *u8 #foreign STB_IMAGE;
cMalloc   :: (size: u64) -> *void #foreign LIBC "malloc";          // renamed symbol
printf    :: (fmt: *u8, args: ..) -> s32 #foreign LIBC #c_variadic;
```

| Feature | Purpose |
| --- | --- |
| `#c_variadic` | C varargs, distinct from Seam's `..Any` |
| `#c_call` | C calling convention; no implicit `context` |
| `push_context ctx { ... }` | Restore a Seam context inside a C callback |
| `#c_layout` | Struct must match C; checked against the header when bindings are generated |
| `#bits N` | Bitfields, for C interop only |
| `tempCString(s)` | Seam strings are `{Data, Count}`, not NUL-terminated |
| `#export "name"` | Export a proc with C ABI |
| `writeCHeader(path, procs)` | Generate a header for exported procs |

**Rules**

- `#foreign` implies `#c_call`. `#export` without `#c_call` is an error, because a C caller cannot pass a `Context`.
- A `#foreign` proc has no body. `#foreign` and `#export` procs have no polymorphic parameters and at most one result.
- `#foreign lib` uses the declared name as the C symbol; `#foreign lib "symbol"` renames it. Two `#foreign` declarations of one C symbol in one module must have identical types. Two modules (also the modules of the prelude) can declare the symbol with different types, and each caller uses the type of its own declaration. When C passes a parameter or the result of the two types in different ways, one declaration is wrong, and the compiler gives the warning `foreign_mismatch`. A declaration without a result ignores a result in registers and gets no warning. A program cannot define a symbol with `#export` that a module or the prelude declares with `#foreign`.
- `args: ..` (no type) is allowed only as the last parameter of a `#foreign #c_variadic` proc. Extra arguments get the C default promotions: `f32` to `f64`; integers and enums smaller than 32 bits to `s32`; untyped integer constants to `s32` when they fit, else `s64`; untyped floats to `f64`. Pointers, enums (as their backing type) and `#c_call` proc values are allowed. `bool` (use `cast(s32)`), strings, slices, structs and `Any` are errors.
- `#library "path"` is relative to the declaring file, then to each `-library-path <dir>` of the compiler command. Windows links `path.lib`; Linux links `path.a`, else `path.so`. A missing file is a compile error at the directive.
- `#system_library "X"`: Linux links `-l` with `X` without a `lib` prefix; Windows links `X.lib`. `libc` and `libm` are the C runtime on Windows.
- On Windows, an executable or a DLL that has a `#library` or names `libc` or `libm` links the C runtime. Other programs link without it and import only system DLLs: `kernel32`, `ntdll` (`memcpy`, `memmove`, `memset`, `memcmp`, `__chkstk`) and, for `fma` on CPUs without FMA instructions, `ucrtbase`. The Seam runtime then gives the entry `mainCRTStartup`, the TLS directory, `_fltused` and `floor`, `ceil`, `trunc` and `round`. A static library always expects the C runtime.
- `#c_layout` does not change the layout (plain structs already use the C layout). It allows `#bits N` fields. A `#c_layout` struct cannot have size 0 or contain a zero-size struct. On a union it has no effect and gives a warning (a union already has the C layout). The check against a header comes with `cBindings`.
- `#bits N` is allowed only in `#c_layout` structs, only on integer fields, with `1 <= N <=` the bit width of the field type. Bitfields use the layout of the C compiler of the target: MSVC rules on Windows, System V rules on Linux. In a `#pack` struct, System V puts the bits after the previous field without padding, as `#pragma pack` of GCC and Clang does; a `#run` cannot pass such a struct to C by value. A bitfield has no address and no `offsetOf`. The directive comes after the type and before a default value: `mask: u32 #bits 8 = 0xFF;`.
- The interpreter calls `#foreign` procs through `libffi`. It loads the symbol from a dynamic library: first the declared library (`path.dll` on Windows, `path.so` on Linux), then the system library (`X.dll`, `libX.so`), then the C runtime. A library that has only a static file is an error at the call. A Seam procedure value given to C in `#run` is an error.
- C calls and `#c_call` procs follow the C calling convention and the struct passing rules of the target (Windows x64 or System V). A `#c_call`, `#foreign`, `#export` or `#export_instance` procedure cannot pass or return a zero-size struct by value (C does not allow zero-size structs).
- A `#simd` value is a vector of the C compiler (`__m128`, `vector_size`). System V: a vector of 16 bytes, also as the only field of a struct, is in one vector register, one of 32 bytes only with AVX (else a parameter is in memory); a vector of 8 bytes is in a vector register, a smaller one in an integer register. Windows x64: a parameter larger than 8 bytes is by reference, a result is in vector registers.
- A `#c_call` proc with more than one result returns them as one C struct of the results, in order, with C alignment. The C rules of the target pass that struct. `#foreign` and `#export` procs have at most one result, so only Seam code calls such a proc.
- `seam build` writes an executable. `-build-mode dll` writes a shared library (`.dll` on Windows, `.so` on Linux, `.dylib` on macOS) and `-build-mode lib` writes a static library (`.lib` on Windows, `.a` elsewhere). A library needs no `main` and exports only the `#export` procs. A static library holds the program and the Seam runtime, but not the libraries of `#library` and `#system_library`: the C program links them.

**Generated bindings.** The `CBindings` standard module parses C headers into a mutable declaration IR (`parse -> transform -> emit`). Build metaprograms (`Build.sm`) decide when to generate bindings, in the same way they drive `Testing` (for example `seam build Build.sm - bindings` or when generated files are missing). Inline `#insert #run` is also supported:

```
#insert #run CBindings.cBindings("vendor/miniaudio.h", .{
    Library = "miniaudio", Include = .["ma_*", "MA_*"],
});
```

A pure Seam C11 preprocessor and parser is the default so `#insert #run` needs no external tool and stays cacheable. In `Build.sm`, `generateBindings` can set `PreprocessWithClang = true` for headers that pull in large OS SDK headers, and can run the target C compiler as a layout oracle (`VerifyLayouts = true`) to emit exact `#assert sizeOf(...)`, `#assert alignOf(...)` and `#assert offsetOf(...)` checks. Multi-platform libraries emit one file per target OS and one dispatcher file that loads them with `#if OS`.

A declaration in the output always has the layout and the value of C. `CBindings` computes the C layout of the target (`#pragma pack`, alignment attributes, bitfields) and compares it with the layout of the Seam struct. When they are different, the type is an opaque `struct {}`, and so is each type that contains it by value. A procedure that has such a type by value is not in the output. A procedure with a calling convention that is not the one of the target (`__vectorcall`, `sysv_abi` on Windows) is also not in the output, and a pointer to such a procedure is `*void`. A macro or an enum member whose value is not an integer, a floating-point literal or a string literal is also not in the output. Each case gives a message, also as a comment in the output. A flexible array member is `[0] T`. When two C names give the same Seam name, one gets a `_` suffix: `typedef struct Foo *Foo;` gives `Foo_ :: struct {}` and `Foo :: *Foo_`.

**C and interfaces**

1. **Foreign impls.** An impl may satisfy interface procs directly with foreign symbols, with signatures still checked against the `.smi`:

   ```
   #implements Audio, "fmod";
   play :: (sound: *Sound, volume: f32) #foreign FMOD "fmod_shim_play";
   ```
2. **Exporting an instance.** `#export_instance Gfx, prefix = "gfx_", header = "out/gfx.h";` generates C entry points and a header. A relative `header` path starts at the build directory (see "Build metaprogram"). Each generated entry point has `#c_call`, creates a default `Context` on entry, and calls the underlying Seam procedure. Parameters of type `Allocator` whose default is `context.Allocator` are omitted from the C entry point and receive the default context allocator, so resource interfaces work with `#export_instance` and `#plugin`. Opaque types become incomplete C types. The header declares each struct before the first definition, so that types can point to each other. A parameter or result that is an array by value is a compile error, because C has none. Polymorphic and `#compile_time` procedures are skipped. Required constants are exported as read-only globals `<prefix><NAME>`. The header declares them with `SEAM_IMPORT`, which is `__declspec(dllimport)` on Windows; a program that links the static library defines `SEAM_STATIC`. The header keeps the layout of `#pack` and `#align` structs and checks their size. A C symbol that another `#export_instance` or an `#export` defines is a compile error. C types, opaque pointers, `string` and `[] T` (as `{ Data, Count }` structs) are supported; multi-return procedures, `Any`, and non-`#c_call` procedure parameters are compile errors.
3. **Plugin impls.** `#import "Gfx"(impl = #plugin "gfx_*.dll", prefix = "gfx_")` binds an interface to a C shared library loaded at runtime that exports the symbols from (2). Opaque types are pointer-only, so the program does not need the sizes of a plugin. A plugin auto-loads the first library matching the pattern on first use, and also provides `loadPlugin(path: string) -> bool` and `unloadPlugin()` on the instance. Required constants are read at runtime from the exported globals (not compile-time constants). `#optional` procedures resolve to nullable function pointers; `#exists(Gfx.opt)` is a runtime `bool` on a plugin instance. `#add_context` is disallowed in `#plugin` impls (both in impls exported by `#export_instance` and impls marked `#implements Iface, "Name" #plugin;`).

## Design review: points to tighten

A review of the draft named five areas that need more precision. Each entry below gives the concern, a response, and a proposal to accept or reject.

### A. Ownership of structs (Accepted)

**Concern:** a struct that owns a resource copies bit for bit, and two copies then share one handle.

**Response:** I disagree with making structs non-copyable by default. Seam is Jai-shaped: structs are plain data, and there are no move semantics or destructors. A default copy ban would require move semantics for every return by value, which is an ownership system through the back door.

**Rule (accepted):** a struct marked `#no_copy` cannot be copied implicitly. Moving it requires `move(x)`, and the source is left zeroed. Passing it by pointer is unrestricted. Interface resources are opaque, so user code holds only pointers to them.

### B. `#creates` / `#destroys` (Removed)

Removed together with dynamic interfaces (2026-12-16).

### C. Optional procedures under dynamic binding (Removed)

Removed together with dynamic interfaces (2026-12-16).

### D. `#forward` (Accepted)

**Concern:** forwarding must be simple and precise, not magic.

**Response:** agreed. `#forward` is defined purely at the declaration level.

**Rule (accepted):** `#forward inner;` generates, for each interface member the wrapper does not declare itself:

| Member | Generated |
| --- | --- |
| Constant | `NAME :: inner.NAME;` |
| Opaque type | An alias of `inner`'s type |
| Shared type that depends on the instance | The type of `inner`, when each interface parameter and member that the type names is the same in both instances: a parameter with the same value, or a member that `#forward` generates. Else the wrapper has its own type |
| Required or default proc | `name :: inner.name;` |
| Optional proc | `name :: inner.name;` only if `inner` has it, so the wrapper's optional procs mirror `inner`'s |

A declaration in the wrapper always wins. Nothing else is generated. `seam expand` shows the result.

### E. Signature repetition (Accepted)

**Concern:** repeating every signature in the impl is duplication, and the interface should be the source of truth.

**Response:** I agree that the interface is the source of truth. I disagree with making the shorthand the only form. In a full signature, the parameter types and names are readable right where the body uses them, which matters when an impl file is read on its own (code review, grep, a diff on GitHub). Editors can show the signature, but not every place code is read has an editor.

**Rule (accepted):** allow both forms.

```
// full form: checked exactly against the interface
createBuffer :: (device: *Device, size: u64, usage: BufferUsage) -> Buffer { ... }

// shorthand: signature and parameter names come from the interface
createBuffer :: #signature { ... }
```

The forms differ when the interface changes: a changed signature is a compile error for a full form and is picked up silently by a shorthand. `seam fmt --expand-signatures` converts between the two forms.

## Decisions and open questions

**Decided**

| Topic | Decision |
| --- | --- |
| Name | Seam (working name); `.sm` / `.smi` |
| Naming | CamelCase types, members and enum members; camelCase procedures, variables and notes; UPPER\_SNAKE\_CASE constants; lower\_snake\_case directives; CamelCase module and implementation files. Table in "Naming" |
| Compile speed | Long-term target of 1 million lines of code per second; not a requirement for any stage |
| Build cache | Content hashes of the inputs: one object file for each source file of a large debug build, keyed by its Lowered IR; `#run` results without effects, keyed by their Seam IR and checked against their declared inputs. Check and lowering run on each build. Table in "Build cache" (decided 2026-12-16) |
| Build cache removal | A hit sets the modification time of the entry; once per day a build removes the entries not used for 7 days; `seam clean-cache` removes the cache. `FileSystem` gives `DirEntry.ModificationTime` and `setModificationTime` (decided 2026-12-16) |
| Compiler update | `seam update` replaces the files of an installed release with the latest release: the compiler, `modules/`, `examples/` and the license files. Other files in the directory stay. It uses `curl` and `tar` of the system and checks the SHA-256 that GitHub gives. `seam update -check` only prints the latest release. No other command looks for updates (decided 2026-12-31) |
| Operator precedence | Odin levels; table in "Syntax and module system" |
| Loops | `for` only, no `while`; `for cond` needs a `bool` |
| Ranges | `a..<b` (end excluded) and `a..=b` (end included); the start is always included; no plain `a..b` |
| Anonymous procedures | Procedure literals only; no lambda syntax |
| Closures | None. Callbacks take an explicit data parameter; `#expand` macros with `Code` parameters cover inline lambda uses |
| Forced inlining | `#force_inline` on a procedure (every call) or before a call (that call) |
| Tail calls | `return #tail f(args);` is a guaranteed tail call (LLVM `musttail`, frame reuse in the interpreter); caller and callee must pass parameters and results the same way in the Seam ABI; not with `#cold` (LLVM `coldcc` and `musttail` do not work together); error at the call when the frame of the caller is still needed |
| Branch and cold hints | `#likely` / `#unlikely` before an `if` condition or `case` label; `#cold` on procedures (error with `#force_inline`); cold calls and compiler error paths mark branches unlikely; `#cold` uses LLVM `coldcc` only in optimized builds (decided 2026-12-15); optimization hints only, ignored by the interpreter |
| Procedure overloading | As in Jai: automatic overload sets by name; exact match beats implicit conversion, concrete beats polymorphic; `#procedure_of_call` selects an overload as a value |
| Overload ranking | Lowest conversion cost first; concrete over polymorphic only breaks a tie |
| Overload sets across modules | All visible procedures with a name (file, module, imports) form one set; equal signatures from two modules are ambiguous at the call |
| Operator overloading | As in Jai: `operator <op> :: (...)` for user-defined types, `#symmetric`, `==` provides `!=`, compound assignment with `*T` or fallback, `[]` / `[]=` / `*[]`; no `=`, `&&`, `||` |
| Operator lookup | An operator is found in the scope and in the exported declarations of the modules of the operand types; both form one overload set, so operators work with a named import (decided 2026-12-30) |
| Operators by name | `N.operator +(a, b)` calls an operator of the module `N`, `operator +(a, b)` one of the own module; this replaces `a N.+ b`. An ambiguous operator expression stays an error (decided 2026-12-30) |
| Subscript operator parameters | `operator []` takes `T`; `operator []=` and `operator *[]` take `*T`. User operators are tried before the built-in operators |
| Error handling | No exceptions; `or_return`, `or_else`, `or_break` (Odin-style) and `errdefer` (Zig-style) |
| `#no_copy` (review A) | Opt-in `#no_copy` on any struct; moving requires `move(x)` which zeroes the source; passing by pointer is unrestricted |
| Relative pointers | Jai-style relative pointers (`~T`, `~s16 T`) stored as a signed offset from their own address |
| Thread-local storage | `#thread_local` on global variables |
| SoA | Library built with `#insert` and reflection, not a built-in language feature |
| Shaders in Seam | Standard module using `TypedCode` and reflection to emit SPIR-V, HLSL/DXIL, MSL and GLSL for `#run` and `Gfx` (stage F) |
| SIMD | Portable `#simd [N] T` vector types (`N` power of 2, `<= 64` bytes, `alignOf == sizeOf`), unsigned lane masks (`~0`/`0`), uppercase `.XYZW`/`.RGBA` power-of-2 swizzles (writable when no lane repeats), untyped constant broadcast only, portable `Simd` module, `SimdX86` intrinsics with `ARCH`/`CPU_FEATURES`, `#target_features(...)` and runtime `cpuHasFeature` in stage F; Seam IR, VM, LLVM and Seam backend (decided 2026-12-22) |
| SIMD float and `SimdX86` results | `Simd.min` / `max` ignore a NaN operand and give the second of two equal operands, reductions have a fixed order, `SimdX86` intrinsics give the result of their instruction (2026-12-26) |
| Binding syntax | At the import: `#import "X"(impl = ...)`; the build passes constants |
| Binding modes | Static binding at the import (`#dynamic` binding and `#creates` / `#destroys` / `#borrows` removed 2026-12-16) |
| Interface dependencies | Explicit parameters (`P: Platform`) |
| Interfaces as capabilities | Standard library convention: pass `FileSystem`, `Clock`, `Random` and `Net` as interface parameters; no new syntax |
| Capability interface APIs | `Random`, `Clock`, `FileSystem`, `Net` as in "Capability interfaces"; impls `OS` (one folder impl for every OS) and the test impls `Fixed` (`Random`, `Clock`) and `Memory` (`FileSystem`, `Net`); loaded only by an explicit `#import` (decided 2026-12-07) |
| Prelude modules | Every module in `modules/Prelude/` is loaded into every program, `Memory` first; imports inside a prelude module look only in the standard modules directory; their instances give no `.InterfaceInstance` messages (decided 2026-12-07) |
| Context random | Prelude module `Rand`: a per-thread xoshiro256** state in `context.RandomState`, seeded from OS entropy at the first use; `randomSeed(seed)` makes the thread deterministic, and its new threads get jumps of its state (decided 2026-12-07) |
| `OSMemory` | Required constants `PAGE_SIZE` and `RESERVE_GRANULE`; procs `reserve`, `commit`, `decommit`, `release`; impls `win32` and `posix`; `Memory` binds it by OS (decided 2026-12-07) |
| Conformance tests | A `@test` procedure with one instance parameter `$G: X`; no compiler test command; the standard module `Testing` collects the tests in the build metaprogram, the build file gives the instances (usually from `implementationsOf`), and the generated `runAllTests` runs each conformance test once per instance (decided 2026-12-07) |
| `implementationsOf` | `#compiler` procedure of the `Compiler` module: the impls whose `#where` is true with the arguments of an `.InterfaceInstance` message and impl parameter defaults; only the message of the last wait (decided 2026-12-07) |
| Impl lookup | By file or folder name |
| Required constants | In an interface, `X :: T;` with a type that is not a `struct`, `enum`, `enum_flags` or `union` literal is a required constant; a shared alias is `X :: #type T;`; `X :: value;` is a shared constant (decided 2026-12-06) |
| Impl parameters | Passed by name at the import together with the interface parameters; names must differ from the interface parameters (decided 2026-12-06) |
| Interface parameters | `P: Platform` takes an instance of the interface, no default; `#interface "X"` names the interface; `==` compares instances; an instance argument is part of the instance identity (decided 2026-12-06) |
| Overloaded interface procedures | Each interface overload matches the impl procedure of the same type; other impl overloads are private; no `#signature` for an overloaded name (decided 2026-12-06) |
| Shared types | One per interface; one per instance when the declaration depends on the instance (names a parameter, an opaque type, a required constant, a procedure or such a type, or is inside an `#if`) (decided 2026-12-06) |
| Polymorphic interface members | The impl gives the same polymorph names, parameters and defaults; the interface `#modify` is the only `#modify`; polymorphic opaque types are polymorphic impl structs with the same parameters (decided 2026-12-06) |
| Overloaded polymorphic interface procedures | The impl gives each overload with its parameter types; other impl overloads are private; interface overloads with the same parameter types are an error (decided 2026-12-07) |
| Shared types and `#load` / bare `#import` | A name from a `#load` file of the interface depends on the instance by the same test; a name from a bare `#import` depends when the import arguments name the parameters; names of other modules do not (decided 2026-12-07) |
| `TypeInfoInterface` completeness | Declarations inside a top-level `#if` are listed with `IsConditional`; procedures have `Notes`; notes and `IsRequired` come from the first instance; `typeInfo` of an interface without an instance is an error (decided 2026-12-07) |
| `Testing` runner output | `test name(Impl)`; the import arguments in place of the impl name when the impl has more than one instance of the interface (decided 2026-12-07) |
| `#modify` with an instance parameter | `$G: X` is the instance in the block: readable (`#exists(G.f)`, `G.NAME`, `G == H`), not assignable (decided 2026-12-07) |
| `checkAllImplementations` | Checks every other impl of each instance that the workspace imports, with the interface arguments of the instance and impl parameter defaults; impls without defaults for their parameters and impls with a false `#where` are skipped (decided 2026-12-06) |
| `.InterfaceInstance` | One message per instance, when the import makes it; `Arguments` as name and text (decided 2026-12-06) |
| Interface type info | `typeInfo(#interface "X")` gives `*TypeInfoInterface` from the interface file alone (signatures as text); `typeInfo(instance)` gives `*TypeInfoInterfaceInstance` with impl name, arguments and required constant values (decided 2026-12-06) |
| Instance parameters | `$G: X` takes an instance of the interface `X`, given explicitly at the call, not inferred; one procedure instance per instance (decided 2026-12-06) |
| Required aggregate constants | A required constant of struct or array type; the impl constant has exactly that type (decided 2026-12-06) |
| Impl access | Sealed; no access to impl-only fields or procs |
| Multiple instances | Allowed, like loading a Jai module more than once |
| Partial types | None. An interface has shared and opaque types. A resource is opaque: the create proc returns `*T` and takes `allocator := context.Allocator`; the impl keeps the allocator in the object; public data is read through interface procs |
| `#forward` (review D) | Declaration-level forwarding only: generates constants, type aliases, required/default procs, and optional procs present in `inner`; a shared type that depends on the instance is the type of `inner` when all that it names is the same there; wrapper declarations always win; `seam expand` shows the result |
| Signature repetition (review E) | Allow both full checked signatures and shorthand `name :: #signature { ... }` in impls; `seam fmt --expand-signatures` converts between them |
| Impl initialization | No `#init` / `#deinit` hooks; impls initialize explicitly through interface procs |
| Generics | Jai polymorphs and `#modify` |
| Macros | Jai macros: hygienic, backtick escapes; a macro with results is an expression, `return` leaves the macro and `` `return `` the caller; arguments that are not `Code` are evaluated once (decided 2026-12-08) |
| Trailing-block macro calls | Yes (allocator blocks) |
| Notes | Typed arguments: `@range(0, 100)` |
| `#insert` | Strings and `Code` trees; quasi-quote with `#unquote` |
| `#insert` in interfaces | Allowed, declarations only |
| `Code` values | Compile time only; a `#code` without `#unquote` is a constant; inserted `Code` is hygienic, backticked names resolve and declare at the insertion site |
| Code nodes | `compilerGetNodes` gives one `CodeNode` struct for each kind of syntax node (a full mirror of the syntax tree); operators are the enum `CodeOperator`; `make` procedures give `Code` (decided 2026-12-08) |
| `TypedCode` | Built-in type with the rules of `Code`; converts implicitly to `Code`; a macro argument is checked in the caller's scope at the call and its nodes carry `Type` (decided 2026-12-08) |
| `#compiles(expr)` | Yes |
| C plugin impls | Yes |
| Bootstrap compiler | Odin; Seam IR with an interpreter and LLVM C API backend; implemented phases 1 to 4 (removed at stage D) |
| Interpreter `#foreign` calls | Uses `libffi` to call C functions from `#run` |
| LLVM version | Pinned to LLVM 23 (major version 23) |
| Self-hosting | The compiler moves to Seam after phase 4; at the swap the Odin compiler is removed from the repository (updated 2026-12-16) |
| Bootstrap after the swap | A chain of tagged releases: stage 0 is the latest release, each release contains the Seam compiler of its commit, and the compiler source uses a new feature only after a release that has it; no checked-in `.ll` build (decided 2026-12-16; latest release instead of a pinned one decided 2026-12-22) |
| Seam backend | Multi-target machine-code backend (`Seam` impl of `Backend.smi`), written in the self-hosted compiler after the Solver module and before phase 7; stage E implements x86-64 first and tests phases 1 to 4, 6 and SIMD on both backends; later adds ARM64, other targets and optimization passes with the long-term goal to replace LLVM and become the only backend (updated 2026-12-16) |
| Integer conversions | As in Jai: untyped constants; implicit only from a smaller to a larger int of the same sign; `int` = `s64`, `float` = `f32` |
| Format strings | `%` for each value; `\%` becomes ASCII `0x10` (DLE) in string literals and writes `%` in format strings |
| Pointer conversions | `*T` to `*void` is implicit; `*void` to `*T` needs a cast |
| Procedure pointer casts | A procedure type casts only to and from `*void`. A call through the wrong procedure type traps in debug builds and in `#run`; a release build does not check it and follows the ABI. A procedure without type data (C library, release build) is not checked (decided 2027-01-01) |
| Pointer index | `p[i]` on `p: *T` is `(p + i).*`, as in Jai, without a bounds check (decided 2026-12-22) |
| Pointer outside its array | Valid, also before the first element; only a load or store through it must be inside the array. The compiler does not assume that pointer arithmetic stays inside (decided 2026-12-26) |
| Zero-size types | A struct without fields has size 0; `sizeOf(void)` is 0 |
| Zero initialization | Every variable without a value is zero, padding included, then gets its field defaults; no syntax for a variable without initialization |
| Seam IR form | Basic blocks, typed virtual registers, locals in stack slots, no phi nodes |
| Array `.Count` | Compile-time constant when the base expression has no side effects; otherwise the base runs and returns `s64` |
| Bounds checks | Checked in debug builds and the interpreter; omitted in release builds; `#no_bounds_check` opt-out |
| Shifts | Constant count checked at compile time; runtime count `< 0` or `>= bits` traps in debug and interpreter, masked with `count & (bits - 1)` in release |
| Relative pointer range | An offset that does not fit in the offset type traps in debug builds and the interpreter; not checked in release builds (decided 2026-12-26) |
| Integer division | Division or remainder by zero traps in all builds and the interpreter; signed `min / -1` wraps to `min` and `min % -1` gives `0` |
| Context and allocators | Implicit context as in Jai/Odin; allocator = proc + data; built-in heap, arena, virtual arena (via the `OSMemory` interface), per-thread temp, tracking |
| Allocator protocol | `AllocatorMode`, `AllocatorCaps` (`Free`, `FreeAll`, `MarkRewind`, `StableAddresses`), `AllocatorProc` (with context) and `Allocator`, declared in the `Memory` module; `.Caps` returns the flags cast to `*void` |
| `Memory` module | Seam code in `modules/Prelude/Memory/Memory.sm`, loaded into every program without an import (as Jai's preload). It declares the allocator protocol, the context fields `Allocator` and `TemporaryStorage` with `#add_context`, the heap, arena, virtual arena, temp and tracking allocators, `alloc`, `free`, `new`, `newArray`, `tempCString`, and `RawArray`, `growArray` and `freeArray` for dynamic arrays. Program declarations hide its names. Only procedures that the program uses are compiled. Its declarations give no `.Typechecked` messages |
| Allocator blocks | `withAllocator`, `withTempMark` and `pushAllocator` are `#expand` macros and come with phase 4. Until then code saves `context.Allocator`, sets it and restores it with `defer`, and uses `tempMark` / `tempRewind` |
| Struct and array constants | A compound literal whose elements are all constants is a constant, also as a parameter, field or `#add_context` default (`HEAP :: Allocator.{ heapProc, null };`) |
| Array constants are read-only | `for * ARR` and a write through a slice of the constant are compile errors; the data is in read-only memory. The memory that a pointer or slice in a `#run` result points to can be written (decided 2026-12-26) |
| `#no_copy` constants | Each use of a constant is a new value, so a `#no_copy` constant can be used more than once without `move` (decided 2026-12-26) |
| `#no_copy` arrays as slices | `[N] T` converts to `[] T` without `move`: the slice is a view, not a copy (decided 2026-12-26) |
| Opaque types in generic code | Code of a polymorphic procedure uses an opaque type by value only when the type is in its type arguments: with `$T = Buffer`, `*$T` gives access and `$P = *Buffer` does not, also when the impl makes the call (decided 2026-12-26) |
| Reflection of opaque types | `typeInfo` shows the fields of an opaque type (decided 2026-12-26) |
| Reflection of field defaults | `TypeInfoStruct.Default` points to the start value of the type; null when it is zero |
| Maximum type size | 1152921504606846975 bytes (`0x0FFF_FFFF_FFFF_FFFF`): the size in bits fits in `s64`. A larger type is a compile error (decided 2026-12-26) |
| Allocator parameter | A procedure that allocates takes `allocator := context.Allocator` as its last parameter (a default value, not an overload): one declaration and one interface member per procedure; callers pass `allocator = a` by name. Only a `loc := #caller_location` parameter can come after it |
| Dynamic arrays | `[..] T` is `Data`, `Count`, `Allocated`, `Allocator` (40 bytes). It allocates only through its `Allocator`; an unset allocator becomes `context.Allocator` at the first growth. `arrayFree` keeps the allocator. Growth calls `growArray` of the `Memory` module, so `arrayAdd`, `arrayReserve` and `arrayFree` need a context |
| Context passing | Hidden last parameter (`*Context`) on every procedure that is not `#c_call`, passed in a dedicated callee-saved register (`r13` on x86-64, via LLVM `swiftself`) so it does not use an argument register; writes are visible to the caller, as in Jai |
| Seam calling convention | One convention for all Seam procedures per platform: the Windows x64 register rules on Windows (more saved XMM registers), System V on Linux. No choice by signature: a Windows procedure that calls a System V procedure saves XMM6 to XMM15, RSI and RDI |
| Seam ABI | Values split into 8-byte INTEGER or SSE parts, passed as scalars (no LLVM aggregates); one part at a time into the next free register, else the stack; parameters larger than 16 bytes as a read-only pointer to the caller's value; results in RAX, RDX, XMM0, XMM1, else through hidden pointers to the destination as the first parameters; context in R13. Rules in "Seam ABI" |
| LLVM backend interface | The LLVM C API, statically linked from the pinned LLVM version (`vendor/llvm/`, Git LFS); no `.ll` text and no `clang` compile step between the backend and the object file. Reading the text and the process start took about 40% of the `clang` time of a `-O0` build |
| `push_context` | Aliases an addressable operand; copies any other value |
| `#add_context` | Constant defaults only; zero without a default; names unique across all modules and the built-in fields; top-level code and top-level imports before `Context` layout only (later imports or injected source are an error); disallowed in `#plugin` interface impls |
| `#c_call` procedure types | `#c_call` is part of the procedure type; no implicit conversion to or from Seam procedure types |
| `#foreign` and `#export` | `#foreign` implies `#c_call`; `#export` without `#c_call` is an error; at most one result, no polymorphic parameters |
| `#c_call` with more than one result | The results are one C struct of the results, in order, passed by the C rules of the target (decided 2026-12-05) |
| Library output | `seam build -build-mode exe\|dll\|lib`, default `exe`; a library has no `main` and exports only `#export` procs; a static library includes the Seam runtime |
| C runtime on Windows | An executable or DLL without `#library` and without `libc` / `libm` links no C runtime, only system DLLs; the others and static libraries keep it (decided 2026-12-13) |
| `#c_variadic` arguments | C default promotions; untyped integers become `s32` when they fit; `bool`, strings, slices, structs and `Any` are errors |
| `#bits N` layout | Same as the C compiler of the target (MSVC on Windows, System V on Linux); only in `#c_layout` structs, only on integer fields |
| Interpreter `#foreign` calls | `libffi`; symbols from dynamic libraries only (declared library, system library, C runtime); a Seam procedure value given to C in `#run` is an error |
| `#run` state | A new interpreter for each `#run`; globals start at their initializers; no order between independent `#run`s |
| `#run` results | Scalars and strings become constants; other values become read-only global data; pointed-to memory is copied by type and relocated; memory that relative pointers reach stays in one global with them, so that the distance is constant; a relative pointer to a global of the program, or from a global of `a, b := f();` to other memory, is an error; stack pointers, foreign memory, `*void`, `Any` and `[..] T` are errors |
| Global initializers | A global whose initializer is not constant runs it as an implicit `#run` |
| `#compile_time` uses | Only in `#run` code and in other `#compile_time` procs; never sent to the backend |
| `#assert` | `#assert cond[, "message"];` with a `bool` condition, evaluated as an implicit `#run`; file scope and procedure bodies |
| `TypeInfo` | Built in by the compiler; `typeInfo(T)` returns `*TypeInfo`; one pointer per type everywhere, also in `#run` results |
| Note representation | Notes are not declared; `Note { Name; Args: [] NoteArg }`, `NoteArg { Name; Value: Any }`; arguments are constant expressions |
| `#modify` | Runs at each call after inference; polymorph names are variables; returns `bool` or `bool, string`; assignments rewrite the instance arguments; a rejected overload candidate does not match |
| `Type` values | `Type` is a value type represented as `*TypeInfo`; `==`, `!=` and casts to and from `*TypeInfo` only; a `#run` with a `Type` result gives a type |
| `#caller_location` | Built-in `SourceCodeLocation { FullyPathedFilename; LineNumber; CharacterNumber }`; a parameter default is evaluated at the call; a call in `Code` that a macro gets has its own location, not that of the macro call; `compilerReport(message, loc := #caller_location)` stays a built-in `#compile_time` procedure |
| `#compiles(expr)` semantics | Constant `bool`; checked as an overload trial (no instances, no `#run`, `#modify` runs); errors are discarded |
| `seam run` | Builds the program with the backend and runs the executable; the interpreter runs only `#run` code and the test suite |
| `tempCString` | In the `Memory` module, because it needs temp storage |
| Build metaprogram | Jai style: `Compiler` module with workspaces, build options, `addBuildFile` / `addBuildString` and an intercepted message loop; an intercepted workspace compiles only inside `compilerWaitForMessage`; the default workspace writes its output unless `setBuildOptionsDc(.{DoOutput = false})`; compile-time arguments after a lone `-`; `.Typechecked` gives name, kind, `Type`, location and notes, and for a polymorphic procedure its instance parameters |
| `#compiler` | Body-less `#compile_time` procedures implemented by the compiler; only in the `Compiler` module; not a procedure value |
| `#intrinsic` | Body-less procedures that the compiler implements as instructions; only in the `Thread`, `Math`, `Bits`, `Syscall`, `Simd` and target SIMD modules; the declared names select the intrinsic; not a procedure value |
| `syscall` | `#intrinsic` of the `Syscall` module: number and 0 to 6 integer, enum or pointer arguments as `s64`, result `s64`; Linux x86-64 only (compile error on other targets); an error in `#run` (decided 2026-12-13) |
| Target constants | Built-in `OS` (`OperatingSystem`), `ARCH` (`Architecture`: `X86_64`, `ARM64`) and `CPU_FEATURES` (`CpuFeature` flags from `-cpu`/`-features`) (updated 2026-12-22) |
| Address sanitizer | `-sanitize address` on Windows and Linux: the LLVM pass and the runtime of clang. The built-in constant `SANITIZE_ADDRESS` moves `HEAP` and the `Heap` module to the C heap, and the arenas poison their free bytes. In a release build the checks are added before the optimizer, so it cannot remove a wrong access (decided 2026-12-30) |
| `Bits` module | `leadingZeros`, `trailingZeros` and `popCount` as `#intrinsic`; the zero counts of 0 are the width of the type (decided 2026-12-30) |
| Atomics | `#intrinsic` procedures of the `Thread` module (`atomicLoad`, `atomicStore`, `atomicExchange`, `atomicCompareExchange[Weak]`, `atomicAdd` / `Sub` / `And` / `Or` / `Xor` / `Nand` / `Min` / `Max`, `atomicIncrementWrap` / `DecrementWrap`, `atomicFence`, `atomicSignalFence`, `cpuRelax`); RMW procedures return the old value |
| Memory order | `MemoryOrder` of the `Thread` module (`Relaxed`, `Acquire`, `Release`, `AcqRel`, `SeqCst`); constant arguments only; default `.SeqCst` |
| `Thread` module | Threads, `Mutex`, `Condition`, `Semaphore`, `Once` in one module; no allocation; the caller owns the `Thread`; phase 1 uses `#if OS` and `#foreign` |
| Threads in `#run` | An error |
| `#char` | `#char "x"` is the codepoint of a one-character string literal as an untyped int constant; Seam has no character literal (decided 2026-12-22) |
| Array literal count | `T.[...]` with an element type `T` is `[N] T.[...]`, `N` from the elements; with an array, `#simd` or slice type `T` the literal has type `T` (decided 2026-12-22) |
| Build paths | Relative paths in a build metaprogram start at the directory of the build file: `addBuildFile`, `compilerReadFile`, `compilerListFiles`, `#export_instance` `header`, `OutputPath` and `ImportPath` of `BuildOptions`; `getBuildOptions` gives absolute paths. A created workspace finds `modules/` next to its first file (decided 2026-12-22) |
| Array to slice | `[N] T` converts implicitly to `[] T`; a literal or call result is first stored in a hidden local of the enclosing block (decided 2026-12-22) |
| Immutable strings | `s[i]`, `s.Data` and `s.Count` are read-only values; string literals live in read-only memory and writes trap in the interpreter; ordinary code builds strings with `StringBuilder`; `cast(string)` converts `[] u8` or `[..] u8` to `string`, and `cast([] u8)` views a `string` as bytes |
| IR layers | Seam IR holds language semantics and is what the interpreter reads; the Lowered IR holds the code generation decisions (machine types, ABI parts, stack slots, expansions) and is what both backends read; it is in the Odin compiler and the Seam compiler (decided 2026-12-05) |
| Targets and platforms | One `Target` value; one folder per platform for triple, data layout, ABI, runtime, libraries, linker, entry point and packaging; LLVM knows nothing of the SDK; closed platform folders live outside the repository |
| Compile-time tooling | `seam build -trace-run`, `seam build -profile-run`, `seam expand`; errors in generated code show the chain of invocations |
| Call explanation | `seam explain-call <file> <name>` shows candidates, inferred parameters, `#modify` results, rejections and the selection |
| `#run` determinism | Declared inputs (`CompileTimeCommandLine`, `compilerReadFile`, `compilerListFiles`, `compilerGetEnv`) are recorded; `#foreign` calls stay allowed, are untracked and prevent caching of the result |
| `#caller_scope` | Parameter type on an `#expand` macro (`c: #caller_scope`) that exposes a caller's lexical scope via `c.name` alongside backticks; omitted arguments bind implicitly to the immediate caller's scope; `#caller_scope` parameters can be forwarded explicitly to nested macros (`nested(c1)`) and multiple `#caller_scope` parameters are allowed; direct scope lookup only with no implicit chaining; compile-time only (decided 2026-12-06, updated 2026-12-09) |
| Compiler warnings and `#no_warnings` | Warnings carry a `lower_snake_case` tag (`[unused_var]`, `[self_assign]`, ...); `#no_warnings` / `#no_warnings("name", ...)` disables warnings on a procedure, statement, declaration, block or rest of file; `-Werror` treats warnings as errors and `-no-warnings` suppresses them; unused non-call expression statements are a warning (`unused_expr`) with assignment typo hints (decided 2026-12-06) |
| `#scope_file` return types | An exported procedure cannot return a `#scope_file` named type (`struct`, `union`, `enum`, `enum_flags` or `#type,distinct`), directly or inside compound types or polymorphic struct arguments; a `#scope_file` procedure can return `#scope_file` types, and an exported procedure can return a `#scope_file` procedure value when its signature contains no `#scope_file` types (decided 2026-12-08) |
| `forExpansion` lookup | A `for` statement finds `forExpansion` in the scope of the loop and in the exported declarations of the module that declares the type of the loop value (after one `*`); both form one overload set, so iteration works with a named import (decided 2026-12-11) |
| `#export_instance` | `#export_instance Inst, prefix = "...", header = "...";` generates `#c_call` entry points that create a default `Context` on entry, exports required constants as read-only globals, skips polymorphic, `#compile_time` and missing `#optional` procedures, supports C types, opaque pointers, `string` and `[] T`, and rejects multi-return procedures, `Any` and non-`#c_call` procedure parameters; writes a C header when `header` is given (decided 2026-12-22) |
| `#plugin` impls | `#import "Iface"(impl = #plugin "pattern", prefix = "...")` binds an interface to a runtime shared library; auto-loads the first match on first use and exposes `loadPlugin(path: string) -> bool` and `unloadPlugin()`; required constants are runtime values; `#optional` procedures use nullable function pointers and `#exists(Inst.opt)` is a runtime `bool`; `#add_context` is disallowed in impls exported by `#export_instance` and in `#implements Iface, "Name" #plugin;` impls (decided 2026-12-22) |
| `CBindings` (C header parser) | Standard module `modules/CBindings/` with a 3-stage `parse -> transform -> emit` pipeline over a mutable declaration IR; driven from `Build.sm` (like `Testing`, so the build script decides when to regenerate) or inline `#insert #run`. Pure Seam C11 preprocessor and parser by default, with optional `PreprocessWithClang` for heavy SDK headers; `VerifyLayouts` runs a target C compiler probe to emit ground-truth `#assert sizeOf` / `offsetOf` checks; multi-platform bindings emit one file per OS with one `#if OS` dispatcher file (decided 2026-12-25) |
| Default heap | `HEAP` is the native heap (`Heap` module) and `HEAP_PLATFORM` the heap of the OS; debug builds of the compiler use the native heap with `CHECKS` (decided 2026-12-25) |
| C symbols of the prelude | A `#foreign` declaration of the program can have another type than the one of a prelude module for the same C symbol; each caller uses the type of its own declaration, and the one of the program is the declaration in the object file (decided 2026-12-26) |
| C symbols of modules | The same rule for all modules: each module has its own types for a C symbol, and two declarations in one module must agree. A difference in the C calling convention is the warning `foreign_mismatch` (decided 2026-12-28) |
| `#export` and the prelude | A program cannot define a C symbol that the prelude declares: the heap would call the procedure of the program, which can allocate (decided 2026-12-28) |
| `` `defer `` in a conditional operand | A `` `defer `` of a macro that is called in an operand of `&&`, `||`, `ifx` or `or_else` runs only when the operand ran (decided 2026-12-26) |
| `errdefer` in a macro | The macro is the enclosing procedure: its last result decides, not the results of the caller (decided 2026-12-26) |
| `#insert(break = code)` and `or_break` | The replacement of `break` also applies to `or_break` in the inserted code (decided 2026-12-26) |
| Runtime float-to-int cast out of range | Traps in debug builds and `#run`; saturates (clamps to target min/max, NaN to 0) in release builds. Constant casts out of range or from NaN are compile errors (decided 2026-12-27) |
| Evaluation order | Operands of binary operators, calls, indexing and slicing are evaluated left to right (decided 2026-12-27) |
| `#export_instance` and `Allocator` | Parameters of type `Allocator` with default `context.Allocator` are omitted from `#export_instance` / `#plugin` C entry points and receive the default context allocator on entry (decided 2026-12-27) |
| Value polymorph (`$N: T`) types | Integers, floats, `bool`, enums, `enum_flags`, `string`, `Type` and `#type,distinct` of them, procedure constants and constant `[] Type` lists; structs, other arrays and slices, and pointers are compile errors (decided 2026-12-27, procedures and `[] Type` 2026-12-31) |
| Interface type naming (`Iface.Type`) | Instance-independent shared types and shared constants can be named through `#interface "X"` (`Gfx.Color`) (decided 2026-12-27) |
| `seam expand` output | Human-readable diagnostic view, not guaranteed re-parseable Seam (decided 2026-12-27) |
| Wide SIMD vectors in Seam ABI | Vectors up to 16 bytes pass in XMM registers; >16-byte vectors pass by reference (decided 2026-12-27) |
| `cpuHasFeature` in `#run` | Checks all requested bits: `(CPU_FEATURES & feature) == feature && feature != 0` (decided 2026-12-27) |
| `#procedure_name` | Constant `string` of the enclosing procedure name; `#procedure_name(depth)` with negative `depth` steps out through `#expand` macro callers (decided 2026-12-27) |
| Format string checking | `@format` (or `@format(paramIndex)`) on a procedure checks that the number of `%` in a constant format string matches the number of values (decided 2026-12-27) |
| No undefined behavior | Seam aims to have no undefined behavior: every runtime error either traps in debug and `#run` or has defined wrapping/saturating/clamping semantics in release (decided 2026-12-27) |
| Struct `#pack` and `#pack(N)` | `struct #pack` sets maximum field alignment to 1 (no padding) and `struct #pack(N)` sets it to a power-of-two `N`; `#align(N)` sets the minimum alignment of the struct (decided 2026-12-27) |
| Variables in `.smi` files | Variable declarations (such as `y: s64;`) are a compile error in `.smi` interface files; interfaces declare only types, constants and procedures (decided 2026-12-27) |
| `XML` `MaxEntityExpansions` | Default is 65536 expansions per document (decided 2026-12-27) |
| Vectors in shaders | Shader code uses the vectors and matrices of `Math`; the `Shader` module has no vector types (decided 2026-12-29) |
| Value without a member in a `#complete` switch | The switch stops the program in all builds, also an `ifx` switch that covers all members. A constant cast to an enum without a member of that value, and a cast of a member value in a `case`, are compile errors (decided 2027-01-01) |
| Read through null | A fault of the hardware in all builds: LLVM procedures have `null_pointer_is_valid` (decided 2027-01-01) |
| `using` field and conversion | `using field: T;` gives no implicit conversion to `T` or `*T` (decided 2027-01-01) |
| Address of a `#pack` field | A compile error when the field can be below the alignment of its type; reads and writes of the field stay valid (decided 2027-01-01) |
| `or_else` and ranges | `or_else` binds tighter than a range: `0..<f() or_else 3` is `0..<(f() or_else 3)` (decided 2027-01-01) |
| `;` after `}` in a declaration | Required: `x := #run -> int { return 1; };` (decided 2027-01-01) |
| `defer` in `#insert` | A `defer` in an inserted text belongs to the scope around the `#insert`, as its declarations. A `defer` in a `Code` value runs at the end of the code (decided 2027-01-01) |
| `xx` and interface instances | `xx` does not convert between pointers to types of different instances; an explicit `cast` does (decided 2027-01-01) |
| Invalid pointers in `#run` | A limit: a pointer that is not null and not valid can stop the compiler (decided 2027-01-01) |
| `#procedure_name` in a polymorphic procedure | The plain name without the arguments: `poly`, not `poly(s64)` (decided 2027-01-01) |
| Untyped floats and overloads | `Math.pow(10.0, -0.5)` selects the `f32` overload: `f32` is the default type (decided 2027-01-01) |
| Names of imports | A declaration that an `#if`, `#insert` or `#import` of the module makes hides the import for all uses; a use that such a directive needs is a compile error when its meaning changes |
| Type of a compile-time parameter | `$n: T` uses the bound polymorphic `T`, never a `T` of the file |
| License of the runtime | zlib, because each program contains it (decided 2027-01-01) |
| Defaults of nested fields | `Field.Name = value;` in a struct body, with the name of a field that is declared above it; the value is a constant or a `#run` result (decided 2027-01-01) |

**Open**

- [ ] Language name and file extensions: final choice.
