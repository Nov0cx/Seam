#!/bin/sh
# Builds the compiler with the thread sanitizer and compiles programs with -jobs 8 and small backend
# batches. Run from the repository root on Linux (WSL: wsl -d Ubuntu-24.04 --cd /mnt/d/seam -- sh tools/tsan_compiler.sh).
# Needs build/linux/seam (build/linux/stage0/seam build compiler/Build.sm - out=build/linux, after
# bash tools/bootstrap.sh build/linux/stage0).
set -e
mkdir -p build/linux
./build/linux/seam build compiler/main_tsan.sm -sanitize thread -module-path compiler/modules -module-path modules -no-warnings -o build/linux/seam_tsan
export TSAN_OPTIONS="halt_on_error=0"
status=0
for program in tests/run/threads.sm compiler/main_tsan.sm; do
    report=build/linux/tsan_report.txt
    ./build/linux/seam_tsan build "$program" -jobs 8 -part-procs 4 -module-path compiler/modules -module-path modules -no-warnings -o build/linux/tsan_out 2> "$report" || status=1
    races=$(grep -c "WARNING: ThreadSanitizer" "$report" || true)
    echo "$program: $races report(s)"
    [ "$races" = "0" ] || status=1
done
exit $status
