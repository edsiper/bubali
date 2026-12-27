# CPU samples for warmed Richards

This Linux x86-64 tool builds a private copy of the engine from each frozen source tree. It leaves the binaries used in the timing trials untouched. Provide Zig 0.17.1, GNU sed, nm, the [fixed Octane inputs](../../docs/benchmarks.md) and two empty output paths. The input trees must have the same `benchmarks/measure.js`.

```sh
set -eu
export TZ=UTC LC_ALL=C
p=$PWD/tools/sampling
work=$(mktemp -d)
cmp "$before/benchmarks/measure.js" "$after/benchmarks/measure.js"
bash "$p/instrument.sh" "$before" "$work/old"
bash "$p/instrument.sh" "$after" "$work/new"
zig test "$p/count.zig"
zig build-exe "$p/count.zig" -O safe -femit-bin="$work/count"
for n in 1 2 3 4 5 6 7; do
    order="old new"
    if [ $((n%2)) = 0 ]; then order="new old"; fi
    for label in $order; do
        dir="$work/$label"
        taskset -c 2 "$dir/bubali" "$octane/base.js" "$octane/richards.js" \
            "$dir/measure.js" -- octane richards 300 1000 7 \
            3>"$dir/sample-$n.bin" >"$dir/sample-$n.json"
        grep -q '"signature":"Richards"' "$dir/sample-$n.json"
    done
done
for label in old new; do
    dir="$work/$label"
    "$work/count" "$dir/symbols.txt" "$dir"/sample-*.bin >"$dir/results.tsv"
done
```

Each timed batch runs the same benchmark and checksum as the performance trials. Two private markers delimit the sampling window after warmup and before teardown. The sampler writes the interrupted instruction pointer approximately once per millisecond of CPU time. Each machine code publication records a byte range for the new mapping. The decoder processes events in order so a reused page belongs to the latest image. Run with a regular file on descriptor 3 and a single JS thread.

The denominator is all CPU samples, including code outside generated functions. The historical call-stub measure sums `execution.knownCallStub` and `execution.polymorphicCallStub`. The table also gives independent counts for arrow stubs, general fast stubs and monomorphic stubs that can enter functions with proper tail calls. Sum all five counts for the share across these call stubs. A missing optional symbol in an older build contributes zero. `get_pc` uses the last bytecode offset at or below the PC, with later bytecodes breaking ties. An offset for a resumed operation can point to a cold reload block. `get_emitted` separately counts samples in the emitted read ranges, including `get_inlined`. A fused native instruction can do several operations. These percentages estimate where CPU time went and cannot be added to predict a speedup.
