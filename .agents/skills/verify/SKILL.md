---
name: verify
description: >-
  Runs Seam's full verification sweep: compiler build, Odin unit tests,
  test-suite, seam-sketch check, formatting, and Linux WSL checks when needed.
  Use after changing compiler, runtime, or module code and before reporting work as done.
---

# Verify

Run these steps in order. Stop at the first failure.

## 1. Build the compiler

```powershell
odin build compiler -collection:seam=. -out:build/seam.exe -debug
```

## 2. Run all Odin unit tests

Run every compiler package that CI runs (`.github/workflows/ci.yml`):

```powershell
$pkgs = @('compiler','compiler/lexer','compiler/parser','compiler/types','compiler/check','compiler/ir','compiler/lower','compiler/lir','compiler/codegen','compiler/interp','compiler/llvm','compiler/ffi','compiler/suite')
foreach ($p in $pkgs) { odin test $p -collection:seam=. -debug; if ($LASTEXITCODE -ne 0) { break } }
```

To run a single test:

```powershell
odin test compiler/<pkg> -collection:seam=. -debug -define:ODIN_TEST_NAMES=<pkg>.<test_name>
```

## 3. Run the Seam test suite

```powershell
build/seam.exe test-suite
```

Check the output for `skipping LLVM`. If the LLVM half was skipped, `clang` or LLVM is not available on PATH and the run is incomplete.

## 4. Check the sketches

```powershell
build/seam.exe check seam-sketch
```

Must report zero errors.

## 5. Check formatting

```powershell
thor fmt -w compiler tools
```

## 6. Linux (WSL) check when needed

If the change touches the C ABI, struct or bitfield layout, library lookup, linking, `runtime/`, `modules/Thread/`, or atomics, also run the `wsl-linux-test` skill.

## Reporting

State which steps ran and their exact results. If a step was skipped, state that explicitly.
