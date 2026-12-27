# Build 819 paired benchmark records

See the [summary](../../inlining-results.md), [per-program times](programs.md), [numerical overview](overview.tsv), [interactive chart](index.html), [Build 819 verification](../verified-819/README.md), [inliner control](control/README.md), [fixed-count runs](counters/README.md) and [Richards CPU samples](profile/README.md).

## Primary comparison

The six timed runs used Linux x86-64 on an AMD Ryzen 9 7940HS. The [start](host/start.txt) and [finish](host/finish.txt) records identify the system, power settings and clock range. The driver, each engine and its child threads ran on logical CPU 6. A separate observer on CPU 1 sampled CPU 6 and its SMT sibling, CPU 14. Only one timed shell ran at a time. The machine was shared and CPU frequency could change.

* `zig` was Build 819, local commit `f9d66b8`. `zig-previous` was the unchanged [Build 220](../verified-220/README.md) release. Both shells used Zig 0.17.1, fast optimization, default automatic tiering and no profiling switches. The benchmark used byte-identical copies in matching directory structures. Their executable filenames and path lengths matched.
* `v8` was the same standalone d8 16.2.68 used for the [earlier comparison](../rc4/README.md). The file `workloads.js` came from that run’s frozen Rust project. `rust/` in the tables denotes a JavaScript workload source. Each row compares the two Zig shells and V8.
* The [executable hashes](data/executables.sha256), [external input hashes](../verified-819/inputs.sha256), [benchmark source hashes](../verified-819/benchmark.sha256) and [tool hashes](../verified-819/harness.sha256) identify the inputs. We checked hashes before and after the runs. The [driver](../../../tools/bench.zig) and workload scripts matched the Build 220 tree.
* Each of seeds 4367, 19937 and 481516 ran the main suite followed by the 35 [focused JIT cases](../../../benchmarks/guarded.js). A seed changes the order of the workloads and engines. The three engines for a program and trial always ran consecutively in a shuffled order. Each launch started a fresh process. The [observed launch orders](order.tsv) retain both directions for every pair.
* The 59 main programs and 35 JIT cases each ran 11 times per seed. The 15 warmed programs are ten libraries and five Octane cases within the 59. The ten cold library loads are separate programs in the 59. Cold shell startup ran 201 times per seed, outside the 59. Together these are 3,705 matched trios and 11,115 launches. Every launch passed. The [run inventory](data/runs.tsv) records timestamps, counts and SHA-256 for each uncompressed file.

## How to read the results

For warmed cases the [JavaScript harness](../../../benchmarks/measure.js) checked a fixed input sequence, warmed the workload, then timed seven batches. It targeted at least 250 ms of warmup and about 100 ms per batch. Faster engines can repeat the input sequence more times. Each process contributes its median time per full function call across the batches. The harness verifies a checksum after each batch and the driver checks signatures across processes. Stateful Splay and NavierStokes have fixed warmup and batch counts with deterministic initialization. Each Octane case times the first benchmark in its suite. These per-operation times do not constitute an official Octane score.

Startup times the full process running `print(6 * 7)` and checks for `42`. A cold library load times the full process through loading the library, first use and exit. A new process can still benefit from the filesystem cache. Neither cold measure includes a deliberate cache flush.

The headline compares **medians of process times**. A speedup of 2 means the earlier build took twice as long. A time ratio to V8 of 2 means Zig took twice as long as V8. Each program has equal weight in a group’s geometric mean. The tables also show the median of the ratios within matched trials. Those two statistics can disagree, especially near 1.

The paired 95% intervals invert a two-sided sign test on matched ratios. The actual coverage from the discrete binomial distribution is recorded in each row. These are descriptive per-program intervals, with no adjustment for multiple comparisons. The groups use the original data with every trial retained. `main57` omits two exact integer reductions `zig/sum` and `rust/sumSquares` so that their impact on the comparison with V8 is visible.

## Data and cross-checks

| Data | Main suite and startup | Focused JIT |
|---|---|---|
| Times in ns, peak RSS in KiB, ratios, wins and speedup by seed | [programs](main-combined.tsv) | [programs](jit-combined.tsv) |
| Geometric means and number of faster medians | [groups](main-groups.tsv) | [groups](jit-groups.tsv) |
| Each engine pair and metric in the Zig reporter’s A/B orientation | [matched trials](main-paired.tsv) | [matched trials](jit-paired.tsv) |
| Variation between runs | [seeds](main-seeds.tsv) | [seeds](jit-seeds.tsv) |
| Report used in the offline chart | [pooled](main-pool.tsv) | [pooled](jit-pool.tsv) |
| CPU time divided by elapsed process time | [processes by seed](host/main-cpu.tsv) | [processes by seed](host/jit-cpu.tsv) |
| CPU activity over each complete trio | [trios](host/main-host.tsv.gz) | [trios](host/jit-host.tsv.gz) |

