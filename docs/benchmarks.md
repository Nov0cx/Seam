# Compile-speed benchmarks

Baseline measurements for the Odin bootstrap compiler before self-hosting (stage B). The stage 2 Seam compiler (stage C) runs the same workloads for comparison.

## Environment (Odin baseline)

- Date: 2026-12-10
- Host: Windows x64, AMD Ryzen 5 2600X (6 cores)
- Compiler: Odin bootstrap compiler built with `-o:speed` (`build/bench/seam.exe`)
- Odin: `dev-2026-12-nightly:709b1cf`
- LLVM / Clang: `23.1.4`
- Method: 1 warmup run + 5 timed runs per workload (`tools/bench/run_bench.ps1`), reporting average wall time and per-phase `-timings` averages in milliseconds.

## Workloads

- `stdlib-lib`: `tools/bench/stdlib_lib.sm` built with `-build-mode lib` (47 files, 8,740 lines across `Core`, `Strings`, `Math`, `Thread`, `SOA`, `Clock`, `Random`, `FileSystem`, `Net`, `OSMemory` and `HashMap` impls).
- `seam-sketch`: `seam-sketch/Build.sm` build metaprogram compiling `src/main.sm` (`-O0` and `- release`) and `tests/gfx_tests.sm` (`- test`, all `Gfx` impls).
- `multi50`: generated 50-module project (`tools/gen_bench -modules 50 50000 build/bench/multi50`, 66 files including prelude and `Core`, 50,554 lines).
- `multi100`: generated 100-module project (`tools/gen_bench -modules 100 100000 build/bench/multi100`, 116 files including prelude and `Core`, 101,102 lines).
- `single-93k`: generated single-file program (`tools/gen_bench 93000 build/bench/bench.sm`, 16 files including prelude and `Core`, 92,984 lines).

## Stage B baseline (Odin compiler, `-o:speed`, single-threaded)

| Workload | Files | Lines | Wall (ms) | Lex (ms) | Parse (ms) | Check (ms) | Lower (ms) | `#run` (ms) | Backend (ms) | Total LOC/s | Frontend LOC/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `stdlib-lib (-O0)` | 47 | 8,740 | 408.9 | 3.4 | 4.0 | 39.2 | 13.8 | 7.1 | 313.4 | 21,376 | 144,657 |
| `stdlib-lib (-O2)` | 47 | 8,740 | 589.2 | 3.4 | 3.9 | 38.1 | 13.0 | 6.7 | 495.0 | 14,835 | 149,936 |
| `seam-sketch (-O0)` | 38 | 2,859 | 545.0 | 2.4 | 2.8 | 11.5 | 3.3 | 521.3 | 463.8 | 5,246 | 142,742 |
| `seam-sketch (-O2)` | 38 | 2,859 | 753.8 | 2.6 | 3.1 | 12.9 | 3.8 | 723.0 | 660.3 | 3,793 | 127,794 |
| `seam-sketch (test)` | 43 | 2,859 | 527.4 | 3.1 | 3.7 | 24.3 | 3.8 | 478.3 | 413.1 | 5,421 | 82,137 |
| `multi50 (-O0)` | 66 | 50,554 | 2,071.6 | 21.8 | 23.4 | 265.0 | 100.4 | 0.0 | 1,597.6 | 24,403 | 123,124 |
| `multi100 (-O0)` | 116 | 101,102 | 4,168.2 | 42.5 | 44.8 | 750.3 | 193.9 | 0.0 | 3,040.9 | 24,255 | 98,018 |
| `single-93k (-O0)` | 16 | 92,984 | 3,844.0 | 1.0 | 80.3 | 653.3 | 179.0 | 0.0 | 2,845.7 | 24,189 | 101,777 |

Notes:

- Frontend LOC/s is `Lines / (lex + parse + check + lower)`.
- For `seam-sketch`, `Build.sm` runs the target workspace inside `#run`, so `#run` overlaps with the child workspace phases. `Wall (ms)` is the external wall-clock time.
- For `single-93k`, the entry file (`bench.sm`) is lexed inside `parser.parse_file`, so its lex time is included in `Parse (ms)` while `Lex (ms)` counts only imported modules.

### Backend breakdown (ms)

