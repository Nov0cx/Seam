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

Note: `seam-sketch` and `tools/gen_bench` were historical workloads used during stages B and C before `seam-sketch` was replaced by `examples/` and `tools/gen_bench` was removed.

- `stdlib-lib`: `tools/bench/stdlib_lib.sm` built with `-build-mode lib` (47 files, 8,740 lines across `Core`, `Strings`, `Math`, `Thread`, `SOA`, `Clock`, `Random`, `FileSystem`, `Net`, `OSMemory` and `HashMap` impls).
- `seam-sketch`: `seam-sketch/Build.sm` build metaprogram compiling `src/main.sm` (`-O0` and `- release`) and `tests/gfx_tests.sm` (`- test`, all `Gfx` impls).
- `multi50`: generated 50-module project (`tools/gen_bench -modules 50 50000 build/bench/multi50`, 66 files including prelude and `Core`, 50,554 lines).
- `multi100`: generated 100-module project (`tools/gen_bench -modules 100 100000 build/bench/multi100`, 116 files including prelude and `Core`, 101,102 lines).
- `single-93k`: generated single-file program (`tools/gen_bench 93000 build/bench/bench.sm`, 16 files including prelude and `Core`, 92,984 lines).
- `run-heavy`: `tools/bench/run_heavy.sm`, five compute-bound `#run` constants (prime sieve to 2,000,000, recursive `fib(27)`, quicksort of 200,000 structs, 200 x 200 Mandelbrot, FNV hash of a 1.2 MB string). The time is in the interpreter: the Odin IR interpreter in the bootstrap compiler, the bytecode VM in the Seam compiler.
- `run-many`: generated program with many small compile-time blocks (`tools/gen_bench -run 1000 build/bench/run_many.sm`, 10,028 lines). Each of the 1,000 units has a `#run` constant, an `#insert #run` of a string, an `#insert #run` of `Code` and a call that runs a `#modify` block: 4,000 compile-time calls. The helpers call `Core` procedures (`tprint`). The time is in the lowering of the `#run` code and in the VM start.
- `self`: `compiler/Build.sm` builds a debug Seam compiler (154 files; `Lines` counts `compiler/` and `modules/`). `cold` is a build without the cache. `cache, no change` is a build with all objects and `#run` results in the cache. `cache, 1 file` puts one more empty line at the start of `compiler/modules/Check/stmt.sm` before each run, so the object batch of that file is built again. Only the Seam compiler has the cache.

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

## Stage C: stage 2 Seam compiler against the Odin compiler

- Date: 2026-12-16, commit `2528183`, same host and LLVM as the baseline
- Odin column: the bootstrap compiler built with `-o:speed` (`build/bench/seam.exe`), measured again on the same day because the standard library and `seam-sketch` changed since the baseline (`stdlib-lib` is 9,752 lines in 49 files)
- Seam columns: the stage 2 release compiler (`build/bench/stage2r/seam.exe`). The bootstrap builds stage 1 with `- release`, stage 1 builds stage 2 with `- release`
- Method: 1 warmup run and 5 timed runs (`tools/bench/run_bench.ps1`). The Seam compiler runs with `-jobs 1` or `-jobs 12` (6 cores, 12 hardware threads) and `-no-cache`, except in the `cache` rows

### Wall time

| Workload | Lines | Odin (ms) | Seam `-jobs 1` (ms) | Seam `-jobs 12` (ms) | Odin / `-jobs 1` | Odin / `-jobs 12` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `stdlib-lib (-O0)` | 9,752 | 452.2 | 335.0 | 190.9 | 1.35x | 2.37x |
| `stdlib-lib (-O2)` | 9,752 | 544.7 | 477.8 | 464.1 | 1.14x | 1.17x |
| `seam-sketch (-O0)` | 2,701 | 356.6 | 143.5 | 143.4 | 2.49x | 2.49x |
| `seam-sketch (-O2)` | 2,701 | 573.6 | 426.5 | 443.6 | 1.34x | 1.29x |
| `seam-sketch (test)` | 2,701 | 373.0 | 158.0 | 153.8 | 2.36x | 2.43x |
| `multi50 (50 mods, -O0)` | 50,554 | 1,891.4 | 1,451.9 | 425.6 | 1.30x | 4.44x |
| `multi100 (100 mods,-O0)` | 101,102 | 3,761.9 | 2,831.5 | 777.6 | 1.33x | 4.84x |
| `single-93k (-O0)` | 92,984 | 3,412.3 | 2,592.2 | 797.0 | 1.32x | 4.28x |
| `run-heavy (#run)` | 113 | 11,439.3 | 1,135.7 | 1,137.9 | 10.07x | 10.05x |
| `self (cold)` | 69,510 | 4,343.6 | 3,099.0 | 1,004.5 | 1.40x | 4.32x |
| `self (cache, no change)` | 69,510 | | 1,057.0 | 680.6 | | |
| `self (cache, 1 file)` | 69,510 | | 1,115.7 | 713.9 | | |

### Phases (ms)

