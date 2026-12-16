---
name: ste-docs
description: >-
  Guides edits to Seam documentation, specs, and sketches under AGENTS.md rules.
  Use when updating Seam Language Design.md, docs/plan.md, README.md, or seam-sketch/ files.
---

# Seam documentation and spec rules

Follow these rules from `AGENTS.md` when editing docs or sketches.

## English style

- Use ASD-STE100 Simplified Technical English: short sentences, active voice, one instruction per sentence.
- Do not use em dashes. Use a colon, period, or parentheses instead.
- Do not use unnecessary adjectives or storytelling.
- Do not write a user guide before the feature works.

## Spec and sketch sync

1. `Seam Language Design.md` is the source of truth. If a sketch disagrees with it, the design document wins.
2. Make syntax or semantics changes in `Seam Language Design.md` first, then update every affected file in `seam-sketch/`, `examples/`, and `tests/`.
3. Record each decided item in the "Decided" table and close it in "Open". Never decide an open question without the user.
4. Check Seam naming rules for all Seam code in docs and sketches:
   - `CamelCase`: types, modules, struct and union members, enum members, generic parameters, module and impl files.
   - `camelCase`: procedures, variables, parameters, `@` notes.
   - `UPPER_SNAKE_CASE`: constants.
   - `lower_snake_case`: `#` directives.
   - Acronyms stay uppercase (`GPUBuffer`). OS impl names (`win32`, `posix`), units (`KiB`), and C names keep their spelling.
5. After editing `seam-sketch/`, run `build/stage1/seam.exe check seam-sketch` and confirm zero errors.
