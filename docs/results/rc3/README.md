# Third comparison records

The [comparison](../../comparison-rc3.md) and [interactive chart](index.html) use fixed builds of Bubali and Bump Rust from 20 December 2026. Later working trees can have the same version labels. Check the [executable and archive hashes](inputs.sha256) to identify a particular build.

## Inputs

* Bubali used Zig 0.17.1 and `-Doptimize=fast`. The local release used here is `zig-out/hot110/bin/bubali`. The local archive `zig-out/snapshots/bubali-110.tar.gz` contains the [engine](zig-source.sha256), [tests](zig-fixtures.sha256) and [drivers](runner-source.sha256).
* Bump Rust used Rust 1.93.1 and `cargo build --release --locked -p bump`. The [source](rust-source.sha256) and [test](rust-fixtures.sha256) manifests correspond to a copy of the neighboring Rust project at 14:22 UTC. That snapshot was still in development. The build inputs are in `zig-out/snapshots/bump-rust-rc3.tar.gz` and the JavaScript tests are in `zig-out/snapshots/bump-rust-tests-rc3.tar.gz`. The JavaScript workload file has the same digest as in both previous comparisons.
* The [standalone V8 shell](https://v8.dev/docs/d8) is the same d8 16.2.68 executable used in both previous comparisons. The [setup instructions](../../benchmarks.md) include its download, archive hash and [library manifest](../../../tools/benchmarks.txt).

I verified the source, fixture and runner manifests after extracting the three local archives. The [chart and report source hashes](report-source.sha256) identify the updated viewer that displays all three engines together. These presentation changes came after the benchmark code was frozen.

The host was a shared Linux x86-64 system with a Ryzen 9 7940HS, 8 cores, 16 hardware threads and 29.2 GiB RAM. All engines used `TZ=UTC` and `LC_ALL=C`. Single-CPU runs pinned each process and all its threads to logical CPU 2. The unrestricted run left CPUs 0–15 available.

## Timing

Each row links to a TSV report and the corresponding compressed JSON Lines file. The process counts include startup and first-use cases. Sample counts include only timed batches after warmup. Times are UTC on 20 December 2026.

| Run | Processes | Samples | Start | Finish |
| --- | ---: | ---: | ---: | ---: |
| [First run on CPU 2](pinned.tsv) | [1,362](pinned.jsonl.gz) | 7,203 | 14:58:32 | 15:21:55 |
| [Repeat on CPU 2](repeat.tsv) | [1,362](repeat.jsonl.gz) | 7,203 | 15:47:53 | 16:11:49 |
| [All 16 logical CPUs](all.tsv) | [1,362](all.jsonl.gz) | 7,203 | 16:30:26 | 16:53:46 |
| [JIT controls on CPU 2](jit.tsv) | [942](jit.jsonl.gz) | 4,200 | 15:22:02 | 15:29:41 |
| [Allocation controls on CPU 2](allocations.tsv) | [84](allocations.jsonl.gz) | 588 | 16:53:47 | 16:55:13 |
| [Array searches on CPU 2](searches.tsv) | [105](searches.jsonl.gz) | 735 | 16:55:13 | 16:57:03 |

Each full run used 41 fresh startup processes per engine and seven fresh processes for each of 59 workloads. The ten cold library cases each measure launching the engine, loading the library, running a first call and exiting. The other 49 workloads used a minimum 250 ms warmup and seven timed batches targeting 100 ms each per process. The full runs used the same seed, 4367. The two supplemental experiments use those same batch settings. The allocation cases include one repeated main-suite workload. Neither supplement contributes to the 59-workload totals.

For the JIT controls each engine ran normally and again with its JIT disabled. This used 17 startups and five trials for each of the 28 microbenchmarks per configuration, five samples per trial, 150 ms warmup, a 60 ms batch target and seed 5021. Use the [runner](../../../tools/bench.zig) with `--interpreter --rust-interpreter --v8-jitless` and omit the library, Octane and WebAssembly flags.

The checks covered process order, signatures, sample counts, time medians, median absolute deviations, peak resident memory, process CPU time and paired trial ratios. The full runs and JIT controls were checked against their counterparts from the first comparison for matching signatures and trial order.

To regenerate one table, run the [report tool](../../../tools/bench_report.zig) at the repository root.

```sh
dir=docs/results/rc3
gzip -dc "$dir/repeat.jsonl.gz" > /tmp/bubali-third.jsonl
zig build report -- /tmp/bubali-third.jsonl > /tmp/bubali-third.tsv
diff -u "$dir/repeat.tsv" /tmp/bubali-third.tsv
```

The [cross-run report](repeatability.tsv) compares the three full runs in the order first pinned, repeat pinned and unrestricted. The [pinned](pinned-sensitivity.tsv) and [repeat](repeat-sensitivity.tsv) sensitivity checks show the impact of excluding interrupted trials. The [instructions](../../benchmarks.md#comparing-repeated-runs) explain the columns and commands.

## Compatibility

The [validation report](../../validation-rc3.md) explains the results and exclusions. It includes [engine tests](engine-tests.txt), [Test262 runs](test262.txt), [suite totals](checks.tsv), [per-case differences](differences.tsv), [a module control](module-control.tsv), [WebAssembly core](wasm-core.txt) and [JavaScript API](wasm-api.txt) logs.

A timing-sensitive Intl assertion also has [51 repeats per engine](intl-repeat.tsv), a separate [probe](intl-timing.js) and [270 timed batches](intl-timing.tsv). The supplemental results leave the original suite scores intact.
