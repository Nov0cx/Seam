# libffi 3.4.6

The interpreter calls `#foreign` procedures in `#run` code through libffi. License: MIT (`LICENSE`).

- `linux/libffi.a`: `libffi_pic.a` of the Ubuntu 24.04 package `libffi-dev` 3.4.6-1build1 (position-independent code).
- `windows/ffi.lib`: built from the release archive `libffi-3.4.6.tar.gz`
  (SHA-256 `b0dea9df23c863a7a50e825440f3ebffabd65df1497108e5d437747843895a4e`) with clang 23:
  - `include/ffi.h` from `ffi.h.in` with `X86_WIN64`, no long double, no trampoline table. `fficonfig.h` is in `windows/`.
  - `clang --target=x86_64-pc-windows-msvc -O2 -DFFI_STATIC_BUILD -Xclang -fno-autolink -c` for
    `src/{prep_cif,types,raw_api,java_raw_api,closures}.c`, `src/x86/ffiw64.c` and `src/x86/win64.S`.
  - `llvm-lib /out:ffi.lib *.obj`. The objects name no C runtime, so the library links with the runtime of the program.
