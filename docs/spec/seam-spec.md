# Seam Language Specification

Version 0.4 (Bootstrap Phases 1 to 4)

## 1. Overview and Scope

Seam is a statically typed systems programming language with explicit memory management, compile-time execution, and module-level interfaces. Interface files (`.smi`) declare contracts; implementations (`.sm`) satisfy them and are bound at the `#import` site.

This specification defines the Seam language implemented in Phases 1 to 4 of the compiler. Planned features of Phases 5 and 6 (`#dynamic` binding, `#forward`, `#export_instance`, `#plugin`) are marked explicitly.

### Design Principles

- No hidden allocations and no hidden control flow.
- No classes, no per-object vtables, and no closures.
- Zero initialization of all variables and omitted fields.
- Identical user code for static and `#dynamic` interface bindings.
- Compile-time `#run` code runs in the IR interpreter, independent of any machine-code backend.

## 2. Lexical Structure

Source files are encoded in UTF-8.

### Comments

- Line comments start with `//` and end at the next newline.
- Block comments start with `/*` and end with `*/`. Block comments nest.

### Identifiers

An identifier starts with an ASCII letter (`a` to `z`, `A` to `Z`) or underscore (`_`), followed by letters, digits (`0` to `9`), or underscores. Identifiers are case-sensitive.

### Keywords

```seam
struct    union     enum      enum_flags  if        else      ifx
then      for       case      return      defer     errdefer  break
continue  cast      xx        using       push_context        operator
or_return or_else   or_break  true        false     null
```

### Directives

Directives start with `#` and use `lower_snake_case`:

```seam
#import           #load             #module_parameters  #scope_file
#scope_export     #run              #insert             #code
#unquote          #expand           #if                 #assert
#compiles         #exists           #where              #interface
#implements       #signature        #distinct           #opaque
#default          #optional         #required_if        #creates
#destroys         #borrows          #compile_time       #modify
#caller_location  #caller_scope     #procedure_of_call  #type
#no_copy          #c_layout         #bits               #c_call
#c_variadic       #foreign          #library            #system_library
#export           #force_inline     #cold               #tail
#likely           #unlikely         #no_bounds_check    #no_warnings
#thread_local     #add_context      #complete           #symmetric
#string           #compiler         #intrinsic
```

### Literals

- **Integers:** decimal (`42`, `1_000_000`), hexadecimal (`0xFF`, `0xDEAD_BEEF`), binary (`0b1010_0101`), octal (`0o755`). Underscores separate digits.
- **Floats:** decimal with fractional part or exponent (`3.14`, `1.0e-5`, `0.5`).
- **Booleans:** `true`, `false`.
- **Null pointer:** `null`.
- **Quoted strings:** enclosed in `"..."`. Supported escapes: `\n`, `\r`, `\t`, `\\`, `\"`, `\0`, `\xNN`, and `\%` (which produces ASCII `0x10` DLE for literal `%` in format strings).
- **Raw strings:** `#string TAG` followed by a newline, raw text (no escape processing), and `TAG` on its own line.

### Typed Notes

Declarations and struct fields accept `@name` or `@name(args...)` notes. Note arguments are compile-time constant expressions, optionally named (`@range(0, 100)`, `@rateLimit(perSecond = 2)`). Notes are readable through `TypeInfo` and `.Typechecked` compiler messages.

## 3. Naming Conventions

The compiler does not enforce naming style. Standard modules, built-in names, and repository code follow this table:

| Item | Style | Example |
| --- | --- | --- |
| Types, interfaces, modules, import names | `CamelCase` | `ArenaChunk`, `TypeInfo`, `OSMemory` |
| Struct/union fields, enum members, `#add_context` fields | `CamelCase` | `ChunkSize`, `.Allocate`, `context.ThreadIndex` |
| Procedures, variables, parameters, named results | `camelCase` | `arenaInit`, `sizeOf`, `itIndex` |
| Value constants, value module parameters | `UPPER_SNAKE_CASE` | `PAGE_SIZE`, `HEAP`, `TEMP` |
| Units | As written | `KiB`, `MiB`, `GiB` |
| `#` directives | `lower_snake_case` | `#caller_location`, `#no_copy` |
| `@` notes and note arguments | `camelCase` | `@test`, `@short("o")` |
| Generic and interface instance parameters | `CamelCase` | `$T`, `$G`, `P` |
| Module folders, `.smi` files, impl files | `CamelCase` | `Gfx/Gfx.smi`, `Gfx/Null.sm` |
| OS impl names | As written | `win32`, `posix`, `linux_x11` |
| Program, test, example, and `#load` files | `lower_snake_case` | `error_handling.sm` |
| Build metaprogram file | `CamelCase` | `Build.sm` |
| `#foreign` C symbols | C spelling | `VirtualAlloc`, `snprintf` |

Acronyms remain uppercase (`GPUBuffer`, `RGBA8Unorm`), except at the start of a `camelCase` name (`gpuBuffer`).

## 4. Modules, Files, and Visibility

### File Extensions

- `.sm`: ordinary source files, module entry files, and interface implementations.
- `.smi`: interface declaration files.

### Module Layout and Search Paths

A module `Name` resides in a directory `Name/` containing `Name.sm` (ordinary module) or `Name.smi` (interface module). The compiler searches:

1. `modules/` next to the program or build file.
2. Directories passed with `-module-path`.
3. The standard `modules/` directory shipped with the compiler.

### Imports and Loads

| Form | Meaning |
| --- | --- |
| `#import "X"` | Import exported declarations of `X` into the current scope |
| `X :: #import "X"` | Import `X` into the named namespace `X` |
| `#import "X"(P = v)` | Pass module or interface parameters |
| `#module_parameters(P := v)` | Declare module parameters in a module entry file |
| `#load "file.sm"` | Include another `.sm` file in the current module |

Declarations at file scope may appear in any order across files of a module. Cyclic constant or type definitions are compile errors.

### Visibility

- `#scope_export` (default): following declarations are visible to importers.
- `#scope_file`: following declarations are private to the current file.

An exported procedure cannot expose a `#scope_file` named type (`struct`, `union`, `enum`, `enum_flags`, or `#type,distinct`) in its return type, directly or inside pointers, arrays, slices, dynamic arrays, procedure types, or polymorphic struct arguments.

### Prelude Modules

Modules inside `modules/Prelude/` (`Memory`, `Rand`) are loaded automatically into every program, with `Memory` loaded first. Prelude modules are lowered lazily and do not emit `.Typechecked` or `.InterfaceInstance` messages.

## 5. Types and Memory Layout

### Core Types

