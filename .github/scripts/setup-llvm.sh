#!/usr/bin/env bash
# Downloads the pinned LLVM release of the host and adds its bin directory to PATH.
set -euo pipefail

version=23.1.4

case "$RUNNER_OS-$RUNNER_ARCH" in
    Windows-X64)   asset="clang+llvm-$version-x86_64-pc-windows-msvc" ;;
    Windows-ARM64) asset="clang+llvm-$version-aarch64-pc-windows-msvc" ;;
    Linux-X64)     asset="LLVM-$version-Linux-X64" ;;
    Linux-ARM64)   asset="LLVM-$version-Linux-ARM64" ;;
    macOS-ARM64)   asset="LLVM-$version-macOS-ARM64" ;;
    *) echo "no LLVM release for $RUNNER_OS-$RUNNER_ARCH"; exit 1 ;;
esac
# The architecture of the tools can differ from the architecture of the runner.
if [ -n "${LLVM_ASSET:-}" ]; then
    asset="${LLVM_ASSET//VERSION/$version}"
fi

temp="$RUNNER_TEMP"
if [ "$RUNNER_OS" = Windows ]; then
    temp="$(cygpath -u "$RUNNER_TEMP")"
fi
mkdir -p "$temp/llvm"
cd "$temp"
gh release download "llvmorg-$version" -R llvm/llvm-project -p "$asset.tar.zst"
# The static libraries of LLVM itself are not used and fill the disk.
zstd -dc --long=31 "$asset.tar.zst" | tar -xf - -C llvm --strip-components=1 \
    --exclude='*/lib/libLLVM*.a' --exclude='*/lib/libclang[A-Z]*.a' --exclude='*/lib/liblld*.a' \
    --exclude='*/lib/libMLIR*.a' --exclude='*/lib/libflang*' --exclude='*/lib/liblldb*.a' \
    --exclude='*/lib/LLVM*.lib' --exclude='*/lib/clang[A-Z]*.lib' --exclude='*/lib/MLIR*.lib' \
    --exclude='*/lib/flang*.lib' --exclude='*/lib/lldb*.lib'
rm "$asset.tar.zst"

bin="$temp/llvm/bin"
"$bin/clang" --version
"$bin/clang" --version | grep -q "clang version ${version%%.*}\."
if [ "$RUNNER_OS" = Windows ]; then
    cygpath -w "$bin" >> "$GITHUB_PATH"
else
    echo "$bin" >> "$GITHUB_PATH"
fi
if [ "$RUNNER_OS" = macOS ]; then
    echo "SDKROOT=$(xcrun --show-sdk-path)" >> "$GITHUB_ENV"
fi

# The compiler links the shared library of the LLVM C API: libLLVM-23.so on Linux, libLLVM.dylib
# on macOS. On Windows LLVM-C.dll is in bin.
lib="$temp/llvm/lib"
if [ "$RUNNER_OS" = Linux ]; then
    if [ ! -e "$lib/libLLVM-${version%%.*}.so" ]; then
        ln -s "$(basename "$(ls "$lib"/libLLVM.so.* | head -n 1)")" "$lib/libLLVM-${version%%.*}.so"
    fi
    echo "LIBRARY_PATH=$lib" >> "$GITHUB_ENV"
    echo "LD_LIBRARY_PATH=$lib" >> "$GITHUB_ENV"
elif [ "$RUNNER_OS" = macOS ]; then
    echo "LIBRARY_PATH=$lib" >> "$GITHUB_ENV"
    echo "DYLD_LIBRARY_PATH=$lib" >> "$GITHUB_ENV"
fi
