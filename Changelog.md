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

## v0.6.1 (2027-01-01)

- Support casts between procedure types and `*void`, and trap on calls through the wrong procedure type in debug builds and `#run`.
- Expand LSP support with call hierarchy, folding, selection ranges, links, token deltas, snippets, watched files, workspace symbols, extract variable/procedure, inline variable, and inactive `#if` branches.

## v0.6.0 (2026-12-31)

- Add `seam update` to replace an installed release with the latest release (`-check` checks for updates).
- Make operators, `forExpansion`, and imports in a macro body hygienic.
- Add LSP snapshot caching, expansion previews, and refactoring improvements for bare imports and file moves.