| Workload | Compiler | Wall | Lex | Parse | Check | Lower | `#run` | Backend | LLVM emit | LLVM opt | LLVM obj | Link | Total LOC/s | Frontend LOC/s |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `stdlib-lib (-O0)` | Odin | 452.2 | 3.7 | 4.0 | 40.1 | 15.2 | 8.8 | 351.5 | 45.8 | 2.5 | 235.9 | 60.2 | 21,563 | 155,083 |
| `stdlib-lib (-O0)` | Seam `-jobs 1` | 335.0 | 3.4 | 3.1 | 19.8 | 13.2 | 0.6 | 265.2 | 20.5 | 0.0 | 174.1 | 55.0 | 29,111 | 247,499 |
| `stdlib-lib (-O0)` | Seam `-jobs 12` | 190.9 | 0.8 | 2.2 | 14.6 | 6.7 | 0.7 | 132.7 | 22.2 | 0.0 | 183.8 | 56.3 | 51,072 | 402,509 |
| `stdlib-lib (-O2)` | Odin | 544.7 | 3.4 | 3.6 | 33.8 | 12.4 | 6.4 | 459.2 | 21.5 | 241.7 | 141.5 | 52.9 | 17,903 | 183,157 |
| `stdlib-lib (-O2)` | Seam `-jobs 1` | 477.8 | 3.4 | 3.1 | 19.8 | 12.7 | 0.6 | 410.0 | 8.7 | 214.5 | 121.5 | 54.7 | 20,411 | 250,201 |
| `stdlib-lib (-O2)` | Seam `-jobs 12` | 464.1 | 0.8 | 2.1 | 14.4 | 6.8 | 0.7 | 406.9 | 8.6 | 214.2 | 122.1 | 56.6 | 21,013 | 405,644 |
| `seam-sketch (-O0)` | Odin | 356.6 | 2.1 | 2.2 | 7.8 | 2.5 | 335.4 | 298.8 | 10.0 | 0.6 | 45.7 | 240.5 | 7,575 | 184,565 |
| `seam-sketch (-O0)` | Seam `-jobs 1` | 143.5 | 2.1 | 1.8 | 9.9 | 5.5 | 2.3 | 97.4 | 5.1 | 0.0 | 41.0 | 47.4 | 18,818 | 139,639 |
| `seam-sketch (-O0)` | Seam `-jobs 12` | 143.4 | 0.6 | 1.8 | 9.7 | 4.6 | 2.3 | 97.8 | 5.2 | 0.0 | 41.2 | 48.0 | 18,830 | 161,789 |
| `seam-sketch (-O2)` | Odin | 573.6 | 2.1 | 2.2 | 7.8 | 2.4 | 551.7 | 514.9 | 4.9 | 197.1 | 146.3 | 165.2 | 4,709 | 185,294 |
| `seam-sketch (-O2)` | Seam `-jobs 1` | 426.5 | 2.1 | 1.9 | 9.8 | 5.2 | 2.2 | 380.5 | 2.0 | 192.2 | 138.8 | 44.5 | 6,333 | 142,987 |
| `seam-sketch (-O2)` | Seam `-jobs 12` | 443.6 | 0.6 | 1.8 | 9.8 | 4.5 | 2.3 | 390.4 | 2.2 | 194.8 | 145.3 | 45.3 | 6,088 | 161,632 |
| `seam-sketch (test)` | Odin | 373.0 | 2.7 | 2.8 | 17.3 | 3.0 | 347.4 | 304.0 | 10.7 | 0.6 | 50.8 | 239.9 | 7,242 | 104,890 |
| `seam-sketch (test)` | Seam `-jobs 1` | 158.0 | 2.5 | 2.3 | 11.7 | 6.2 | 5.0 | 105.7 | 6.0 | 0.0 | 47.5 | 47.9 | 17,091 | 118,804 |
| `seam-sketch (test)` | Seam `-jobs 12` | 153.8 | 1.1 | 2.3 | 11.1 | 4.3 | 4.6 | 102.9 | 5.6 | 0.0 | 46.5 | 47.1 | 17,564 | 144,287 |
| `multi50 (50 mods, -O0)` | Odin | 1,891.4 | 18.8 | 18.6 | 232.8 | 85.8 | 0.0 | 1,482.7 | 220.7 | 11.2 | 953.6 | 262.9 | 26,729 | 142,020 |
| `multi50 (50 mods, -O0)` | Seam `-jobs 1` | 1,451.9 | 19.9 | 17.1 | 98.9 | 71.4 | 0.0 | 1,189.3 | 125.2 | 0.0 | 882.2 | 83.6 | 34,819 | 243,858 |
| `multi50 (50 mods, -O0)` | Seam `-jobs 12` | 425.6 | 0.2 | 0.9 | 55.8 | 24.6 | 0.0 | 272.3 | 270.0 | 0.0 | 1,456.0 | 85.5 | 118,785 | 620,901 |
| `multi100 (100 mods,-O0)` | Odin | 3,761.9 | 36.8 | 36.1 | 697.0 | 182.7 | 0.0 | 2,728.8 | 452.6 | 21.1 | 1,885.8 | 288.6 | 26,875 | 106,148 |
| `multi100 (100 mods,-O0)` | Seam `-jobs 1` | 2,831.5 | 33.6 | 31.1 | 186.5 | 151.3 | 0.0 | 2,348.3 | 260.3 | 0.0 | 1,748.6 | 130.6 | 35,706 | 251,190 |
| `multi100 (100 mods,-O0)` | Seam `-jobs 12` | 777.6 | 0.2 | 0.9 | 135.7 | 50.1 | 0.0 | 478.2 | 563.2 | 0.0 | 2,915.3 | 108.1 | 130,020 | 540,876 |
| `single-93k (-O0)` | Odin | 3,412.3 | 0.9 | 65.4 | 580.4 | 157.7 | 0.0 | 2,535.6 | 421.9 | 19.6 | 1,738.9 | 283.6 | 27,250 | 115,601 |
| `single-93k (-O0)` | Seam `-jobs 1` | 2,592.2 | 29.7 | 27.7 | 170.7 | 134.1 | 0.0 | 2,158.2 | 247.5 | 0.0 | 1,603.3 | 119.1 | 35,870 | 256,788 |
| `single-93k (-O0)` | Seam `-jobs 12` | 797.0 | 28.8 | 28.7 | 107.2 | 47.4 | 0.0 | 494.7 | 511.1 | 0.0 | 2,659.1 | 95.5 | 116,670 | 438,687 |
| `run-heavy (#run)` | Odin | 11,439.3 | 0.9 | 1.0 | 6.1 | 2.1 | 11,121.6 | 289.1 | 7.7 | 0.5 | 34.5 | 245.0 | 10 | 11,160 |
| `run-heavy (#run)` | Seam `-jobs 1` | 1,135.7 | 0.8 | 0.8 | 4.1 | 6.9 | 1,011.5 | 89.1 | 3.7 | 0.0 | 31.0 | 51.4 | 100 | 8,931 |
| `run-heavy (#run)` | Seam `-jobs 12` | 1,137.9 | 0.2 | 0.9 | 4.0 | 6.3 | 1,014.4 | 88.3 | 4.1 | 0.0 | 32.3 | 49.0 | 99 | 9,992 |
| `self (cold)` | Odin | 4,343.6 | 26.7 | 25.8 | 546.5 | 218.6 | 4,660.5 | 3,047.4 | 552.6 | 28.1 | 2,082.8 | 285.9 | 16,003 | 85,023 |
| `self (cold)` | Seam `-jobs 1` | 3,099.0 | 25.7 | 21.2 | 233.9 | 216.5 | 28.5 | 2,497.0 | 292.3 | 0.0 | 1,770.5 | 197.6 | 22,430 | 139,778 |
| `self (cold)` | Seam `-jobs 12` | 1,004.5 | 1.2 | 13.3 | 136.5 | 83.1 | 18.4 | 635.7 | 752.5 | 0.0 | 3,365.6 | 209.6 | 69,199 | 296,878 |
| `self (cache, no change)` | Seam `-jobs 1` | 1,057.0 | 25.6 | 21.1 | 225.7 | 214.6 | 59.1 | 462.7 | 0.0 | 0.0 | 79.8 | 220.9 | 65,762 | 142,744 |
| `self (cache, no change)` | Seam `-jobs 12` | 680.6 | 1.2 | 13.0 | 137.9 | 89.1 | 48.3 | 328.6 | 0.0 | 0.0 | 153.7 | 222.4 | 102,128 | 288,202 |
| `self (cache, 1 file)` | Seam `-jobs 1` | 1,115.7 | 25.9 | 21.4 | 233.3 | 220.8 | 59.5 | 500.8 | 6.4 | 0.0 | 105.5 | 218.3 | 62,302 | 138,635 |
| `self (cache, 1 file)` | Seam `-jobs 12` | 713.9 | 1.2 | 13.5 | 138.4 | 89.0 | 48.2 | 358.6 | 13.0 | 0.0 | 180.9 | 223.5 | 97,370 | 287,049 |

Notes:

- `seam build -timings` of the Seam compiler gives exclusive phases: the rows add up to the total, and `#run` is only the time of the interpreter. In the Odin rows of `seam-sketch` and `self`, `#run` contains the phases of the workspace that the build metaprogram makes, so these phases count two times.
- With `-jobs 12`, `Lex` and `Parse` are the time of the driving thread (worker threads lex and parse the other files), and `LLVM emit` and `LLVM obj` add the time of all threads, so they can be more than `Backend`.
- `-O0` programs with more than 50,000 lines: 1.3x faster than the Odin compiler with `-jobs 1`, 4.3x to 4.8x with `-jobs 12`. The check is 2.4x to 3.7x faster with `-jobs 1`. LLVM object output is the largest phase in all of them (60 to 65 percent of the wall time with `-jobs 1`).
- `seam-sketch`: the link cache (`compiler/modules/Link`) removes the `clang` driver from the link (240 ms to 47 ms). The programs are too small for `-jobs`.
- `-O2` builds: one LLVM module for the whole program, so `-jobs` does not help. The LLVM optimizer is the same in both compilers (about 200 ms).
- `run-heavy`: the bytecode VM runs the `#run` code 11.0x faster than the Odin IR interpreter (1,012 ms against 11,122 ms). The VM runs on one thread.
- `self`: a cold self-build takes 3.1 s with `-jobs 1` and 1.0 s with `-jobs 12`, against 4.3 s with the Odin compiler. With the cache, check and lower (0.44 s) and the link (0.22 s) still run: 0.66 s of the 1.06 s with `-jobs 1`. The `#run` results from the cache take 48 to 59 ms, more than the 18 to 29 ms to run them without the cache.
- Distance to the target of 1 million lines per second: the best total is 130,000 lines per second (`multi100`, `-jobs 12`), and the best frontend (lex, parse, check, lower) is 621,000 lines per second (`multi50`, `-jobs 12`).

## `#run` baseline (stage 2 Seam compiler)

Baseline for the work in "Improve `#run` speed" (`docs/plan.md`).

- Date: 2026-12-16, commit `9960708`, same host and LLVM as the baseline
- Compiler: the stage 2 release compiler (`build/bench/stage2r/seam.exe`), built by stage 1 with `- release`
- Method: 1 warmup run and 5 timed runs (`tools/bench/run_bench.ps1 -Only run-`), with `-no-cache`