The [sensitivity table](sensitivity.tsv) recomputes the comparison separately for each launch order, low sibling activity, high process CPU share and both conditions together. [Per-program rows](program-sensitivity.tsv) show how much data remains. `previous-first` means Build 220 ran before Build 819 within the trio, regardless of V8’s position. `sibling-quiet` requires at most 10% non-idle ticks on CPU 14. `high-cpu` requires every process to report at least 90% CPU time relative to elapsed time. The Linux tick interval is too coarse for short cold launches and process startup can itself lower the CPU fraction. An unmeasurable tick interval cannot qualify as quiet. The value `n/a` means at least one program had no qualifying trials. These checks can detect variation with host activity, but cannot separate cache, frequency and scheduling effects.

The [trial summaries](block-summary.tsv) show how often the result held over a complete pass through a suite. Each [row](blocks.tsv) takes the geometric mean across programs at a single seed and trial number. For instance, the warm group uses the 15 matched trios from that trial. The table reports the lowest, median and highest of these 33 speedups for each group. This gives the range observed over time, independent of how we pool the launches.

The offline chart starts with the 15 warmed programs ordered by speedup. Its summary cards compare Build 819 to Build 220 and each build to V8, using the geometric means of the displayed ratios. The chart uses the unrounded timings. Choose **Head to head** for paired wins and **Peak memory** for maximum resident set sizes. A [separate set of repeats](repeat/README.md) checks small differences without adding them to the primary counts. The [pre-inlining comparison](before/README.md) uses Build 236 as an additional reference for the 59 main programs and startup.

The [counter runs](counters/README.md#replaying-the-workloads-on-both-architectures) replayed all 95 programs with fixed call counts on both architectures. The [bailout counts](counters/README.md#counting-frames-on-exits) separate suspended frames from successful tail-call wrappers. These checks did not contribute timing samples.

The Zig reporter and an independent calculation agreed on the individual times, peak RSS values, matched win counts and paired speedup intervals. Replaying all the schedules through the driver’s `--resume` check reproduced the saved JSON Lines byte for byte.

## Reproduction

From the repository root, use Bash, Zig 0.17.1, GNU coreutils, gzip and tar to [verify the archived runs](verify.sh). This builds only the reporting and sampling tools. It checks the compressed and uncompressed files, regenerates the pooled and paired tables, checks the cross-architecture results and frame totals, and decodes the Richards traces. It requires no external workloads or d8 binary.

```sh
bash docs/results/inlining/verify.sh
```

To regenerate just the primary tables in a temporary directory, use the following commands.

```sh
set -eu
p=docs/results/inlining
( cd "$p" && sha256sum -c --quiet SHA256SUMS )
work=$(mktemp -d)
for kind in main jit
do
    set --
    for seed in 4367 19937 481516
    do
        f="h819-$kind-$seed.jsonl"
        gzip -dc "$p/data/$f.gz" > "$work/$f"
        set -- "$@" "$work/$f"
    done
    for mode in pool paired
    do
        zig build report -- "--$mode" "$@" > "$work/$kind-$mode.tsv"
        cmp "$p/$kind-$mode.tsv" "$work/$kind-$mode.tsv"
    done
done
```

To time the programs again, use the [fixture setup](../../benchmarks.md#three-engines) and the hashes above. Supply `before` and `after` as the two shell paths, `d8` as the V8 executable, `inputs` as the fixture directory and `workloads` as the frozen `workloads.js`. Choose an available CPU with the same affinity for every engine.

```sh
set -eu
export TZ=UTC LC_ALL=C
zig build benchmark-runner -Doptimize=fast
runner=zig-out/bin/bubali-compare
for seed in 4367 19937 481516
do
    set -- "$after" "--previous=$before" "--v8=$d8" "--seed=$seed" \
        --trials=11 --samples=7 --warmup=250 --ms=100 --startup=201 --timeout=240
    taskset -c 6 "$runner" "$@" --cold "--libraries=$inputs" --wasm \
        "--octane=$inputs" "--workloads=$workloads" > "h819-main-$seed.jsonl"
    taskset -c 6 "$runner" "$@" --guarded --filter=guarded/ > "h819-jit-$seed.jsonl"
done
```

To audit an existing run, append `--resume=` with the path to the full uncompressed file to the corresponding command. Direct output to a new file and compare it with the original. The [reporting guide](../../benchmarks.md#matched-trials-across-seeds) explains the chart, matched comparisons and peak RSS.
