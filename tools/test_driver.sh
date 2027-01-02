#!/bin/bash
# Tests the commands of the compiler executable: exit codes, and which stream has the output.
# Run from the repository root: bash tools/test_driver.sh build/stage1/seam
seam="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0

# expect <exit code> <stdout|stderr|none> <text> <arguments...>: the stream contains the text.
expect() {
    local code="$1" stream="$2" text="$3"
    shift 3
    "$seam" "$@" > "$work/stdout" 2> "$work/stderr" < /dev/null
    local got=$?
    if [ "$got" != "$code" ]; then
        echo "FAIL: seam $*: exit $got, expected $code"
        cat "$work/stdout" "$work/stderr"
        failed=1
    elif [ "$stream" != none ] && ! grep -qF -- "$text" "$work/$stream"; then
        echo "FAIL: seam $*: '$text' is not in $stream"
        cat "$work/stdout" "$work/stderr"
        failed=1
    fi
}

cat > "$work/good.sm" <<'SM'
#import "Core";
#import "Args";

main :: () {
    args := Process.arguments(context.Allocator);
    defer free(args.Data, args.Count * sizeOf(string));
    print("hello %\n", args.Count);
    if args.Count > 2  exitProcess(7);
}
SM
mkdir "$work/extra"
echo 'Process :: #import "Process"(impl = "OS");' > "$work/extra/Args.sm"
echo 'main :: () { x: u8 = "text"; _ = x; }' > "$work/type_error.sm"
echo 'main :: () { x := ; }'                  > "$work/syntax_error.sm"
echo 'main :: () { unused := 1; }'            > "$work/warning.sm"
echo 'main :: () { a := 0; _ = 1 / a; }'      > "$work/trap.sm"
mkdir "$work/mixed"
cp "$work/good.sm" "$work/syntax_error.sm" "$work/mixed"
paths=(-module-path "$work/extra")

expect 2 stderr "usage: seam"
expect 0 stderr "usage: seam" --help
expect 0 stdout "seam " version
expect 2 stderr "unexpected argument" version more
expect 0 none   "" changelog
expect 2 stderr "unknown command 'nope'" nope

expect 2 stderr "error:" tokens
expect 0 stdout "main" tokens "$work/good.sm"
expect 0 stdout "main" parse "$work/good.sm"
expect 1 stderr "error:" parse "$work/syntax_error.sm"
expect 1 none   "" parse "$work/missing.sm"

expect 0 none   "" check "$work/good.sm"
expect 0 none   "" check "$work/type_error.sm"
expect 1 stderr "syntax_error.sm" check "$work/mixed"

expect 0 none   "" typecheck "$work/good.sm" "${paths[@]}"
expect 1 stderr "error:" typecheck "$work/good.sm"
expect 1 stderr "error:" typecheck "$work/type_error.sm"
expect 0 stderr "warning:" typecheck "$work/warning.sm"
expect 1 none   "" typecheck "$work/warning.sm" -Werror
expect 2 stderr "error:" typecheck "$work/good.sm" -nope
expect 0 stdout "main" ir "$work/trap.sm"
expect 0 stdout "main" lir "$work/trap.sm"
expect 1 stderr "error:" ir "$work/type_error.sm"
expect 0 stdout "main" expand "$work/trap.sm"
expect 0 stdout "print" explain-call "$work/good.sm" print "${paths[@]}"

expect 0 stdout "hello 1" run "$work/good.sm" "${paths[@]}"
expect 7 stdout "hello 4" run "$work/good.sm" "${paths[@]}" -- a b "c d"
expect 1 stderr "error:" run "$work/type_error.sm"
"$seam" run "$work/trap.sm" > "$work/stdout" 2> "$work/stderr"
if [ $? = 0 ] || ! grep -q "trap.sm:1:.*division by zero" "$work/stderr"; then
    echo "FAIL: seam run trap.sm: no trap"
    cat "$work/stderr"
    failed=1
fi

expect 0 none   "" build "$work/good.sm" "${paths[@]}" -o "$work/out/prog.exe"
if [ "$("$work/out/prog.exe" | tr -d '\r')" != "hello 1" ]; then
    echo "FAIL: the executable of seam build -o"
    failed=1
fi
expect 2 stderr "error:" build "$work/good.sm" -build-mode nope
expect 2 stderr "error:" build "$work/good.sm" -- a
expect 2 stderr "error:" test-suite one two
expect 1 none   "" test-suite "$work/no_tests"
expect 2 stderr "error:" fuzz -count nope
expect 1 stderr "error:" fuzz -count 1 -clang no-such-clang

[ "$failed" = 0 ] && echo "driver tests passed"
exit $failed
