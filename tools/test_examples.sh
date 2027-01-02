#!/bin/bash
# Runs the examples and compares the output with tests/examples/<category>/<name>.txt.
# Run from the repository root: bash tools/test_examples.sh build/stage1/seam [-update]
seam="$1"
update="$2"
root="$(pwd -W 2>/dev/null || pwd)"
failed=0
count=0

# Examples without a fixed output: they open a window, need a device, or print times, threads, the CPU or
# the system. The libraries and the metaprograms have no output of a program.
skipped="
08_advanced_interfaces/export_instance
08_advanced_interfaces/plugin
09_metaprogramming/static_if
11_c_interop/c_bindings
11_c_interop/c_bindings_build
11_c_interop/calling_c
11_c_interop/export_library
12_concurrency/threads
12_concurrency/worker_pool
13_simd/cpu_features
14_modules/directx
14_modules/opengl
14_modules/time_random_process
14_modules/vulkan
14_modules/window
15_programs/ui_editor
15_programs/vulkan
"

for file in examples/[0-9]*/*.sm; do
    name="${file#examples/}"
    name="${name%.sm}"
    [ "$(basename "$name")" = Build ] && continue
    grep -qxF "$name" <<< "$skipped" && continue
    expected="tests/examples/$name.txt"
    output="$("$seam" run -no-warnings "$file" 2>&1 < /dev/null)"
    code=$?
    output="$(tr -d '\r' <<< "$output")"
    output="${output//"$root/"/}"
    count=$((count + 1))
    if [ $code != 0 ]; then
        echo "FAIL: $file: exit $code"
        echo "$output"
        failed=1
    elif [ "$update" = -update ]; then
        mkdir -p "$(dirname "$expected")"
        printf '%s\n' "$output" > "$expected"
    elif ! diff "$expected" - <<< "$output"; then
        echo "FAIL: $file: the output is not that of $expected"
        failed=1
    fi
done
echo "$count examples"
exit $failed
