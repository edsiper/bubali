# Bubali, Bump Rust and V8 on 59 workloads

**V8 won every warmed library and Octane test. Zig was second on all 15, started fastest and beat Rust on the same 48 of 59 workloads in three runs.** Rust won nine microbenchmarks outright, including both JSON tests. For a short command that loads a library, the choice depends on the library. V8 won eight of ten such tests on one CPU and nine with all CPUs available.

[Open the interactive comparison](results/rc4/index.html) or see the [raw data and build hashes](results/rc4/README.md). This fourth comparison used Zig build 220, a Rust snapshot taken on 20 December 2026 at 23:43 UTC, and the standalone V8 shell d8 16.2.68. The [validation report](validation-rc4.md) describes compatibility and known differences.

## Warm libraries and Octane

The first run on CPU 2 put V8 **9.66× ahead of Zig on libraries** and **9.59× ahead on Octane** by geometric mean. Zig was 7.10× and 3.02× faster than Rust respectively. Median times in milliseconds include only the measured operation after warmup. The last column divides Zig time by V8 time before rounding. Navier–Stokes and Splay use fixed call counts so all engines process the same sequence. The [method](results/rc4/README.md#timing) gives the warmup and batch sizes.

| Program | Zig | Rust | V8 | V8 speedup over Zig |
| --- | ---: | ---: | ---: | ---: |
| Acorn | 66.576 | 669.868 | 4.157 | 16.01× |
| Babel | 85.106 | 527.771 | 8.000 | 10.64× |
| Handlebars | 1.062 | 6.996 | 0.142 | 7.47× |
| Lodash | 2.107 | 17.302 | 0.346 | 6.09× |
| Marked | 5.455 | 40.412 | 0.680 | 8.03× |
| Mustache | 1.466 | 9.847 | 0.160 | 9.18× |
| Pako | 4.529 | 53.300 | 0.897 | 5.05× |
| Prettier | 68.972 | 446.778 | 6.005 | 11.49× |
| React | 3.301 | 15.432 | 0.140 | 23.55× |
| TypeScript | 62.093 | 338.031 | 6.838 | 9.08× |
| DeltaBlue | 0.958 | 7.245 | 0.042 | 22.69× |
| Navier–Stokes | 3.879 | 4.356 | 2.199 | 1.76× |
| RayTrace | 11.283 | 33.249 | 0.377 | 29.94× |
| Richards | 0.619 | 0.921 | 0.043 | 14.51× |
| Splay | 1.472 | 9.897 | 0.316 | 4.66× |

The gaps range from 1.76× for Navier–Stokes to 29.94× for RayTrace. A single average conceals that spread. With all CPUs available, TypeScript took 3.21 ms on V8, 62.93 ms on Zig and 340.61 ms on Rust. The two single-CPU runs had put V8 at 6.84 and 6.49 ms. Unpinning allows multiple threads to run concurrently and also changes scheduling on this shared machine.

## Where the ranking changes

[First run on CPU 2](results/rc4/pinned.tsv) timings use the median of seven independent process medians for each workload. Each ratio names the faster engine and gives the geometric mean of individual speed ratios. The first two rows are parts of the third. The fourth row shows sensitivity to three easily optimized programs.

| Group | Cases | Fastest Zig / Rust / V8 | Zig vs Rust | Zig vs V8 |
| --- | ---: | ---: | ---: | ---: |
| Zig microbenchmarks | 15 | 7 / 7 / 1 | Zig 1.11× | Zig 8.19× |
| Rust microbenchmarks | 13 | 8 / 2 / 3 | Zig 1.86× | Zig 2.97× |
| All microbenchmarks | 28 | 15 / 9 / 4 | Zig 1.41× | Zig 5.11× |
| Excluding both sums and the arithmetic callback | 25 | 12 / 9 / 4 | Zig 1.19× | Zig 3.15× |
| Warm libraries | 10 | 0 / 0 / 10 | Zig 7.10× | V8 9.66× |
| Library load and first call | 10 | 2 / 0 / 8 | Zig 2.60× | V8 1.42× |
| Octane subset | 5 | 0 / 0 / 5 | Zig 3.02× | V8 9.59× |
| WebAssembly | 6 | 3 / 0 / 3 | Zig 1.07× | Zig 1.27× |
| All workloads | 59 | 20 / 9 / 30 | Zig 2.13× | Zig 1.18× |

With equal weights the 28 microbenchmarks account for nearly half the total. Bubali's [optimizer](engine.md) can simplify particular loop and call patterns to arithmetic. The callback took 137 ns on Zig, 499 ns on Rust and 26,100 ns on V8. On the branch loop, Rust took 1.21 µs, Zig 28.86 µs and V8 39.95 µs. Such large advantages on individual loops have limited predictive value for applications.

For a single Mustache render including launch and exit, Zig took 9.95 ms, Rust 33.89 ms and V8 17.16 ms. The first render and warm measurements use separate processes. Marked also finished first on Zig when pinned. With all CPUs available V8 took 27.09 ms on Marked against Zig's 31.75 ms.

## Three runs on the same machine

| Run | Fastest Zig / Rust / V8 | Zig ahead of Rust | Zig ahead of V8 | V8 over Zig on warm libraries | V8 over Zig on Octane |
| --- | ---: | ---: | ---: | ---: | ---: |
| [CPU 2](results/rc4/pinned.tsv) | 20 / 9 / 30 | 48 | 29 | 9.66× | 9.59× |
| [CPU 2 repeat](results/rc4/repeat.tsv) | 19 / 9 / 31 | 48 | 28 | 9.71× | 9.72× |
| [All CPUs](results/rc4/all.tsv) | 20 / 9 / 30 | 48 | 29 | 11.52× | 9.97× |

The [three runs](results/rc4/repeatability.tsv) agreed on **54 of 59 winners**. V8 led 28 consistently, Zig 17 and Rust nine. The five changes involved `load/marked`, `rust/bitwise`, `rust/denseArray`, `wasm/oscillator` and `zig/f64-dot`. Requiring the same winner and a runner-up taking at least 5% longer every time leaves 25 for V8, 16 for Zig and eight for Rust. This descriptive threshold illustrates the effect of close results. In 43 of Zig's 48 wins over Rust it was faster in every one of the 21 paired trials.

For each workload, we divided the median absolute deviation by the median time. Across all 59 cases the median of those percentages was 3.71% for Zig, 2.97% for Rust and 2.74% for V8 on the first run. It fell to 0.95%, 0.97% and 1.29% on the repeat. The [first](results/rc4/pinned-sensitivity.tsv) and [repeat](results/rc4/repeat-sensitivity.tsv) checks excluded a matched trial if any warm process took more than 1.2 times its CPU time. Dropping 11 of 343 triples and seven of 343 respectively changed no head-to-head winner. All results above retain every trial.

### Startup and peak memory

Startup measures launching the shell, printing a value and exiting. Each cell summarizes 41 fresh processes per engine.

| Run | Zig | Rust | V8 |
| --- | ---: | ---: | ---: |
| CPU 2 | 1.67 ms | 4.26 ms | 9.56 ms |
| CPU 2 repeat | 1.48 ms | 3.73 ms | 9.01 ms |
| All CPUs | 2.42 ms | 4.47 ms | 9.45 ms |
| Peak RSS at startup on CPU 2, first run | 3.84 MiB | 14.33 MiB | 16.40 MiB |

Zig had the lowest median peak RSS on 52 workloads in each pinned run and 51 in the unrestricted run. The only change was `zig/map`, where Rust led with all CPUs available. Peak RSS includes code, libraries and the heap over the process lifetime. It gives no direct measurement of allocation rate or GC pauses.

## What the smaller experiments show

The following experiments are separate from the main rankings. All ran on CPU 2.

**JIT on and off.** In the [942 control launches](results/rc4/jit.tsv), each Bubali engine was faster with native compilation on all 28 microbenchmarks and in all 140 paired trials. V8 won 27 of 28 by median and 138 of 140 pairs. On `zig/json` the V8 median with `--jitless` was 39.68 µs against 59.67 µs with normal settings in this shorter run. The main run had a longer warmup and a V8 median of 30.60 µs.

| Selection | Zig speedup over interpreter | Rust speedup over interpreter | V8 speedup over jitless |
| --- | ---: | ---: | ---: |
| All 28 | 392.38× | 692.65× | 8.32× |
| Without the two sums | 258.80× | 525.64× | 7.82× |

The ratios depend on interpreter cost and the optimizer's ability to skip work. Use the direct timings to compare engines.

**Allocation.** The [four cases](results/rc4/allocations.tsv) create 512 records per call in JavaScript and sum their coordinates. The last one publishes the array and checks distinct identities on successive calls. Times are microseconds per call.

| Consumer | Zig | Rust | V8 |
| --- | ---: | ---: | ---: |
| Immediate `for…of` loop | **0.151** | 0.665 | 2.498 |
| Immediate indexed loop | **0.155** | 3.130 | 2.175 |
| Fractional coordinates | **0.662** | 3.624 | 2.819 |
| Retained records | 6.779 | 348.548 | **2.714** |

Zig's [specialized optimizer](../src/jit_fusion.zig) can replace the temporary records with arithmetic. Keeping the objects accessible made the Zig call 45× slower and put V8 2.50× ahead. This comparison includes constructing, storing and reading the objects.

**Array searches.** In the [ten search cases](results/rc4/searches.tsv) Zig won the four long dense searches, sparse reverse search and sparse search with a getter. V8 won the short mixed array, sparse forward search, sparse NaN search and the search across a tail of empty slots. Zig beat Rust on all ten. The [implementation](../src/array_search.zig) uses vector comparisons on dense data and can skip large empty ranges in sparse arrays.

**Additional JIT workloads.** The [35 focused cases](results/rc4/guarded.tsv) exercise object, array, string, mathematical and binding operations. V8 won 30. Zig led `math-map`, `math-reduce`, `sum-integers`, `sum-set` and `text-fold`. Zig beat Rust on 29 cases. The [same sensitivity check](results/rc4/guarded-sensitivity.tsv) removed 21 of 245 matched triples. Only `sum-array` changed leader, from V8 to Zig. The geometric mean V8 advantage over Zig was 4.02× with all trials and 4.01× after filtering.

## Scope and reproducibility

All 6,057 launches passed output checks across seven experiments, including 33,012 timed batches. The [records](results/rc4/README.md) include exact dates and configurations, process-level results and steps to regenerate the tables. The host was a shared Ryzen 9 7940HS running Linux. The five [Octane programs](https://github.com/chromium/octane) are a subset of a [retired benchmark](https://v8.dev/blog/retiring-octane). The numbers describe the measured scripts and supplied inputs.

Bubali and Bump Rust both passed the same 103,968 Test262 variants. Zig passed across five configurations, including forced optimized execution with frequent garbage collection, and recorded no compilation fallbacks or interpreter entries in JIT modes. Zig matched 296 of 297 optimization-status expectations, Rust 297 and d8 290. Compatibility differences remain in the [developer shell and WebAssembly API tests](validation-rc4.md). Passing a test of a tier decision does not imply equivalent generated code.

In the [third comparison](comparison-rc3.md) Zig beat Rust on 45 workloads in both pinned runs. Rust has since taken both JSON tests and the mixed-key Map test. Zig has taken both sums, both recursive JavaScript cases and property updates. V8's first-run advantage over Zig went from 11.04× to 9.66× for warm libraries and from 11.17× to 9.59× for Octane. Those measurements were made at different times on a shared host. A direct, interleaved comparison would be needed to assign the change to a particular optimization.