| Workload | Compiler | Lines | Calls | Wall (ms) | Check (ms) | Lower (ms) | `#run` (ms) | Backend (ms) | Wall min | Wall max |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `run-heavy` | Seam `-jobs 1` | 113 | 5 | 1,220.2 | 4.6 | 8.0 | 1,090.1 | 92.3 | 1,191.6 | 1,261.1 |
| `run-heavy` | Seam `-jobs 12` | 113 | 5 | 1,238.7 | 4.2 | 6.8 | 1,107.2 | 93.1 | 1,177.0 | 1,312.6 |
| `run-many` | Seam `-jobs 1` | 10,028 | 4,000 | 3,578.6 | 120.8 | 2,406.1 | 632.1 | 363.7 | 3,388.1 | 3,650.7 |
| `run-many` | Seam `-jobs 12` | 10,028 | 4,000 | 3,930.6 | 139.6 | 2,879.6 | 692.0 | 168.2 | 3,092.7 | 5,454.9 |

Notes:

- `Calls` is the number of compile-time calls in `-trace-run`. In `run-many`: 1,000 `#run` constants, 2,000 `#insert` and 1,000 `#modify`.
- `Lower` contains the lowering of each `#run` to Seam IR (`Comptime.evaluate`). `#run` contains the VM start and the execution. The compile-time work runs on one thread, so `-jobs 12` does not help.
- `run-many`: the lowering of the `#run` code is 67 percent of the wall time, about 0.6 ms for each call. The lowering of the program code is about 15 ms (`single-93k`: 134 ms for 93,000 lines). Each `#run` lowers again the `Core` procedures that it calls. The VM start and execution take 0.16 ms for each call.
- `run-heavy`: the VM execution is 89 percent of the wall time.

## `#run` with one module for each check

The first changes of "Improve `#run` speed" (`docs/plan.md`): one persistent `IR.Module` for each check, a rollback for a `#run` that must wait for a body, one arena for each host that is rewound after each `#run`, and reserved instruction arrays.

- Host: Linux x64, 2 cores, LLVM 23.1.4. Not the host of the baseline above, so only compare the two rows of this table
- Compilers: release builds of the commit before (`before`) and of this change (`after`), `-jobs 1 -no-cache`, median of 5 runs
- `run-many` is generated with the same text as `tools/gen_bench -run 1000`, and its program prints the same number with both compilers

| Workload | Compiler | Wall (ms) | Lower (ms) | `#run` (ms) |
| --- | --- | ---: | ---: | ---: |
| `run-many` | before | 3,047.5 | 2,249.7 | 429.7 |
| `run-many` | after | 817.9 | 136.8 | 333.8 |
| `run-heavy` | before | 807.3 | 7.3 | 733.5 |
| `run-heavy` | after | 832.4 | 3.8 | 760.1 |

Notes:

- `run-many`: the lowering is 94 percent less. The procedures that all `#run` blocks share (the default `Context`, `Core`, `Strings`) are lowered once. The reserved arrays alone take 7 percent from the lowering.
- With the `#run` cache, the key is the text of the IR that the `#run` reaches, so it does not depend on the other `#run` blocks. The time of `run-many` with a warm cache is about 2.3 s with both compilers. It is the read of 3,000 entries and the hash of the IR text of each `#run`.
- `run-heavy` does not change. The VM runs the same bytecode.

## `#run` with one machine for each check

One `VM.Machine` for the module of the `#run` blocks of a check (`docs/plan.md`, "Improve `#run` speed"). The bytecode, the strings and the globals stay from one `#run` to the next. Each `#run` starts with the initial values of the globals.

- Host: Windows 10 x64, AMD Ryzen 5 2600X, LLVM 23.1.4. Not the host of the tables above
- Compilers: release builds of the commit before (`before`) and of this change (`after`), `-jobs 1 -no-cache`. Wall: median of 7 runs. `#run`: the `#run` time of `-timings`, range of 6 runs
- The programs of both compilers give the same output

| Workload | Compiler | Wall (ms) | `#run` (ms) |
| --- | --- | ---: | ---: |
| `run-many` | before | 1,712 | 564 to 702 |
| `run-many` | after | 931 | 33 to 37 |
| `run-heavy` | before | 1,504 | 1,270 to 1,316 (3 runs) |
| `run-heavy` | after | 1,482 | 1,223 to 1,241 (3 runs) |

Notes:

- `run-many`: the `#run` time is 94 percent less. Before, each `#run` reserved and released 68 GiB of virtual memory, copied all strings and globals of the module into a new machine and made the bytecode of the called procedures again. Now a `#run` copies the initial bytes of the globals and rewinds the allocations.
- The wall times of this host change much from run to run (`before`, `run-many`: 1,150 to 2,066 ms). The `#run` times are stable.
- `run-heavy` does not change. The VM runs the same bytecode.

## Compact VM frames

Registers and aggregate values that are not live at the same time share frame offsets (`compiler/modules/VM/frame.sm`).

- Host: Linux x64, Intel Core i5-6500, LLVM 23.1.8. Not the host of the tables above
- Compilers: release builds of the commit before (`before`) and of this change (`after`), `-jobs 1 -no-cache`, median of 7 runs (`run-heavy`: 15)
- The programs of both compilers give the same output, and both compilers build the same bytes of the release compiler

| Workload | Compiler | Wall (ms) | `#run` (ms) |
| --- | --- | ---: | ---: |
| `run-many` | before | 712.5 | 20.9 |
| `run-many` | after | 710.2 | 24.2 |
| `run-heavy` | before | 605.3 | 477.2 |
| `run-heavy` | after | 605.6 | 476.9 |

Notes:

- The frames of the procedures in `compiler/tests/vm_tests.sm` are 60 to 75 percent smaller (`sum`: 208 to 72 bytes, `conv`: 408 to 104 bytes).
- `run-heavy` does not change: its hot frames were already in the L1 cache.
- `run-many`: the layout adds about 3 ms to the lowering to bytecode.
- A recursion with a depth of 900 and a struct parameter is about 4 percent faster (220 to 212 ms). The runs differ by more than that.

## Direct-threaded VM dispatch

The opcode word of an instruction is the distance to its handler, the fast paths of the handlers have no stack frame, and the VM runs the byte procedures of `Memory` itself (`docs/plan.md`, "Speed up VM dispatch and hot operations").

- Host: Linux x64, Intel Core i5-6500, LLVM 23.1.8
- Compilers: release builds of the commit before (`before`) and of this change (`after`), `-jobs 1 -no-cache`, median of 7 runs (`run-heavy`: 15)
- The programs of both compilers give the same output, and both compilers build the same bytes of the release compiler

| Workload | Compiler | Wall (ms) | `#run` (ms) |
| --- | --- | ---: | ---: |
| `run-many` | before | 745.3 | 24.6 |
| `run-many` | after | 742.7 | 25.7 |
| `run-heavy` | before | 617.6 | 486.4 |
| `run-heavy` | after | 565.3 | 436.0 |

The dispatch forms, with the `#run` time of each part of `run-heavy` in a program of its own (other sizes for `sieveCount`, `fib` and `mandelbrot`), minimum of 9 runs in ms. `Table`, `Pointer` and `Distance` have the same handlers without stack frames; `Distance` is this change and also has the byte builtins and the new field order:

| Part | Before | Table | Pointer (64-bit) | Distance (32-bit) |
| --- | ---: | ---: | ---: | ---: |
| `sieveCount(4000000)` | 220.8 | 218.1 | 189.6 | 197.5 |
| `fib(29)` | 39.8 | 36.2 | 35.7 | 37.6 |
| `sortChecksum(200000)` | 136.6 | 129.3 | 125.9 | 124.9 |
| `mandelbrot(250, 200)` | 91.5 | 91.4 | 83.0 | 76.9 |
| `fnvText(100000)` | 158.7 | 146.0 | 140.3 | 135.5 |
| 2,000 copies, zeroes and compares of up to 4 KiB | 11.2 | 11.1 | 9.1 | 0.8 |

Notes:

- The medians of the runs differ by up to 5 percent from one measurement to the next. The difference between `Pointer` and `Distance` is not larger than that, except for `mandelbrot`.
- Before, `copyBytes` and `zeroBytes` were C calls through libffi, and `copyMemory` and `zeroMemory` byte loops in the VM. A `#run` that calls them has no C call now, so its result can be in the `#run` cache.

