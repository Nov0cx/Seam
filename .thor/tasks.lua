return {
    tasks = {
        { name = "build", command = "odin build compiler -collection:seam=. -out:build/seam.exe -debug -vet -strict-style" },
        { name = "build release", command = "odin build compiler -collection:seam=. -out:build/seam.exe -o:speed -vet -strict-style" },
        { name = "test", command = "odin test compiler -collection:seam=. -debug && odin test compiler/lexer -collection:seam=. -debug && odin test compiler/parser -collection:seam=. -debug && odin test compiler/types -collection:seam=. -debug && odin test compiler/check -collection:seam=. -debug && odin test compiler/ir -collection:seam=. -debug && odin test compiler/lower -collection:seam=. -debug && odin test compiler/lir -collection:seam=. -debug && odin test compiler/codegen -collection:seam=. -debug && odin test compiler/interp -collection:seam=. -debug && odin test compiler/llvm -collection:seam=. -debug && odin test compiler/ffi -collection:seam=. -debug && odin test compiler/suite -collection:seam=. -debug && odin test compiler/fuzz -collection:seam=. -debug" },
        { name = "test suite", command = "build/seam.exe test-suite" },
        { name = "fuzz", command = "build/seam.exe fuzz -count 50" },
        { name = "test interp", command = "odin test compiler/interp -collection:seam=. -debug -vet -strict-style" },
        { name = "test llvm", command = "odin test compiler/llvm -collection:seam=. -debug -vet -strict-style" },
        { name = "run example", command = "build/seam.exe run examples/hello.sm" },
        { name = "build example", command = "build/seam.exe build examples/hello.sm -o build/hello.exe" },
        { name = "ir example", command = "build/seam.exe ir examples/hello.sm" },
        { name = "check sketches", command = "build/seam.exe check seam-sketch" },
        { name = "bench gen", command = "odin build tools/gen_bench -out:build/bench/gen_bench.exe -o:speed && build/bench/gen_bench.exe 93000 build/bench/bench.sm && build/bench/gen_bench.exe -modules 50 50000 build/bench/multi50 && build/bench/gen_bench.exe -modules 100 100000 build/bench/multi100" },
        { name = "bench", command = "odin build compiler -collection:seam=. -out:build/bench/seam.exe -o:speed && powershell -ExecutionPolicy Bypass -File tools/bench/run_bench.ps1" },
        { name = "fmt", command = "thor fmt -w compiler tools" },
    },
}
