# Bubali 0.0.1, Bump Rust and V8

[See the second comparison](comparison-rc2.md) for newer snapshots of Bubali and Bump Rust.

**Zig won the head-to-head comparison with Rust on 57 of 59 workloads. V8 led the three engines on 42 of 59**, including every warm library, Octane and WebAssembly case. Zig led 16 cases and Rust led one. Startup was measured separately. Zig launched fastest and used the least peak resident memory on 50 of the 59 workloads.

[Open the interactive chart](results/0.0.1/index.html) locally to compare per-workload median times, variation and peak RSS. The [full table](results/0.0.1/pinned.tsv) also works without JavaScript.

These measurements describe the first ready Zig release and a Rust snapshot taken at the same milestone on 20 December 2026 UTC. Both projects continued to change. For short-lived scripts and these memory-sensitive cases, Zig was the stronger of the Bubali and Bump Rust builds. For sustained work in large JS libraries, V8 was considerably faster.

## Speed by workload

For each comparison, we divided the other engine's median time by Zig's median time on each workload and took the geometric mean across the group. For results below one, the table shows the reciprocal and names the other engine. The counts show how often each engine had the lowest median among all three. The first four rows overlap. Every engine ran both projects' workloads.

| Workload group | Cases | Fastest Zig / Rust / V8 | Zig vs Rust | Zig vs V8 |
| --- | ---: | ---: | ---: | ---: |
| Zig microbenchmarks | 15 | 8 / 1 / 6 | Zig 141.36× | Zig 1.69× |
| Rust microbenchmarks | 13 | 7 / 0 / 6 | Zig 2.65× | Zig 1.81× |
| All microbenchmarks | 28 | 15 / 1 / 12 | Zig 22.30× | Zig 1.75× |
| Excluding the two sums | 26 | 13 / 1 / 12 | Zig 14.86× | Zig 1.18× |
| Warm libraries | 10 | 0 / 0 / 10 | Zig 6.30× | V8 26.56× |
| Library load and first use | 10 | 1 / 0 / 9 | Zig 4.09× | V8 1.96× |
| Octane subset | 5 | 0 / 0 / 5 | Zig 35.40× | V8 17.63× |
| WebAssembly | 6 | 0 / 0 / 6 | Zig 15.94× | V8 12.95× |

Zig's optimizer recognizes certain integer recurrences and can replace a loop with exact arithmetic. This has an outsized effect on `zig/sum` and `rust/sumSquares`. Removing them reduces Zig's advantage over V8 in the microbenchmarks from 1.75× to 1.18×. On those remaining 26 cases, each engine beat the other on 13. A single combined score would depend heavily on which kinds of programs were included.

## Selected medians

| Workload | Zig | Rust | V8 |
| --- | ---: | ---: | ---: |
| Startup and print | **2.06 ms** | 6.57 ms | 10.67 ms |
| Startup peak RSS | **3.42 MiB** | 13.39 MiB | 16.62 MiB |
| `zig/json` | 35.47 µs | **24.85 µs** | 30.27 µs |
| `rust/objects` | 2.39 µs | 1.33 µs | **1.16 µs** |
| `rust/json` | 14.61 µs | 19.76 µs | **13.92 µs** |
| `zig/sum` | **141.44 ns** | 19.62 ms | 80.76 µs |
| `rust/sumSquares` | **91.91 ns** | 12.77 µs | 12.02 µs |
| `load/mustache` | **13.25 ms** | 58.21 ms | 16.71 ms |
| `libraries/marked` | 45.16 ms | 52.36 ms | **652.92 µs** |
| `libraries/acorn` | 125.69 ms | 2.20 s | **4.08 ms** |
| `libraries/pako` | 34.58 ms | 259.49 ms | **872.29 µs** |
| `libraries/typescript` | 110.57 ms | 1.08 s | **6.77 ms** |
| `octane/richards` | 1.33 ms | 42.94 ms | **42.71 µs** |
| `wasm/recursion` | 237.56 µs | 1.19 ms | **4.86 µs** |

Rust beat Zig on the same two workloads in all seven rounds. `zig/json` repeatedly parses and edits a small object. `rust/objects` alternates between objects with different property orders. Zig beat Rust in every round on 55 cases and in six rounds on the other two. Rust's measurements and reference fixtures come from the [identified snapshot](results/0.0.1/README.md).

The peak RSS figures include code, data and the runtime. On the ten warm library workloads, Zig used about 73% of Rust's peak RSS and 45% of V8's, by geometric mean. A peak resident set is sensitive to how much of an executable and its data has been touched.

## How stable were the results?

