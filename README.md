# Seam
A system programming language inspired by Jai and Odin.

## Build

The compiler is written in Odin. Run the commands from the repository root.

```
odin build compiler -collection:seam=. -out:build/seam.exe -debug
```

On Linux, use `-out:build/seam`. For an optimized build, use `-o:speed` instead of `-debug`.

CI builds and tests the compiler on Windows and Linux (x64). Linux ARM64 and macOS builds are not ported yet.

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
odin test compiler/lexer -collection:seam=.
odin test compiler/parser -collection:seam=.
odin test compiler/types -collection:seam=.
odin test compiler/check -collection:seam=.
odin test compiler/ir -collection:seam=.
odin test compiler/lower -collection:seam=.
odin test compiler/interp -collection:seam=.
odin test compiler/llvm -collection:seam=.
odin test compiler/suite -collection:seam=.
build/seam.exe test-suite
build/seam.exe check seam-sketch
```

The Thor tasks in `.thor/tasks.lua` run the same commands.

## License

- Compiler (the Odin source of the `seam` compiler and its tools): Apache License 2.0, see `LICENSE`.
- Everything else (runtime, standard modules, examples, `seam-sketch/`, the design document): zlib, see `LICENSE-ZLIB`.