| Workload | Backend | LLVM emit | LLVM opt | LLVM obj | Link | Wall min | Wall max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `stdlib-lib (-O0)` | 313.4 | 40.4 | 2.1 | 203.8 | 60.3 | 399.3 | 416.0 |
| `stdlib-lib (-O2)` | 495.0 | 23.2 | 255.5 | 153.0 | 61.6 | 574.1 | 604.3 |
| `seam-sketch (-O0)` | 463.8 | 26.4 | 0.6 | 76.4 | 358.2 | 397.1 | 1,068.9 |
| `seam-sketch (-O2)` | 660.3 | 6.6 | 254.9 | 174.0 | 223.3 | 732.9 | 790.9 |
| `seam-sketch (test)` | 413.1 | 16.2 | 0.9 | 64.2 | 329.4 | 485.1 | 566.0 |
| `multi50 (-O0)` | 1,597.6 | 247.1 | 11.3 | 996.6 | 301.5 | 2,004.0 | 2,204.1 |
| `multi100 (-O0)` | 3,040.9 | 492.3 | 22.1 | 1,967.8 | 459.5 | 3,958.2 | 4,377.7 |
| `single-93k (-O0)` | 2,845.7 | 461.9 | 22.5 | 1,896.5 | 357.8 | 3,743.5 | 3,897.2 |

## Stage C (Seam compiler, release, single-threaded)

`seam build -timings` of the Seam compiler prints one row per phase in the format of the bootstrap compiler, so `run_bench.ps1` reads the phases. The rows without indent add up to the total: a phase inside another phase (the check of a workspace that a `#run` makes) counts only once, and `#run` is the time of the interpreter. Build the compiler with `seam build compiler/Build.sm - release out=build/stage1r`, then run `tools/bench/run_bench.ps1 -Compiler build\stage1r\seam.exe`. Average of 5 runs after 1 warmup. `stdlib-lib` is 9,640 lines (49 files) here against 8,740 in the baseline.

| Workload | Wall (ms) | Check (ms) | Lower (ms) | Backend (ms) | LLVM emit | LLVM opt | LLVM obj | Link |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `stdlib-lib (-O0)` | 407.4 | 29.8 | 11.2 | 320.4 | 28.5 | 2.7 | 237.3 | 59.8 |
| `stdlib-lib (-O2)` | 602.1 | 31.7 | 12.0 | 512.3 | 11.7 | 266.4 | 160.5 | 56.6 |
| `multi50 (-O0)` | 2,150.4 | 213.3 | 87.8 | 1,746.6 | 147.2 | 10.8 | 973.6 | 372.6 |
| `multi100 (-O0)` | 4,099.3 | 685.9 | 170.5 | 3,077.7 | 305.5 | 21.5 | 1,907.5 | 637.2 |
| `single-93k (-O0)` | 3,685.2 | 591.2 | 159.5 | 2,626.5 | 287.9 | 20.2 | 1,776.6 | 470.7 |

Notes:

- Backend contains the Lowered IR step (codegen), the LLVM steps and the link. LLVM object output is 55 to 65 percent of the wall time of the `-O0` workloads, and it runs on one thread.
- Wall times of a run vary by up to 15 percent with the load of the machine (`WallMinMs` and `WallMaxMs` are in the script output).
- `-jobs N` runs the file loading, lexing, parsing, the procedure bodies of the check, lowering, Lowered IR, Lowered IR verification and LLVM steps on N threads (`docs/plan.md`, C.4). A release build keeps one LLVM module. A release compiler compiles the compiler itself (debug, Windows x64, 12 hardware threads, mean of 3): 3.6 s with `-jobs 1`, 2.3 s with 2, 1.7 s with 4, 1.4 s with 8, 1.35 s with 12 (1.47 s with 12 when the check used one thread). With `-timings`, the `threads` column gives the time of the worker threads for lex and parse, and the llvm steps add the time of all threads.

## Reproducing

With Thor:

```powershell
thor bench gen
thor bench
```

Or directly:

```powershell
odin build compiler -collection:seam=. -out:build/bench/seam.exe -o:speed
odin build tools/gen_bench -out:build/bench/gen_bench.exe -o:speed
.\build\bench\gen_bench.exe 93000 build/bench/bench.sm
.\build\bench\gen_bench.exe -modules 50 50000 build/bench/multi50
.\build\bench\gen_bench.exe -modules 100 100000 build/bench/multi100
powershell -ExecutionPolicy Bypass -File .\tools\bench\run_bench.ps1
```
