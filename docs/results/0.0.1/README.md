# First release measurement records

These files identify the binaries and sources used for the [initial comparison](../../comparison.md). Development continued in both projects after the snapshots were taken. The numbers here belong to the frozen revisions.

## Inputs

* [Binary, data and source archive checksums](inputs.sha256) identify the exact local inputs. The two source archives are retained under `zig-out/snapshots` in the measurement workspace. That directory is ignored by Git. The Rust snapshot includes the source and fixtures used here. No Rust source or executable is part of the Zig build.
* [Zig sources](zig-source.sha256), [Zig tests](zig-fixtures.sha256), [driver and benchmark files](runner-source.sha256), [Rust sources and workload file](rust-source.sha256) and [Rust tests](rust-fixtures.sha256) have per-file SHA-256 digests relative to each project root. The tests accompanying the initial Zig CLI comprise 48 scripts. Run `sha256sum -c` from the corresponding snapshot root.
* The starting point was the creation of [FINISHED.md](../../../FINISHED.md) on 2026-12-20 at 03:22 UTC. The Rust project was being developed separately. A copy of its sources was verified against a manifest computed before copying. The Cargo build used Rust 1.93.1, its existing release profile with thin LTO and `cargo build --release --locked -p bump`. Rust ran with `--d8` for the host APIs used by its own benchmarks. Zig 0.17.1 used `zig build -Doptimize=fast` with default automatic tiering. The third executable was the official x64 release of [V8 d8 16.2.68](https://storage.googleapis.com/chromium-v8/official/canary/v8-linux64-rel-16.2.68.zip).
* Linux 7.0.0-43-generic, AMD Ryzen 9 7940HS, 8 cores, 16 hardware threads, 29.2 GiB RAM, amd-pstate-epp with the powersave governor. The timing environment used `TZ=UTC`, `LC_ALL=C` and `taskset -c 2` for all shells including helper threads. The SMT sibling is logical CPU 10. The machine was shared. No governor, power, turbo, swap or OS cache settings were changed. Other work elsewhere on the host can affect these numbers.

## Timing runs

Use [the benchmark instructions](../../benchmarks.md) and the [pinned fixture manifest](../../../tools/benchmarks.txt). Each full run scheduled 41 startup measurements and seven fresh processes per engine per non-startup workload, each with seven timed samples for warm workloads. The target warmup was 250 ms and the sample target 100 ms. The seed was 4367. Each group of three process results is written in execution order after checks against d8.

* [First run](concurrent.tsv) and [raw records](concurrent.jsonl.gz) ran from 03:31:29 to 04:15:41 UTC. A concurrent Rust WebAssembly API limit test ended with SIGKILL during a period of high memory pressure. The system OOM counter increased. One d8 process for `zig/f64-dot` took over 36 seconds of wall time for under 3 seconds of CPU. This run is included for sensitivity analysis.
* [Repeat](pinned.tsv) and [raw records](pinned.jsonl.gz) ran from 04:15:54 to 04:57:55 UTC. There was no concurrent WebAssembly limit test. The runner was terminated after 768 recorded processes, between the fourth-round `rust/typedArray` group and the next recorded group. At 04:39:15 UTC the continuation driver replayed the shuffles and verified each prior engine, position, trial, name, planned count, sample and reference signature before resuming with `libraries/marked`. It did not time those 768 results again. The first 768 JSON lines retained SHA-256 `5615ec56194a945a59c5b3ccff59e812a9db36cce5e666fe9083b73b83bcd45d`. The checksums for both runner executables are in the input list. The engines and workload sources stayed fixed. Only complete groups enter the file.
* [JIT controls](jit.tsv) and [raw records](jit.jsonl.gz) ran from 04:58:03 to 05:06:12 UTC with the same three binaries and CPU affinity. The third driver (`bubali-compare-controls`) also ran each engine with JIT compilation disabled. The Zig shell used `--jit=off`, Rust used `--no-jit` and V8 used `--jitless`. Run the microbenchmarks without the optional library, Octane, load and WebAssembly groups. Use `--interpreter --rust-interpreter --v8-jitless --trials=5 --samples=5 --warmup=150 --ms=60 --startup=17 --seed=5021 --timeout=180` after the three executable and workload paths. The run recorded 4,200 samples plus startup across 942 processes.

Regenerate a report from the repository root with these commands.

```sh
dir=docs/results/0.0.1
gzip -dc "$dir/pinned.jsonl.gz" > /tmp/bubali-run.jsonl
zig build report -- /tmp/bubali-run.jsonl > /tmp/bubali-run.tsv
diff -u "$dir/pinned.tsv" /tmp/bubali-run.tsv
```

## Correctness

[Runner summaries](test262.txt) cover the exact same [Test262 revision](https://github.com/tc39/test262/tree/2d7b22ad527737bf5017469aacffb5fa7ba19c60). The sorted verbose lines beginning with `RUN ` had SHA-256 `e469b508cec7bbeda13d2d5ee86646ba142310e1bb5d6ce32969929c32c90420` in every run. Each line includes the path and variant. [V8 differences](v8-test262.tsv) list the variants where at least one d8 configuration differed, with the failure phase in each run. The proposal run enabled specific flags according to each file's feature metadata. Async failures are included in the runtime total.

[Other suite counts](checks.tsv) and [differences by case](differences.tsv) record the pinned mjsunit selection (`mjs`), extended selection (`more`), V8 Intl tests (`intl`), compatibility table (`compat`), Zig project's differential checks (`diff`), Rust project's differential checks (`rustfix`) and the common WebAssembly JS API subset (`wapi`). For the differential tests d8 supplies reference output. The four Zig modes each ran the 48 local scripts. The comparison against Rust ran them once in Rust's default JIT mode. The Rust fixtures count 19 scripts with the date script repeated in five time zones. The first Zig CLI lacked several of the optional developer-shell modes exercised by these tests. A failure to support a mode is counted.

The common WebAssembly API subset covers all 47 files for which each process completed. The separate `limits.any.js` file contributed 136/143 for Zig and 133/143 for V8. Rust did not finish that file, so its assertions are unmeasured. A second Rust run excluding only that file completed with zero harness errors. See [validation](../../validation.md) and [test procedures and adapter differences](../../testing.md).
