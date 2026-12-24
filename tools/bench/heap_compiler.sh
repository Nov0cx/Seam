#!/usr/bin/env bash
# Heap benchmark with a real workload (zlib license, see LICENSE-ZLIB): two optimized compilers from
# the committed source (HEAD), one with HEAP and one with HEAP_NATIVE of the Heap module as the
# general heap (context.Allocator and each HEAP of compiler/). Each builds compiler/Build.sm of HEAD
# without the cache, with -jobs 1 and -jobs 12. heap_bench --measure gives the wall time and the peak
# memory.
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
mkdir -p "$work/src" "$work/native"
for tree in src native; do
    git archive HEAD compiler modules | tar -x -C "$work/$tree"
    # From the working tree: the LLVM libraries are in Git LFS, and git archive needs git-lfs for them.
    tar -c --exclude='vendor/llvm/*-*' vendor | tar -x -C "$work/$tree"
    cp -r "vendor/llvm/$platform" "$work/$tree/vendor/llvm/"
done

# HEAP_NATIVE in each file of the compiler that names HEAP; the module of the file imports Heap.
cd "$work/native"
for f in $(grep -rlw HEAP compiler/main.sm compiler/modules --include=*.sm --include=*.smi); do
    sed -i 's/\bHEAP\b/NativeHeap.HEAP_NATIVE/g' "$f"
done
for f in compiler/modules/Backend/Backend.smi \
         compiler/modules/Check/Check.sm compiler/modules/Codegen/Codegen.sm compiler/modules/Diag/Diag.sm \
         compiler/modules/Jobs/Jobs.sm compiler/modules/LIR/LIR.sm compiler/modules/Lower/Lower.sm \
         compiler/modules/Workspace/Workspace.sm compiler/main.sm; do
    sed -i '0,/^#import "Core";\|^Target :: #import "Target";/s//&\nNativeHeap :: #import "Heap";/' "$f"
    grep -q '^NativeHeap :: #import "Heap";' "$f" || { echo "no import in $f"; exit 1; }
done
sed -i 's/^\(\s*\)exitCode = runDriver();$/\1withAllocator(NativeHeap.HEAP_NATIVE) { exitCode = runDriver(); }/' compiler/main.sm
grep -q 'withAllocator(NativeHeap.HEAP_NATIVE)' compiler/main.sm || { echo "no allocator in main.sm"; exit 1; }
"$seam" build compiler/Build.sm -no-cache - release out=bin

cd "$work/src"
"$seam" build compiler/Build.sm -no-cache - release out=bin

for jobs in 1 12; do
    for heap in platform native; do
        compiler="$work/src/bin/seam$exe"
        [ "$heap" = native ] && compiler="$work/native/bin/seam$exe"
        [ -n "$exe" ] && compiler=$(cygpath -m "$compiler")
        echo "-jobs $jobs, $heap"
        "$bench" --measure "$runs" "$compiler" build compiler/Build.sm -jobs "$jobs" -no-cache -no-warnings - out=../out
    done
done
