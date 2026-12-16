---
name: wsl-linux-test
description: >-
  Builds and tests Seam on Linux via WSL (Ubuntu-24.04), including System V ABI,
  linking, test-suite, and ThreadSanitizer (tsan) checks.
  Use after changing the C ABI, struct or bitfield layout, library lookup, linking, the runtime (compiler/modules/Runtime), Thread, or atomics.
---

# Linux (WSL) test runbook

Linux behavior (System V calling convention, System V bitfield layout, `.a` and `.so` libraries, `-l` names, and ThreadSanitizer) is tested in WSL `Ubuntu-24.04`. Build into `build/linux/` so the Windows build in `build/stage1/` stays intact.

## 1. Build the Linux compiler

Stage 0 is the pinned release in `build/linux/stage0`. Download it once with `bash tools/bootstrap.sh build/linux/stage0` in WSL (needs `gh`):

```powershell
wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- bash -c "./build/linux/stage0/seam build compiler/Build.sm - out=build/linux"
```

## 2. Run Linux unit tests

```powershell
wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- bash -c "./build/linux/seam build compiler/Build.sm - test out=build/linux/tests"
```

## 3. Run the Linux test suite

```powershell
wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- ./build/linux/seam test-suite
```

Check that the suite does not print `skipping the builds of executables`.

## 4. ThreadSanitizer checks (Linux only)

`seam test-suite` runs `// suite: tsan` and `// suite: tsan-race` markers on Linux. To run a single file with TSan:

```powershell
wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- bash -c "./build/linux/seam build <file.sm> -o build/linux/tsan_test -sanitize thread && ./build/linux/tsan_test"
```

## Reporting

Report both Windows and Linux results separately. Do not infer Linux results from Windows runs.