Both complete runs passed all 1,362 process checks, including output signatures. The [first run](results/0.0.1/concurrent.tsv) overlapped a memory-intensive external test. The repeat excluded that test. The repeat resumed once at a complete group boundary after a termination signal. We verified the saved records byte for byte and matched the full schedule and all workload signatures across the two runs. The [run history](results/0.0.1/README.md#timing-runs) records the interruption and verification.

Zig beat Rust on exactly the same 57 workloads in both runs. V8 led 38 workloads in the first run and 42 in the repeat. The lead changed on `rust/denseArray`, `zig/dense-read`, `zig/i32-write` and `zig/f64-dot`. Treat close rankings cautiously. Median relative absolute deviation across the 59 workloads was 1.62% for Zig, 1.93% for Rust and 2.10% for V8. Individual workloads can vary much more.

## How much did JIT compilation help?

We reran the 28 microbenchmarks with each engine's normal JIT settings and its own interpreter mode. Each factor is the geometric mean of interpreter time divided by JIT time across that group.

| JIT vs interpreter | Zig | Rust | V8 |
| --- | ---: | ---: | ---: |
| Zig microbenchmarks | 154.87× | 2.46× | 9.78× |
| Rust microbenchmarks | 114.15× | 109.54× | 7.61× |
| All microbenchmarks | 134.42× | 14.35× | 8.70× |
| Excluding the two sums | 83.87× | 13.85× | 8.18× |
| Lower median with JIT | 28 / 28 | 26 / 28 | 28 / 28 |

A large factor can reflect a slow interpreter, a fast native path or both. For example, on `rust/objects`, Zig improved from 328.45 µs to 2.54 µs. V8 improved from 28.98 µs to 1.17 µs. V8 had the lower absolute time in both configurations. The Rust JIT was slower on `zig/properties` and `zig/recursive` in this experiment.

All [942 process checks](results/0.0.1/jit.jsonl.gz) passed, including 17 startup measurements per configuration. Use the [per-case table](results/0.0.1/jit.tsv) or select the JIT run in the [chart](results/0.0.1/index.html) to see individual workloads. The controls cover small JavaScript programs. Larger libraries and WebAssembly require separate measurements.

## Correctness and coverage

| Check | Bubali | Bump Rust | V8 d8 |
| --- | ---: | ---: | ---: |
| Test262 variants | 103,968 / 103,968 | 103,968 / 103,968 | 102,459 / 103,968 |
| V8 mjsunit, main | 630 / 634 | 632 / 634 | 633 / 634 |
| V8 mjsunit, extended | 296 / 301 | 277 / 301 | 301 / 301 |
| V8 Intl | 312 / 319 | 318 / 319 | 319 / 319 |
| Compatibility table | 1,058 / 1,058 | 1,056 / 1,058 | 1,054 / 1,058 |
| WebAssembly JavaScript API, shared subset | 1,056 / 1,057 | 1,049 / 1,057 | 1,055 / 1,057 |
| Zig project's differential scripts | 48 / 48 in each of four modes | 44 / 48 | Reference |
| Rust project's differential runs | 6 / 23 | 23 / 23 | Reference |

Bubali and Bump Rust both passed every variant in [the pinned Test262 checkout](https://github.com/tc39/test262/tree/2d7b22ad527737bf5017469aacffb5fa7ba19c60). The same 54,110 non-fixture files were selected, with no skips. The suite includes staging tests and proposals. A second d8 run, enabling eight proposal flags according to feature metadata, passed **103,432 / 103,968**. The remaining [536 differences](results/0.0.1/v8-test262.tsv) include proposal behavior and implementation choices. They do not establish that one engine implements the entire standard better. See the [external adapter limitations](testing.md#external-test262-runs).

Zig's automatic and forced optimizing modes both passed with zero interpreter entries and zero JavaScript interpreter fallbacks. The [validation report](validation.md) gives the actual native-entry, deoptimization and loop-transfer counts. The JIT uses [its own lowering and guards](engine.md#the-jit). The tests establish coverage for these revisions. Identical optimization decisions and complete V8 behavior remain unverified.

The Rust project had stronger coverage of its own shell extensions. In the frozen Zig version, output differences in stack traces, dates, number formatting and math as well as unsupported diagnostic flags cost a full test each. The [case list](results/0.0.1/differences.tsv) includes the failures. Subsequent work on the optional Zig `--d8` mode is separate from the frozen comparison.

The common WebAssembly API comparison excludes `limits.any.js` for all three engines. The Rust process running that file was killed during high host memory pressure. Across all 48 files Zig passed 1,192 / 1,200 and V8 passed 1,188 / 1,200. The full Rust total is unknown. The Intl count also includes a millisecond timing assertion that fails intermittently on all three shells.

## Method and reproducibility

* Zig 0.17.1 with `-Doptimize=fast`, Rust 1.93.1 with the project's locked release profile and thin LTO, and standalone [V8 d8](https://v8.dev/docs/d8) 16.2.68 ran on Linux x86-64 on a Ryzen 9 7940HS. These are snapshots of two independent implementations. Compiler language alone does not explain the result.
* Every process and its threads used one logical CPU. This limits parallel compilation and GC. Results on other machines or with unrestricted threads can differ. The shared host was available to other work. Neither Node.js nor a browser was included.
* The runner randomized the order of cases and engines. It compared every result to d8 and checked timed batch totals. Each non-startup case ran in seven independent processes per engine. Warm cases have seven samples per process after warmup. Load cases measure launch, initialization, first use and exit. Startup ran 41 times per engine. One operation is one invocation of the entire workload.
* Each timing is a median of process medians or a median of whole-process times for loads and startup. Group ratios use the geometric mean of per-workload ratios with equal weight per case. The [Octane subset](https://v8.dev/blog/retiring-octane) represents historical JavaScript workloads. We report latency per invocation, with no Octane score.
* [Commands and methodology](benchmarks.md), [measured inputs and run history](results/0.0.1/README.md), [raw JSON Lines](results/0.0.1/pinned.jsonl.gz), [median and variation tables](results/0.0.1/pinned.tsv) and [test summaries](results/0.0.1/test262.txt) are available for verification.
