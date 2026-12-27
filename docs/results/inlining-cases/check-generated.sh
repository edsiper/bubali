#!/usr/bin/env bash
# Re-run the generated inlining fixtures with the same d8 and JIT options.
set -euo pipefail
export TZ=UTC LC_ALL=C
if [[ $# != 2 ]]; then
    echo "Usage: bash $0 /path/to/bubali /path/to/d8" >&2
    exit 2
fi
engine=$(realpath "$1")
reference=$(realpath "$2")
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
tar -xzf "$here/generated.tar.gz"
files=0
runs=0
lines=0
while IFS=$'\t' read -r family path source_hash reference_hash variants count; do
    if [[ $family == family ]]; then continue; fi
    printf '%s  %s\n' "$source_hash" "$path" | sha256sum -c --quiet -
    IFS=, read -ra modes <<<"$variants"
    flags=()
    if [[ $variants == *.* ]]; then flags+=(--expose-gc); fi
    "$reference" "${flags[@]}" "$path" > reference.out
    if ! printf '%s  reference.out\n' "$reference_hash" | sha256sum -c --quiet -; then
        echo "$path differs from the pinned d8 output" >&2
        exit 1
    fi
    for mode in "${modes[@]}"; do
        options=("--jit=${mode%%.*}" "${flags[@]}")
        if [[ $mode == *.* ]]; then options+=("--gc-interval=${mode#*.}"); fi
        if ! "$engine" "${options[@]}" --jit-stats "$path" > actual.out 2> engine.log ||
            ! cmp reference.out actual.out; then
            echo "Failed $path ($mode)" >&2
            cat engine.log >&2
            diff -u reference.out actual.out >&2
            exit 1
        fi
        ((++runs))
        ((lines+=count))
    done
    ((++files))
done < "$here/generated.tsv"
printf '%d input files, %d executions and %d output lines matched d8\n' "$files" "$runs" "$lines"
[[ $files == 2072 && $runs == 6149 && $lines == 88927 ]]
