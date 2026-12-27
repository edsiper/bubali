#!/usr/bin/env bash
# Usage from the repository root
#   bash replay.sh D8 RELEASE default|d8 auto|optimized GC_INTERVAL [QEMU] PROBE
set -euo pipefail
export TZ=UTC LC_ALL=C
ulimit -c 0
if (( $# < 6 )); then
    echo 'expected d8, release, dialect, tier, GC interval and probe command' >&2
    exit 2
fi
d8=$1
release=$2
dialect=$3
tier=$4
interval=$5
shift 5
file=tests/ssa-recovery.js
work=$(mktemp -d)
trap 'rm -f "$work"/{ref,out,err}; rmdir "$work"' EXIT
unset BUBALI_EXIT_ORDINAL
options=(--expose-gc --jit="$tier" --jit-stats --gc-interval="$interval")
case "$dialect" in
    d8)
        "$d8" --expose-gc "$file" >"$work/ref"
        options+=(--d8)
        ;;
    default)
        "$release" --expose-gc --jit=off "$file" >"$work/ref"
        ;;
    *) exit 2 ;;
esac
test "$(wc -l <"$work/ref")" -eq 415
keys=(probe_max probe_sites probe_depth_{1..9} ssa_sites ssa_hits inline_bailouts
      reconstructed_frames deopts native_entries interpreter_entries gc minor_gc)
printf 'dialect\ttier\tgc_interval\tordinal'
printf '\t%s' "${keys[@]}"
printf '\n'
check() {
    local ordinal=$1
    shift
    if [[ $ordinal != control ]]; then export BUBALI_EXIT_ORDINAL=$ordinal; fi
    if ! timeout 240 "$@" "${options[@]}" "$file" >"$work/out" 2>"$work/err"; then
        echo "failed to run $dialect $tier $interval $ordinal" >&2
        tail -n 10 "$work/err" >&2
        exit 1
    fi
    if ! cmp -s "$work/ref" "$work/out"; then
        echo "mismatch in $dialect $tier $interval $ordinal" >&2
        diff -u "$work/ref" "$work/out" >&2
        exit 1
    fi
    local data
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
    printf '%s\t%s\t%s\t%s\t%s\n' "$dialect" "$tier" "$interval" "$ordinal" "$data"
    if [[ $ordinal == control ]]; then count=${data%%$'\t'*}; fi
}
check control "$@"
test "$count" -gt 0
for ((i=0; i<count; i++)); do
    check "$i" "$@"
done