| Type | Size / Layout | Description |
| --- | --- | --- |
| `s8`, `s16`, `s32`, `s64` | 1, 2, 4, 8 bytes | Two's-complement signed integers |
| `u8`, `u16`, `u32`, `u64` | 1, 2, 4, 8 bytes | Unsigned integers |
| `int` | 8 bytes | Alias for `s64` |
| `f32`, `f64` | 4, 8 bytes | IEEE 754 floating-point numbers |
| `float` | 4 bytes | Alias for `f32` |
| `bool` | 1 byte | `true` (1) or `false` (0) |
| `string` | `{ Data: *u8; Count: s64; }` (16 bytes) | Immutable UTF-8 byte slice, not NUL-terminated |
| `void` | 0 bytes | Empty type |
| `*T` | 8 bytes (64-bit targets) | Pointer to `T`; zero value is `null` |
| `~T`, `~s16 T` | 4 bytes (`s32` default) or explicit signed int | Relative pointer: signed byte offset from its own address (`0` is null) |
| `[N] T` | `N * sizeOf(T)` | Fixed-size array stored inline |
| `[] T` | `{ Data: *T; Count: s64; }` (16 bytes) | Slice view |
| `[..] T` | `{ Data: *T; Count: s64; Allocated: s64; Allocator: Allocator; }` (40 bytes) | Dynamic array |
| `Any` | `{ Type: *TypeInfo; Data: *void; }` (16 bytes) | Type-erased value reference |
| `Type` | 8 bytes | Compile-time and runtime type value (`*TypeInfo`) |
| `Code` | opaque handle | Untyped syntax tree value for `#code` / `#insert` |
| `TypedCode` | opaque handle | Typechecked syntax tree value whose nodes carry `.Type` |

### Composite Types

- **Structs:** `Point :: struct { X: f32 = 0.0; Y: f32 = 0.0; }`. Standard C field alignment and padding. Structs are nominal.
- **`#no_copy` structs:** `Handle :: struct #no_copy { Fd: s32; }`. Implicit copies (assignment, pass-by-value, return) are compile errors. Moving requires `move(x)`, which transfers the value and zeroes `x`. Passing by pointer (`*Handle`) is unrestricted.
- **Unions:** `Value :: union { I: s64; F: f64; }`. All members start at offset 0; size is the largest member rounded to maximum alignment.
- **Enums:** `Color :: enum u8 { Red; Green; Blue; }`. Backing type defaults to `s64`. Values increment from 0 unless explicitly assigned (`Red :: 1;`).
- **`enum_flags`:** `Flags :: enum_flags u8 { Read; Write; Exec; }`. Values are powers of two (`1 << 0`, `1 << 1`, ...). Supports bitwise `|`, `&`, `^`, `~`.
- **Type aliases and distinct types:**
  - `MyInt :: #type s32;` creates an alias (identical to `s32`).
  - `Port :: #type,distinct u16;` creates a distinct nominal type with the layout of `u16` and no implicit conversion to or from `u16`.
- **Procedure types:** `(a: s32, b: s32) -> s32` or `#type (code: s32) #c_call`.

### Zero-Size Types and Zero Initialization

A struct with no fields, `void`, and arrays of zero-size types have size 0 and alignment 1. A field of a zero-size type adds no bytes to its enclosing struct.

Every variable without an explicit initializer is zero-initialized (including padding bytes). Struct field default values are applied after zeroing. Loop-local variables re-initialize on every iteration.

### Strings

`string` is immutable. Indexing `s[i]` returns a `u8` value. Assigning to `s[i]`, `s.Data`, or `s.Count`, or taking their address, is a compile error. String literals reside in read-only memory. Slicing `s[lo..<hi]` returns a `string`. At low-level boundaries, `cast(string) bytes` converts `[] u8` or `[..] u8` to `string` without copying, and `cast([] u8) s` views the bytes of `s`.

### C Layout and Bitfields

`#c_layout` marks a struct for C ABI layout compatibility and enables bitfields (`field: u32 #bits 24;`), laid out according to the target C ABI (MSVC on Windows x64, System V on Linux x64).

## 6. Constants and Conversions

### Untyped Constants

Numeric, boolean, and string literals are untyped constants. An untyped constant converts implicitly to any target type that can represent its value without overflow or truncation. Out-of-range conversions (`x: u8 = 300;`) are compile errors. An untyped float converts to an integer type only if its fractional part is zero. When no target type is given, untyped constants default to `s64`, `f64` (or `f32` where context dictates), `bool`, or `string`.

### Compound Constants

A struct or array literal whose elements are all compile-time constants is itself a constant (for example `HEAP :: Allocator.{ heapProc, null };`). It can be used as a field default, parameter default, or `#add_context` default.

### Implicit Conversions

Only the following conversions are implicit:

1. Widening between integers of the same sign (`u8` to `u32`, `s16` to `s64`).
2. `f32` to `f64`.
3. `null` to any pointer type `*T` or relative pointer `~T`.
4. `*T` to `*void`.
5. `[..] T` to `[] T` and `[N] T` to `[] T` where a slice is expected.
6. Any value to `Any`.
7. `TypedCode` to `Code`.

All other conversions require an explicit `cast(T) expr` or `xx expr` (auto-cast to the expected type).

## 7. Expressions and Operators

### Operator Precedence

Binary operators are left-associative.

| Level | Operators |
| --- | --- |
| 1 (highest) | Postfix: `f(x)`, `a[i]`, `a.b`, `p.*`, `T.{...}`, `T.[...]` |
| 2 | Unary: `-`, `!`, `~`, `*` (address-of), `xx`, `cast(T)` |
| 3 | `*`, `/`, `%`, `&`, `<<`, `>>` |
| 4 | `+`, `-`, `\|`, `^` |
| 5 | `==`, `!=`, `<`, `<=`, `>`, `>=` |
| 6 | `&&` |
| 7 | `\|\|` |
| 8 (lowest) | `..<`, `..=` |

`ifx` and `#if ... then ... else` bind weakest and extend to the right.

### Arithmetic, Division, and Shifts

