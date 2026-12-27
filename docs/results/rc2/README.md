# Second comparison records

These are frozen development snapshots from 20 December 2026 UTC. Both projects use the same version labels as in the [first comparison](../../comparison.md). Use the checksums to identify what ran.

* The [input checksums](inputs.sha256) cover the engines, measurement and validation tools, supporting V8 files, Rust workload file and source archives. The local archives are `zig-out/snapshots/bubali-39.tar.gz` and `zig-out/snapshots/bump-rust-rc2.tar.gz`.
* The Zig executable was built with Zig 0.17.1 and `-Doptimize=fast`. See the [engine](zig-source.sha256), [tests](zig-fixtures.sha256), [benchmark and validation drivers](runner-source.sha256) and [report tools](report-source.sha256). Later development in this working tree is separate.
* Bump Rust came from a copy of the adjacent `bubali` project taken at 07:45 UTC, built with Rust 1.93.1 and `cargo build --release --locked -p bump`. See the [Rust sources](rust-source.sha256) and [fixtures](rust-fixtures.sha256). The other project was still under development. Its workload definitions have the same digest as in the first comparison.
* The V8 engine is the same standalone Linux x86-64 d8 16.2.68 used in the first comparison. All three engines ran on the same Ryzen 9 7940HS system with 8 cores, 16 hardware threads and 29.2 GiB RAM. The host was shared. The environment used `TZ=UTC` and `LC_ALL=C`.

## Timing

The [commands and workload definitions](../../benchmarks.md) cover the three-engine comparison. Each full run contains 41 startup processes and seven fresh processes for each of the 59 other workloads per engine. Each timed batch workload uses 250 ms of warmup and seven samples targeting at least 100 ms each. The seed was 4367. The library load measurements include startup and one call. They have no warmup.

* [First single-CPU run](pinned.tsv) and [raw records](pinned.jsonl.gz) ran from 08:48:47 to 09:20:45 UTC on logical CPU 2. All 1,362 launches passed. Other activity on the host affected timing, especially startup.
* [Single-CPU repeat](repeat.tsv) and [raw records](repeat.jsonl.gz) ran from 09:33:46 to 10:02:17 UTC on logical CPU 2. All 1,362 launches passed. This is the primary run in the report and chart. It repeated the process order and signatures of the first run with lower overall variation.
* [Unrestricted run](all.tsv) and [raw records](all.jsonl.gz) ran from 11:07:45 to 11:35:51 UTC on logical CPUs 0–15. All 1,362 launches passed in the same order with the same signatures as both single-CPU runs. The typical timing MAD across workloads was 1.98% for Zig, 1.95% for Rust and 2.31% for V8.
* [JIT controls](jit.tsv) and [raw records](jit.jsonl.gz) ran from 09:25:24 to 09:33:04 UTC on logical CPU 2. They used five processes per case, five samples per process, at least 150 ms of warmup, a 60 ms sample target, 17 startups and seed 5021. The six configurations were the three normal engines, each Bubali interpreter and V8 with `--jitless`. All 942 launches passed.

For each run, separate checks verified the order of launches, expected process and sample counts, workload signatures, medians, median absolute deviations, RSS, CPU times and matched comparisons. The trial order and signatures were also compared to the equivalent first-release run.

Regenerate a TSV from the saved inputs with the recorded report tool.

```sh
dir=docs/results/rc2
gzip -dc "$dir/pinned.jsonl.gz" > /tmp/bubali-second.jsonl
zig build report -- /tmp/bubali-second.jsonl > /tmp/bubali-second.tsv
diff -u "$dir/pinned.tsv" /tmp/bubali-second.tsv
```

## Compatibility

The [validation report](../../validation-rc2.md) describes the case selection, modes, exclusions and all observed differences. Supporting records include [offline tests](engine-tests.txt), [Test262](test262.txt), [suite totals](checks.tsv), [additional optimizer checks](optimizer.tsv), [differences](differences.tsv) and the [full Zig WebAssembly JS API run](wasm-api.txt).

The [stricter assertion checks](recheck.tsv) reran the seven earlier V8 suites and added a [module manifest](../../../tests/mjsunit-modules-16.2.68.txt). The [runner and manifest hashes](recheck.sha256) identify this run. The [module differences](modules.tsv) include a printed asynchronous exception in a d8 process that returned zero.

The V8 Intl timing test varied across processes. The [repeat](intl-repeat.tsv) uses the original file. The [supplemental probe](intl-timing.js) and [batch timings](intl-timing.tsv) measure the operations separately with a higher-resolution timer.