## `Core` formatter in the VM

The formatter copies with `copyBytes` and appends the digits of a number in one call, and a read of one field of a dynamic array does not load the whole array (`docs/plan.md`, "Improve `#run` speed").

- Host: Linux x64, Intel Core i5-6500, LLVM 23.1.8
- Compilers: release builds of the commit before (`before`) and of this change (`after`), each with its own `modules/`, `-jobs 1 -no-cache`, the runs of both alternate. Median of 7 runs (`run-heavy`: 15, `fnvText`: 11)
- The programs of both compilers give the same output. Stage 3 and stage 4 of the release compiler have the same bytes

| Workload | Compiler | Wall (ms) | `#run` (ms) |
| --- | --- | ---: | ---: |
| `run-many` | before | 704.6 | 25.0 |
| `run-many` | after | 710.8 | 23.8 |
| `run-heavy` | before | 523.9 | 422.6 |
| `run-heavy` | after | 495.8 | 390.4 |
| `fnvText(100000)` | before | 235.6 | 136.7 |
| `fnvText(100000)` | after | 194.2 | 96.7 |

VM instructions of `fnvText(100000)` in millions, from a compiler that counts each dispatch:

| Part | Before | After |
| --- | ---: | ---: |
| `tprint` and `builderAppend` | 64.9 | 36.1 |
| `fnvText` (the calls and the hash loop) | 11.5 | 11.5 |

Notes:

- `run-many` does not change: the difference of the wall time is in the noise.
- Before, `builderAppendBytes` was 30 percent of the formatter, `appendU64` with its `builderAppendByte` calls 31 percent and the scan of the format string 17 percent.

## Object batches of release builds and `#run` spaces

- Date: 2026-12-29, Windows, same host and LLVM 23.1.4. `before` is commit `c8e7e5c`
- Release compilers (stage 2), except in the last row. The sources of the workloads are those of `before`
- Method: 1 warmup run, then the median of 5 runs (3 runs for `-O2`, `release` and the debug compiler); the two compilers take turns. `-no-cache`, except in the `cache` rows
- `ui_editor` and `vulkan` are in `examples/15_programs`, `model` in `examples/14_modules`, `hello` in `examples/01_basics`. `multi20` is a generated project of 20 modules

| Workload | `-jobs 1` before (ms) | after (ms) | Change | `-jobs 12` before (ms) | after (ms) | Change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `self (cold)` | 5,333 | 5,107 | -4.2% | 2,352 | 2,121 | -9.8% |
| `self (cache, no change)` | 2,452 | 2,091 | -14.7% | 1,920 | 1,533 | -20.2% |
| `stdlib-lib (-O0)` | 455 | 429 | -5.8% | 220 | 205 | -6.9% |
| `multi100 (-O0)` | 3,318 | 3,280 | -1.1% | 870 | 869 | -0.1% |
| `single-93k (-O0)` | 3,086 | 3,045 | -1.3% | 917 | 893 | -2.7% |
| `ui_editor (-O0)` | 1,347 | 1,321 | -1.9% | 579 | 540 | -6.8% |
| `model (-O0)` | 2,011 | 2,001 | -0.5% | 676 | 640 | -5.3% |
| `vulkan (-O0)` | 627 | 615 | -2.0% | 400 | 356 | -11.1% |
| `hello (cache)` | 105 | 95 | -9.3% | 95 | 83 | -11.8% |
| `hello (-O0)` | 301 | 291 | -3.5% | 297 | 222 | -25.1% |
| `run-heavy` | 853 | 846 | -0.7% | 840 | 779 | -7.3% |
| `run-many` | 771 | 759 | -1.6% | 495 | 481 | -2.9% |
| `stdlib-lib (-O2)` | 729 | 705 | -3.3% | 642 | 634 | -1.1% |
| `multi20 (-O2)` | 4,007 | 3,974 | -0.8% | 3,951 | 3,824 | -3.2% |
| `ui_editor (-O2)` | 6,737 | 6,692 | -0.7% | 6,588 | 5,053 | -23.3% |
| `model (-O2)` | 11,772 | 11,782 | +0.1% | 11,566 | 8,810 | -23.8% |
| `self (release)` | 29,625 | 29,480 | -0.5% | 29,228 | 20,162 | -31.0% |
| `self (cold)`, debug compiler | 9,950 | 8,910 | -10.4% | 4,226 | 3,383 | -19.9% |

- A release build generates the code of its procedures in batches on the threads. The passes still run on the whole module on one thread: 16 s of the 20 s of `self (release)`. The peak memory of `self (release)` with `-jobs 12` goes from 893 MB to 1,714 MB, because each batch has a copy of the module
- The `#run`s of a workspace of a build metaprogram share one module and one machine: `lower` of `self (cold)` goes from 251 ms to 85 ms with `-jobs 12`
- A debug build has batches of 64 procedures or more (before: 256)

## Heap allocators

`tools/bench/heap_bench.sm` compares three allocators through the `Allocator` interface. Each one gives zeroed blocks:

- `platform`: `HEAP_PLATFORM` of the `Memory` module (`HEAP` before the switch of 2026-12-25). Windows: `HeapAlloc` of the process heap and a zero fill. Linux: glibc `malloc` and `memset`.
- `native`: `HEAP_NATIVE` of the `Heap` module. `HEAP` uses the same code.
- `mimalloc`: mimalloc 2.2.4 (`mi_zalloc_aligned`, `mi_realloc_aligned`, `mi_free`), built from upstream `src/static.c` with clang 23 (`-O3 -DNDEBUG -DMI_SHARED_LIB -DMI_SHARED_LIB_EXPORT`, and `-DMI_WIN_NOREDIRECT` on Windows) as a shared library and loaded at run time.

Each run of a workload is a child process of the benchmark. The time is the wall time of the workload in the child. The peak memory is that of the child process: `PeakPagefileUsage` of `GetProcessMemoryInfo` (committed bytes) on Windows, `VmHWM` of `/proc/self/status` (resident bytes) on Linux. It includes the start of the process (about 1 MiB) and, for `mimalloc`, the memory that mimalloc takes at its start (Windows: about 32 MiB committed).

Workloads:

- `single`: one thread replaces random blocks of a set of 4,096 live blocks, 5,000,000 times. Sizes: 80 percent 16 to 256 bytes, 18 percent to 4 KiB, 2 percent to 64 KiB.
- `pairs`: 20,000,000 times one block of 64 bytes and its free.
- `threads`: each logical processor runs the workload of `single` with 2,000,000 replacements on its own blocks.
- `producer-consumer`: 6 producer threads give 2,000,000 blocks each (sizes of `single`) through a ring to 6 consumer threads, which free them.
- `large`: 20,000 blocks of 128 KiB to 4.1 MiB, each with a write at the start and at the end, and its free.
- `resize`: 8 dynamic arrays of `s64` grow in turn with `arrayAdd`, each to a random count from 1 to 100,000 (the bit length of the count is uniform), then `arrayFree`; 100,000,000 elements in all.
- `burst`: each logical processor allocates 1,000,000 blocks of 16 to 256 bytes, then frees all; 2 rounds.
- `cross`: each logical processor has 1,024 slots. 1,000,000 times, a thread frees the block of a random slot of another thread and puts a new block (sizes of `single`) in a random own slot.
- `larson`: 40 generations of one thread for each logical processor. Each thread gets the 1,000 blocks of a thread of the last generation and replaces random blocks 50,000 times (16 to 512 bytes).
- `aligned`: the workload of `single` with 3,000,000 replacements and random alignments from 32 to 4,096.

Host: AMD Ryzen 5 2600X (6 cores, 12 threads); Windows 10 and Ubuntu 24.04 in WSL 2 on the same machine. No Linux host without WSL was available. Release builds (`-release`) of the stage 1 compiler. Milliseconds: the median of 5 runs, with the fastest and the slowest run (2026-12-22).

