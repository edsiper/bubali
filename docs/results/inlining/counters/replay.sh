#!/usr/bin/env bash
# Run from the repository root. Only compare results and counts across targets.
# The harness timer runs as usual, but no elapsed times are reported.
set -euo pipefail
export LC_ALL=C TZ=UTC
if (( $# < 3 )); then
    echo 'usage: bash replay.sh FIXTURES WORKLOADS_JS SHELL [SHELL_OPTIONS...]' >&2
    exit 2
fi
inputs=$1
workloads=$2
shift 2
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -f "$work"/{stdout,stderr}; rmdir "$work"' EXIT
mapfile -t programs < <(awk -F '\t' 'FNR>1 { print $1 }' "$here"/../{main,jit}-combined.tsv | sort -u)
test "${#programs[@]}" = 95
stats=(native_entries optimized_entries interpreter_entries osr deopts ssa_sites ssa_calls ssa_depth
       ssa_hits ssa_guards_removed ssa_bounds_removed ssa_loads_removed inline_bailouts reconstructed_frames)
# The optional depth patch records cold exits and native wrappers separately.
if [[ ${BUBALI_REPLAY_DEPTH:-0} == 1 ]]; then
    stats+=(native_wrappers exit_depth_{1..9})
fi
printf 'program\tsignature\twarm_calls\tbatch_1_calls\tbatch_2_calls'
printf '\t%s' "${stats[@]}"
printf '\n'
for program in "${programs[@]}"; do
    suite=${program%/*}
    name=${program#*/}
    protocol=$suite
    measure=$here/fixed.js
    case "$suite" in
        startup) args=(-e 'print(6 * 7)') ;;
        zig) args=(benchmarks/run.js) ;;
        rust) args=("$workloads") ;;
        wasm) args=(benchmarks/wasm.js) ;;
        guarded)
            args=(benchmarks/guarded.js)
            protocol=zig
            measure=$here/guard-measure.js
            ;;
        octane)
            args=("$inputs/base.js" "$inputs/$name.js")
            measure=$here/measure.js
            ;;
        libraries|load)
            args=(benchmarks/host.js)
            case "$name" in
                acorn) args+=("$inputs/acorn.js" "$inputs/acorn-source.js") ;;
                prettier) args+=("$inputs/prettier2.js" "$inputs/parser-babel.js") ;;
                react) args+=("$inputs/react.js" "$inputs/render.js") ;;
                *) args+=("$inputs/$name.js") ;;
            esac
            args+=(benchmarks/libraries.js)
            if [[ $suite == load ]]; then
                args+=(benchmarks/load.js -- libraries "$name")
            fi
            measure=$here/measure.js
            ;;
        *) echo "unknown program $program" >&2; exit 1 ;;
    esac
    if [[ $suite != load && $suite != startup ]]; then
        args+=("$measure" -- "$protocol" "$name" 1 1 2)
    fi
    if [[ $suite == wasm ]]; then
        args+=("$(od -An -v -tx1 "benchmarks/wasm/$name.wasm" | tr -d '[:space:]')")
    fi
    if ! timeout 1800 "$@" "${args[@]}" >"$work/stdout" 2>"$work/stderr"; then
        echo "failed to run $program" >&2
        cat "$work/stdout" "$work/stderr" >&2
        exit 1
    fi
    test "$(wc -l < "$work/stdout")" = 1
    if [[ $suite == load || $suite == startup ]]; then
        row=$(jq -Rer '[., "-", "-", "-"] | @tsv' "$work/stdout")
    else
        row=$(jq -er 'select((.times | length) == 2 and .warmCalls > 0 and all(.times[]; .calls > 0))
            | [.signature, .warmCalls, .times[].calls] | @tsv' "$work/stdout")
    fi
    printf '%s\t%s' "$program" "$row"
    # The fields below are present only for the Zig shell with --jit-stats.
    awk -v names="${stats[*]}" '
        BEGIN { n=split(names, keys, " ") }
        /^\[jit\] / {
            if (++lines != 1) exit 1
            for (i=2; i<=NF; i++) {
                split($i, pair, "=")
                values[pair[1]]=pair[2]
            }
        }
        END {
            for (i=1; i<=n; i++) {
                if (lines && !(keys[i] in values)) exit 1
                printf "\t%s", lines ? values[keys[i]] : "-"
            }
            print ""
        }
    ' "$work/stderr"
done
