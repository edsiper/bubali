# Comparing JavaScript engines

The [current comparison with V8](results/bubali-v8-20261230-3/README.md) uses 15 JavaScript applications. It reports total process CPU time, elapsed time and peak resident memory for equal amounts of work, with separate results for startup and warmed execution.

The [earlier comparison](results/bubali-v8-20261227/README.md) measures elapsed time, CPU time, peak resident memory and speed after warmup. The [offline chart](results/bubali-v8-20261227/index.html) includes the effect of enabling a 256 MiB live heap limit and a separate run on one CPU.

The [inlining comparison](inlining-results.md) measures Zig Builds 220 and 819 against d8 16.2.68 across three seeds. The [per-program tables](results/inlining/programs.md) give process medians, paired speedups and intervals for the 59 main programs, the 35 focused JIT cases and cold startup. Open the [offline chart](results/inlining/index.html) to explore the warmed subset or use the [reproduction guide](results/inlining/README.md#reproduction) to verify the measurements.

The [fourth comparison](comparison-rc4.md) includes [seven sets of trials](results/rc4/README.md) and an [offline chart](results/rc4/index.html). It uses the same 59 primary workloads as the [first](comparison.md), [second](comparison-rc2.md) and [third](comparison-rc3.md) comparisons. The [driver](../tools/bench.zig) measures a fresh process for each engine, trial and workload. Run from the Bubali repository root. A Zig-only check needs no downloads.

```sh
zig build compare -Doptimize=fast -- --interpreter --trials=3 --samples=5 > quick.jsonl
zig build report -- quick.jsonl > quick.tsv
```

## Three engines

Use a release build of the Rust engine and its matching `benchmarks/workloads.js`. V8 runs in [d8](https://v8.dev/docs/d8), which avoids the initialization and host APIs of a larger application. The reference build is the [16.2.68 Linux x64 release archive](https://storage.googleapis.com/chromium-v8/official/canary/v8-linux64-rel-16.2.68.zip), SHA-256 `e3cfafd57c5f4588d102b0b6059847197d77901fa6d5eb5dd22334de7cfffe2a`. Keep its data files next to the executable.

```sh
export TZ=UTC LC_ALL=C
rust=/path/to/bump-rust
d8=/path/to/d8
(cd "$rust" && cargo build --release --locked -p bump)
zig build -Doptimize=fast --prefix zig-out/compare install benchmark-runner
zig build benchmark-data -- /tmp/bubali-fixtures
taskset -c 4 zig-out/compare/bin/bubali-compare zig-out/compare/bin/bubali \
    --v8="$d8" --rust="$rust/target/release/bump" \
    --workloads="$rust/benchmarks/workloads.js" \
    --libraries=/tmp/bubali-fixtures --octane=/tmp/bubali-fixtures --cold --wasm \
    --trials=7 --samples=7 --warmup=250 --ms=100 --startup=41 --seed=4367 \
    --timeout=180 > results.jsonl 2> results.log
zig build report -- results.jsonl > results.tsv
```

The fourth comparison used `taskset -c 2` for the two single-CPU runs and left all 16 logical CPUs available for the third. Choose an available logical CPU for `taskset`. Pinning limits all of an engine's threads to the same CPU. This measures latency and throughput under a single-CPU budget. Omit `taskset` to allow concurrent JIT and GC threads to use other CPUs. Use the same policy on every process in a run.

The [fixture tool](../tools/bench_data.zig) fetches optional inputs from a [versioned manifest](../tools/benchmarks.txt), verifies SHA-256 for each download and each extracted member, and rechecks existing files on subsequent runs. No package installation is required. To narrow a run, use `--filter=libraries/`, `--filter=wasm/` or a particular case such as `--filter=rust/objects`. Add `--interpreter`, `--rust-interpreter` and `--v8-jitless` to measure the same JavaScript inputs with the respective JITs off. The d8 jitless setting is incompatible with the WebAssembly group. The source labels `zig/` and `rust/` identify who supplied the workload. Every engine runs both sets.

To compare interpreters on their own, pass `--interpreter-only` in a
separate JS run. This keeps the same workload and trial grouping. It
selects `--jit=off` for both Zig builds, `--jitless` for d8 and
`--no-jit` for Rust. Only the supplied engines run. Each engine name
gets an `-off` suffix. As in a normal run, d8 supplies the reference
result when present. Keep this group separate from default-mode results.

## Temporary and retained arrays

The [first allocation experiment](results/allocations/README.md) and [more recent measurements](results/rc4/allocations.tsv) show how keeping an array alive changes the ranking. Run the [allocation controls](../benchmarks/allocations.js) on their own with the original benchmark. The 59-workload schedule keeps its original case list when the option is omitted.

```sh
taskset -c 4 zig-out/compare/bin/bubali-compare zig-out/compare/bin/bubali \
    --v8="$d8" --rust="$rust/target/release/bump" \
    --allocations --filter=zig/allocation --trials=7 --samples=7 \
    --warmup=250 --ms=100 --seed=4367 > allocations.jsonl
zig build report -- allocations.jsonl > allocations.tsv
```

Each call constructs 512 pairs of coordinates in the source program and adds the coordinates. The original `zig/allocation` loop reads the points with `for…of`. An optimizer may eliminate the intermediate array and compute an integer series. The indexed case walks the same elements with an integer cursor. The fractional case adds a quarter to each x-coordinate, keeping the checksum integral. The live case publishes the entire array in a global on every call, and checks the identities and coordinates of two generations before timing. It measures an allocation pattern where the records remain accessible after the function returns. Compare these cases individually.

## Array search controls

Run the optional [array search cases](../benchmarks/searches.js) separately from the 59-workload comparison. `--searches` adds five controls with short or densely stored arrays. The [original search results](results/rc3/searches.tsv) use the third comparison builds.

```sh
taskset -c 4 zig-out/compare/bin/bubali-compare zig-out/compare/bin/bubali \
    --v8="$d8" --rust="$rust/target/release/bump" \
    --searches --filter=zig/search- --trials=7 --samples=7 \
    --warmup=250 --ms=100 --seed=4367 > searches.jsonl
zig build report -- searches.jsonl > searches.tsv
```

One operation searches an array built before warmup. Each pair of inputs alternates a hit and a miss. The long arrays have 4,096 positions. The forward searches compare numbers or strings near the end. The reverse search compares object identities near the beginning. The `includes` workload searches for undefined at a hole, then for a missing NaN. A seven-element mixed array exercises call overhead, negative offsets and signed zeros. Every case checks both return values before timing.

Add `--sparse-searches` to include five arrays with 32,768 positions and only a few populated indices. The cases exercise search direction, offsets, duplicate matches, `NaN`, indexed getters and a tail of empty slots. One case checks on every call that the getter ran exactly once. Use `--filter=zig/search-sparse-` to select just these five.

The [two array search runs](results/searches/README.md) compare builds 198 and 195, Rust RC3 and d8. Use the [offline chart](results/searches/index.html) to view the dense and sparse groups separately.

```sh
taskset -c 6 zig-out/compare/bin/bubali-compare zig-out/compare/bin/bubali \
    --previous="$zig_previous" --v8="$d8" --rust="$rust/target/release/bump" \
    --searches --sparse-searches --filter=zig/search- \
    --trials=7 --samples=7 --warmup=250 --ms=100 --seed=4367 > array-searches.jsonl
zig build report -- array-searches.jsonl > array-searches.tsv
zig build bench-view -- 'Searches=array-searches.tsv' > array-searches.html
```

## Focused JavaScript workloads

The optional [guarded workloads](../benchmarks/guarded.js) exercise specific optimization paths. The 35 cases include property access, object copies, exact sums, array and typed array methods, string operations, and mutable bindings. Keep these timings separate from the 59-workload comparison. They focus on operations the Zig compiler is designed to optimize.

See the [two measured runs](results/guarded/README.md) and the [offline chart](results/guarded/index.html) for builds 180 and 173. Choose **Four builds** to include the previous Zig build in the overview or **Head to head** to compare any two builds.

Use `--previous` with any suite to include an earlier build of Bubali in the same randomized trials. The runner labels that column `zig-previous`. With `--v8`, the runner uses d8 as the output reference regardless of execution order. The guarded workloads use the Zig suite's alternating inputs and measurement protocol.

```sh
taskset -c 7 zig-out/compare/bin/bubali-compare "$zig_current" \
    --previous="$zig_previous" --v8="$d8" --rust="$rust/target/release/bump" \
    --guarded --filter=guarded/ --trials=7 --samples=7 \
    --warmup=250 --ms=100 --seed=4367 > guarded.jsonl
zig build report -- guarded.jsonl > guarded.tsv
```

Use `--filter=guarded/sum-` or `--filter=guarded/record-` to run just the four sum or four object cases. Each array sum changes the first element between calls. The set stays fixed and the caller adds the varying seed to the result. The object programs perform 96 operations per call and consume values from the result.

## What is measured

| Group | Operations |
| --- | --- |
| `startup/` | Launch the shell, evaluate `print(6 * 7)`, verify 42, and exit. |
| `zig/`, `rust/` | [15 local microbenchmarks](../benchmarks/run.js) and 13 functions from the other project's workload file. One operation is a whole function invocation, including any inner loops. |
| `libraries/` | [Ten JS library cases](../benchmarks/libraries.js) with deterministic inputs. Acorn parses its own source, Lodash aggregates rows, Marked renders Markdown, Pako compresses and inflates, Mustache and Handlebars render templates, React renders a list, Prettier formats JS, and TypeScript and Babel transpile typed source. |
| `load/` | Launch a fresh shell, load the same library, run each input once, print the checked result, and exit. This includes parsing, compilation, initialization, computation and shutdown. The OS file cache can be warm. |
| `wasm/` | [Six binary modules](../benchmarks/wasm) exercise integer and floating-point loops, memory, SIMD, recursion and JS imports. The [JS driver](../benchmarks/wasm.js) checks against scalar implementations. |
| `octane/` | Richards, DeltaBlue, RayTrace, NavierStokes and Splay from [Octane](https://github.com/chromium/octane/tree/570ad1ccfe86e3eecba0636c8f932ac08edec517). Report elapsed time per invocation. The [retired suite](https://v8.dev/blog/retiring-octane) represents older JS patterns. No Octane score is computed. |

The parent shuffles workload and engine order using the seed. Each process loads identical scripts and uses the same [batching code](../benchmarks/measure.js). The warmup and sample durations are targets in milliseconds. Workloads with long calls or a minimum call count can exceed these targets. NavierStokes and Splay require identical numbers of state changes and use fixed batch sizes. The driver checks signed integer batch totals and result signatures, with additional end-state checks on stateful cases. The first valid reference signature must match every subsequent signature. With `--v8` the reference is always d8, independent of execution order.

A timeout, failed process, incorrect output or invalid sample is a failed trial. The driver writes JSON Lines and exits nonzero if any trial fails. Run the report even on a partial result. It also exits nonzero on incomplete cases. Keep the log for the diagnostics. Missing workloads in a completely interrupted run cannot be inferred from the rows, so check the final process count as well. The full command above schedules 41 startup runs and 7 trials of 59 workloads per engine, or 1,362 processes.

## Reading the report

[The report](../tools/bench_report.zig) divides each sample time by its call count, takes a median within that process, then reports the median of those process medians. Fresh loads and startup use process wall time. `MAD%` is the median absolute deviation across processes divided by the median, in percent. Values close to each other relative to this variation deserve another measurement.

On Linux `RSS_KiB` is the median of the process peaks from `wait4`, including mapped code, data and runtime memory. `process_CPU_us` is median total process CPU time including warmup. CPU time should be interpreted with the number of calls, which varies by engine. Result files retain raw call counts and process order.

All-engine group ratios include only cases with every scheduled trial successful on every engine. Pairwise ratios use the shared successes for that pair and show the denominator. Geometric means weight each included workload equally. `first_over_second` below 1 means the first engine used less time or peak resident memory. The `micro-without-sums` rows omit `zig/sum` and `rust/sumSquares` because an exact recurrence optimization can eliminate the loop. The `micro-without-sums-or-calls` rows also omit `zig/calls`, which sums the result of an arithmetic callback. Both Bubali engines can optimize this type of work. Evaluate these groups alongside the full microbenchmark rows and the library results.

The final table compares process times within matching trial numbers. Each row has two engines and gives the number of trials in which each finished faster, ties and the median, minimum and maximum of the ratios of their times. Each ratio divides the first time by the second. A value below one favors the first engine. Only complete pairs appear. The earlier tables compare medians, so their winner may have lost several individual trials.

## Comparing repeated runs

Use the same workloads and trial counts in every input. Each input should come from one complete run. Keep the engine binaries and warmup and sampling settings fixed when measuring repeatability. Change CPU affinity separately to measure how the scheduler affects results.

```sh
zig build report -- --repeat first.jsonl repeat.jsonl unrestricted.jsonl > repeatability.tsv
```

The first table reports a leader only if the same engine has the lowest median across all runs. `varies` means the result changes. `tie` records equal lowest medians. The smallest ratio of the second-lowest median to the lowest median shows how narrow the closest lead was. For example, 1.01 means the next engine was 1% above the leader in at least one run.

The second table counts wins and ties both by run and by paired trial. Each per-run ratio divides A's median by B's median. A ratio below one favors A. Both tables include peak RSS only where every process supplied it. The [comparison code](../tools/bench_repeats.zig) checks engine labels, workload names, signatures, trial counts, missing or failed processes and sample counts. It cannot verify binary identity or CPU policy from the timings alone.

### Matched trials across seeds

For runs with the same measurement settings, use a different seed in each run. Keep the test data fixed. To see one row per workload, metric and engine pair, run

```sh
zig build report -- --paired first.jsonl second.jsonl third.jsonl > pairs.tsv
```

The reporter matches engines by file and trial number before computing ratios. The `A_over_B` column divides the two overall medians. The `paired_median` column takes the median of the individual A/B ratios. A ratio below one favors A. Every process has equal weight, including those that completed fewer operations.

The two interval columns give a distribution-free 95% interval for the median paired ratio by inverting a two-sided sign test. With fewer than six pairs both fields are blank. An interval spanning one gives no clear direction. The calculation assumes independent pairs. Shared machine activity can affect several trials together, and the intervals apply to individual comparisons.

To generate one standard report for the [chart](#offline-chart), pool the process medians across seeds.

```sh
zig build report -- --pool first.jsonl second.jsonl third.jsonl > pooled.tsv
```

This checks the workload names, engines, result signatures, sample counts and complete trial plans across files. Each input gets a separate range of trial numbers. Engines are paired only within the same input and trial. A process with more operations has the same weight as any other process. Supply each run once.

The `warm` group includes the library and Octane workloads. The `all-except-startup` group includes the cold library loads and all other cases except `startup/print`. The `all-except-startup-and-sums` group also excludes `zig/sum` and `rust/sumSquares` to show the influence of exact series reduction.

### Sensitivity to other activity

Run `zig build report -- --sensitivity pinned.jsonl > sensitivity.tsv` on the raw results of a single-CPU run. This keeps the original medians alongside a second calculation for warm benchmarks. If any engine in a trial took more than 1.2 times its process CPU time on the clock, the second calculation omits that trial for every engine on that workload. A row with no retained trials has no second median. This is a check for sensitivity to interruptions. A process can also spend time blocked for reasons intrinsic to the workload.

The calculation uses CPU time for the entire process. The threshold does not identify competition for cache, frequency or memory bandwidth. Avoid applying it to multi-core workloads, where process CPU time sums the work of several cores.

## Continuing an interrupted run

The comparison driver can resume a prefix consisting of complete process groups. Keep the same binaries, inputs, arguments, CPU policy and environment. Record these independently, including their hashes. The driver checks the order, planned trial counts, measurement structure, sample counts, previous failures and signatures. It cannot infer from a saved row which compiler options, warmup target or binaries produced it.

Pass `--resume=previous.jsonl` with the same arguments as the original command and redirect to a **different** file. The driver re-emits every verified row before continuing at the next group. Keep the original file intact. A partial group or truncated line is rejected. A failed trial must remain in the evidence for that run. Use a new, separately reported run to measure a fix.

## Offline chart

Convert one or more complete reports to a self-contained HTML file. The chart opens with all three engines side by side for runs with Zig, Rust and V8. Select **Head to head** to compare two engines directly. Runs with JIT controls open in the paired view. Select a group, filter by name, sort by the lead or variation, or switch from median time to median peak RSS. The data stays local.

```sh
zig build bench-view -- 'First run=results.tsv' 'Repeat=repeat.tsv' > comparison.html
zig build test-bench
```

The chart uses the table of per-workload medians. Rounding can cause very small differences from the group ratios in the TSV, which use the original precision. Under each measured time the chart shows how often the engine was faster when matching trials are available. With older TSV files it displays the trial count.