| Workload | Windows `platform` | Windows `native` | Windows `mimalloc` | Linux `platform` | Linux `native` | Linux `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `single` | 942 (924-1,027) | 390 (374-396) | 477 (462-499) | 620 (588-668) | 406 (384-446) | 506 (490-525) |
| `pairs` | 1,292 (1,277-1,324) | 382 (371-389) | 345 (342-371) | 361 (348-371) | 286 (274-292) | 347 (343-349) |
| `threads` | 2,771 (2,749-2,895) | 2,181 (2,133-2,225) | 2,561 (2,545-2,625) | 2,447 (2,407-2,526) | 2,220 (2,195-2,346) | 2,667 (2,627-2,811) |
| `producer-consumer` | 1,706 (1,675-1,876) | 581 (455-726) | 466 (418-563) | 2,831 (2,596-3,376) | 663 (556-780) | 614 (601-628) |
| `large` | 9,267 (7,406-9,990) | 716 (708-719) | 840 (811-900) | 922 (905-997) | 398 (386-415) | 1,070 (939-1,197) |
| `resize` | 687 (622-740) | 432 (418-444) | 214 (211-218) | 411 (396-458) | 576 (574-636) | 235 (220-319) |
| `burst` | 2,450 (2,348-2,743) | 763 (720-808) | 689 (664-821) | 3,179 (2,845-4,322) | 698 (682-754) | 678 (641-775) |
| `cross` | 1,319 (1,260-1,463) | 580 (562-605) | 948 (915-969) | 1,413 (1,373-1,445) | 666 (624-695) | 1,011 (1,004-1,038) |
| `larson` | 545 (523-754) | 171 (168-193) | 151 (148-157) | 356 (352-383) | 255 (250-260) | 214 (209-214) |
| `aligned` | 877 (860-987) | 392 (386-397) | 776 (755-820) | 977 (974-1,007) | 503 (477-621) | 906 (877-1,337) |

Peak memory in MiB, the median of the 5 runs:

| Workload | Windows `platform` | Windows `native` | Windows `mimalloc` | Linux `platform` | Linux `native` | Linux `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `single` | 12 | 22 | 33 | 10 | 15 | 18 |
| `pairs` | 1 | 1 | 33 | 2 | 2 | 4 |
| `threads` | 94 | 235 | 161 | 96 | 130 | 132 |
| `producer-consumer` | 12 | 101 | 226 | 13 | 26 | 52 |
| `large` | 7 | 5 | 33 | 10 | 2 | 8 |
| `resize` | 5 | 8 | 33 | 6 | 6 | 8 |
| `burst` | 2,065 | 1,801 | 1,925 | 1,880 | 1,798 | 1,919 |
| `cross` | 25 | 200 | 107 | 20 | 57 | 93 |
| `larson` | 8 | 16 | 49 | 9 | 10 | 11 |
| `aligned` | 16 | 34 | 33 | 13 | 24 | 22 |

A real workload: `tools/bench/heap_compiler.sh` builds two optimized compilers from the committed source. In one of them, a script sets `HEAP` of the `Memory` module to the heap of the OS (before the switch: `HEAP` of `compiler/` to `HEAP_NATIVE`). Each compiler builds `compiler/Build.sm` without the cache (a debug build of the compiler). Milliseconds and peak memory in MiB, the median of 5 runs, with the fastest and the slowest run:

| Build | Windows `platform` | Windows `native` | Linux `platform` | Linux `native` |
| --- | ---: | ---: | ---: | ---: |
| `-jobs 1`, time | 3,252 (3,198-3,449) | 3,237 (3,152-3,553) | 5,274 (5,051-6,300) | 5,222 (4,979-6,035) |
| `-jobs 1`, peak memory | 946 | 1,086 | 808 | 794 |
| `-jobs 12`, time | 1,062 (1,017-1,144) | 1,065 (982-1,120) | 2,025 (1,985-3,026) | 2,133 (2,021-2,176) |
| `-jobs 12`, peak memory | 1,093 | 1,275 | 873 | 857 |

Notes:

- `native` is faster than `platform` in each workload on both systems, except `resize` on Linux. glibc `realloc` moves a large block with `mremap` and does not copy it; `native` copies each block that cannot grow in place.
- mimalloc is more than 5 percent faster than `native` in `pairs` (Windows), `producer-consumer` (both systems), `resize` (both systems), `burst` (Windows) and `larson` (both systems).
- The spread of `producer-consumer` is large for `native` (455 to 726 ms on Windows, 556 to 780 ms on Linux). The consumer frees each block remotely; the time depends on how often the owner collects its list.
- Peak memory of `native` is more than 10 percent above `platform` in `single`, `threads`, `producer-consumer`, `resize`, `cross`, `larson` and `aligned` (Windows), and in `single`, `threads`, `producer-consumer`, `cross`, `larson` and `aligned` (Linux). The largest differences are in `producer-consumer` and `cross` on Windows (101 and 200 MiB against 12 and 25 MiB): the blocks that other threads free wait in the list of the owner until its next allocation, and on Windows the peak counts committed slices that wait for the purge delay.
- The compiler build with `native` has the same time on Windows. On Linux, `-jobs 12` is 5 percent slower (median). The peak memory is 15 to 17 percent higher on Windows and 2 percent lower on Linux.
- Windows `platform` fills each large block with zeros; the other two get zero pages from the OS.

Run:

```powershell
.\build\stage1\seam.exe build tools/bench/heap_bench.sm -release -o build/bench/heap_bench.exe
copy <mimalloc>\mimalloc.dll build\bench\
.\build\bench\heap_bench.exe
bash tools/bench/heap_compiler.sh build/stage1/seam.exe build/bench/heap_bench.exe
```

`heap_bench <workload> ...` runs only the given workloads. On Linux, put `libmimalloc.so` in a directory of `LD_LIBRARY_PATH`, and give `heap_compiler.sh` a directory outside `/mnt` as the fourth argument in WSL.

### Remote free for each page

Each page has its own atomic list of blocks that other threads freed (`ThreadFree`). The owner takes the list of a page when the page has no local free blocks. A full page goes on a list of the heap at its first remote free (a flag in bit 0 of `ThreadFree`). Same host; the workloads with remote frees, all three allocators in one run (2026-12-22). Other programs used the CPU during these runs: compare the columns of one system, not the runs.

| Workload | Windows `platform` | Windows `native` | Windows `mimalloc` | Linux `platform` | Linux `native` | Linux `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `threads` | 3,006 (2,993-3,059) | 2,248 (2,222-2,265) | 2,659 (2,581-2,726) | 2,690 (2,629-2,753) | 2,387 (2,372-2,451) | 2,909 (2,855-2,989) |
| `producer-consumer` | 1,925 (1,840-2,178) | 575 (515-693) | 622 (473-738) | 2,753 (2,541-2,939) | 804 (677-835) | 900 (671-970) |
| `burst` | 2,777 (2,574-2,920) | 867 (816-881) | 770 (739-801) | 3,722 (3,571-4,151) | 991 (909-1,045) | 779 (712-881) |
| `cross` | 1,515 (1,438-1,553) | 657 (618-724) | 868 (840-876) | 1,727 (1,608-2,083) | 834 (818-899) | 1,200 (1,164-1,274) |
| `larson` | 632 (547-719) | 209 (171-263) | 175 (144-226) | 379 (333-563) | 255 (230-279) | 216 (209-231) |

Peak memory in MiB:

| Workload | Windows `platform` | Windows `native` | Windows `mimalloc` | Linux `platform` | Linux `native` | Linux `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `threads` | 94 | 235 | 161 | 96 | 130 | 132 |
| `producer-consumer` | 14 | 87 | 226 | 13 | 22 | 53 |
| `burst` | 1,956 | 1,798 | 1,892 | 1,880 | 1,796 | 1,823 |
| `cross` | 25 | 200 | 107 | 20 | 55 | 88 |
| `larson` | 8 | 16 | 112 | 9 | 10 | 12 |

- `producer-consumer` and `cross` of `native` are below mimalloc on both systems (the target of the step).
- mimalloc is still faster in `burst` and `larson`. The peak memory of `native` in `cross` and `threads` on Windows does not change.

### Fast path of allocation and free

