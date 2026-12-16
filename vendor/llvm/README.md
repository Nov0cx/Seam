# LLVM 23.1.4 C API

The LLVM backend (`compiler/modules/Backend/LLVM`) builds the module through the LLVM C API (`llvmc.sm`). License: Apache-2.0 WITH LLVM-exception (`LICENSE`).

The folder names are `<ODIN_OS>-<ODIN_ARCH>`.

- `windows-amd64/LLVM-C.lib`: the import library of `LLVM-C.dll`, from `lib/` of the LLVM 23.1.4 Windows install (SHA-256 of the file `f8b52031f1e5b547bb94c7ef7d6a0b00893bcde5ea72cc7bc124ab934d2acad6`). At run time `LLVM-C.dll` comes from `PATH`: the `bin/` folder of the LLVM install, which also has `clang`.
- Linux and macOS link the shared library of the installed LLVM: `libLLVM-23.so` (Linux) and `libLLVM.dylib` (macOS). Nothing is vendored.
