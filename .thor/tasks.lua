return {
    tasks = {
        { name = "bootstrap", command = "bash tools/bootstrap.sh" },
        { name = "build", command = "build/stage0/seam.exe build compiler/Build.sm" },
        { name = "build self", command = "build/stage1/seam.exe build compiler/Build.sm - out=build/stage2" },
        { name = "build release", command = "build/stage0/seam.exe build compiler/Build.sm - release" },
        { name = "test", command = "build/stage1/seam.exe build compiler/Build.sm - test" },
        { name = "test suite", command = "build/stage1/seam.exe test-suite" },
        { name = "tsan compiler", command = "wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- sh tools/tsan_compiler.sh" },
        { name = "fuzz", command = "build/stage1/seam.exe fuzz -count 50" },
        { name = "run example", command = "build/stage1/seam.exe run examples/hello.sm" },
        { name = "build example", command = "build/stage1/seam.exe build examples/hello.sm -o build/hello.exe" },
        { name = "ir example", command = "build/stage1/seam.exe ir examples/hello.sm" },
        { name = "check sketches", command = "build/stage1/seam.exe check seam-sketch" },
        { name = "bench gen", command = "odin build tools/gen_bench -out:build/bench/gen_bench.exe -o:speed && build/bench/gen_bench.exe 93000 build/bench/bench.sm && build/bench/gen_bench.exe -modules 50 50000 build/bench/multi50 && build/bench/gen_bench.exe -modules 100 100000 build/bench/multi100" },
        { name = "bench", command = "build/stage1/seam.exe build compiler/Build.sm - release out=build/bench && powershell -ExecutionPolicy Bypass -File tools/bench/run_bench.ps1" },
        { name = "fmt", command = "thor fmt -w tools" },
    },
}
