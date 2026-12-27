#!/usr/bin/env bash
# From the repository root, run bash docs/results/inlining/verify.sh.
# Does not execute a benchmark, download fixtures, or rebuild either engine.
set -euo pipefail
export LC_ALL=C TZ=UTC
results=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
( cd "$results" && sha256sum --quiet -c SHA256SUMS )
echo 'Checksums verified'
zig build-exe tools/bench_report.zig -O fast -femit-bin="$work/report"
for experiment in . control repeat before; do
    data=$results/$experiment/data
    total=0
    while IFS=$'\t' read -r run _ _ _ _ launches _ _ raw_hash host_hash; do
        if [[ $run == run ]]; then continue; fi
        file=$work/$run.jsonl
        gzip -dc "$data/$run.jsonl.gz" >"$file"
        gzip -dc "$data/$run-host.tsv.gz" >"$work/host.tsv"
        ( cd "$work" && printf '%s  %s\n' "$raw_hash" "$run.jsonl" "$host_hash" host.tsv | sha256sum --quiet -c - )
        [[ $(wc -l <"$file") -eq $launches ]]
        [[ $(wc -l <"$work/host.tsv") -eq $((launches + 2)) ]]
        "$work/report" "$file" >"$work/run.tsv"
        total=$((total + launches))
    done <"$data/runs.tsv"
    echo "$experiment verified $total launches"
done

for kind in main jit; do
    files=("$work/h819-$kind-4367.jsonl" "$work/h819-$kind-19937.jsonl" "$work/h819-$kind-481516.jsonl")
    for mode in pool paired repeat; do
        suffix=$mode
        if [[ $mode == repeat ]]; then suffix=seeds; fi
        "$work/report" "--$mode" "${files[@]}" >"$work/report.tsv"
        cmp "$results/$kind-$suffix.tsv" "$work/report.tsv"
    done
done
"$work/report" --paired "$work"/h819-main-880{39,40,41}.jsonl >"$work/report.tsv"
cmp "$results/before/paired.tsv" "$work/report.tsv"
echo 'Reports match'

counters=$results/counters
for mode in counted opt baseline; do
    table=$counters/replay-host-$mode.tsv
    cmp "$table" "$counters/replay-arm-$mode.tsv"
    cut -f1-5 "$table" >"$work/signatures.tsv"
    cmp "$counters/replay-signatures.tsv" "$work/signatures.tsv"
    awk -F '\t' 'NR > 1 && (NF != 19 || $6 <= 0 || $8 != 0) {exit 1}
        END {if (NR != 96) exit 1}' "$table"
done
awk -F '\t' '
    FNR == 1 {input++; next}
    input <= 2 {
        key=(input == 1 ? "auto" : "optimized") SUBSEP $1
        exits[key]=$18
        frames[key]=$19
        next
    }
    {
        key=$1 SUBSEP $2
        count=weight=0
        for (i=7; i<=15; i++) {
            count+=$i
            weight+=$i*(i-6)
        }
        if (NF != 15 || !(key in exits) || seen[key]++ || exits[key] != $3 ||
            frames[key] != $6 || count != $3 || weight != $4 || $4+$5 != $6) exit 1
        checks++
    }
    END {if (checks != 190) exit 1}
' "$counters"/replay-host-{counted,opt}.tsv "$counters/depth.tsv"
echo 'Signatures, counters and bailout frame totals match'

profile=$results/profile
tar -xzf "$profile/richards-pc.tar.gz" -C "$work"
tar -xzf "$profile/labels.tar.gz" -C "$work"
zig build-exe tools/sampling/count.zig -O safe -femit-bin="$work/count"
for n in 220 819; do
    dir=$work/pc$n
    "$work/count" "$dir/symbols.txt" "$dir"/p819final-*.bin >"$work/counts.tsv"
    cmp "$profile/counts-$n.tsv" "$work/counts.tsv"
done
zig test "$profile/reads.zig"
zig run "$profile/reads.zig" -- "$work/richards.maps" "$work/richards.bin" \
    "$work"/pc819/p819final-*.bin >"$work/reads.tsv"
cmp "$profile/read-ranges.tsv" "$work/reads.tsv"
echo 'Richards samples and read ranges match'
