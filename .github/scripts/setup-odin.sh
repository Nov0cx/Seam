#!/usr/bin/env bash
# Downloads the pinned Odin release and adds it to PATH.
set -euo pipefail

version=dev-2026-12

case "$RUNNER_OS-$RUNNER_ARCH" in
    Windows-*)   asset="odin-windows-amd64-$version.zip" ;;
    Linux-X64)   asset="odin-linux-amd64-$version.tar.gz" ;;
    Linux-ARM64) asset="odin-linux-arm64-$version.tar.gz" ;;
    macOS-ARM64) asset="odin-macos-arm64-$version.tar.gz" ;;
    *) echo "no Odin release for $RUNNER_OS-$RUNNER_ARCH"; exit 1 ;;
esac

temp="$RUNNER_TEMP"
exe=odin
if [ "$RUNNER_OS" = Windows ]; then
    temp="$(cygpath -u "$RUNNER_TEMP")"
    exe=odin.exe
fi
mkdir -p "$temp/odin"
cd "$temp"
gh release download "$version" -R odin-lang/Odin -p "$asset"
case "$asset" in
    # The Windows runners have 7z and no unzip.
    *.zip)    7z x -bso0 "$asset" -oodin ;;
    *.tar.gz) tar -xzf "$asset" -C odin ;;
esac
rm "$asset"

odin="$(find "$temp/odin" -maxdepth 3 -type f -name "$exe" | head -n 1)"
dir="$(dirname "$odin")"
"$odin" version
if [ "$RUNNER_OS" = Windows ]; then
    cygpath -w "$dir" >> "$GITHUB_PATH"
else
    echo "$dir" >> "$GITHUB_PATH"
fi
