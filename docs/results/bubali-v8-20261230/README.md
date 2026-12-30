# Bubali and standalone V8 on Linux, December 30, 2026

Across **15 applications**, Bubali used **1.38× the CPU time**, **2.13× the elapsed time** and **35.0% of the peak resident memory** of d8. Both engines ran the same work with their default JIT settings. The summary gives each application equal weight.

Bubali used less peak memory on **15 of 15** applications. It used less CPU on Splay and Navier–Stokes and finished sooner on Navier–Stokes. RayTrace and DeltaBlue had the largest CPU ratios.

[Download the samples](runs.zip) · [Verify or reproduce this run](#reproduction) · [Measurement protocol](../bubali-v8-20261229/method.md)

## How the workload changes the result

Each number divides Bubali by d8. A smaller ratio favors Bubali. Each row uses the geometric mean of per-program ratios of medians. The first two rows cover startup and first use. The other rows each cover all 15 programs.

| Work per fresh process | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Start a shell and print 42 | 0.225× | 0.127× | 0.259× |
| Load and use each of 10 libraries once | 0.820× | 1.107× | 0.441× |
| Validate and run one more round | 0.726× | 1.036× | 0.399× |
| **Validate and run the fixed batch** | 1.378× | 2.134× | 0.350× |
| Same fixed work on one logical CPU | 1.430× | 1.389× | 0.345× |
| Validate, warm up for one batch and time three batches | 1.874× | 2.606× | 0.285× |
| Short run with both JITs disabled | 2.933× | 2.696× | 0.452× |

The CPU column adds user and system time across all threads. Elapsed time includes startup, compilation, execution and exit. The single-CPU trial pins every thread to one logical CPU. There Bubali finished sooner on Splay and Navier–Stokes. V8 can use multiple threads for background compilation and garbage collection in the four-CPU run.

## Fixed work by application

Each cell with two numbers shows **Bubali / d8**. Times are milliseconds and peak resident memory is MiB. Each number is a median of 11 fresh processes. The CPU ratio uses unrounded measurements. The [round counts](../bubali-v8-20261227/rounds.json) were set before this comparison.

| Application | CPU ms | CPU ratio | Elapsed ms | Peak MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| RayTrace | 176.6 / 80.7 | 2.190× | 176.9 / 56.3 | 8.6 / 32.7 | 0.262× |
| DeltaBlue | 181.9 / 87.4 | 2.080× | 182.0 / 53.3 | 10.1 / 34.5 | 0.293× |
| Handlebars | 130.7 / 72.1 | 1.813× | 130.8 / 63.4 | 11.4 / 34.5 | 0.331× |
| React | 92.8 / 52.7 | 1.762× | 92.9 / 32.3 | 10.5 / 35.6 | 0.295× |
| Lodash | 161.7 / 95.3 | 1.697× | 161.8 / 79.1 | 11.5 / 38.4 | 0.299× |
| Babel | 479.1 / 303.1 | 1.580× | 479.3 / 176.6 | 47.9 / 76.5 | 0.626× |
| Acorn | 235.8 / 152.1 | 1.550× | 236.0 / 65.2 | 28.1 / 59.8 | 0.471× |
| Prettier | 319.0 / 207.5 | 1.538× | 319.4 / 110.0 | 28.8 / 56.8 | 0.507× |
| Marked | 170.0 / 112.7 | 1.508× | 170.1 / 65.7 | 12.1 / 40.1 | 0.303× |
| pako | 173.4 / 124.1 | 1.397× | 173.6 / 84.2 | 12.6 / 57.6 | 0.219× |
| Mustache | 63.1 / 49.6 | 1.273× | 63.3 / 42.9 | 8.1 / 33.1 | 0.245× |
| TypeScript | 398.6 / 315.5 | 1.263× | 398.9 / 168.9 | 65.0 / 77.5 | 0.839× |
| Richards | 275.4 / 226.1 | 1.218× | 275.6 / 212.7 | 7.6 / 31.5 | 0.242× |
| Navier–Stokes | 99.9 / 167.5 | 0.596× | 99.9 / 143.9 | 8.9 / 34.2 | 0.259× |
| Splay | 145.3 / 272.0 | 0.534× | 145.4 / 104.1 | 63.1 / 122.0 | 0.517× |

### Cost of one run of each program

For a job that runs all 15 programs once apiece, the longer programs contribute more to the total. This table adds the individual time medians and takes the largest median peak. Each process exits before the next starts.

| Build | Sum of CPU times | Sum of elapsed times | Largest median peak |
| --- | ---: | ---: | ---: |
| Bubali | 3.103 s | 3.106 s | 65.0 MiB |
| Bubali `e51f553aac42` | 3.215 s | 3.220 s | 66.2 MiB |
| V8 | 2.318 s | 1.459 s | 122.0 MiB |

Weighting also matters for the short runs. Bubali used less CPU on 10 of 15 programs with an equal-weight ratio of 0.726×. The short-run CPU medians summed to 1.020 s for Bubali and 0.916 s for d8.

## What changed in Bubali

The [JIT](../../inlining.md) combines the object check and address extraction on x86-64 and reuses validated prototype links during construction. The [engine](../../engine.md) also specializes key enumeration, reuses call setup for array comparators and gives short-lived objects more time to die before promotion. The measurements cover these changes together.

Compared with [Bubali at `e51f553aac42`](https://github.com/edsiper/bubali/commit/e51f553aac42d655268794b1c7d528f2a46feffd), the fixed batch used **3.55% less CPU**, took **3.59% less elapsed time** and used **1.75% less peak resident memory**. Both executables ran in this same comparison. CPU time fell on 15 applications, elapsed time on 15 and peak memory on 13. Peak memory rose by 1.17% on Lodash and 0.44% on Splay.

The largest CPU improvement was on DeltaBlue at 13.0%. Each ratio in the table divides the current median by the previous median. Values above 1 indicate a higher cost.

<details>
<summary>Per-program ratios against the previous Bubali build</summary>

| Application | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Acorn | 0.975× | 0.975× | 0.989× |
| Babel | 0.974× | 0.972× | 0.996× |
| Handlebars | 0.983× | 0.981× | 0.999× |
| Lodash | 0.926× | 0.925× | 1.012× |
| Marked | 0.986× | 0.986× | 0.979× |
| Mustache | 0.987× | 0.989× | 0.973× |
| pako | 0.991× | 0.990× | 0.979× |
| Prettier | 0.972× | 0.971× | 0.972× |
| React | 0.949× | 0.946× | 0.955× |
| TypeScript | 0.986× | 0.987× | 0.982× |
| DeltaBlue | 0.870× | 0.870× | 0.956× |
| Navier–Stokes | 0.996× | 0.996× | 0.976× |
| RayTrace | 0.922× | 0.923× | 0.997× |
| Richards | 0.965× | 0.965× | 0.972× |
| Splay | 0.996× | 0.996× | 1.004× |

</details>

## Warmed execution

A separate replay measures the CPU used during three fixed batches, after validation and one full warm-up batch. It reads each child's process CPU clock at synchronized boundaries and checks results against the original runs. This includes background compiler and collector threads. For just these batches, Bubali used **2.283×** as much CPU as d8 and took **2.984×** as long. Compared with the previous Bubali build, it used **4.49% less CPU**.

A third run uses the [adaptive harness](../../../benchmarks/measure.js) with a 250 ms warm-up and seven timed samples. Splay and Navier–Stokes have fixed iteration counts because they carry state between calls. For the other programs the amount of work can vary by engine, so we compare elapsed time per call. Bubali took **3.196×** as long per call as d8 and **0.956×** as long as the previous Bubali build.

| Application | Three batches, CPU ms (Bubali / d8) | Warmed CPU | Warmed elapsed | Adaptive time per call |
| --- | ---: | ---: | ---: | ---: |
| React | 252.9 / 53.0 | 4.776× | 5.131× | 5.066× |
| DeltaBlue | 492.9 / 105.1 | 4.691× | 5.004× | 5.079× |
| Acorn | 421.9 / 94.5 | 4.467× | 6.622× | 7.904× |
| RayTrace | 497.5 / 115.9 | 4.294× | 4.415× | 4.582× |
| Marked | 461.8 / 137.5 | 3.358× | 3.827× | 3.805× |
| Prettier | 557.8 / 227.2 | 2.455× | 4.906× | 5.545× |
| Babel | 789.7 / 326.5 | 2.419× | 3.807× | 7.947× |
| Handlebars | 339.2 / 148.7 | 2.282× | 2.414× | 2.488× |
| Lodash | 448.6 / 197.6 | 2.270× | 2.520× | 2.544× |
| pako | 445.0 / 200.0 | 2.225× | 2.480× | 2.434× |
| TypeScript | 478.1 / 231.9 | 2.061× | 5.188× | 6.452× |
| Mustache | 173.4 / 102.4 | 1.693× | 1.810× | 1.828× |
| Richards | 803.7 / 614.1 | 1.309× | 1.322× | 1.327× |
| Navier–Stokes | 282.5 / 377.6 | 0.748× | 0.749× | 0.749× |
| Splay | 330.8 / 468.4 | 0.706× | 1.761× | 1.311× |

## Repeatability

These 95% intervals resample 11 paired trials within each program 5,000 times. They describe variation on this machine for this fixed set of programs. Different inputs or hosts can change the ranking.

| Fixed work relative to | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| `e51f553aac42` | 0.962–0.967× | 0.962–0.967× | 0.977–0.988× |
| d8 | 1.371–1.385× | 2.123–2.143× | 0.349–0.352× |

## Machine and checks

- AMD Ryzen 9 9955HX, 16 cores and 32 hardware threads, 59.5 GiB of memory visible to Linux. Kernel `7.0.0-48-generic`, x86-64, `powersave` governor. CPUs 8–11 for the four-core run and CPU 10 for the single-CPU run. The AArch64 tests and diagnostic builds finished before timing began.
- Both Bubali shells used Zig 0.17.1 with `-Doptimize=fast`. The V8 executable was the standalone Linux x64 release of d8 16.2.68 with its startup files. These measurements cover the ordinary shell. Sandbox and embedding costs depend on the host.
- Each trial used a fresh process, a deterministic shuffle and matched executable copies. Linux child accounting supplied CPU time and peak RSS, including file-backed and shared pages. The separate memory check sampled anonymous, file-backed and shared memory in 135 replays without affecting the timing runs.
- All 2,703 primary process results, 315 warmed CPU replays and 135 memory replays passed the [offline verifier](../bubali-v8-20261229/verify.py). The archive includes hashes of source, inputs, benchmark driver, executable copies and raw measurements.

Measurements ran from 2026-12-30 01:15:02 to 01:27:10 UTC before the separate replays. Every group passed the host activity check on the first attempt. The archive includes the activity readings.

### Engine verification

The same tree passed the [native and differential suites](../../testing.md).
Safe builds ran 1,213 tests on x86-64 and 1,212 on AArch64 under QEMU
10.2.1, including the tools. Both debug builds passed as well. On each
architecture all four execution modes matched d8 on 283 files, for
1,132 comparisons. The optimized release used for timing ran on x86-64.

Test262 at `2d7b22ad527737bf5017469aacffb5fa7ba19c60` ran in ten shards.
The runner used a read-only copy of tzdata 2026f with the legacy
`CST6CDT` alias for `America/Chicago`. Each mode passed all 103,968 variants
across 54,110 files with no skips. Neither mode reported a fallback.
The forced run required native execution and recorded no interpreter entries.
The following commands run the same variants without splitting them into shards.

```sh
zig build test262-runner -Doptimize=safe
zig-out/bin/bubali-test262 /path/to/test262 --jit=auto --fuel=0
zig-out/bin/bubali-test262 /path/to/test262 --jit=optimized --require-native --fuel=0
```

## Reproduction

This run uses the [same driver and method](../bubali-v8-20261229/method.md) as the December 29 comparison. Use the source revision that contains this report to verify its source hashes. From the repository root, the offline checks need only Python 3.10 or newer.

```sh
study=docs/results/bubali-v8-20261229
archive=docs/results/bubali-v8-20261230/runs.zip
python3 -B "$study/verify.py" "$archive" --check-source --intervals
python3 -B "$study/verify.py" "$archive" --details fixed
python3 -B "$study/verify.py" "$archive" --details batch-cpu
```

For a new run, keep `icudtl.dat` and `snapshot_blob.bin` beside d8. The commands download the [pinned inputs](../../../tools/benchmarks.txt) and build both revisions with the same Zig compiler. The CPU arguments match the host used for this report.

```bash
set -eu
export LC_ALL=C TZ=UTC
study=docs/results/bubali-v8-20261229
d8=/absolute/path/to/d8
mkdir -p zig-out
run=$(mktemp -d "$PWD/zig-out/comparison.XXXXXXXX")
mkdir "$run/previous"
git archive e51f553aac42d655268794b1c7d528f2a46feffd | tar -x -C "$run/previous"
(cd "$run/previous" && zig build -Doptimize=fast --prefix "$run/stock" install)
zig build -Doptimize=fast --prefix "$run/build" install benchmark-runner
zig build benchmark-data -- "$run/data"
python3 -B "$study/compare.py" \
  --driver "$run/build/bin/bubali-compare" --current "$run/build/bin/bubali" \
  --stock "$run/stock/bin/bubali" --d8 "$d8" --data "$run/data" \
  --quiet-host --cpus 8-11 --single 10 --out "$run/results"
python3 -B "$study/batch_cpu.py" "$run/results" --data "$run/data"
python3 -B "$study/residency.py" "$run/results" --data "$run/data"
python3 -B "$study/verify.py" "$run/results" --check-source --intervals
```
