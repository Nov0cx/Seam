---
name: leak-check
description: >-
  Finds memory leaks in debug builds of the Seam compiler and its unit tests.
  Use after changing allocation, arenas, ownership, FFI, or when output prints "leaked allocation".
---

# Leak check

Debug builds of the Seam compiler (`compiler/main.sm`) wrap the heap in a `TrackingAllocator`. At exit they print `warning: N leaked allocation(s)`. A leak is a bug.

## 1. Check unit tests

```powershell
build/stage1/seam.exe build compiler/Build.sm - test
```

## 2. Check compiler CLI paths

Build in debug mode, then run both success and error paths (error paths often skip cleanup):

```powershell
build/stage0/seam.exe build compiler/Build.sm
build/stage1/seam.exe run examples/01_basics/hello.sm
build/stage1/seam.exe check examples
build/stage1/seam.exe test-suite
```

Look for `leaked allocation` in stdout/stderr.

## 3. Fix the cause

1. Open the reported file and line.
2. Check the rules in `AGENTS.md`:
   - Procedures that return allocated memory take an allocator as the last parameter.
   - Temporary memory never outlives its scope.
   - Use one arena per compiler phase or per work unit.
   - Check early `return` paths for a missing `defer`.
3. Re-run the failing test or CLI command and confirm zero leaks.
