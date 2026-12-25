#!/usr/bin/env bash
# Heap benchmark with a real workload (zlib license, see LICENSE-ZLIB): two optimized compilers from
# the committed source (HEAD), one with the native heap as HEAP and one with HEAP_PLATFORM. Each
# builds compiler/Build.sm of HEAD without the cache, with -jobs 1 and -jobs 12. heap_bench --measure
# gives the wall time and the peak memory.
#
#   bash tools/bench/heap_compiler.sh <seam> <heap_bench> [runs] [directory]
#
# Run it from the repository root. The files go to the directory (default build/bench/heap-compiler).
set -euo pipefail

seam=$(realpath "$1")
bench=$(realpath "$2")
runs=${3:-5}
work=$(realpath -m "${4:-build/bench/heap-compiler}")
exe=""
platform=linux
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) exe=.exe; platform=windows ;; esac
case "$(uname -m)" in aarch64|arm64) platform+=-arm64 ;; *) platform+=-amd64 ;; esac

rm -rf "$work"
mkdir -p "$work/platform" "$work/native"
for tree in platform native; do
    git archive HEAD compiler modules | tar -x -C "$work/$tree"
    # From the working tree: the LLVM libraries are in Git LFS, and git archive needs git-lfs for them.
    tar -c --exclude='vendor/llvm/*-*' vendor | tar -x -C "$work/$tree"
    cp -r "vendor/llvm/$platform" "$work/$tree/vendor/llvm/"
done

# HEAP of the prelude is the native heap; in the tree "platform" it is the heap of the OS.
cd "$work/platform"
memory=modules/Prelude/Memory/Memory.sm
sed -i 's/^HEAP :: Allocator.{ heapProc, null };/HEAP :: Allocator.{ platformHeapProc, null };/' "$memory"
grep -q '^HEAP :: Allocator.{ platformHeapProc, null };' "$memory" || { echo "no HEAP in $memory"; exit 1; }
"$seam" build compiler/Build.sm -no-cache - release out=bin

cd "$work/native"
"$seam" build compiler/Build.sm -no-cache - release out=bin

for jobs in 1 12; do
    for heap in platform native; do
        compiler="$work/$heap/bin/seam$exe"
        [ -n "$exe" ] && compiler=$(cygpath -m "$compiler")
        echo "-jobs $jobs, $heap"
        "$bench" --measure "$runs" "$compiler" build compiler/Build.sm -jobs "$jobs" -no-cache -no-warnings - out=../out
    done
done
