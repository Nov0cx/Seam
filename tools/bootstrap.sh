#!/usr/bin/env bash
# Downloads the latest Seam release into <dir> (default build/stage0). It builds compiler/ (design
# document, "Bootstrap"). Uses the GitHub CLI (gh), or curl without it. Run from the repository root:
# bash tools/bootstrap.sh [dir]
set -euo pipefail

releases=https://github.com/Nov0cx/Seam/releases
if command -v gh > /dev/null; then
    tag=$(gh release view --json tagName -q .tagName)
else
    # The page of the latest release redirects to .../releases/tag/<tag>.
    url=$(curl -fsSL --retry 5 -o /dev/null -w '%{url_effective}' "$releases/latest")
    tag="${url##*/}"
fi
out="${1:-build/stage0}"
tmp="$out-download"

case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)                          asset=seam-linux-x64.tar.gz ;;
    MINGW*-x86_64 | MSYS*-x86_64)          asset=seam-windows-x64.zip ;;
    *) echo "no Seam release for $(uname -s)-$(uname -m)"; exit 1 ;;
esac

rm -rf "$tmp"
mkdir -p "$tmp"
if command -v gh > /dev/null; then
    gh release download "$tag" -p "$asset" -D "$tmp"
else
    curl -fsSL --retry 5 -o "$tmp/$asset" "$releases/download/$tag/$asset"
fi
case "$asset" in
    # The Windows runners of GitHub have 7z and no unzip.
    *.zip) if command -v unzip > /dev/null; then unzip -q "$tmp/$asset" -d "$tmp"; else 7z x -bso0 "$tmp/$asset" -o"$tmp"; fi ;;
    *)     tar -xzf "$tmp/$asset" -C "$tmp" ;;
esac
rm -rf "$out"
mv "$tmp/${asset%%.*}" "$out"
rm -rf "$tmp"
echo "$out: Seam $tag"
