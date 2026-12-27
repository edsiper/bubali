# How much did the new Zig optimizations help?

**V8 was fastest on 30 of 35 workloads and Zig on five in both runs. Zig beat Rust on the same 33 workloads twice.** These tests focus on specific JavaScript operations. The [main comparison](../../comparison-rc3.md) uses larger programs, including libraries and Octane, and an earlier Zig build.

[Explore the results](index.html) to compare time or peak memory. **Bubali** is [build 180](../verified-180/README.md). **Previous Zig** is [build 173](../verified-173/README.md), included as a control. The chart highlights the fastest of all four builds. The three-engine counts above exclude the control.

## What changed

The eight tests of object creation and `Math.sumPrecise` improved by **6.32× in the first run and 6.67× in the repeat**, using the geometric mean of the speedups. Zig 180 finished faster than Zig 173 in all 112 matched trials on these cases. The remaining 27 tests showed a much smaller difference of 1.014× and 1.007×.

The table gives median microseconds per call from the [repeat](repeat.tsv), which had fewer cases with high timing variation. Lower is better. Speedups compare the two Zig medians. The object cases do 96 operations per call. The sum cases consume 256 values each, except for the unsigned integer array, which has 1,024.

| Workload | Zig 173 | Zig 180 | Rust | V8 | Zig speedup |
|---|---:|---:|---:|---:|---:|
| Object spread | 94.161 | 6.599 | 205.259 | **1.057** | 14.27× |
| `Object.assign` | 159.225 | 20.670 | 295.840 | **7.053** | 7.70× |
| Spread with a read-only field | 105.308 | 9.973 | 220.528 | **1.054** | 10.56× |
| Create and freeze | 37.237 | 21.497 | 319.597 | **2.460** | 1.73× |
| Sum an array | 1.866 | 0.862 | 185.469 | **0.613** | 2.17× |
| Sum a `Uint32Array` | 23.218 | **0.375** | 590.575 | 3.262 | 61.95× |
| Sum a `Float64Array` | 5.981 | 0.924 | 159.717 | **0.863** | 6.47× |
| Sum a `Set` | 1.925 | **0.862** | 144.027 | 1.143 | 2.23× |

The [workloads](../../../benchmarks/guarded.js) change the object fields and the first element of the arrays between calls. The set is fixed and the caller adds the alternating input to the sum. These distinctions matter when interpreting performance.

Across all 35 cases V8 was 4.06× and 4.10× as fast as Zig by geometric mean. Zig was 15.93× as fast as Rust in both runs. The workload mix favors operations that have received specific work in Zig. These ratios do not predict a general JavaScript speedup.

* Zig led on `math-map`, `math-reduce`, `sum-integers`, `sum-set` and `text-fold` in both runs.
* Rust beat Zig on `integer-join` and `word-offsets`. In the second case the repeat medians were 0.817 µs and 0.833 µs, a small gap.
* Zig 180 used less peak resident memory than Rust and V8 on all 35 workloads in both runs. The relative memory ranking between Zig builds changed on 32 cases, so these measurements do not establish a memory improvement between builds.

## Reproducing the measurements

Run the [focused benchmark command](../../benchmarks.md#focused-javascript-workloads) twice, changing the seed from `4367` to `19937`. Both runs used logical CPU 7 on the Ryzen 9 7940HS, the C locale and UTC. The system was shared with concurrent builds and tests. Each workload and configuration used seven fresh processes per run, a 250 ms warmup target and seven timed samples targeting 100 ms each. Each call count is even and the inputs alternate. The median within each process is followed by the median across processes.

| Run on 20 December 2026 UTC | Raw trials | Medians and paired counts | Time MAD above 10% |
|---|---|---|---:|
| 20:47:01 to 21:03:44 | [First](run.jsonl.gz) | [TSV](run.tsv) | 11 of 140 |
| 21:03:59 to 21:20:34 | [Repeat](repeat.jsonl.gz) | [TSV](repeat.tsv) | 1 of 140 |

The engine order changed at 755 of 980 positions within the paired trials. All 1,960 launches agreed on the two input checksums per workload across engines and runs. An independent calculation from 13,720 samples checked the timing medians, median absolute deviations, peak RSS and 420 sets of paired trial counts. The [repeatability table](comparison.tsv) includes the earlier Zig control when picking leaders.

The [input hashes](inputs.sha256) identify both Zig executables compiled with Zig 0.17.1 in fast mode, the [pinned Rust and d8 16.2.68 builds](../rc3/README.md), scripts and tools. The Rust project was still in development. [Result hashes](results.sha256) cover the raw records, tables and chart.
