#!/usr/bin/env bash
# Installs the pinned LLVM of the host and adds its bin directory to PATH. Linux takes the major
# version from apt.llvm.org: the Linux release archives have no shared libLLVM. The other hosts
# take the release.
set -euo pipefail

version=23.1.4
major="${version%%.*}"

if [ "$RUNNER_OS" = Linux ]; then
    codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"
    key=/usr/share/keyrings/llvm-archive-keyring.asc
    curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | sudo tee "$key" > /dev/null
    echo "deb [signed-by=$key] https://apt.llvm.org/$codename/ llvm-toolchain-$codename-$major main" |
        sudo tee "/etc/apt/sources.list.d/llvm-$major.list" > /dev/null
    sudo apt-get update
    sudo apt-get install -y "clang-$major" "llvm-$major" "llvm-$major-dev" "libclang-rt-$major-dev"

    llvm="/usr/lib/llvm-$major"
    "$llvm/bin/clang" --version
    "$llvm/bin/clang" --version | grep -q "clang version $major\."
    echo "$llvm/bin" >> "$GITHUB_PATH"
    # The compiler links libLLVM-$major.so.
    echo "LIBRARY_PATH=$llvm/lib" >> "$GITHUB_ENV"
    echo "LD_LIBRARY_PATH=$llvm/lib" >> "$GITHUB_ENV"
    exit 0
fi

case "$RUNNER_OS-$RUNNER_ARCH" in
    Windows-X64)   asset="clang+llvm-$version-x86_64-pc-windows-msvc" ;;
    Windows-ARM64) asset="clang+llvm-$version-aarch64-pc-windows-msvc" ;;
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
"$bin/clang" --version | grep -q "clang version $major\."
if [ "$RUNNER_OS" = Windows ]; then
    cygpath -w "$bin" >> "$GITHUB_PATH"
else
    echo "$bin" >> "$GITHUB_PATH"
fi

# The compiler links the shared library of the LLVM C API. On Windows LLVM-C.dll is in bin. On macOS
# libLLVM.dylib is a fallback path: DYLD_LIBRARY_PATH would replace the system libc++ for odin.
if [ "$RUNNER_OS" = macOS ]; then
    echo "SDKROOT=$(xcrun --show-sdk-path)" >> "$GITHUB_ENV"
    echo "LIBRARY_PATH=$temp/llvm/lib" >> "$GITHUB_ENV"
    echo "DYLD_FALLBACK_LIBRARY_PATH=$temp/llvm/lib" >> "$GITHUB_ENV"
fi
