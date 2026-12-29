---
name: verify
description: >-
  Runs Seam's full verification sweep: compiler build, compiler unit tests,
  test-suite, examples check, formatting, and Linux WSL checks when needed.
  Use after changing compiler, runtime, or module code and before reporting work as done.
---

# Verify

Run these steps in order. Stop at the first failure. Stage 0 (`build/stage0`, the latest release) comes from `bash tools/bootstrap.sh`.

## 1. Build the compiler

```powershell
build/stage0/seam.exe build compiler/Build.sm
```

The compiler is `build/stage1/seam.exe`. Its debug build prints `warning: N leaked allocation(s)` on a leak.

## 2. Run the compiler unit tests

```powershell
build/stage1/seam.exe build compiler/Build.sm - test
```

## 3. Run the Seam test suite

```powershell
build/stage1/seam.exe test-suite
```

For fast local iteration when `-O2` coverage is not needed (changes outside `Lower`, `Codegen`, and `Backend`), use `-no-release` to skip the release builds of `tests/run`:

```powershell
build/stage1/seam.exe test-suite -no-release
```

Check the output for `skipping the builds of executables`. If it is there, `clang` or LLVM is not available on PATH and the run is incomplete.

## 4. Check the examples

```powershell
build/stage1/seam.exe check examples
```

Must report zero errors.

## 5. Self-build

After a change in `compiler/`, the compiler must build itself:

```powershell
build/stage1/seam.exe build compiler/Build.sm - out=build/stage2
```

## 6. Check formatting of Odin tools

```powershell
thor fmt -w tools
```

## 7. Linux (WSL) check when needed

If the change touches the C ABI, struct or bitfield layout, library lookup, linking, the runtime (`compiler/modules/Runtime`), `modules/Thread/`, or atomics, also run the `wsl-linux-test` skill.

## Reporting

State which steps ran and their exact results. If a step was skipped, state that explicitly.
