#!/usr/bin/env bash
# Builds libffi for one target of vendor/libffi, tests it and puts it into out/<target>/.
set -euo pipefail

target="$1" # linux-arm64, darwin-arm64, darwin-amd64 or windows-arm64
version=3.4.6
sha256=b0dea9df23c863a7a50e825440f3ebffabd65df1497108e5d437747843895a4e

root="$(pwd)"
out="$root/out/$target"
mkdir -p "$out" work
cd work
gh release download "v$version" -R libffi/libffi -p "libffi-$version.tar.gz"
echo "$sha256  libffi-$version.tar.gz" > libffi.sha256
if command -v shasum > /dev/null; then
    shasum -a 256 -c libffi.sha256
else
    sha256sum -c libffi.sha256
fi
tar -xzf "libffi-$version.tar.gz"
cd "libffi-$version"
test="$root/.github/libffi/test.c"

if [ "$target" = windows-arm64 ]; then
    mkdir -p build/include build/obj
    cp src/aarch64/ffitarget.h build/include/
    sed -e "s/@VERSION@/$version/g" -e 's/@TARGET@/AARCH64/g' -e 's/@HAVE_LONG_DOUBLE@/0/g' \
        -e 's/@FFI_EXEC_TRAMPOLINE_TABLE@/0/g' include/ffi.h.in > build/include/ffi.h
    cp "$root/vendor/libffi/windows-arm64/fficonfig.h" build/
    # ffi.c expects two procedures of win64_armasm.S from a compiler with _MSC_VER. clang assembles
    # sysv.S, which does not have them, and can compile their C definitions.
    sed -i 's/^#if defined(_MSC_VER)$/#if defined(_MSC_VER) \&\& !defined(__clang__)/' src/aarch64/ffi.c
    for source in src/{prep_cif,types,raw_api,java_raw_api,closures,tramp}.c src/aarch64/ffi.c src/aarch64/sysv.S; do
        object="build/obj/$(basename "$source" | tr . _).obj"
        clang --target=aarch64-pc-windows-msvc -O2 -DFFI_STATIC_BUILD -Xclang -fno-autolink \
            -Dssize_t=__int64 -Ibuild -Ibuild/include -Iinclude -Isrc/aarch64 -c "$source" -o "$object"
    done
    llvm-lib -out:"$out/ffi.lib" build/obj/*.obj
    cp build/fficonfig.h "$out/"
    clang --target=aarch64-pc-windows-msvc -DFFI_STATIC_BUILD -Ibuild/include "$test" "$out/ffi.lib" -o test.exe
    ./test.exe
else
    flags=()
    cc=cc
    case "$target" in
        # The clang of Xcode rejects the call frame directives in src/aarch64/sysv.S of 3.4.6.
        darwin-arm64) cc="clang -arch arm64";  flags=(--host=aarch64-apple-darwin libffi_cv_as_cfi_pseudo_op=no) ;;
        darwin-amd64) cc="clang -arch x86_64"; flags=(--host=x86_64-apple-darwin) ;;
        linux-arm64) ;;
        *) echo "unknown target $target"; exit 1 ;;
    esac
    export MACOSX_DEPLOYMENT_TARGET=11.0
    ./configure ${flags[@]+"${flags[@]}"} CC="$cc" CFLAGS="-O2 -fPIC" --disable-shared --with-pic --disable-docs --prefix="$PWD/install"
    make -j4
    make install
    library="$(find install -name libffi.a | head -n 1)"
    cp "$library" "$out/libffi.a"
    $cc -Iinstall/include "$test" "$out/libffi.a" -o test
    ./test
fi
