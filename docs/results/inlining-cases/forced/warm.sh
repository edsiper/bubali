#!/usr/bin/env bash
# From the repository root, run
#   bash warm.sh COUNTERS_DIR INPUTS SUITE/NAME [QEMU] PROBE
set -euo pipefail
export TZ=UTC LC_ALL=C
ulimit -c 0
if (( $# < 4 )); then
    echo 'expected counter directory, fixtures, program name and probe command' >&2
    exit 2
fi
dir=$1
inputs=$2
program=$3
shift 3
suite=${program%/*}
name=${program#*/}
case $suite in
    octane) args=("$inputs/base.js" "$inputs/$name.js") ;;
    libraries)
        args=(benchmarks/host.js)
        case $name in
            acorn) args+=("$inputs/acorn.js" "$inputs/acorn-source.js") ;;
            prettier) args+=("$inputs/prettier2.js" "$inputs/parser-babel.js") ;;
            react) args+=("$inputs/react.js" "$inputs/render.js") ;;
            *) args+=("$inputs/$name.js") ;;
        esac
        args+=(benchmarks/libraries.js)
        ;;
    *) exit 2 ;;
esac
args+=("$dir/measure.js" -- "$suite" "$name" 1 1 2)
expected=$(awk -F '\t' -v p="$program" '$1==p' "$dir/replay-signatures.tsv")
test -n "$expected"
work=$(mktemp -d)
trap 'rm -f "$work"/{out,err}; rmdir "$work"' EXIT
unset BUBALI_EXIT_ORDINAL
keys=(probe_max probe_sites probe_depth_{1..9} ssa_hits inline_bailouts
      reconstructed_frames native_entries interpreter_entries gc minor_gc)
printf 'program\tordinal'
printf '\t%s' "${keys[@]}"
printf '\n'
check() {
    local ordinal=$1
    shift
    if [[ $ordinal != control ]]; then export BUBALI_EXIT_ORDINAL=$ordinal; fi
    if ! timeout 600 "$@" --jit=auto --jit-stats "${args[@]}" >"$work/out" 2>"$work/err"; then
        echo "failed to run $program $ordinal" >&2
        tail -n 10 "$work/err" >&2
        exit 1
    fi
    local row data
    row=$(jq -er --arg p "$program" '[$p, .signature, .warmCalls, .times[].calls] | @tsv' "$work/out")
    if [[ $row != "$expected" ]]; then
        echo "wrong result in $program $ordinal" >&2
        printf 'expected %s\ngot %s\n' "$expected" "$row" >&2
        exit 1
    fi
    data=$(awk -v names="${keys[*]}" '
        BEGIN { n=split(names, keys, " ") }
        /^\[jit\] / {
            lines++
            for (i=2; i<=NF; i++) {
                split($i, kv, "=")
                stats[kv[1]]=kv[2]
            }
        }
        END {
            if (lines != 1 || !stats["native_entries"] || stats["interpreter_entries"] != 0) exit 1
            for (i=1; i<=n; i++) {
                if (!(keys[i] in stats)) exit 1
                printf "%s%s", (i==1 ? "" : "\t"), stats[keys[i]]
            }
        }
    ' "$work/err")
    printf '%s\t%s\t%s\n' "$program" "$ordinal" "$data"
    if [[ $ordinal == control ]]; then count=${data%%$'\t'*}; fi
}
check control "$@"
test "$count" -gt 0
for ((i=0; i<count; i++)); do
    check "$i" "$@"
done