Allocation of a block to 1,024 bytes without extra alignment takes the size class from a table (`#run`) and the block from the free list of the page, and zeroes blocks to 256 bytes with stores of 16 bytes; the other cases go to a `#cold` procedure. A free compares one field of the segment (`OwnerHeap`) with the heap of the thread; large blocks, segments with aligned blocks and remote frees go to a `#cold` procedure. In `pairs`, the loop has no calls. Same host, one run of the workloads for each system (2026-12-22); other programs used the CPU, so compare the columns of one system:

| Workload | Windows `platform` | Windows `native` | Windows `mimalloc` | Linux `platform` | Linux `native` | Linux `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `single` | 1,052 (1,001-1,389) | 430 (352-479) | 686 (510-847) | 1,213 (859-1,513) | 514 (453-814) | 706 (571-1,146) |
| `pairs` | 1,310 (1,290-1,830) | 296 (261-312) | 391 (365-417) | 429 (379-505) | 231 (229-243) | 391 (383-401) |
| `threads` | 3,321 (3,128-3,782) | 2,237 (2,213-2,300) | 2,706 (2,643-2,724) | 3,135 (2,876-3,185) | 2,655 (2,614-2,886) | 2,960 (2,936-3,221) |
| `resize` | 693 (659-740) | 457 (433-468) | 205 (183-256) | 421 (398-472) | 650 (621-661) | 271 (252-278) |
| `larson` | 776 (732-821) | 227 (223-257) | 238 (212-253) | 482 (358-535) | 234 (212-257) | 238 (215-254) |
| `aligned` | 969 (951-1,109) | 580 (509-639) | 1,049 (1,026-1,107) | 1,139 (1,087-1,168) | 644 (618-696) | 1,332 (1,113-1,371) |

- `pairs` and `single` of `native` are below mimalloc on both systems (the target of the step). The peak memory does not change.
- `resize` stays slower than mimalloc on both systems and slower than `platform` on Linux: the next step ("large blocks and resize").

### Cache of large segments

Each thread heap keeps up to 8 freed large segments (at most 64 MiB committed) for `PURGE_DELAY_MS`. A large block takes the smallest cached segment that has the space. A block to 1 MiB gets a zero fill (its pages are in memory); a larger block gets new pages (decommit and commit), so a block that is only partly written stays fast. Before the cache, `resize` was mostly page faults of new pages (Linux `perf`: 1,949 `mmap` and 1,935 `munmap` calls in one run). Same host, one run for each system (2026-12-22):

| Workload | Windows `platform` | Windows `native` | Windows `mimalloc` | Linux `platform` | Linux `native` | Linux `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `single` | 1,074 (1,052-1,242) | 454 (360-637) | 576 (513-669) | 931 (694-984) | 464 (412-566) | 916 (650-1,028) |
| `large` | 12,802 (11,575-13,989) | 765 (734-874) | 1,324 (1,206-1,400) | 1,245 (1,186-1,551) | 402 (367-432) | 942 (900-1,191) |
| `resize` | 689 (665-890) | 219 (192-296) | 235 (189-270) | 436 (400-472) | 281 (205-291) | 274 (238-290) |

Peak memory of `resize` in MiB: Windows 5, 11 and 33; Linux 6, 8 and 8 (`platform`, `native`, `mimalloc`).

- `resize` of `native` is now faster than `platform` on both systems, below mimalloc on Windows and 3 percent above it on Linux. Before: 432 and 576 ms.

### Checks and stress tests

`tools/bench/heap_stress.sm` runs the stress program of `tests/run/heap_native_stress.sm` (`tools/bench/heap_stress_body.sm`) for a time. Each round starts 16 threads, which take the heaps of the threads of the last round. Each thread does 200,000 operations on 512 slots: replace a block (45 percent), resize it (20 percent), exchange it with a slot of a shared array of 64 blocks (15 percent; the next thread frees it remotely) and free it (20 percent). Sizes: 70 percent to 256 bytes, 20 percent to 4 KiB, 9.5 percent to 64 KiB, 0.5 percent from 128 KiB to 1 MiB; 10 percent of the blocks have an alignment of 32 to 4,096. Each block holds a pattern from its address. The program checks all bytes of the first and the last KiB of a block and every 251st byte between them: a new block and the new bytes of a resize must be zero, and a block must keep its pattern until its free. Same host, 300 seconds for each run (2026-12-22):

| Run | Windows rounds | Windows wrong bytes | Linux rounds | Linux wrong bytes |
| --- | ---: | ---: | ---: | ---: |
| `CHECKS = false` | 143 | 0 | 106 | 0 |
| `CHECKS = true` | 137 | 0 | 111 | 0 |

- The thread sanitizer reports nothing for `tests/run/heap_native_stress.sm` and `heap_native_stress_checks.sm` (3 rounds of 8 threads with 20,000 operations each).
- A test of the program: without the zero fill of the new bytes of a resize in place, the short test finds 1,571,860 wrong bytes.
- The rounds of the two builds are near: the checks of a free are a few loads. Other programs used the CPU during the runs.

Run:

```powershell
.\build\stage1\seam.exe build tools/bench/heap_stress.sm -release -o build/bench/heap_stress.exe
.\build\bench\heap_stress.exe 300 16
```

The arguments are the seconds and the threads. Set `CHECKS` in the file to `true` for a run with the checks of the heap.

### Commit of pages

On Windows, a page commits its bytes in steps of 16 KiB when its bump pointer reaches them (`COMMIT_STEP`); before, a new page committed all its slices (64 KiB, or 1 MiB for blocks above 8 KiB). Each slice records its committed bytes (`HeapSegment.SliceCommitted`), so a new page on the slices of an earlier page uses their committed bytes. On Linux, a page did not commit in steps (`COMMIT_PAGE`; now the whole segment is committed, see "Burst: commits and first use of blocks"): untouched pages use no memory there, and commits of 16 KiB made `burst` 3 times slower (806 to 2,580 ms), because each `mprotect` takes the lock of the address space. Same host, Windows, one run before and one after the change (2026-12-22):

| Workload | `platform` | `native` before | `native` after | `mimalloc` |
| --- | ---: | ---: | ---: | ---: |
| `single` | 12 | 22 | 13 | 33 |
| `threads` | 94 | 233 | 133 | 161 |
| `producer-consumer` | 12 | 87 | 19 | 226 |
| `resize` | 5 | 12 | 7 | 33 |
| `cross` | 27 | 200 | 56 | 108 |
| `larson` | 8 | 16 | 9 | 49 |
| `aligned` | 17 | 34 | 24 | 33 |

Peak memory in MiB; `platform` and `mimalloc` of the run after the change. The other workloads do not change. Milliseconds of the run after the change:

