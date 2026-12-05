#!/usr/bin/env bash
# Installs the pinned LLVM of the host and adds its bin directory to PATH. The Linux and macOS
# release archives have no shared libLLVM: Linux takes the major version from apt.llvm.org, macOS
# from Homebrew. Windows takes the release.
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

if [ "$RUNNER_OS" = macOS ]; then
    brew install "llvm@$major"
    llvm="$(brew --prefix "llvm@$major")"
    "$llvm/bin/clang" --version
    "$llvm/bin/clang" --version | grep -q "clang version $major\."
    echo "$llvm/bin" >> "$GITHUB_PATH"
    # The compiler links libLLVM.dylib.
    echo "LIBRARY_PATH=$llvm/lib" >> "$GITHUB_ENV"
    echo "SDKROOT=$(xcrun --show-sdk-path)" >> "$GITHUB_ENV"
    exit 0
fi

case "$RUNNER_OS-$RUNNER_ARCH" in
    Windows-X64)   asset="clang+llvm-$version-x86_64-pc-windows-msvc" ;;
    Windows-ARM64) asset="clang+llvm-$version-aarch64-pc-windows-msvc" ;;
    *) echo "no LLVM release for $RUNNER_OS-$RUNNER_ARCH"; exit 1 ;;
esac
# The architecture of the tools can differ from the architecture of the runner.
if [ -n "${LLVM_ASSET:-}" ]; then
    asset="${LLVM_ASSET//VERSION/$version}"
fi

temp="$(cygpath -u "$RUNNER_TEMP")"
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

# The compiler links LLVM-C.lib (vendor/llvm) and loads LLVM-C.dll from bin.
bin="$temp/llvm/bin"
"$bin/clang" --version
"$bin/clang" --version | grep -q "clang version $major\."
cygpath -w "$bin" >> "$GITHUB_PATH"
