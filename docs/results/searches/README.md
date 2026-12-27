# Sparse and dense array searches

**Zig won six cases and V8 won four in both runs. Zig beat Rust on all ten.** V8 led on three of the five sparse cases, including the short `includes` search over empty slots. Zig led on the sparse reverse search and the getter case. These are focused [array operations](../../../benchmarks/searches.js). See the [larger comparison](../../comparison-rc3.md) for application workloads.

[Explore the measurements](index.html) by selecting a run and the dense or sparse group. **Bubali** is [build 198](../verified-198/README.md). **Previous Zig** is [build 195](../verified-195/README.md), the control. The chart ranks all four builds. The three-engine results above exclude that control.

## Why sparse arrays changed

Each sparse array has 32,768 positions and only a few entries. The earlier implementation walked the missing indices. Build 198 [inspects stored entries](../../../src/array_search.zig) and accounts for holes, direction and the starting offset. If the next observable read is a getter, execution stops there and checks the array and its prototype again before continuing. The [regression tests](../../../tests/sparse-search.js) cover mutations during a search.

Build 198 beat build 195 on all 70 paired sparse trials. The geometric mean of the five speedups was 24,468× in the first run and 24,608× in the repeat. This unusually large gain comes from avoiding thousands of individual property lookups. It depends on the gap sizes and the number of populated slots. The build also includes changes to field tracking.

The five controls showed no consistent overall change. The first run measured 0.981× the previous throughput by geometric mean. The repeat measured 1.007×. The string search was a little slower in both. Build 198 had higher median peak resident memory than build 195 on all ten cases in both runs. Among the three engines, Zig used the least peak memory in every case.

## Timings

Each number is the median time per search in nanoseconds from the [repeat](repeat.tsv). Lower is better. The [first run](run.tsv) produced the same winning engine on every case. In the getter case a check inside the measured function confirms exactly one invocation. The short control has seven elements. The other controls have 4,096 positions.

| Search | Zig 195 | Zig 198 | Rust RC3 | V8 16.2.68 |
|---|---:|---:|---:|---:|
| Sparse forward | 2,759,158.75 | 73.59 | 1,696.39 | **27.95** |
| Sparse reverse | 2,919,098.47 | **70.83** | 1,506.92 | 280,485.38 |
| Sparse `NaN` | 2,718,690.86 | 89.29 | 1,377.39 | **23.60** |
| Sparse getter | 2,924,228.65 | **277.61** | 1,724.78 | 62,934.59 |
| Sparse empty tail | 1,303,961.80 | 71.62 | 1,226.83 | **5.78** |
| Number | 357.76 | **354.81** | 29,293.39 | 2,000.60 |
| Object identity | 352.22 | **347.64** | 258,411.00 | 9,645.57 |
| Hole | 519.72 | **519.57** | 33,890.32 | 1,470.47 |
| String | 3,735.48 | **3,792.22** | 31,880.29 | 18,367.03 |
| Short mixed array | 53.64 | 52.24 | 519.64 | **5.84** |

## Reproduction

Run the [four-build command](../../benchmarks.md#array-search-controls) with seeds `4367` and `19937`. Both runs used logical CPU 6 of a Ryzen 9 7940HS on Linux, UTC and the C locale on 20 December 2026. The host was shared with ongoing builds and tests. Zig 0.17.1 compiled both Zig builds in fast mode. The [input hashes](inputs.sha256) identify the two executables, the [pinned Rust and d8 binaries](../rc3/README.md), scripts and tools.

| Run in UTC | Raw trials | Summary | Median absolute deviation above 10% |
|---|---|---|---:|
| 22:13:58 to 22:18:46 | [First](run.jsonl.gz) | [TSV](run.tsv) | 2 of 40 |
| 22:19:04 to 22:23:51 | [Repeat](repeat.jsonl.gz) | [TSV](repeat.tsv) | 0 of 40 |

Each configuration used seven fresh processes per workload and run. Each process warmed up for at least 250 ms and 64 calls, then recorded seven samples targeting 100 ms apiece. Each sample alternated a hit with a miss. The result is the median of the seven process medians. Engine order changed at 213 of 280 positions in the repeat.

All 560 processes passed the result checks. An independent calculation from the 3,920 timed samples verified the signatures, timing medians, median absolute deviations, peak memory and all 120 sets of paired wins and losses. The [repeatability table](comparison.tsv) includes both Zig builds. [Result hashes](results.sha256) cover the raw records, summaries, input manifest and offline chart.