| Workload | Windows `platform` | Windows `native` | Windows `mimalloc` | Linux `platform` | Linux `native` | Linux `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `single` | 1,044 (1,031-1,567) | 520 (420-632) | 760 (684-961) | 730 (697-808) | 468 (440-476) | 568 (528-593) |
| `pairs` | 1,386 (1,334-1,436) | 259 (245-268) | 373 (356-381) | 342 (335-408) | 231 (211-246) | 380 (377-390) |
| `threads` | 3,118 (3,020-3,455) | 2,347 (2,165-2,463) | 2,626 (2,586-2,729) | 2,715 (2,692-2,731) | 2,474 (2,425-2,483) | 2,953 (2,787-2,967) |
| `producer-consumer` | 1,710 (1,678-2,004) | 487 (464-512) | 542 (485-551) | 2,643 (2,550-2,864) | 567 (529-673) | 651 (564-793) |
| `large` | 11,398 (11,305-11,420) | 731 (726-747) | 836 (831-856) | 900 (872-948) | 378 (350-409) | 972 (953-990) |
| `resize` | 609 (590-622) | 291 (251-296) | 223 (206-238) | 414 (384-458) | 265 (244-333) | 269 (246-300) |
| `burst` | 2,344 (2,295-2,395) | 867 (844-880) | 666 (657-672) | 3,193 (3,115-3,362) | 814 (754-896) | 658 (617-682) |
| `cross` | 1,137 (1,084-1,164) | 575 (571-584) | 838 (831-849) | 1,457 (1,358-1,515) | 746 (685-763) | 1,046 (1,016-1,053) |
| `larson` | 526 (523-537) | 147 (144-155) | 157 (150-161) | 374 (355-389) | 233 (219-245) | 215 (212-236) |
| `aligned` | 899 (891-903) | 453 (447-471) | 772 (766-784) | 1,050 (981-1,055) | 603 (555-621) | 916 (907-943) |

- The times of `native` do not change on either system (the run before the change: Windows `burst` 843, `resize` 299; Linux `burst` 811, `resize` 328).
- The peak memory on Linux does not change: `cross` 53 MiB, `producer-consumer` 21, `threads` 130 (`platform`: 19, 13 and 96).
- `resize` on Windows is 30 percent slower than mimalloc in this run and in the run before the change (299 against 225 ms); the run in "Cache of large segments" had 219 against 235 ms.
- `heap_stress` for 300 seconds with 16 threads: 0 wrong bytes without and with `CHECKS` on both systems (Windows 119 and 111 rounds, Linux 43 and 44 rounds; the two systems ran at the same time).

Changes that did not help (Windows, before the step of 16 KiB was fixed):

- A commit that doubles the committed bytes of the page (16, 16, 32 KiB): `cross` 69 MiB against 56 with fixed steps of 16 KiB, at the same speed.
- `PURGE_DELAY_MS = 0`: `cross` 45 MiB and `threads` 120 MiB, but `resize` 536 ms (297 before) and `burst` 1,116 ms (765 before): each page event then decommits and sweeps all pages.
- A limit of 1 MiB of retired bytes for each heap, decommitted at a page event above the limit: `cross` 77 to 71 MiB, `burst` 765 to 1,041 ms (the second round of `burst` uses the retired pages).
- A sweep of all pages (collect the remote frees, retire the empty pages) at a new page, once for each `PageCount / 8` new pages: with the last page of each class, `cross` 124 MiB and `producer-consumer` twice as slow; without it, no change.

The committed memory of `cross` on Windows, for each thread at the end of the workload (a temporary count in the heap; about 4.7 MiB in 47 pages): 1.1 MiB after the bump pointers of the pages (a page on reused slices gets all the committed bytes of the earlier page), 1.1 MiB in local free lists, 0.7 MiB in `ThreadFree` lists, 0.4 MiB retired, 1 MiB live blocks and the segment headers. About 0.9 MiB of the free lists is in pages without live blocks, which stay because each is the last page of its class.

### Arena chunks in the compiler build

With the commit in steps, the compiler build with `native` still used 11 percent (`-jobs 1`) and 10 percent (`-jobs 12`) more peak memory than `platform` on Windows. A count in the heap (temporary, in the build of `tools/bench/heap_compiler.sh`) showed the cause: at the peak, the pages held 605 MiB of blocks in 607 MiB committed, but the program asked for about 120 MiB less. 8,696 blocks of 64 KiB and 32 bytes went into the class of 80 KiB: an arena chunk of 64 KiB took its 32-byte header on top of the chunk size. Now a chunk with its header is `ChunkSize` bytes (`modules/Prelude/Memory/Memory.sm`), so a chunk of a power of two fills a size class. Same host, the median of 5 runs (2026-12-23):

| Build | Windows `platform` | Windows `native` | Linux `platform` | Linux `native` |
| --- | ---: | ---: | ---: | ---: |
| `-jobs 1`, time | 3,680 (3,657-3,773) | 3,614 (3,477-3,706) | 5,896 (5,715-6,036) | 5,824 (5,523-6,109) |
| `-jobs 1`, peak memory | 1,034 | 1,068 | 882 | 862 |
| `-jobs 12`, time | 1,176 (1,137-1,249) | 1,183 (1,167-1,214) | 2,691 (2,354-3,823) | 2,753 (2,335-3,552) |
| `-jobs 12`, peak memory | 1,190 | 1,198 | 952 | 922 |

- Windows peak memory of `native` before the change of the arena: 1,153 MiB (`-jobs 1`) and 1,311 MiB (`-jobs 12`); `platform` 1,039 and 1,189.
- The peak memory of `native` is 3 and 1 percent above `platform` on Windows and below it on Linux. The times are the same.

### Burst: commits and first use of blocks

`perf` (WSL, `burst`) showed 6.3 s of system time for `native` and 2.8 s for mimalloc: 12 threads waited for the lock of the address space in `mprotect` (commit of each page) and in `madvise` with `mprotect` (decommit). 14 percent of the time was in `allocateSlow`, which gave out each block that was never used before. Changes:

- Linux: a segment is committed as a whole with one `mprotect`, and retired slices go back with `MADV_DONTNEED` only (`COMMIT_SEGMENT`).
- A block that was never given out comes from the fast path when the free list and `ThreadFree` of the page are empty.
- Windows: a commit step is at least 1/256 of the committed bytes of the heap (`COMMIT_SHARE`), so a heap above 16 MiB commits pages of 64 KiB with one call.
- `PURGE_DELAY_MS` is 200 (before: 100). With 100, a part of the memory of the first round went back to the OS and was committed again in the second round.

Same host, 21 runs of each allocator in turn, so that the load of the host is the same for all (2026-12-24). Milliseconds:

| Workload | Windows before | Windows after | Windows `mimalloc` | Linux before | Linux after | Linux `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `burst` | 959 (856-1,399) | 823 (721-1,190) | 799 (726-1,136) | 1,193 (910-1,516) | 837 (645-1,150) | 921 (786-1,161) |
| `resize` | 307 (220-334) | 289 (202-356) | 251 (189-340) | 342 (266-399) | 320 (231-435) | 305 (251-387) |
| `larson` | 244 (198-275) | 246 (214-276) | 248 (216-290) | 308 (250-496) | 297 (234-402) | 311 (215-392) |

All workloads after the change on Windows, the median of 5 runs, milliseconds and peak memory in MiB:

