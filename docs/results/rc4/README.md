# Fourth comparison records

The [comparison](../../comparison-rc4.md) and [offline chart](index.html) use fixed executables throughout all seven runs. The [checksums](inputs.sha256) identify each executable, archive and auxiliary input. Bubali and Bump Rust were both under development.

## Builds

* Bubali build 220 used Zig 0.17.1 and `-Doptimize=fast`. Its local binary is `zig-out/hot220/bin/bubali`. The archive `zig-out/snapshots/bubali-220.tar.gz` contains the [engine](zig-source.sha256), [fixtures](zig-fixtures.sha256) and [drivers](runner-source.sha256).
* The Rust project was copied on 20 December 2026 at 23:43 UTC. The build used Rust 1.93.1 and `cargo build --release --locked -p bump`. The [source](rust-source.sha256) and [fixture](rust-fixtures.sha256) manifests correspond to `zig-out/snapshots/bump-rust-rc4.tar.gz` and `zig-out/snapshots/bump-rust-tests-rc4.tar.gz`. The 13 microbenchmarks from Rust come from its matching `benchmarks/workloads.js`.
* V8 used standalone [d8](https://v8.dev/docs/d8) 16.2.68. The [setup guide](../../benchmarks.md) includes the binary download, archive checksum and instructions for retrieving the [input files](../../../tools/benchmarks.txt).

The three local archives were extracted and checked against the manifests. The [report source](report-source.sha256) identifies the Zig programs that summarize the results and render the chart. Variants of the compatibility runner used [additional shell options](module-options.patch) and [more Rust fixtures](extended-fixtures.patch) as described in the [validation notes](../../validation-rc4.md). The timing runs used the same benchmark executable throughout.

## Timing

The host was a shared Linux x86-64 machine with a Ryzen 9 7940HS, eight cores, 16 hardware threads and 29.2 GiB RAM. All runs used `TZ=UTC` and `LC_ALL=C`. Pinning constrained every thread of every engine to logical CPU 2. The unrestricted run allowed CPUs 0–15. Times are UTC on 21 December 2026.

| Report | Processes and raw records | Timed batches | Start | Finish |
| --- | ---: | ---: | ---: | ---: |
| [CPU 2](pinned.tsv) | [1,362](pinned.jsonl.gz) | 7,203 | 00:30:59 | 00:54:52 |
| [JIT controls](jit.tsv) | [942](jit.jsonl.gz) | 4,200 | 00:54:56 | 01:02:54 |
| [CPU 2 repeat](repeat.tsv) | [1,362](repeat.jsonl.gz) | 7,203 | 01:03:03 | 01:26:25 |
| [All CPUs](all.tsv) | [1,362](all.jsonl.gz) | 7,203 | 01:26:25 | 01:49:20 |
| [Temporary and retained records](allocations.tsv) | [84](allocations.jsonl.gz) | 588 | 01:49:23 | 01:50:49 |
| [Dense and sparse searches](searches.tsv) | [210](searches.jsonl.gz) | 1,470 | 01:50:52 | 01:54:28 |
| [Additional JIT workloads](guarded.tsv) | [735](guarded.jsonl.gz) | 5,145 | 01:54:37 | 02:07:07 |
| **Total** | **6,057** | **33,012** | | |

The three full runs each launched 41 fresh startup processes per engine and seven for each of 59 workloads. The ten cold library workloads measure the full process lifetime through the first call. Of the 49 warm workloads, 47 used at least 250 ms of warmup followed by seven timed batches targeting 100 ms each per process. To keep the stateful programs at identical points, Navier–Stokes used 14 warmup calls and eight per batch, and Splay used 31 and 32. Each also ran an initial result check. The three additional workload sets used 250 ms of warmup, seven batches targeting 100 ms each and CPU 2. These six runs used seed 4367. The allocation set repeats one main workload. The three additional sets are excluded from the main totals.

The JIT controls used CPU 2, 17 fresh startups and five processes per microbenchmark for each of six configurations. Each process used 150 ms of warmup and five batches targeting 60 ms. In the [benchmark command](../../benchmarks.md#three-engines), keep the engine and Rust workload paths, omit the library, Octane, cold and WebAssembly options, and use the following switches.

```sh
--interpreter --rust-interpreter --v8-jitless \
    --trials=5 --samples=5 --warmup=150 --ms=60 --startup=17 --seed=5021 --timeout=180
```

The checks covered scheduling, signatures, sample counts, medians, median absolute deviations, peak RSS, CPU time and paired trial ratios. The [repeatability report](repeatability.tsv) lists the runs in the order first pinned, repeat pinned and unrestricted. The [additional workloads](guarded-sensitivity.tsv) use the same sensitivity check as the two pinned runs. The sensitivity checks for the [first](pinned-sensitivity.tsv) and [second](repeat-sensitivity.tsv) pinned runs measure the effect of including trials with high elapsed time relative to CPU time.

To regenerate the repeat table, run these commands at the repository root.

```sh
dir=docs/results/rc4
gzip -dc "$dir/repeat.jsonl.gz" > /tmp/bubali-fourth.jsonl
zig build report -- /tmp/bubali-fourth.jsonl > /tmp/bubali-fourth.tsv
diff -u "$dir/repeat.tsv" /tmp/bubali-fourth.tsv
```

See the [report instructions](../../benchmarks.md#comparing-repeated-runs) for the other tables. The [compatibility results](../../validation-rc4.md) cover [Test262](test262.txt), [engine tests](engine-tests.txt), [cross-engine checks](checks.tsv), [differences by case](differences.tsv), [extended shell fixtures](extended.tsv), [WebAssembly core](wasm-core.txt) and the [WebAssembly JavaScript API](wasm-api.txt).
