# Bubali and standalone V8 on Linux, December 30, 2026

Across **15 applications**, Bubali used **1.35× the CPU time**, **2.07× the elapsed time** and **34.7% of the peak resident memory** of d8. Both engines ran the same work with their default JIT settings. The summary gives each application equal weight.

Bubali used less peak memory on **15 of 15** applications. It used less CPU on Splay and Navier–Stokes and finished sooner on Navier–Stokes. RayTrace and DeltaBlue had the largest CPU ratios.

[Download the samples](runs.zip) · [Verify or reproduce this run](#reproduction) · [Measurement protocol](../bubali-v8-20261229/method.md)

## How the workload changes the result

Each number divides Bubali by d8. A smaller ratio favors Bubali. Each row uses the geometric mean of per-program ratios of medians. The first two rows cover startup and first use. The other rows each cover all 15 programs.

| Work per fresh process | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Start a shell and print 42 | 0.219× | 0.117× | 0.260× |
| Load and use each of 10 libraries once | 0.815× | 1.097× | 0.436× |
| Validate and run one more round | 0.712× | 1.013× | 0.394× |
| **Validate and run the fixed batch** | 1.348× | 2.071× | 0.347× |
| Same fixed work on one logical CPU | 1.392× | 1.353× | 0.342× |
| Validate, warm up for one batch and time three batches | 1.841× | 2.553× | 0.281× |
| Short run with both JITs disabled | 2.830× | 2.619× | 0.449× |

The CPU column adds user and system time across all threads. Elapsed time includes startup, compilation, execution and exit. The single-CPU trial pins every thread to one logical CPU. There Bubali finished sooner on Splay and Navier–Stokes. V8 can use multiple threads for background compilation and garbage collection in the four-CPU run.

## Fixed work by application

Each cell with two numbers shows **Bubali / d8**. Times are milliseconds and peak resident memory is MiB. Each number is a median of 11 fresh processes. The CPU ratio uses unrounded measurements. The [round counts](../bubali-v8-20261227/rounds.json) were set before this comparison.

| Application | CPU ms | CPU ratio | Elapsed ms | Peak MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| RayTrace | 164.5 / 80.8 | 2.035× | 164.6 / 57.7 | 8.1 / 32.8 | 0.248× |
| DeltaBlue | 162.3 / 88.3 | 1.838× | 162.5 / 54.1 | 10.0 / 34.5 | 0.291× |
| Handlebars | 129.4 / 72.7 | 1.780× | 129.5 / 63.9 | 11.7 / 34.5 | 0.338× |
| React | 92.4 / 54.1 | 1.709× | 92.4 / 33.9 | 9.8 / 35.3 | 0.278× |
| Babel | 494.3 / 305.0 | 1.621× | 494.5 / 180.2 | 47.9 / 76.5 | 0.626× |
| Lodash | 153.9 / 96.4 | 1.597× | 154.0 / 79.1 | 11.4 / 38.4 | 0.297× |
| Acorn | 234.2 / 153.2 | 1.529× | 234.6 / 66.0 | 28.2 / 59.3 | 0.475× |
| Prettier | 316.0 / 207.9 | 1.520× | 316.2 / 112.3 | 28.5 / 57.1 | 0.499× |
| Marked | 170.6 / 113.8 | 1.499× | 170.7 / 67.3 | 12.1 / 40.1 | 0.301× |
| pako | 175.5 / 125.4 | 1.400× | 175.7 / 85.2 | 12.5 / 57.6 | 0.217× |
| TypeScript | 405.5 / 318.5 | 1.273× | 405.7 / 171.5 | 64.7 / 77.8 | 0.831× |
| Richards | 274.8 / 225.3 | 1.220× | 275.3 / 213.6 | 7.4 / 31.5 | 0.234× |
| Mustache | 61.6 / 50.6 | 1.218× | 61.7 / 42.8 | 7.9 / 31.8 | 0.248× |
| Navier–Stokes | 100.2 / 167.3 | 0.599× | 100.3 / 144.2 | 8.8 / 33.9 | 0.260× |
| Splay | 149.2 / 274.5 | 0.544× | 149.5 / 109.6 | 63.1 / 122.2 | 0.517× |

### Cost of one run of each program

For a job that runs all 15 programs once apiece, the longer programs contribute more to the total. This table adds the individual time medians and takes the largest median peak. Each process exits before the next starts.

| Build | Sum of CPU times | Sum of elapsed times | Largest median peak |
| --- | ---: | ---: | ---: |
| Bubali | 3.084 s | 3.087 s | 64.7 MiB |
| Bubali `97e4bbcfcbe4` | 3.137 s | 3.139 s | 64.9 MiB |
| V8 | 2.334 s | 1.481 s | 122.2 MiB |

Weighting also matters for the short runs. Bubali used less CPU on 10 of 15 programs with an equal-weight ratio of 0.712×. The short-run CPU medians summed to 1.016 s for Bubali and 0.917 s for d8.

## What changed in Bubali

The [JIT](../../inlining.md) reuses prototype checks across consecutive property additions and can write directly from registers. It checks for a realm switch once on entry to eligible regions. Stable constructors can allocate a record with its final layout, and a guarded array push can append up to eight values into spare capacity. The [engine](../../engine.md) also reduces bookkeeping for heap pages and starts gathering feedback in the interpreter for scripts of at least 8 KiB under the default settings. The measurements cover these changes together.

Compared with [Bubali at `97e4bbcfcbe4`](https://github.com/edsiper/bubali/commit/97e4bbcfcbe4164def7401ee2223cb7fcaa6aa4e), the fixed batch used **2.28% less CPU**, took **2.28% less elapsed time** and used **1.38% less peak resident memory**. Both executables ran in this same comparison. CPU time fell on 12 applications, elapsed time on 12 and peak memory on 13. Peak memory rose by 1.18% on Handlebars.

The largest CPU improvement was on DeltaBlue at 11.3%. Each ratio in the table divides the current median by the previous median. Values above 1 indicate a higher cost.

<details>
<summary>Per-program ratios against the previous Bubali build</summary>

| Application | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Acorn | 0.981× | 0.982× | 0.999× |
| Babel | 1.013× | 1.013× | 0.995× |
| Handlebars | 0.974× | 0.974× | 1.012× |
| Lodash | 0.953× | 0.953× | 0.996× |
| Marked | 0.993× | 0.993× | 0.991× |
| Mustache | 0.973× | 0.972× | 0.969× |
| pako | 1.008× | 1.007× | 0.988× |
| Prettier | 0.981× | 0.981× | 0.988× |
| React | 0.977× | 0.976× | 0.950× |
| TypeScript | 1.001× | 1.001× | 0.996× |
| DeltaBlue | 0.887× | 0.888× | 0.979× |
| Navier–Stokes | 0.998× | 0.996× | 0.994× |
| RayTrace | 0.938× | 0.938× | 0.971× |
| Richards | 0.995× | 0.996× | 0.967× |
| Splay | 0.995× | 0.996× | 1.000× |

</details>

## Warmed execution

A separate replay measures the CPU used during three fixed batches, after validation and one full warm-up batch. It reads each child's process CPU clock at synchronized boundaries and checks results against the original runs. This includes background compiler and collector threads. For just these batches, Bubali used **2.223×** as much CPU as d8 and took **2.905×** as long. Compared with the previous Bubali build, it used **2.93% less CPU**.

A third run uses the [adaptive harness](../../../benchmarks/measure.js) with a 250 ms warm-up and seven timed samples. Splay and Navier–Stokes have fixed iteration counts because they carry state between calls. For the other programs the amount of work can vary by engine, so we compare elapsed time per call. Bubali took **3.119×** as long per call as d8 and **0.973×** as long as the previous Bubali build.

| Application | Three batches, CPU ms (Bubali / d8) | Warmed CPU | Warmed elapsed | Adaptive time per call |
| --- | ---: | ---: | ---: | ---: |
| React | 244.8 / 52.6 | 4.656× | 4.922× | 4.780× |
| Acorn | 429.0 / 96.9 | 4.428× | 6.684× | 7.975× |
| DeltaBlue | 429.3 / 104.0 | 4.126× | 4.387× | 4.411× |
| RayTrace | 449.2 / 114.8 | 3.913× | 4.018× | 4.167× |
| Marked | 462.4 / 138.2 | 3.345× | 3.836× | 3.828× |
| Babel | 800.7 / 332.8 | 2.406× | 3.862× | 7.792× |
| Prettier | 542.3 / 229.9 | 2.359× | 4.721× | 5.459× |
| Handlebars | 337.5 / 145.9 | 2.313× | 2.450× | 2.432× |
| pako | 448.9 / 201.8 | 2.225× | 2.478× | 2.409× |
| Lodash | 422.5 / 198.2 | 2.131× | 2.374× | 2.394× |
| TypeScript | 479.9 / 233.7 | 2.054× | 5.129× | 6.583× |
| Mustache | 168.1 / 101.1 | 1.663× | 1.757× | 1.760× |
| Richards | 792.7 / 611.4 | 1.297× | 1.311× | 1.325× |
| Navier–Stokes | 280.5 / 376.2 | 0.746× | 0.748× | 0.748× |
| Splay | 331.8 / 475.5 | 0.698× | 1.716× | 1.403× |

## Repeatability

These 95% intervals resample 11 paired trials within each program 5,000 times. They describe variation on this machine for this fixed set of programs. Different inputs or hosts can change the ranking.

| Fixed work relative to | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| `97e4bbcfcbe4` | 0.973–0.980× | 0.973–0.980× | 0.979–0.992× |
| d8 | 1.339–1.356× | 2.057–2.081× | 0.342–0.349× |

## Machine and checks

- AMD Ryzen 9 9955HX, 16 cores and 32 hardware threads, 59.5 GiB of memory visible to Linux. Kernel `7.0.0-48-generic`, x86-64, `powersave` governor. CPUs 8–11 for the four-core run and CPU 10 for the single-CPU run. The AArch64 tests and diagnostic builds finished before timing began.
- Both Bubali shells used Zig 0.17.1 with `-Doptimize=fast`. The V8 executable was the standalone Linux x64 release of d8 16.2.68 with its startup files. These measurements cover the ordinary shell. Sandbox and embedding costs depend on the host.
- Each trial used a fresh process, a deterministic shuffle and matched executable copies. Linux child accounting supplied CPU time and peak RSS, including file-backed and shared pages. The separate memory check sampled anonymous, file-backed and shared memory in 135 replays without affecting the timing runs.
- All 2,703 primary process results, 315 warmed CPU replays and 135 memory replays passed the [offline verifier](../bubali-v8-20261229/verify.py). The archive includes hashes of source, inputs, benchmark driver, executable copies and raw measurements.

Measurements ran from 2026-12-30 03:42:13 to 03:55:16 UTC before the separate replays. The host activity check caused 1 group retries in the main run and 2 in the CPU replay. The archive retains every excluded attempt and the activity readings. The results use the first accepted run of each group.

### Engine verification

The same tree passed the [native and differential suites](../../testing.md).
Safe builds ran 1,214 tests on x86-64 and 1,213 on AArch64 under QEMU
10.2.1, including the tools. Both debug builds passed as well. On each
architecture all four execution modes matched d8 on 284 files, for
1,136 comparisons. The optimized release used for timing ran on x86-64.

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
archive=docs/results/bubali-v8-20261230-2/runs.zip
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
git archive 97e4bbcfcbe4164def7401ee2223cb7fcaa6aa4e | tar -x -C "$run/previous"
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
