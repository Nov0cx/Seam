---
name: ste-docs
description: >-
  Guides edits to Seam documentation, specs, and examples under AGENTS.md rules.
  Use when updating Seam Language Design.md, docs/plan.md, README.md, the specification (tools/spec), or examples/ files.
---

# Seam documentation and spec rules

Follow these rules from `AGENTS.md` when editing docs or examples.

## English style

- Use ASD-STE100 Simplified Technical English: short sentences, active voice, one instruction per sentence.
- Do not use em dashes. Use a colon, period, or parentheses instead.
- Do not use unnecessary adjectives or storytelling.
- Do not write a user guide before the feature works.

## Spec and example sync

1. `Seam Language Design.md` is the source of truth. If an example disagrees with it, the design document wins.
2. Make syntax or semantics changes in `Seam Language Design.md` first, then update every affected file in `examples/` and `tests/`.
3. Record each decided item in the "Decided" table and close it in "Open". Never decide an open question without the user.
4. Check Seam naming rules for all Seam code in docs and examples:
   - `CamelCase`: types, modules, struct and union members, enum members, generic parameters, module and impl files.
   - `camelCase`: procedures, variables, parameters, `@` notes.
   - `UPPER_SNAKE_CASE`: constants.
   - `lower_snake_case`: `#` directives.
   - Acronyms stay uppercase (`GPUBuffer`). OS impl names (`win32`, `posix`), units (`KiB`), and C names keep their spelling.
5. After editing `examples/`, run `build/stage1/seam.exe check examples` and confirm zero errors. Run each changed example with `build/stage1/seam.exe run` from the repository root.
6. The specification (`docs/spec/seam-spec.{md,html,pdf}`) is generated. Edit its text only in `tools/spec/content/` (one file per section; `tools/spec/spec.sm` sets the order). Then run `build/stage1/seam.exe run tools/spec/main.sm` from the repository root. It writes the Markdown and the HTML, and `tools/build_spec.mjs` prints the HTML to PDF (needs `node` and Chrome or Edge).
