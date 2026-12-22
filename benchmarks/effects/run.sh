#!/bin/sh
# Run from the repository root. Each observation gets a fresh process.
set -eu
if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
    echo "Usage: sh $0 ENABLED-TREE DISABLED-TREE NEW-OUTPUT-DIRECTORY [PAIRS]" >&2
    exit 1
fi
on=$1 off=$2 out=$3 pairs=${4:-12}
test "$pairs" -gt 0
here=benchmarks/effects
mkdir "$out"
out=$(cd "$out" && pwd)
"${CC:-cc}" -O2 -Wall -dynamiclib "$here/probe.c" -o "$out/probe.dylib"

run() {
    sh "$1/run-sbcl.sh" --noinform --no-sysinit --no-userinit --script \
        "$here/bench.lisp" "$2" "$3" "$out/probe.dylib"
}
run "$on" enabled 0 > "$out/build.txt"
run "$off" disabled 0 > "$out/baseline.txt"
cmp "$out/build.txt" "$out/baseline.txt"

for phase in ordinary handlers; do
    trial=1
    while [ "$trial" -le "$pairs" ]; do
        echo "$phase $trial/$pairs" >&2
        if [ "$phase" = handlers ]; then
            run "$on" handlers "$trial"
        elif [ $((trial % 2)) -eq 1 ]; then
            run "$off" disabled "$trial"
            run "$on" enabled "$trial"
        else
            run "$on" enabled "$trial"
            run "$off" disabled "$trial"
        fi
        trial=$((trial + 1))
    done
done > "$out/samples.sexp"
sh "$on/run-sbcl.sh" --noinform --no-sysinit --no-userinit --script \
    "$here/report.lisp" "$out/samples.sexp" "$pairs" > "$out/summary.md"
cat "$out/build.txt" "$out/summary.md"
