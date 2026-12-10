---
name: leak-check
description: >-
  Finds memory leaks and bad frees in Seam debug builds and Odin unit tests.
  Use after changing allocation, arenas, ownership, FFI, or when output prints "leak:" or "bad free:".
---

# Leak check

Debug builds of the Seam compiler wrap the heap in Odin's tracking allocator. A leak or bad free is a bug.

## 1. Check unit tests

```powershell
odin test compiler-bootstrap/<pkg> -collection:seam=. -debug
```

Odin's test runner fails the test and prints the allocation location for every leak or bad free.

## 2. Check compiler CLI paths

Build in debug mode, then run both success and error paths (error paths often skip cleanup):

```powershell
odin build compiler-bootstrap -collection:seam=. -out:build/seam.exe -debug
build/seam.exe run examples/hello.sm
build/seam.exe check seam-sketch
build/seam.exe test-suite
```

Look for `leak:` or `bad free:` in stdout/stderr.

## 3. Fix the cause

1. Open the reported file and line.
2. Check the rules in `AGENTS.md`:
   - Procs that return allocated memory take `allocator := context.allocator` as the last parameter.
   - `context.temp_allocator` memory never outlives its scope.
   - Use one arena per compiler phase or per work unit.
   - Check early `return` paths for missing `defer delete` or `defer destroy`.
3. Re-run the failing test or CLI command and confirm zero leaks.
