# Bubali, Bump Rust and V8 on the same workloads

**V8 led all ten warm libraries and all five Octane cases. Zig beat Rust on 56 of 59 workloads in both single-CPU runs.** In the repeat, V8 was fastest on 32 workloads, Zig on 26 and Rust on one. Zig had the lowest median peak memory in 51 cases.

For workloads that keep an engine running, the biggest difference was in JavaScript libraries. V8 ran those 13.14× faster than Zig by geometric mean. For short scripts, Zig started fastest at 1.50 ms. It also led 21 of 28 microbenchmarks.

[Explore the results](results/rc2/index.html) in a local browser. Select two engines and a workload group to compare time, variation and peak memory. The fraction under each time shows how often that engine beat the other one in the same trial.

These results use the [second pair of development snapshots](results/rc2/README.md) from 20 December 2026 and standalone [V8 d8](https://v8.dev/docs/d8) 16.2.68. Bubali and Bump Rust kept changing after the snapshots. The [first release comparison](comparison.md) used earlier versions of both.

## Performance by workload

The timing tables use the [single-CPU repeat](results/rc2/repeat.tsv), which had lower variation than the initial single-CPU run across all three engines. The [initial run](results/rc2/pinned.tsv) used the same binaries and settings. Each group reports the number of workloads won by median time and the geometric mean of the per-workload speed ratios. The named engine in a ratio column was faster by that factor. Every engine ran all 15 Zig and 13 Rust microbenchmarks.

| Group | Cases | Fastest Zig / Rust / V8 | Zig vs Rust | Zig vs V8 |
| --- | ---: | ---: | ---: | ---: |
| Zig microbenchmarks | 15 | 11 / 1 / 3 | Zig 1.21× | Zig 1.81× |
| Rust microbenchmarks | 13 | 10 / 0 / 3 | Zig 2.32× | Zig 2.09× |
| All microbenchmarks | 28 | 21 / 1 / 6 | Zig 1.64× | Zig 1.93× |
| Excluding the two sums | 26 | 19 / 1 / 6 | Zig 1.48× | Zig 1.32× |
| Excluding both sums and the arithmetic callback | 25 | 19 / 0 / 6 | Zig 1.73× | Zig 1.35× |
| Warm libraries | 10 | 0 / 0 / 10 | Zig 8.98× | V8 13.14× |
| Library load and first use | 10 | 2 / 0 / 8 | Zig 4.31× | V8 1.47× |
| Octane subset | 5 | 0 / 0 / 5 | Zig 1.90× | V8 13.51× |
| WebAssembly | 6 | 3 / 0 / 3 | Zig 1.30× | V8 1.10× |

Two sums (`zig/sum` and `rust/sumSquares`) and an arithmetic callback (`zig/calls`) can admit closed-form evaluation. An engine that proves exact integer bounds can replace thousands of loop iterations with a few arithmetic operations. The reduced groups show how sensitive the averages are to that optimization.

Zig won Mustache and Pako at first use, WebAssembly SIMD, the oscillator workload and WebAssembly calls to JavaScript. Rust won `zig/calls`. Its other two head-to-head wins over Zig were `zig/allocation` and `zig/map-mixed`, where V8 was fastest. The five [Octane](https://v8.dev/blog/retiring-octane) workloads are historical examples with limited relevance to modern browser workloads.

## Representative timings

Each time is the median for a complete workload invocation. Startup measures launching the shell, evaluating `print(6 * 7)`, checking the result and exiting. Each warm measurement excludes program loading and setup.

| Case | Zig | Rust | V8 |
| --- | ---: | ---: | ---: |
| Startup | 1.50 ms | 4.29 ms | 9.08 ms |
| Startup peak RSS | 3.62 MiB | 14.03 MiB | 16.57 MiB |
| Arithmetic callback | 33.10 µs | 1.02 µs | 25.34 µs |
| Build and read 512 objects | 14.17 µs | 3.95 µs | 2.38 µs |
| Mixed Map keys | 74.41 µs | 67.20 µs | 22.93 µs |
| JSON, Zig workload | 20.83 µs | 25.98 µs | 32.99 µs |
| JSON, Rust workload | 8.92 µs | 19.35 µs | 13.81 µs |
| Mustache load and first use | 12.25 ms | 56.43 ms | 18.01 ms |
| Marked | 7.21 ms | 41.86 ms | 647.90 µs |
| Acorn | 101.46 ms | 1.11 s | 4.21 ms |
| Pako | 7.54 ms | 138.77 ms | 906.13 µs |
| TypeScript | 76.92 ms | 868.37 ms | 6.97 ms |
| Richards | 831.98 µs | 915.85 µs | 44.37 µs |
| WebAssembly recursion | 9.47 µs | 13.79 µs | 4.83 µs |

Zig had the lowest median peak resident memory on 51 of 59 workloads. Rust and V8 each led four. Across the warm libraries, Rust's process peaks were 1.43× Zig's and V8's were 2.19× Zig's by geometric mean. These measures include code and runtime data.

## Repeatability

Both single-CPU runs passed all 1,362 process checks. The same engine won 57 of 59 workloads. Every Zig versus Rust decision was the same in both runs. Of Zig's 56 wins against Rust, 52 were wins in all 14 paired trials.

| Run | Fastest Zig / Rust / V8 | Typical timing MAD for Zig / Rust / V8 | Startup Zig / Rust / V8 |
| --- | ---: | ---: | ---: |
| [First](results/rc2/pinned.tsv) | 24 / 1 / 34 | 6.76% / 7.72% / 6.47% | 5.75 / 15.42 / 24.17 ms |
| [Repeat](results/rc2/repeat.tsv) | 26 / 1 / 32 | 2.41% / 2.43% / 2.50% | 1.50 / 4.29 / 9.08 ms |

The timing dispersion is the median across workloads of each case’s relative median absolute deviation. Startup used 41 separate processes per engine. Its dispersion was 38–51% in the first run and 3–4% in the repeat. The host was shared throughout.

Only Pako’s first use and the WebAssembly oscillator changed winners, both from V8 to Zig. The oscillator medians were particularly close at 105.76 µs for Zig, 106.33 µs for Rust and 107.94 µs for V8. Zig won just three of seven paired trials against V8. Small differences like these are inconclusive.

## What changed with all CPUs available?

The [unrestricted run](results/rc2/all.tsv) used the same binaries, seed, workloads and checks with all 16 logical CPUs available. All 1,362 processes passed. V8 won 35 workloads, Zig won 23 and Rust won one. The same engine led 56 of 59 cases in all three runs. Zig beat Rust on exactly the same 56 workloads in every run. Zig used the least median peak memory on 50 of 59 workloads in the unrestricted run.

| Group | Fastest Zig / Rust / V8 | Zig vs Rust | Zig vs V8 |
| --- | ---: | ---: | ---: |
| All microbenchmarks | 20 / 1 / 7 | Zig 1.65× | Zig 1.93× |
| Excluding both sums and the arithmetic callback | 18 / 0 / 7 | Zig 1.75× | Zig 1.35× |
| Warm libraries | 0 / 0 / 10 | Zig 8.96× | V8 15.73× |
| Library load and first use | 1 / 0 / 9 | Zig 4.10× | V8 2.13× |
| Octane subset | 0 / 0 / 5 | Zig 1.91× | V8 14.74× |
| WebAssembly | 2 / 0 / 4 | Zig 1.32× | V8 1.09× |

V8 led on three workloads Zig had won in the single-CPU repeat. The differences were small on the Rust bitwise workload (4.85 vs 4.89 µs) and the WebAssembly oscillator (101.96 vs 102.63 µs). The larger change came from loading Pako and running it once, where V8 took 26.03 ms and Zig took 46.58 ms. Startup alone was 2.50 ms for Zig, 4.82 ms for Rust and 9.61 ms for V8.

Relative to the single-CPU repeat, the warm library group ran 1.22× faster in V8 and about 1.02× faster in each Bubali engine. For library load and first use, the typical ratio of total CPU time to elapsed process time was 1.39 in V8 and close to 1 in each Bubali engine. This ratio uses the median across processes for each case, then the median across cases. A ratio above 1 indicates overlapping CPU work on multiple threads. The runs occurred at different times on a shared host, so the comparison also includes changes in host load.

## Changes since the first release

Relative to the [first release’s repeat](results/0.0.1/pinned.tsv), Zig was 1.98× faster on warm libraries, 1.33× faster on first use, 1.24× faster on the Octane subset and 11.59× faster on WebAssembly by geometric mean. The Marked workload fell from 45.16 ms to 7.21 ms. WebAssembly recursion fell from 237.56 µs to 9.47 µs. The Zig string case went the other way, from 1.38 µs to 1.81 µs.

Rust also changed substantially, including the arithmetic callback and WebAssembly workloads. V8 ran the same executable in both comparisons. Its warm library timings differed by about 2% overall, and some individual cases varied more. These comparisons across runs include host variation as well as implementation changes.

## How much did JIT compilation help?

We compared each engine with its own interpreter configuration. The [JIT controls](results/rc2/jit.tsv) passed all 942 launches. The JIT won all five paired trials on all 28 workloads for every engine. The factors below are geometric means of interpreter time divided by normal time. They depend on the speed of each engine's interpreter.

| Workloads | Zig | Rust | V8 |
| --- | ---: | ---: | ---: |
| All 28 microbenchmarks | 148.59× | 197.04× | 8.64× |
| Excluding two sums | 92.97× | 138.89× | 8.14× |
| Excluding both sums and the arithmetic callback | 88.48× | 114.19× | 7.69× |

## Correctness

Zig and Rust each passed all 103,968 variants of the same [Test262 revision](https://github.com/tc39/test262/tree/2d7b22ad527737bf5017469aacffb5fa7ba19c60). Zig repeated that result in five configurations, including optimized execution under frequent collection. All four JIT configurations recorded zero JavaScript interpreter entries and zero compilation fallbacks. Native code can call runtime helpers. The [validation report](validation-rc2.md) lists the actual native counts, AArch64 tests, V8 suite comparisons, WebAssembly checks, differences and exclusions. These results leave untested programs and some host and proposal behavior open.

## Reproduction

Zig 0.17.1, Rust 1.93.1 and V8 ran on the same Linux x86-64 machine. In the two pinned runs and the JIT controls, each engine and all its helper threads shared one logical CPU. The unrestricted run allowed the scheduler to use all available CPUs. The [benchmark guide](benchmarks.md) explains the timing windows, stateful workload exceptions, seed and signatures. See the [input checksums and run history](results/rc2/README.md) for the precise builds and source records. The raw [repeat](results/rc2/repeat.jsonl.gz), [first run](results/rc2/pinned.jsonl.gz), [unrestricted](results/rc2/all.jsonl.gz) and [JIT control](results/rc2/jit.jsonl.gz) records contain the original samples.