| Workload | `platform` | `native` | `mimalloc` | Memory `platform` | Memory `native` | Memory `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `single` | 1,827 | 796 | 930 | 12 | 14 | 33 |
| `pairs` | 1,520 | 359 | 466 | 1 | 1 | 33 |
| `threads` | 3,403 | 2,297 | 2,745 | 93 | 141 | 160 |
| `producer-consumer` | 2,214 | 654 | 633 | 13 | 21 | 226 |
| `large` | 12,868 | 836 | 1,030 | 7 | 5 | 33 |
| `resize` | 737 | 291 | 242 | 5 | 7 | 33 |
| `burst` | 3,018 | 750 | 735 | 1,993 | 1,801 | 1,925 |
| `cross` | 1,336 | 636 | 939 | 27 | 55 | 108 |
| `larson` | 631 | 244 | 271 | 8 | 10 | 204 |
| `aligned` | 1,129 | 590 | 1,154 | 16 | 25 | 33 |

- `burst` is 3 percent slower than mimalloc on Windows and 9 percent faster on Linux.
- `resize` is 15 percent slower than mimalloc on Windows and 5 percent on Linux. Its spread is larger than the difference: in another run with 11 runs in turn on Windows, both had 326 ms.
- The peak memory on Linux does not change more than 4 MiB in any workload. On Windows, the longer delay adds 5 MiB in `threads` (136 to 141).
- The compiler build with `native`, peak memory against `platform`: Windows 1,084 and 1,033 MiB (`-jobs 1`), 1,199 and 1,192 (`-jobs 12`); Linux 827 and 846, 889 and 910. The times differ by at most 3 percent.
- `heap_stress` for 300 seconds with 16 threads: 0 wrong bytes without and with `CHECKS` (Windows 94 and 98 rounds, Linux 44 and 47; the two systems ran at the same time).
- No gain: the release of a segment without pages with no decommit before it (825 and 851 ms in `burst` on Windows).

### Resize: bytes written two times

A resize that moves a block set the whole new block to zero and then copied the old bytes over it. Now only the bytes after the copied ones become zero (`skip` of `allocateSlow`). `resize`, 21 runs of each allocator in turn, milliseconds (2026-12-24):

| System | `native` before | `native` after | `mimalloc` |
| --- | ---: | ---: | ---: |
| Windows | 289 (194-335) | 254 (192-288) | 242 (182-319) |
| Linux | 314 (227-336) | 284 (209-325) | 271 (240-325) |

- The medians on Windows depend on the run: with 81 runs in turn, the mean is 274 ms before, 267 after and 224 for mimalloc.
- The rest of the difference on Windows is not in the allocator. With a timer around each call, the calls take 56 to 63 ms with `native` and 63 to 65 ms with mimalloc, and both have about 2,400 page faults. The loop that adds the elements is slower on the blocks of `native`, but only the loop of this workload: with the same allocations, a loop that adds 16 elements in turn to each array takes 310 and 307 ms, and the same loop with a timer in it 297 and 287 ms (`native` and mimalloc, 40 runs in random order on one core).
- No gain: a different offset for each large block (by pages or by cache lines), no growth in place, and no decommit of a part of a cached segment.
- `heap_stress` for 300 seconds with 16 threads: 0 wrong bytes without and with `CHECKS` (Windows 105 and 114 rounds, Linux 46 and 49; the two systems ran at the same time).

### Span pages and aligned blocks

A count in the heap and a simulation of `threads` showed the causes of the peak memory: each size class from 8 to 64 KiB kept the memory of its own largest number of blocks (about 7 MiB for each thread, with 2.7 MiB of live blocks), and small pages in the middle of 16 free slices made the next page of 16 slices take a new segment. Changes:

- A block with an alignment above 16 has its size rounded up to the alignment. The block size of its class is then a multiple of the alignment, so the block needs no padding, and a free does not search for the block start.
- Blocks above 4 KiB (to 128 KiB) are runs of 4 KiB units in pages of 1 MiB that all sizes share (span pages). Free runs next to each other join.
- A small page takes the last free slice of a segment and a span page the first free run of 16 slices.
- A new span page goes to the end of the list, so the older pages fill first and the newest become empty.

Same host, one run of all workloads for each system, the median of 5 runs (2026-12-25). "Before" is the run in "Burst: commits and first use of blocks" for Windows and the notes of "Commit of pages" for Linux. Peak memory in MiB:

| Workload | Windows before | Windows after | Windows `platform` | Linux after | Linux `platform` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `single` | 14 | 12 | 12 | 13 | 10 |
| `threads` | 141 | 109 | 93 | 102 | 96 |
| `producer-consumer` | 21 | 13 | 13 | 14 | 13 |
| `resize` | 7 | 7 | 5 | 8 | 6 |
| `burst` | 1,801 | 1,802 | 2,041 | 1,798 | 1,880 |
| `cross` | 55 | 28 | 27 | 25 | 20 |
| `larson` | 10 | 9 | 8 | 10 | 9 |
| `aligned` | 25 | 15 | 16 | 17 | 13 |

Linux before: `threads` 130, `producer-consumer` 21, `cross` 53. Milliseconds:

| Workload | Windows `platform` | Windows `native` | Windows `mimalloc` | Linux `platform` | Linux `native` | Linux `mimalloc` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `single` | 1,036 (985-1,079) | 357 (346-373) | 527 (518-528) | 682 (637-734) | 417 (403-473) | 541 (528-584) |
| `threads` | 2,887 (2,849-3,003) | 2,124 (2,103-2,137) | 2,561 (2,532-2,599) | 2,648 (2,634-2,738) | 2,442 (2,423-2,453) | 2,927 (2,867-2,935) |
| `producer-consumer` | 1,717 (1,710-1,795) | 425 (350-475) | 568 (380-639) | 2,810 (2,391-2,939) | 504 (367-580) | 630 (520-772) |
| `resize` | 607 (592-650) | 277 (260-286) | 236 (214-254) | 372 (360-405) | 280 (210-300) | 255 (248-293) |
| `burst` | 2,368 (2,358-2,402) | 715 (681-726) | 683 (671-693) | 3,150 (3,016-3,421) | 661 (647-705) | 733 (704-814) |
| `cross` | 1,158 (1,142-1,201) | 389 (378-395) | 848 (846-849) | 1,540 (1,510-1,584) | 511 (473-517) | 1,015 (994-1,061) |
| `larson` | 564 (530-577) | 154 (145-185) | 164 (152-208) | 368 (356-373) | 234 (215-241) | 215 (211-235) |
| `aligned` | 890 (888-925) | 379 (369-386) | 793 (781-827) | 1,043 (1,021-1,057) | 476 (469-487) | 974 (948-1,030) |

- On Windows, before and after on the same day: `cross` 699 and 389 ms, `aligned` 638 and 379, `single` 450 and 357.
- `pairs` and `large` do not change.
- The compiler build with `native` against `platform`: Windows peak memory 1,070 and 1,037 MiB (`-jobs 1`), 1,200 and 1,192 (`-jobs 12`); Linux 850 and 846, 894 and 909. The times on Windows differ by at most 2 percent. Linux `-jobs 1`: 6,676 and 6,686 ms (15 runs in turn).
- `heap_stress` for 300 seconds with 16 threads, now with alignments to 64 KiB: 0 wrong bytes without and with `CHECKS` (Windows 114 and 117 rounds, Linux 55 and 55; the two systems ran at the same time).
- No gain: pages of 4 or 8 slices for the blocks above 8 KiB (before the span pages; `cross` 70 and 57 MiB against 53), commit steps of 4 or 8 KiB, and a new page on committed slices first (`threads` 151 MiB against 138).

### The native heap as `HEAP`

`HEAP` is the native heap and `HEAP_PLATFORM` the heap of the OS. The `Memory` module loads `Heap` in every program, with only the atomics of `Thread` and no `Clock`. Windows, same host, release compilers (2026-12-25). Compile of `examples/01_basics/hello.sm` without the cache, the median of 21 runs in turn:

| Build | Before | After |
| --- | ---: | ---: |
| Debug, time | 129 ms | 150 ms |
| Debug, executable | 65,024 bytes | 88,576 bytes |
| `-release`, time | 352 ms | 509 ms |
| `-release`, executable | 43,008 bytes | 53,760 bytes |

- The time is LLVM work for the procedures of the heap, the same for each program.
- 50,000,000 pairs of an allocation of 64 bytes and its free: `HEAP` 635 to 794 ms, `HEAP_PLATFORM` 3,276 to 3,588. Without `#force_inline` of `nativeHeapProc`, `HEAP` had one more call and was 20 percent slower than `HEAP_NATIVE`.
- The compiler builds `compiler/Build.sm` with `-jobs 12` in 2,282 ms with the native heap and 2,319 ms with the platform heap (median of 31 runs in turn), and has 1 percent more peak memory (1,221 and 1,212 MiB). With `-jobs 1`: the same time and 3 percent more peak memory (1,093 and 1,060 MiB).
- `heap_stress` for 300 seconds with 16 threads: 0 wrong bytes without and with `CHECKS` (Windows 106 and 101 rounds, Linux 51 and 54; the two systems ran at the same time).

## Reproducing

With Thor:

```powershell
thor bench gen
thor bench
```

For the Seam compiler, build stage 2 and run the script with `-Jobs`:

```powershell
.\build\bench\seam.exe build compiler/Build.sm - release out=build/bench/stage1r
.\build\bench\stage1r\seam.exe build compiler/Build.sm -no-cache - release out=build/bench/stage2r
powershell -ExecutionPolicy Bypass -File .\tools\bench\run_bench.ps1 -Compiler build\bench\stage2r\seam.exe -Jobs 1
powershell -ExecutionPolicy Bypass -File .\tools\bench\run_bench.ps1 -Compiler build\bench\stage2r\seam.exe -Jobs 12
```

Only the `#run` workloads (`-Only` takes name prefixes):

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\bench\run_bench.ps1 -Compiler build\bench\stage2r\seam.exe -Jobs 1 -Only run-
```

The Odin compiler (in the git history before the swap) without Thor:

```powershell
odin build compiler-bootstrap -collection:seam=. -out:build/bench/seam.exe -o:speed
odin build tools/gen_bench -out:build/bench/gen_bench.exe -o:speed
.\build\bench\gen_bench.exe 93000 build/bench/bench.sm
.\build\bench\gen_bench.exe -modules 50 50000 build/bench/multi50
.\build\bench\gen_bench.exe -modules 100 100000 build/bench/multi100
.\build\bench\gen_bench.exe -run 1000 build/bench/run_many.sm
powershell -ExecutionPolicy Bypass -File .\tools\bench\run_bench.ps1
```
