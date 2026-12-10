---
name: wsl-linux-test
description: >-
  Builds and tests Seam on Linux via WSL (Ubuntu-24.04), including System V ABI,
  linking, test-suite, and ThreadSanitizer (tsan) checks.
  Use after changing the C ABI, struct or bitfield layout, library lookup, linking, runtime/, Thread, or atomics.
---

# Linux (WSL) test runbook

Linux behavior (System V calling convention, System V bitfield layout, `.a` and `.so` libraries, `-l` names, and ThreadSanitizer) is tested in WSL `Ubuntu-24.04`. Build into `build/linux/` so `build/seam.exe` stays intact.

## 1. Build the Linux compiler

```powershell
wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- bash -c "mkdir -p build/linux && odin build compiler-bootstrap -collection:seam=. -out:build/linux/seam -debug"
```

## 2. Run Linux unit tests

```powershell
wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- bash -c 'for p in compiler-bootstrap compiler-bootstrap/{lexer,parser,types,check,ir,lower,lir,codegen,interp,comptime,workspace,llvm,ffi,suite,fuzz}; do echo "=== $p ==="; odin test "$p" -collection:seam=. -debug || exit 1; done'
```

## 3. Run the Linux test suite

```powershell
wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- ./build/linux/seam test-suite
```

Check that the LLVM half is not skipped.

## 4. ThreadSanitizer checks (Linux only)

`seam test-suite` runs `// suite: tsan` and `// suite: tsan-race` markers on Linux. To run a single file with TSan:

```powershell
wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- bash -c "./build/linux/seam build <file.sm> -o build/linux/tsan_test -sanitize thread && ./build/linux/tsan_test"
```

## Reporting

Report both Windows and Linux results separately. Do not infer Linux results from Windows runs.
