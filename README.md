# Seam
A system programming language inspired by Jai and Odin.

## Build

The compiler is written in Seam and is in `compiler/`. A release of the compiler builds it (stage 0). Run the commands from the repository root (on Windows in Git Bash). `tools/bootstrap.sh` needs the GitHub CLI (`gh`).

```
bash tools/bootstrap.sh                               download the latest release into build/stage0
build/stage0/seam build compiler/Build.sm             build the compiler into build/stage1
build/stage0/seam build compiler/Build.sm - release   build an optimized compiler into build/stage1
```

`- out=<dir>` sets the output directory. CI builds and tests the compiler on Windows and Linux (x64). Linux ARM64 and macOS are not ported yet.

## Runtime requirements

LLVM 23 is statically linked into `seam`. Install `clang` 23 (major version 23) and put its `bin/` directory on `PATH` for linking compiled programs:

- Windows x64: `clang` from the LLVM 23 Windows release on `PATH`.
- Linux x64: `clang` from LLVM 23 (for example `clang-23` from `apt.llvm.org`, with `/usr/lib/llvm-23/bin` on `PATH`).

## Run

```
seam tokens <file>          print the tokens of a file
seam parse <file>           print the syntax tree of a file
seam check <file|dir>       parse files and report errors
seam typecheck <file>       parse and type check one file
seam ir <file>              print the Seam IR of one file
seam lir <file>             print the Lowered IR of one file
seam run <file> [-- args]   build through LLVM 23 and run the executable
seam build <file> -o <exe>  build through LLVM 23 (clang); a build metaprogram takes arguments after a lone -
seam test-suite             run tests/run, tests/build and tests/error
seam changelog              print the changelog embedded in a release build
seam update                 replace an installed release with the latest release (-check only looks)
seam fuzz                   compare the VM and the executables on generated programs
```

`seam -h` shows all commands and flags.

## Test

```
build/stage1/seam build compiler/Build.sm - test   build and run the unit tests of the compiler
build/stage1/seam test-suite
build/stage1/seam check examples
```

The Thor tasks in `.thor/tasks.lua` run the same commands.

## License

- Compiler (the source of the `seam` compiler in `compiler/` and its tools): Apache License 2.0, see `LICENSE`.
- Everything else (standard modules, examples, the design document): zlib, see `LICENSE-ZLIB`.
