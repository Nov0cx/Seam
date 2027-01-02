# Changelog

All notable changes to Seam are recorded in this file.

## Unreleased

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

### Standard modules and tools
- `HashMap`: free the old table after the last read of the arguments in `set` and `getOrPut`.
- `Sort`: prevent an inconsistent comparison from writing before the slice.
- `JSON`, `XML`, `Image`, `Model`, `Font`: add limits and linear-time parsing for nested paths, entity chains, AVIF frames, Draco groups, and glyph substitutions.
- `LSP`: keep an import in Organize when it shares its lines with other code.
- `LSP`: drop unsaved checks at a close, keep the diagnostics of each open program, and check the files of each `Build.sm` entry and impls with required parameters.
- `LSP`: show types and signatures in Seam syntax, and list enum members without a value and declarations in `#if`.
- `LSP`: do not offer "Extract to a variable" when it changes the order of calls and reads, and put the comma of a new field before a comment.
- `HashMap`: use only the bytes up to `Count` of a `FixedString` key.
- `Memory`: align the address in the virtual arena, also above the page size.
- `Strings`: report an assertion failure when a `SmallString` gets no memory.
- `Heap`: stop at a free or resize of a block that was never given out (`CHECKS`), and give zeroed memory after `mlock` and `mlockall` on Linux.
- `Sort`: sort elements with relative pointers inside the slice.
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
- `Model`: check all indices before a scene is written, give different images with one path different files, and correct OBJ winding, MTL paths and faces that draw nothing.

## v0.6.1 (2027-01-01)

- Support casts between procedure types and `*void`, and trap on calls through the wrong procedure type in debug builds and `#run`.
- Expand LSP support with call hierarchy, folding, selection ranges, links, token deltas, snippets, watched files, workspace symbols, extract variable/procedure, inline variable, and inactive `#if` branches.

## v0.6.0 (2026-12-31)

- Add `seam update` to replace an installed release with the latest release (`-check` checks for updates).
- Make operators, `forExpansion`, and imports in a macro body hygienic.
- Add LSP snapshot caching, expansion previews, and refactoring improvements for bare imports and file moves.