- Integer `+`, `-`, `*`, and unary `-` wrap at the type width (two's complement).
- Integer division and remainder by zero trap in all builds (debug, release, and interpreter).
- Signed `MIN / -1` wraps to `MIN`, and `MIN % -1` evaluates to `0` in all builds and the interpreter.
- A constant shift count outside `0..<bits` is a compile error.
- A runtime shift count `< 0` or `>= bits` traps in debug builds and the interpreter; release builds mask the count with `count & (bits - 1)`.

### Bounds Checks and `.Count`

Indexing an array, slice, or string checks `0 <= i && i < count` at runtime in debug builds and the interpreter, trapping on failure. Release builds omit bounds checks. `#no_bounds_check` disables bounds checks on a procedure, block, or statement in all modes.

On a fixed array `[N] T`, `a.Count` is a compile-time constant `N` if `a` has no side effects; otherwise `a` is evaluated and `a.Count` yields `N` as `s64`.

### Built-in Expression Forms

- `ifx cond then a else b`: conditional expression.
- `ifx a else b`: evaluates to `a` if `a` is non-zero, non-null, or non-empty; otherwise `b`.
- `sizeOf(T)`, `alignOf(T)`, `offsetOf(S, Field)`: compile-time layout queries returning `s64`.
- `typeInfo(T)`: returns `*TypeInfo` for type `T` (or `*TypeInfoInterface` / `*TypeInfoInterfaceInstance` for interfaces and instances).
- `move(x)`: transfers a `#no_copy` value and zeroes `x`.
- `#compiles(expr)`: compile-time `bool`, true if `expr` typechecks without error.
- `#exists(expr)`: compile-time `bool`, true if a conditional or optional member exists.
- `#procedure_of_call f(args...)`: selects an overload of `f` as a procedure value without calling `f`.

## 8. Statements and Control Flow

### Declarations and Assignments

- Constant: `NAME :: expr;` or `NAME : T : expr;`
- Variable: `x := expr;`, `x: T = expr;`, or `x: T;` (zero-initialized)
- Multiple assignment / declaration: `a, b := f();`
- Compound assignment: `+=`, `-=`, `*=`, `/=`, `%=`, `&=`, `|=`, `^=`, `<<=`, `>>=`.

### Conditional and Switch Statements

```seam
if cond {
    // ...
} else if other {
    // ...
} else {
    // ...
}

if value == {
    case .A;  handleA();
    case .B;  handleB();
    case;     handleDefault();
}
```

`#complete` before an enum switch requires every enum member to be covered by a `case`.

Compile-time conditional compilation uses `#if cond { ... } else { ... }`, allowed at file scope, inside structs, inside interfaces, and inside procedures. Untaken branches are not typechecked.

### Loops

`for` is the only loop keyword:

| Form | Meaning |
| --- | --- |
| `for i: 0..<n { }` | `i` from `0` to `n - 1` (exclusive upper bound) |
| `for i: 1..=n { }` | `i` from `1` to `n` (inclusive upper bound, safe at type max) |
| `for 0..<n { }` | Range loop with implicit counter `it` |
| `for items { }` | Iterates array, slice, dynamic array, or string (`it`, `itIndex`) |
| `for x, i: items { }` | Named element and index |
| `for * items { }` | `it` is a pointer to each element |
| `for < items { }` | Reverse iteration |
| `for <=COND items { }` | Reverse iteration when compile-time constant `COND` is true |
| `for cond { }` | Loops while `bool` expression `cond` is true |

Custom types support `for` loops by defining a `forExpansion` `#expand` macro taking `(container, body: Code, flags: ForFlags)`.

### Defer and Error Handling

- `defer stmt;` executes `stmt` in LIFO order when the enclosing lexical scope exits (by fallthrough, `return`, `break`, or `continue`). Return values are evaluated before deferred statements run.
- `errdefer stmt;` runs on scope exit only when the enclosing procedure returns an error value (trailing `bool` equal to `false`, or trailing enum/error value not equal to zero/`.None`).
- `or_return`: unwraps a call whose last result is an error; on failure, returns that error from the enclosing procedure.
- `or_else fallback`: provides a fallback value when a call fails (`v := parse(s) or_else 0;`).
- `or_break`: breaks out of the enclosing loop when a call fails.

### `using` and `push_context`

- `using field: T;` in a struct or parameter list brings the fields of `T` into the enclosing scope.
- `push_context newCtx { ... }` replaces `context` for the duration of the block and restores the previous `context` on exit.

## 9. Procedures, Overloading, and Generics

### Procedures

```seam
add :: (a: s32, b: s32 = 1) -> sum: s32 {
    return a + b;
}
```

- Procedures may return multiple values (`-> *Device, ok: bool`).
- Parameters support default values, named arguments (`foo(b = 2)`), variadics (`args: ..T`, `args: ..Any`), and spread calls (`foo(..slice)`).
- **No closures:** nested procedures and procedure literals cannot capture local variables from enclosing procedures.
- `#force_inline` on a procedure or call site inlines direct non-recursive calls even in debug builds.
- `#cold` marks a procedure as unlikely to execute (uses `coldcc` / `preserve_most`). Cannot be combined with `#force_inline`.
- `#likely` and `#unlikely` annotate `if` conditions and `case` labels.
- `return #tail f(args);` enforces a guaranteed tail call (LLVM `musttail`, interpreter frame reuse) when ABI and lifetime rules are satisfied.

### Procedure Overloading

Multiple procedures with the same name at one lookup level form an overload set. Duplicate parameter signatures in the same scope are compile errors. Overload resolution ranks candidates by conversion cost (exact match = 0, untyped constant conversion = 1, widening/other implicit conversions > 1), breaking ties in favor of concrete procedures over polymorphic ones.

### Operator Overloading

User-defined types (`struct`, `union`, `enum`, `#type,distinct`) can overload operators with `operator <op> :: (...)`:

- Binary: `+`, `-`, `*`, `/`, `%`, `&`, `|`, `^`, `<<`, `>>`, `==`, `<`, `<=`, `>`, `>=`.
- Unary: `-`, `~`.
- Compound assignment: `+=`, `-=`, `*=`, `/=`, `%=`, `&=`, `|=`, `^=`, `<<=`, `>>=` (first parameter `*T`; falls back to binary operator if undefined).
- Subscript: `[]`, `[]=`, `*[]`.
- `operator ==` automatically provides `!=`.
- `#symmetric` matches both `(A, B)` and `(B, A)`.
- `=`, `&&`, and `||` cannot be overloaded.

### Generics and `#modify`

- Polymorphic parameters use `$`: `swap :: (a: *$T, b: *T) { ... }` or `TypedBuffer :: struct ($T: Type) { ... }`.
- Type arguments are inferred at the call site and monomorphized once per distinct argument tuple.
- `#modify { ... }` runs at compile time during instantiation to constrain or rewrite polymorphic parameters:

```seam
setPushConstants :: (frame: *Frame, value: $T)
#modify {
    return (cast(*TypeInfo) T).RuntimeSize <= 128, "push constants max 128 bytes";
} {
    // ...
}
```

## 10. Context and Allocators

### Implicit Context

Every Seam procedure (except `#c_call` and `#foreign`) receives an implicit pointer to a thread-local `Context` struct in register `R13` (on x86-64).

Modules extend `Context` at top level with `#add_context`:

```seam
#add_context FrameIndex: u64 = 0;
```

Default `Context` fields include `ThreadIndex`, `Allocator`, `TemporaryStorage`, `AllocLocation`, `RandomState`, `Logger`, `LoggerData`, and `AssertionFailed`.

### Allocator Protocol

All allocators implement `Allocator :: struct { Proc: AllocatorProc; Data: *void; }` with modes `.Allocate`, `.Resize`, `.Free`, `.FreeAll`, `.Mark`, `.Rewind`, and `.Caps`.

Standard allocators in `modules/Prelude/Memory`:

- `HEAP`: default `context.Allocator`, backed by C `malloc` / `realloc` / `free`.
- `Arena`: chunked bump allocator with `arenaInit`, `arenaMark`, `arenaRewind`, `arenaReset`, `arenaFree`.
- `VirtualArena`: virtual-memory arena backed by `OSMemory`, supporting stable addresses and in-place growth.
- `TEMP`: per-thread temporary storage (`tempMark`, `tempRewind`, `resetTemporaryStorage`, `withTempMark`, `tempCString`).
- `TrackingAllocator`: wraps any allocator, records `#caller_location` per allocation, detects invalid frees, and reports leaks (`trackingReport`).
- Scope macros: `withAllocator(a) { ... }`, `pushAllocator(a)`, `withTempMark { ... }`.

**Allocator parameter rule:** Every standard module procedure that allocates memory takes `allocator := context.Allocator` as its last parameter.

## 11. Threads and Atomics

- Built-in constant `OS` of type `OperatingSystem :: enum { Windows; Linux; MacOS; }`.
- `#thread_local` declares thread-local global variables.
- `Thread` module provides OS threads (`threadCreate`, `threadJoin`, `threadSleep`, `currentThreadId`), `Mutex`, `Condition`, `Semaphore`, and `Once`. A new thread inherits a copy of its parent's `Context` with a fresh `ThreadIndex`, its own `TemporaryStorage`, and a jumped `RandomState`.
- Starting threads inside `#run` is a compile-time/interpreter error.
- Atomic `#intrinsic` procedures in `Thread` (`atomicLoad`, `atomicStore`, `atomicExchange`, `atomicCompareExchangeStrong`, `atomicCompareExchangeWeak`, `atomicAdd`, `atomicSub`, `atomicAnd`, `atomicOr`, `atomicXor`, `atomicNand`, `atomicMin`, `atomicMax`, `atomicFence`, `cpuRelax`) accept a compile-time constant `MemoryOrder` (`.Relaxed`, `.Acquire`, `.Release`, `.AcqRel`, `.SeqCst`).

## 12. Compile-Time Execution and Metaprogramming

### `#run` and `#compile_time`

- `#run expr`, `#run -> T { ... }`, and `#run { ... }` execute in the IR interpreter during typechecking.
- Constant results are baked into the binary as constants or relocated global data.
- `#compile_time` marks procedures that exist only during compilation and cannot be called at runtime.
- `#assert cond;` evaluates `cond` at compile time and fails compilation if false.
- `#caller_location` evaluates to the `SourceCodeLocation` of the call site.

### Reflection

`typeInfo(T)` returns a `*TypeInfo` describing any type: primitives, pointers, relative pointers, arrays, slices, dynamic arrays, structs (with field names, offsets, types, and `@notes`), unions, enums, procedures, interfaces (`TypeInfoInterface`), and interface instances (`TypeInfoInterfaceInstance`).

### `#insert`, `Code`, and AST Rewriting

- `#insert expr;` pastes a compile-time `string` or `Code` value into the enclosing scope.
- `#code expr` and `#code { ... }` construct a hygienic `Code` AST value.
- `#unquote(x)` and `#unquote(..list)` splice `Code`, types, identifiers, or constants into `#code`.
- `TypedCode` macro parameters are typechecked in the caller's scope before the macro receives them, populating `.Type` on every `*CodeNode`.
- The `Compiler` module provides `compilerGetNodes`, `compilerGetCode`, `codeNodeChildren`, `codeRewrite`, `makeIdent`, `makeLiteral`, `makeCall`, `makeBlock`, and `makeProcedure`.

### Build Metaprograms and Workspaces

A build metaprogram (`Build.sm`) runs via `#run` and uses the `Compiler` module to create workspaces (`compilerCreateWorkspace`), configure `BuildOptions`, add files and generated strings (`addBuildFile`, `addBuildString`), intercept compilation messages (`compilerBeginIntercept`, `compilerWaitForMessage`, `compilerEndIntercept`), inspect `.Typechecked`, `.InterfaceInstance`, `.Phase`, and `.Complete` messages, and query `implementationsOf` or `checkAllImplementations`.

Declared compile-time inputs (`compilerReadFile`, `compilerListFiles`, `compilerGetEnv`) are recorded by the compiler and shown by `-trace-run`. Untracked `#foreign` calls in `#run` are also reported by `-trace-run`.

## 13. Macros

A procedure marked `#expand` is a hygienic macro expanded at the call site:

```seam
withAllocator :: (a: Allocator, body: Code) #expand {
    old := context.Allocator;
    context.Allocator = a;
    defer context.Allocator = old;
    #insert body;
}
```

- **Hygiene:** names declared inside the macro do not collide with caller names.
- **Backtick escape:** `` `name `` resolves or declares `name` in the caller's scope. `` `defer `` registers a defer in the caller's scope. `` `return `` returns from the caller's procedure.
- **`#caller_scope`:** a parameter `c: #caller_scope` binds implicitly to the caller's lexical scope, exposes caller bindings via `c.name`, and can be forwarded explicitly to nested `#expand` macros.
- **Trailing blocks:** when the last parameter of an `#expand` macro is `body: Code` or `body: TypedCode`, callers may pass a block directly after the call (`withAllocator(TEMP) { ... }` or `withTempMark { ... }`).
- **Statement substitution:** `#insert(name = code) body;` replaces occurrences of `name;` inside `body` with `code`. `#insert(break = break) body;` redirects `break` to the macro's loop.

## 14. Interfaces and Implementations

### Interface Files (`.smi`)

An interface file starts with `#interface Name;` or `#interface Name(params...);`, where `Name` matches the folder name. Parameters may be constants, types, or other interface constraints (`P: #interface "Platform"`).

| Member Kind | Interface Syntax | Implementation Requirement | User Access |
| --- | --- | --- | --- |
| Shared type | Full type definition | None | Full access; identical across all instances |
| Opaque type | `Device :: struct #opaque;` | Full struct definition | Pointer only (`*Device`) |
| Required constant | `IMPL_NAME :: string;` | Constant value of matching type | Compile-time constant |
| Required procedure | Signature without body | Exact matching body (or `#signature`) | Callable |
| Default procedure | Body marked `#default` | Optional override | Callable |
| Optional procedure | Signature marked `#optional` (and optional `#required_if CONST`) | Optional (required if `#required_if` is true) | Guarded with `#if #exists(...)` |
| Compile-time procedure | Signature marked `#compile_time` | Compile-time body | Callable in `#run` only |

Interfaces may also contain `#insert` declarations (generated before implementation checks).

### Implementations (`.sm`)

An implementation file starts with `#implements Interface, "ImplName";` (or `#implements Interface, "ImplName"(implParams...);`), where `ImplName` matches the file name (`Null.sm`) or subfolder name (`Vulkan/Vulkan.sm`).

- Implementations are **sealed**: declarations not present in the `.smi` file are invisible to callers.
- `#where cond;` gates whether an implementation is valid for the target and parameters.
- `#signature` shorthand (`createDevice :: #signature { ... }`) inherits the parameter and result signature from the interface.

### Binding and Type Identity

- **Static binding (Phase 3):** `Gfx :: #import "Gfx"(impl = "Software", P = Plat);`. Zero runtime overhead.
- **Instance identity:** two imports with the same interface, impl, and arguments produce the same instance unless `#distinct` is appended (`M2 :: #import "FileSystem"(impl = "Memory") #distinct;`).
- **Type identity:** shared types are identical across all instances of an interface (`Ref.Color == Real.Color`). Opaque types are distinct per instance (`Ref.Buffer != Real.Buffer`) with no implicit conversion.
- **Generic over instances:** `run :: ($G: #interface "Gfx", d: *G.Device)` instantiates once per interface instance.
- **Lifecycle annotations:** `#creates`, `#creates(when = ok)`, `#destroys(param)`, and `#borrows` are checked at compile time on interface procedures.
- **Conformance tests:** `@test` procedures with one `$G: Interface` parameter are collected by the `Testing` module and run against every implementation returned by `implementationsOf`.

### Planned Interface Features (Phases 5 and 6)

- **Phase 5 (`#dynamic` binding):** `#import "Gfx"(impl = #dynamic .["Vulkan", "D3D12"])` generates a runtime dispatch table (`Impl`, `available`, `select`, `selected`, `unselect`, `has`, `#probe`, `#on_unselect`, live-object leak checks from `#creates`/`#destroys`, compile-time guard checks for `#optional` procs).
- **Phase 6:** `#forward inner;` declaration-level wrapper forwarding, `#export_instance` C API generation, and `#plugin` runtime dynamic library loading with hot reload.

## 15. C Interop

- `#library "name"` links a project static or dynamic library; `#system_library "name"` links a system library (`libc`, `kernel32`, `ws2_32`, etc.).
- `#foreign LIB` or `#foreign LIB "c_symbol"` declares a C function.
- `#c_variadic` marks variadic C functions (applying C default argument promotions).
- `#c_call` declares a Seam procedure with the target C calling convention and no implicit `context`. Callbacks from C restore a saved context using `push_context`.
- `#export "c_name"` exports a Seam procedure symbol for shared (`-build-mode dll`) or static (`-build-mode lib`) libraries.
- `#foreign` calls from `#run` execute through `libffi` using the dynamic form of the library.

## 16. Seam ABI

All non-`#c_call` procedures follow the Seam ABI so objects produced by the LLVM backend and the future Seam backend link together.

### Value Classification (8-byte Parts)

- Values of size 0 have no parts.
- Values of 1 to 16 bytes are split into one or two 8-byte parts. A part containing only `f32`/`f64` bytes is class `SSE`; every other part is class `INTEGER`.
- Values larger than 16 bytes are passed by read-only pointer (callee copies only on write or address-of) and returned via a hidden destination pointer passed before declared parameters.

### Registers (x86-64)

| Role | Windows x64 | System V (Linux x64) |
| --- | --- | --- |
| Argument registers | 4 positional slots: `RCX`/`XMM0`, `RDX`/`XMM1`, `R8`/`XMM2`, `R9`/`XMM3` | `INTEGER`: `RDI`, `RSI`, `RDX`, `RCX`, `R8`, `R9`; `SSE`: `XMM0` to `XMM7` |
| Result registers | `RAX`, `RDX`, `XMM0`, `XMM1` | `RAX`, `RDX`, `XMM0`, `XMM1` |
| Context pointer | `R13` (callee-saved, LLVM `swiftself`) | `R13` (callee-saved, LLVM `swiftself`) |
| Stack alignment | 16-byte aligned at call, 32-byte shadow space | 16-byte aligned at call, 128-byte red zone |

## 17. Standard Modules and CLI Reference

### Standard Modules (`modules/`, zlib license)

| Module | Kind | Purpose |
| --- | --- | --- |
| `Prelude/Memory` | Prelude | `Allocator`, `HEAP`, `Arena`, `VirtualArena`, `TEMP`, `TrackingAllocator`, `withAllocator`, `withTempMark`, `pushAllocator` |
| `Prelude/Rand` | Prelude | Per-thread `context.RandomState` and deterministic PRNG |
| `Core` | Module | `print`, `tprint`, `sprint`, `aprint`, `StringBuilder`, `typeToString`, `assert`, `log`, `logError`, `CLI` |
| `Strings` | Module | ASCII byte classes, search, compare, trim, `cut`, `split` and `splitLines` iteration, `join`, `replaceAll`, case, integer parsing; UTF-8 decode, encode, validation, codepoint iteration |
| `Math` | Module | Scalar math (`#intrinsic` ops), `Vec2`/`Vec3`/`Vec4`, `Mat2`/`Mat3`/`Mat4`, `Complex`, `Quat` |
| `Thread` | Module | Threads, `Mutex`, `Condition`, `Semaphore`, `Once`, atomic `#intrinsic` operations |
| `OSMemory` | Interface | Page-level virtual memory (`win32`, `posix`) |
| `FileSystem` | Interface | File and directory I/O (`OS`, `Memory`) |
| `Clock` | Interface | Monotonic/wall clocks and `sleepPrecise` (`OS`, `Fixed`) |
| `Random` | Interface | Entropy source (`OS`, `Fixed`) |
| `Net` | Interface | TCP and UDP sockets (`OS`, `Memory`) |
| `HashMap` | Interface | Generic hash map (`SwissSWAR`, `BackwardShift`, `LinearTombstone`) |
| `SOA` | Module | Struct-of-arrays container built with `#insert` and reflection |
| `Compiler` | Module | Workspaces, build options, messages, `Code` AST API, declared input helpers |
| `Testing` | Module | `@test` collection, conformance runner, `expect` / `expectEq` / ... helpers |

### Compiler CLI (`seam`)

- `seam tokens <file>`: dump lexer tokens.
- `seam parse <file>`: dump parsed AST.
- `seam check <file|dir>`: parse all `.sm` and `.smi` files.
- `seam typecheck <file>`: typecheck a program.
- `seam ir <file>`: print Seam IR.
- `seam lir <file>`: print Lowered IR.
- `seam expand <file>`: print source after `#insert`, macros, and generated interfaces.
- `seam explain-call <file> <name>`: explain overload resolution for calls to `<name>`.
- `seam run <file>`: compile with LLVM and execute.
- `seam build <file> [-o <path>] [-release] [-build-mode exe|dll|lib] [-module-path <dir>] [-trace-run] [-profile-run] [-Werror] [-no-warnings] [- arg...]`: build a program or run a build metaprogram.
- `seam test-suite`: run `tests/run`, `tests/build`, and `tests/error`.
- `seam fuzz`: differential fuzzer comparing the IR interpreter and LLVM backend.

## 18. Formal Language Definition

This section gives the formal lexical grammar, context-free syntax (EBNF), static semantics (type system and interface conformance), and dynamic semantics (evaluation and trap rules) for Seam Phases 1 to 4.

### 18.1 Meta-Notation

The grammar uses Extended Backus-Naur Form (EBNF):

- `A ::= rhs` defines non-terminal `A`.
- `a b` denotes sequence; `a | b` denotes alternation.
- `[ a ]` denotes optional occurrence (0 or 1 times).
- `{ a }` denotes repetition (0 or more times).
- `( ... )` groups alternatives.
- `"..."` denotes a literal terminal token or character sequence.
- `c1 .. c2` denotes an inclusive Unicode scalar range; `~set` denotes any character not in `set`.

### 18.2 Formal Lexical Grammar

```ebnf
TokenStream   ::= { Trivia | Token } EOF ;
Trivia        ::= Whitespace | LineComment | BlockComment ;

Whitespace    ::= " " | "\t" | "\r" | "\n" ;
LineComment   ::= "//" { ~("\n" | EOF) } ;
BlockComment  ::= "/*" { BlockComment | ~("*/" | EOF) } "*/" ;

Token         ::= Keyword | Ident | IntLit | FloatLit | StringLit
                | RawStringLit | Directive | Note | Operator | Punct ;

Letter        ::= "a".."z" | "A".."Z" | "_" ;
Digit         ::= "0".."9" ;
HexDigit      ::= Digit | "a".."f" | "A".."F" ;
BinDigit      ::= "0" | "1" ;
OctDigit      ::= "0".."7" ;

Ident         ::= Letter { Letter | Digit } ;

IntLit        ::= "0" ( "x" | "X" ) HexDigit { HexDigit | "_" }
                | "0" ( "b" | "B" ) BinDigit { BinDigit | "_" }
                | "0" ( "o" | "O" ) OctDigit { OctDigit | "_" }
                | Digit { Digit | "_" } ;

FloatLit      ::= Digit { Digit | "_" } "." Digit { Digit | "_" } [ Exponent ]
                | Digit { Digit | "_" } Exponent ;
Exponent      ::= ( "e" | "E" ) [ "+" | "-" ] Digit { Digit | "_" } ;

StringLit     ::= "\"" { Escape | ~("\"" | "\\" | "\n") } "\"" ;
Escape        ::= "\\" ( "n" | "r" | "t" | "\\" | "\"" | "0" | "%"
                       | "x" HexDigit HexDigit ) ;

RawStringLit  ::= "#string" { " " | "\t" } Ident "\n"
                  { RawChar } "\n" Ident ;

Directive     ::= "#" Ident ;
Note          ::= "@" Ident ;

Keyword       ::= "if" | "else" | "then" | "ifx" | "for" | "return"
                | "defer" | "errdefer" | "or_return" | "or_else" | "or_break"
                | "case" | "break" | "continue" | "struct" | "union"
                | "enum" | "enum_flags" | "using" | "cast" | "xx"
                | "null" | "true" | "false" | "push_context" | "operator" ;

Punct         ::= "(" | ")" | "{" | "}" | "[" | "]" | "," | ";" | ":"
                | "::" | ":=" | "." | ".." | "..<" | "..=" | "->" | "$" | "`" ;

Operator      ::= "=" | "==" | "!=" | "<" | "<=" | ">" | ">="
                | "+" | "-" | "*" | "/" | "%" | "&" | "|" | "^" | "~" | "!"
                | "&&" | "||" | "<<" | ">>"
                | "+=" | "-=" | "*=" | "/=" | "%="
                | "&=" | "|=" | "^=" | "<<=" | ">>=" ;
```

Reserved keywords take precedence over `Ident`. Maximal munch resolves overlapping punctuation and operators (for example `..=` before `..`, `::` before `:`). In `StringLit`, `\%` produces the byte `0x10` (ASCII DLE).

### 18.3 Formal Context-Free Grammar

#### Files, Statements, and Declarations

```ebnf
File          ::= { Stmt } EOF ;

Stmt          ::= Block
                | IfStmt
                | ForStmt
                | ReturnStmt
                | DeferStmt
                | BranchStmt
                | UsingStmt
                | PushContextStmt
                | OperatorDecl
                | DirectiveStmt
                | BacktickStmt
                | SimpleStmt [ ";" ] ;

Block         ::= "{" { Stmt } "}" ;

SimpleStmt    ::= ExprList [ DeclTail | AssignTail ] ;

DeclTail      ::= "::" ExprList { Note }
                | ":=" ExprList { Note }
                | ":" Type [ "=" ExprList | ":" ExprList ]
                  { BitsDirective | FlagDirective | Note } ;

AssignTail    ::= AssignOp ExprList ;
AssignOp      ::= "=" | "+=" | "-=" | "*=" | "/=" | "%="
                | "&=" | "|=" | "^=" | "<<=" | ">>=" ;

OperatorDecl  ::= "operator" OverloadOp "::" ProcLit ;
OverloadOp    ::= "+" | "-" | "*" | "/" | "%" | "&" | "|" | "^" | "<<" | ">>"
                | "~" | "==" | "<" | "<=" | ">" | ">="
                | "+=" | "-=" | "*=" | "/=" | "%="
                | "&=" | "|=" | "^=" | "<<=" | ">>="
                | "[" "]" | "[" "]" "=" | "*" "[" "]" ;

IfStmt        ::= [ "#complete" ] "if" [ BranchHint ] Expr "==" "{" { CaseClause } "}"
                | "if" [ BranchHint ] Expr Stmt [ "else" Stmt ] ;

CaseClause    ::= "case" [ BranchHint ] [ ExprList ] ";" { Stmt } ;
BranchHint    ::= "#likely" | "#unlikely" ;

ForStmt       ::= "for" [ "*" ] [ "<" [ "=" Expr ] ]
                  [ Ident [ "," Ident ] ":" ] Expr Stmt ;

ReturnStmt    ::= "return" [ ExprList ] ";" ;
DeferStmt     ::= ( "defer" | "errdefer" ) Stmt ;
BranchStmt    ::= ( "break" | "continue" ) [ Ident ] ";" ;
UsingStmt     ::= "using" Stmt ;
PushContextStmt ::= "push_context" Expr Block ;
BacktickStmt  ::= "`" ( DeferStmt | ReturnStmt | SimpleStmt [ ";" ] ) ;
```

#### Directives

```ebnf
DirectiveStmt ::= "#if" Expr Stmt [ "else" Stmt ]
                | "#import" StringLit [ "(" ArgList ")" ] [ "#distinct" ] ";"
                | "#load" StringLit ";"
                | "#module_parameters" "(" FieldList ")" ";"
                | "#scope_file" [ ";" ]
                | "#scope_export" [ ";" ]
                | "#interface" Ident [ "(" FieldList ")" ] ";"
                | "#implements" Ident "," StringLit [ "(" FieldList ")" ] ";"
                | "#where" Expr ";"
                | "#assert" Expr [ "," Expr ] ";"
                | "#add_context" SimpleStmt ";"
                | "#run" ( "->" Type Block | Block | Expr ";" )
                | "#insert" [ "(" InsertBindList ")" ] Expr [ ";" ]
                | "#no_bounds_check" Stmt
                | "#no_warnings" [ "(" ArgList ")" ] ( ";" | Stmt ) ;

InsertBindList ::= InsertBind { "," InsertBind } ;
InsertBind    ::= ( Ident | "break" ) "=" ( "break" | Block | Expr ) ;

FlagDirective ::= "#thread_local" | "#distinct" ;
BitsDirective ::= "#bits" Expr ;
Note          ::= "@" Ident [ "(" ArgList ")" ] ;
```

#### Expressions

Expression precedence is encoded from lowest (`Expr`) to highest (`PrimaryExpr`):

```ebnf
ExprList      ::= Expr { "," Expr } ;

Expr          ::= IfxExpr
                | StaticIfExpr
                | RangeExpr ;

IfxExpr       ::= "ifx" Expr "==" "{" { CaseClause } "}"
                | "ifx" Expr "then" Expr "else" Expr
                | "ifx" Expr "else" Expr ;

StaticIfExpr  ::= "#if" Expr "then" Expr "else" Expr ;

RangeExpr     ::= OrElseExpr [ ( "..<" | "..=" ) OrElseExpr ] ;
OrElseExpr    ::= LogicalOrExpr { "or_else" LogicalOrExpr } ;
LogicalOrExpr ::= LogicalAndExpr { "||" LogicalAndExpr } ;
LogicalAndExpr ::= CompareExpr { "&&" CompareExpr } ;
CompareExpr   ::= AddExpr { ( "==" | "!=" | "<" | "<=" | ">" | ">=" ) AddExpr } ;
AddExpr       ::= MulExpr { ( "+" | "-" | "|" | "^" ) MulExpr } ;
MulExpr       ::= UnaryExpr { ( "*" | "/" | "%" | "&" | "<<" | ">>" ) UnaryExpr } ;

UnaryExpr     ::= ( "-" | "!" | "~" | "*" | "xx" | "`" ) UnaryExpr
                | "cast" "(" Type ")" UnaryExpr
                | "#force_inline" UnaryExpr
                | "#tail" UnaryExpr
                | "#procedure_of_call" UnaryExpr
                | PostfixExpr ;

PostfixExpr   ::= PrimaryExpr { PostfixOp } ;
PostfixOp     ::= "(" [ ArgList ] ")" [ Block ]
                | "[" Expr [ ( "..<" | "..=" ) Expr ] "]"
                | "." Ident
                | "." "*"
                | "." "{" [ ArgList ] "}"
                | "." "[" [ ArgList ] "]"
                | "or_return"
                | "or_break" ;

PrimaryExpr   ::= Ident
                | "$" Ident
                | IntLit | FloatLit | StringLit | RawStringLit
                | "true" | "false" | "null"
                | "." Ident
                | "." "{" [ ArgList ] "}"
                | "." "[" [ ArgList ] "]"
                | "(" Expr ")"
                | ProcLit
                | StructType | UnionType | EnumType | ArrayType
                | RelativePtrType
                | DirectiveExpr ;

ArgList       ::= Arg { "," Arg } [ "," ] ;
Arg           ::= [ Ident "=" ] [ ".." ] Expr ;

DirectiveExpr ::= "#import" StringLit [ "(" ArgList ")" ] [ "#distinct" ]
                | "#interface" StringLit
                | "#library" StringLit
                | "#system_library" StringLit
                | "#type" [ "," "distinct" ] Type
                | "#run" ( "->" Type Block | Block | Expr )
                | "#code" ( Block | Expr )
                | "#unquote" "(" [ ".." ] Expr ")"
                | "#compiles" "(" Expr ")"
                | "#exists" "(" Expr ")"
                | "#caller_location"
                | "#caller_scope"
                | "#signature" Block ;
```

#### Types and Procedure Definitions

```ebnf
Type          ::= "*" Type
                | RelativePtrType
                | ArrayType
                | StructType
                | UnionType
                | EnumType
                | ProcType
                | ".." Type
                | "#type" [ "," "distinct" ] Type
                | "#interface" StringLit
                | "#caller_scope"
                | "$" Ident
                | QualifiedIdent [ "(" ArgList ")" ] ;

QualifiedIdent ::= Ident { "." Ident } ;

RelativePtrType ::= "~" [ Type ] Type ;
ArrayType     ::= "[" ( ".." | [ Expr ] ) "]" Type ;

StructType    ::= "struct" [ "(" FieldList ")" ] { StructDirective }
                  ( ";" | "{" { Stmt } "}" ) ;
StructDirective ::= "#opaque" | "#c_layout" | "#no_copy" ;

UnionType     ::= "union" [ "(" FieldList ")" ] { StructDirective }
                  "{" { Stmt } "}" ;

EnumType      ::= ( "enum" | "enum_flags" ) [ Type ] "{" { Stmt } "}" ;

ProcType      ::= "(" [ FieldList ] ")" [ "->" ResultList ] { ProcDirective } ;
ProcLit       ::= ProcType [ ModifyClause ] ( Block | ";" ) ;

ModifyClause  ::= "#modify" Block ;

ProcDirective ::= "#expand" | "#compile_time" | "#compiler" | "#intrinsic"
                | "#force_inline" | "#cold" | "#no_bounds_check"
                | "#no_warnings" [ "(" ArgList ")" ]
                | "#c_call" | "#c_variadic" | "#symmetric"
                | "#default" | "#optional" | "#required_if" Expr
                | "#creates" [ "(" "when" "=" Ident ")" ]
                | "#destroys" "(" Ident ")" | "#borrows"
                | "#foreign" Ident [ StringLit ]
                | "#export" [ StringLit ] ;

FieldList     ::= Field { "," Field } [ "," ] ;
Field         ::= [ "using" ] [ "$" ] Ident { "," [ "$" ] Ident }
                  ( ":" Type [ "=" Expr ] | ":=" Expr )
                | Type ;

ResultList    ::= Result { "," Result } ;
Result        ::= [ Ident ":" ] Type ;
```

### 18.4 Formal Static Semantics

#### Type Universe

Let `T` be the universe of Seam types:

```text
τ ::= void | bool | string | Any | Type | Code | TypedCode
    | s8 | s16 | s32 | s64 | u8 | u16 | u32 | u64 | f32 | f64
    | *τ | ~(δ) τ                       (δ ∈ {s8, s16, s32, s64}, default s32)
    | [n] τ | [] τ | [..] τ             (n ∈ ℕ)
    | struct_id(F) | union_id(F)        (nominal, unique definition id)
    | enum_id(β, E) | flags_id(β, E)    (nominal, backing integer β)
    | distinct_id(τ)                    (nominal wrapper over τ)
    | proc(P → R, cc)                   (cc ∈ {Seam, C}, variadic flag)
    | iface(I)                          (interface constraint #interface "I")
    | inst(I, impl, A, k)               (interface instance; fresh k if #distinct)
    | opaque(inst, id)                  (opaque struct belonging to inst)
```

Untyped constants have pseudo-types `untyped_int(v)`, `untyped_float(v)`, `untyped_bool(b)`, `untyped_string(s)`.

#### Type Equivalence (`τ₁ ≡ τ₂`)

1. Primitives are equal iff identical (`int ≡ s64`, `float ≡ f32`).
2. Nominal types (`struct_id`, `union_id`, `enum_id`, `flags_id`, `distinct_id`) are equal iff their definition identities `id` (and monomorphized type arguments, if polymorphic) are identical.
3. Composite types (`*τ`, `~(δ) τ`, `[n] τ`, `[] τ`, `[..] τ`, `proc`) are equal structurally iff their constructors, sizes/conventions, and component types are equivalent.
4. **Shared interface types:** a non-opaque type `T` declared in `I.smi` has a single identity `id` owned by `I` (parameterized only by arguments `T` depends on), so for any two instances `G₁, G₂` of `I`, `G₁.T ≡ G₂.T`.
5. **Opaque interface types:** `opaque(inst₁, id) ≡ opaque(inst₂, id)` iff `inst₁ = inst₂` and `id₁ = id₂`. Two imports of `I` produce equal instances iff `(I, impl, A)` are identical and neither import carries `#distinct`.

#### Implicit Conversion (`τ₁ ⪯ τ₂`) and Overload Cost

`τ₁ ⪯ τ₂` holds iff one of the following rules applies:

| Rule | Condition | Overload Cost |
| --- | --- | --- |
| Identity | `τ₁ ≡ τ₂` | `0` |
| Untyped default | `τ₁` is untyped and `τ₂` is its default type | `0` |
| Untyped representable | `τ₁` is untyped and `v` is representable in `τ₂` (integers: `min(τ₂) ≤ v ≤ max(τ₂)`; floats to int: `frac(v) = 0`) | `1` |
| Same-sign int widening | `τ₁, τ₂` both signed or both unsigned and `width(τ₁) < width(τ₂)` | `2` |
| Float widening | `τ₁ ≡ f32` and `τ₂ ≡ f64` | `2` |
| Null pointer | `τ₁ = null` and `τ₂ ∈ {*τ, ~(δ) τ, proc(...)}` | `2` |
| Pointer to `*void` | `τ₁ ≡ *τ` and `τ₂ ≡ *void` | `2` |
| Slice decay | `τ₁ ∈ {[n] τ, [..] τ}` and `τ₂ ≡ [] τ` | `2` |
| Any boxing | `τ₂ ≡ Any` and `τ₁` is a concrete value type | `2` |
| Code decay | `τ₁ ≡ TypedCode` and `τ₂ ≡ Code` | `2` |

Given overload set `S` and argument types `(α₁, …, αₙ)`, candidate `f ∈ S` is viable if arguments match positional, named, default, variadic, and polymorphic parameters (and `#modify` succeeds). Candidate `f` beats `g` iff:

1. `max_i cost(αᵢ, paramᵢ(f)) < max_i cost(αᵢ, paramᵢ(g))`, or on tie `∑_i cost(αᵢ, paramᵢ(f)) < ∑_i cost(αᵢ, paramᵢ(g))`;
2. On equal cost, concrete `f` beats polymorphic `g`.

If no single viable candidate strictly beats all others, the call is a compile error.

#### `#no_copy` Ownership Rule

Let `nocopy(τ)` hold if `τ` is a `#no_copy` struct or a struct/array/union transitively containing a `#no_copy` field. For any expression `e` of type `τ` with `nocopy(τ)`:

- `e` may be used as a value only if `e` is a fresh rvalue (compound literal, call result, or `move(x)` where `x` is an addressable lvalue).
- Copying an lvalue `x` (assignment, parameter passing by value, `return x`) without `move(x)` is a compile error.
- Taking `*x` or reading/writing fields through `*τ` does not copy `τ` and is always permitted.

#### `#scope_file` Export Rule

Let `private(τ)` hold if `τ` is a `#scope_file` nominal type or transitively contains one (through pointers, relative pointers, arrays, slices, dynamic arrays, procedure parameters/results, or polymorphic struct arguments). For any exported procedure `f :: (P) -> R`, `∀ r ∈ R: ¬private(r)`.

#### Interface Conformance (`Γ ⊢ Impl ⊨ I(A)`)

An implementation `Impl` conforms to interface `I` instantiated with arguments `A` iff:

1. Every `#where e` gate in `Impl` evaluates to `true` under `A` and target `OS`.
2. Every required constant `C :: τ` in `I` is defined in `Impl` as a compile-time constant `v` with `type(v) ⪯ τ`.
3. Every opaque type `T :: struct #opaque` in `I` is defined in `Impl` as a complete `struct` type.
4. Every required procedure `p :: sig` in `I` is defined in `Impl` (explicitly or via `#signature`) with identical parameter types, parameter names, result types, result names, and calling convention.
5. Every `#optional` procedure `p` with `#required_if K` is defined in `Impl` whenever `K` evaluates to `true` in `Impl`.
6. Every `#default` procedure overridden in `Impl` matches the interface signature exactly.
7. **Sealing:** for code outside `Impl`, member lookup `G.m` succeeds iff `m` is declared in `I.smi` (under active `#if` branches and `#insert` expansions).

### 18.5 Formal Dynamic Semantics

#### Machine State and Memory Model

Execution operates on a state `⟨σ, κ, ρ⟩`:

- `σ : Addr → Byte` is a flat byte-addressed memory store with allocation extents and read-only segments (string literals and constant data).
- `κ` is the current thread's `Context` pointer (passed implicitly in `R13` in compiled code).
- `ρ` is the current stack frame's lexical binding environment (local slots and register values).

**Zero initialization:** allocating any local slot `x : τ` writes `sizeOf(τ)` zero bytes to `σ`, then evaluates default field initializers of `τ` in declaration order.

#### Defined Arithmetic, Division, Shifts, and Bounds

Let `w = width(τ)` in bits:

- **Integer `+`, `-`, `*`, unary `-`:** computed modulo `2^w` in two's complement.
- **Integer `/` and `%`:**
  - If `b = 0`: `Trap("division by zero")` in debug, release, and interpreter.
  - If signed and `a = -2^(w-1)` and `b = -1`: `a / b ↦ -2^(w-1)` and `a % b ↦ 0` in all modes.
- **Shifts `a << k`, `a >> k`:**
  - In debug builds and interpreter: if `k < 0` or `k ≥ w`, `Trap("shift out of range")`.
  - In release builds: effective shift count is `k & (w - 1)`.
  - `>>` is arithmetic (sign-extending) for signed types and logical (zero-filling) for unsigned types.
- **Indexing `a[i]` (array, slice, string of length `n`):**
  - In debug builds and interpreter (unless `#no_bounds_check`): if `i < 0` or `i ≥ n`, `Trap("index out of bounds")`.
  - In release builds (or under `#no_bounds_check`): no runtime check is emitted.

#### Scope Exit, `defer`, `errdefer`, and `#tail`

Each lexical block maintains a LIFO stack of deferred actions `(stmt, is_err)`.

- On normal scope exit, `break`, or `continue`: every action with `is_err = false` runs in LIFO order.
- On `return e₁, …, eₘ`: first `e₁, …, eₘ` are evaluated into result values `v₁, …, vₘ`. Let `failed` be `true` iff `m ≥ 1` and `vₘ` is `false` (for `bool`) or non-zero (for an error enum). Then for every enclosing block up to the procedure body, each action runs in LIFO order if `¬is_err ∨ failed`. Finally `v₁, …, vₘ` are returned.
- On `return #tail f(a₁, …, aₖ)`: arguments are evaluated, the current stack frame is replaced in-place by `f`'s frame, and control jumps to `f` (valid only when no `defer`/`errdefer` or `push_context` is active and ABI parts match).

#### Compile-Time Staging (`#run`)

A `#run` expression lowers the reachable subgraph of procedures and globals to Seam IR and executes it in the IR interpreter with a fresh machine `⟨σ_ct, κ_ct, ρ_ct⟩` subject to step and memory limits:

- Allocations through `context.Allocator` and `TEMP` live in `σ_ct`.
- If `#run` returns a value `v : τ`, pointers reachable from `v` into `σ_ct` are serialized into relocated constant data globals in the target module.
- `#foreign` calls in `#run` resolve dynamic symbols through `libffi` and are recorded as untracked inputs; thread creation (`CreateThread`, `_beginthreadex`, `pthread_create`) traps immediately.

