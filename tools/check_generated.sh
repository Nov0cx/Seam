#!/bin/bash
# Runs the generators of tools/ with the inputs of the committed files and compares the output. Downloads the
# inputs to build/generated. Run from the repository root: bash tools/check_generated.sh build/stage1/seam
set -e
seam="$1"
dir=build/generated
mkdir -p $dir/ucd $dir/Vulkan $dir/OpenGL $dir/DirectX
unicode=https://www.unicode.org/Public
khronos=https://raw.githubusercontent.com/KhronosGroup
vulkan_version="v1.4.$(sed -n 's/^VK_HEADER_VERSION :: cast(u32) \([0-9]*\);/\1/p' modules/Vulkan/constants.sm)"
opengl_commit=1cdd228e34966dd6b95bd203e9f84faba0f371a1
failed=0

fetch() { [ -s "$dir/$2" ] || { curl -fsSL --retry 5 "$1" -o "$dir/$2.part" && mv "$dir/$2.part" "$dir/$2"; }; }

# A checkout on Windows can have CRLF line ends.
same() {
    if cmp <(tr -d '\r' < "$1") <(tr -d '\r' < "$2"); then
        echo "same: $2"
    else
        diff "$1" "$2" | head -20 || true
        failed=1
    fi
}

# As same, but the first file can have more lines: a later revision of the SDK adds declarations.
same_or_more() {
    local changes
    changes="$(diff <(tr -d '\r' < "$1") <(tr -d '\r' < "$2") || true)"
    if [ -z "$changes" ]; then
        echo "same: $2"
    elif grep -q '^>' <<< "$changes"; then
        head -20 <<< "$changes"
        echo "error: $2 has lines that the generator does not write"
        failed=1
    else
        echo "note: the SDK has $(grep -c '^<' <<< "$changes") lines that are not in $2"
    fi
}

for f in CaseFolding DerivedCoreProperties DerivedNormalizationProps PropList PropertyAliases PropertyValueAliases \
         ScriptExtensions Scripts UnicodeData BidiBrackets BidiMirroring emoji/emoji-data extracted/DerivedBidiClass \
         extracted/DerivedBinaryProperties extracted/DerivedCombiningClass extracted/DerivedGeneralCategory \
         extracted/DerivedJoiningType; do
    fetch "$unicode/16.0.0/ucd/$f.txt" "ucd/$(basename $f).txt"
done
fetch "$unicode/idna/16.0.0/IdnaMappingTable.txt" ucd/IdnaMappingTable.txt
fetch "$unicode/emoji/16.0/emoji-sequences.txt" ucd/emoji-sequences.txt
fetch "$unicode/emoji/16.0/emoji-zwj-sequences.txt" ucd/emoji-zwj-sequences.txt
"$seam" run tools/gen_bidi/main.sm -- --ucd $dir/ucd --out $dir/bidi_table.sm
same $dir/bidi_table.sm modules/UI/bidi_table.sm
"$seam" run tools/gen_unicode/main.sm -- --ucd $dir/ucd --out $dir/unicode_table.sm --hostname-out $dir/hostname_table.sm
same $dir/unicode_table.sm modules/Regex/unicode_table.sm
same $dir/hostname_table.sm modules/JSON/hostname_table.sm

fetch "$khronos/Vulkan-Docs/$vulkan_version/xml/vk.xml" "vk-$vulkan_version.xml"
fetch "$khronos/Vulkan-Docs/$vulkan_version/xml/video.xml" "video-$vulkan_version.xml"
"$seam" run tools/gen_vulkan/main.sm -- --vk-xml "$dir/vk-$vulkan_version.xml" --video-xml "$dir/video-$vulkan_version.xml" --out $dir/Vulkan
for f in $dir/Vulkan/*.sm; do same "$f" "modules/Vulkan/$(basename "$f")"; done

fetch "$khronos/OpenGL-Registry/$opengl_commit/xml/gl.xml" gl.xml
"$seam" run tools/gen_opengl/main.sm -- --gl-xml $dir/gl.xml --out $dir/OpenGL
for f in $dir/OpenGL/*.sm; do same "$f" "modules/OpenGL/$(basename "$f")"; done

# The DirectX headers are only in the Windows SDK.
sdk="C:/Program Files (x86)/Windows Kits/10/Include/10.0.26100.0"
if [ -d "$sdk" ]; then
    "$seam" run tools/gen_directx/main.sm -- --sdk-include "$sdk" --out $dir/DirectX
    for f in $dir/DirectX/*.sm; do same_or_more "$f" "modules/DirectX/$(basename "$f")"; done
elif [ "$OS" = Windows_NT ]; then
    echo "error: no Windows SDK 10.0.26100.0"
    failed=1
fi

# The tool writes the specification in its place. The PDF is not compared: it needs node and a browser.
cp docs/spec/seam-spec.* $dir
"$seam" run tools/spec/main.sm || true
for f in md html; do same docs/spec/seam-spec.$f $dir/seam-spec.$f; done
cp $dir/seam-spec.* docs/spec
exit $failed
