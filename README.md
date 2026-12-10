# Seam
A system programming language inspired by Jai and Odin.

## Build

The Odin bootstrap compiler is in `compiler-bootstrap/`. Run the commands from the repository root.

```
odin build compiler-bootstrap -collection:seam=. -out:build/seam.exe -debug
```

On Linux, use `-out:build/seam`. For an optimized build, use `-o:speed` instead of `-debug`.

CI builds and tests the compiler on Windows and Linux (x64). Linux ARM64 and macOS builds are not ported yet.

## Runtime requirements

Release archives do not bundle LLVM. Install LLVM 23 (major version 23) and put its `bin/` directory on `PATH`:

- Windows x64: `LLVM-C.dll` and `clang` from the LLVM 23 Windows release on `PATH`.
- Linux x64: `libLLVM-23.so` and `clang` from LLVM 23 (for example `clang-23` and `llvm-23` from `apt.llvm.org`, with `/usr/lib/llvm-23/bin` on `PATH` and `/usr/lib/llvm-23/lib` on `LD_LIBRARY_PATH` if needed).

## Run

```
build/seam.exe tokens <file>        print the tokens of a file
build/seam.exe parse <file>         print the syntax tree of a file
build/seam.exe check <file|dir>     parse files and report errors
build/seam.exe typecheck <file>     parse and type check one file
build/seam.exe ir <file>            print the Seam IR of one file
build/seam.exe run <file> [-- args] build through LLVM 23 and run the executable
build/seam.exe build <file> -o <exe>  compile one file through LLVM 23 (clang)
build/seam.exe test-suite [dir]     run tests/run/*.sm and tests/error/*.sm
```

The compiler has a lexer, parser, type checker, IR lowering, IR interpreter and LLVM backend for a core subset of one file.

## Test

```
odin test compiler-bootstrap -collection:seam=.
odin test compiler-bootstrap/lexer -collection:seam=.
odin test compiler-bootstrap/parser -collection:seam=.
odin test compiler-bootstrap/types -collection:seam=.
odin test compiler-bootstrap/check -collection:seam=.
odin test compiler-bootstrap/ir -collection:seam=.
odin test compiler-bootstrap/lower -collection:seam=.
odin test compiler-bootstrap/lir -collection:seam=.
odin test compiler-bootstrap/codegen -collection:seam=.
odin test compiler-bootstrap/interp -collection:seam=.
odin test compiler-bootstrap/llvm -collection:seam=.
odin test compiler-bootstrap/ffi -collection:seam=.
odin test compiler-bootstrap/suite -collection:seam=.
odin test compiler-bootstrap/fuzz -collection:seam=.
build/seam.exe test-suite
build/seam.exe check seam-sketch
```

The Thor tasks in `.thor/tasks.lua` run the same commands.

## License

- Compiler (the Odin source of the `seam` compiler and its tools): Apache License 2.0, see `LICENSE`.
- Everything else (runtime, standard modules, examples, `seam-sketch/`, the design document): zlib, see `LICENSE-ZLIB`.
