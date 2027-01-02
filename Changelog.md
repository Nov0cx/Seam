# Changelog

All notable changes to Seam are recorded in this file.

## Unreleased

## v0.7.0 (2027-01-02)

### Language and compiler
- Add `seam changelog` to print the changelog embedded in a release build.
- Support `Field.Name = value;` for default values of nested struct fields, and allow `#run` results as field defaults.
- Return the plain name from `#procedure_name` in polymorphic and overloaded procedures.
- Report an error when taking the address of an unaligned `#pack` field, and copy a `#pack` field passed by reference.
- Reject `xx` conversions between pointers to types of two interface instances.
- Require `;` after statements that end with `}`.
- Bind `defer` in an inserted string to the enclosing scope.
- Check `or_break` reachability, reject enum values without a member in complete `switch` statements, and check constant indices and shifts.
- Trap on reads through `null` in all builds, and copy structs read before a vector store into them.
- Report an error for a `#tail` call of an `#expand` macro, for exported polymorphic and `#foreign` procedures that return a `#scope_file` type, for polymorphic impl procedures whose results do not match the interface, and for `$N: P` parameters with a type that is not permitted, also without a call.
- Report ambiguous overloads in procedure values, and select an overload in index assignments, `or_else` and `ifx` switches.
- Make declarations from `#if`, `#insert` and `#import` hide an import for all uses of the name.
- Use the bound type `T` in `$n: T`, and give a type for `ifx` with a constant condition and two types.
- Accept constant casts of `bool`, `string` and `null`, global initializers that use their own address, `switch` as an operand, and array and struct constants of an interface from `#run`.
- Skip `#optional` overloads that an impl omits, and correct `#exists` for them.
- Apply `#no_bounds_check` to `#expand` procedures, give the file of the macro for `#caller_location` in a macro body, and do not run a `` `defer `` after the only exit of a macro.
- Keep the target of relative pointers in `ifx`, `or_else`, inlined bodies and macros.
- Correct the System V layout of `#bits` fields in `#pack` structs, and the calling convention of `#pack` structs.
- `#export_instance`: keep `#pack` and `#align` in the C header, rename C and C++ keywords, and report C symbols that are not unique.
- `#plugin`: report array parameters and results by value as errors, and load plugins from paths that are not ASCII on Windows.
- `#run`: use the CPU features of the target, write the error output again on a cache hit, and correct stops of the compiler with `#plugin`, Seam procedures passed to C and indirect `#c_variadic` calls.
- Check the range of floats in `Simd.castLanes`, and mask SIMD lane indices that are out of range.
- `seam check`: report the errors of the other files when one file cannot be read.
- `seam update`: keep the old files when an install did not complete.
- `seam run`: accept a negative exit code of the program on Windows.
- Include `LIBRARY_PATH` and the other variables of the clang driver in the key of the link cache.

### Standard modules and tools
- `HashMap`: free the old table after the last read of the arguments in `set` and `getOrPut`.
- `Sort`: prevent an inconsistent comparison from writing before the slice.
- `JSON`, `XML`, `Image`, `Model`, `Font`: add limits and linear-time parsing for nested paths, entity chains, AVIF frames, Draco groups, and glyph substitutions.
- `LSP`: keep an import in Organize when it shares its lines with other code.
- `LSP`: drop unsaved checks at a close, keep the diagnostics of each open program, and check the files of each `Build.sm` entry and impls with required parameters.
- `LSP`: show types and signatures in Seam syntax, and list enum members without a value and declarations in `#if`.
- `LSP`: do not offer "Extract to a variable" when it changes the order of calls and reads, and put the comma of a new field before a comment.
- `HashMap`: use only the bytes up to `Count` of a `FixedString` key.
- `HashMap`, `SOA`: keep the target of relative pointers when elements move.
- `Memory`: align the address in the virtual arena, also above the page size.
- `Strings`: report an assertion failure when a `SmallString` gets no memory.
- `Heap`: stop at a free or resize of a block that was never given out (`CHECKS`), and give zeroed memory after `mlock` and `mlockall` on Linux.
- `Sort`: sort elements with relative pointers inside the slice.
- `Math`: give exact results of `log2` and `log10` for powers of 2 and 10.
- `Solver`: reject matrices that are not finite in QR, SVD and the eigenvalue solvers.
- `Testing`: report a `@test` parameter that the runner cannot fill at the test.
- `Process`: on Linux and macOS, keep the output of a program when the standard streams are closed, and give the exit code -1 when the OS does not give one. `arguments` allocates each string on each OS.
- `Net`: listen again on a port immediately after a server stops on Linux and macOS.
- `FileSystem`: read pipes and `/proc` files with `readEntireFile`, and resolve `/`, `.`, `..` and the empty path in `Memory` as in `OS`.
- `Window`: on Linux, add `KeyRepeat` events, text input for the number pad and all keyboard layouts (X11), UTF-8 titles and the hidden cursor (X11), and free the buffers after a resize (Wayland).
- `JSON`: keep a `SchemaSet` unchanged after an error, compare duplicate keys in their order, and give `OutOfRange` for a number that is too large for a float field.
- `XML`: declare UTF-8 in written documents, write `?>` in an instruction as `? >`, and accept parameter entities that reference other ones.
- `Regex`: match `^` and `$` with `MultiLine` at U+2028 and U+2029.
- `CBindings`: expand macro calls on several lines, chained `##` and macros that give macro names; support `enum E : T` and `typedef struct Foo *Foo;`; give a message for calling conventions that Seam does not have; give equal Seam names a `_` suffix.
- `Shader`: accept `~` and `>>` in constants, rename locals and entries that are reserved words of the target, and add `entryPointName`.
- `Shader`: correct the reuse of loop indices, the order of compound assignments, `u64` casts and constants that mix floats and integers.
- `Vulkan`: correct the value of `NO_REFERENCE_PICTURE`.
- `Model`: check all indices before a scene is written, give different images with one path different files, and correct OBJ winding, MTL paths and faces that draw nothing.
- `Model`, `UI`: `allocator` is the last parameter of `computeTangents`, `bidiResolveParagraph` and `bidiResolveLineBytes`. Change calls that pass it by position.

## v0.6.1 (2027-01-01)

- Support casts between procedure types and `*void`, and trap on calls through the wrong procedure type in debug builds and `#run`.
- Expand LSP support with call hierarchy, folding, selection ranges, links, token deltas, snippets, watched files, workspace symbols, extract variable/procedure, inline variable, and inactive `#if` branches.

## v0.6.0 (2026-12-31)

- Add `seam update` to replace an installed release with the latest release (`-check` checks for updates).
- Make operators, `forExpansion`, and imports in a macro body hygienic.
- Add LSP snapshot caching, expansion previews, and refactoring improvements for bare imports and file moves.
