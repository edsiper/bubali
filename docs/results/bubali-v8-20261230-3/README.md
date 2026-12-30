# Bubali and standalone V8 on Linux, December 30, 2026

Across **15 applications**, Bubali used **1.30× the CPU time**, **2.00× the elapsed time** and **33.8% of the peak resident memory** of d8. Both engines ran the same work with their default JIT settings. The summary gives each application equal weight.

Bubali used less peak memory on **15 of 15** applications. It used less CPU on Splay and Navier–Stokes and finished sooner on Navier–Stokes. RayTrace and DeltaBlue had the largest CPU ratios.

[Download the samples](runs.zip) · [Verify or reproduce this run](#reproduction) · [Measurement protocol](../bubali-v8-20261229/method.md)

## How the workload changes the result

Each number divides Bubali by d8. A smaller ratio favors Bubali. Each row uses the geometric mean of per-program ratios of medians. The first two rows cover startup and first use. The other rows each cover all 15 programs.

| Work per fresh process | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Start a shell and print 42 | 0.227× | 0.121× | 0.273× |
| Load and use each of 10 libraries once | 0.796× | 1.069× | 0.433× |
| Validate and run one more round | 0.712× | 1.008× | 0.388× |
| **Validate and run the fixed batch** | 1.300× | 2.005× | 0.338× |
| Same fixed work on one logical CPU | 1.350× | 1.311× | 0.334× |
| Validate, warm up for one batch and time three batches | 1.774× | 2.465× | 0.277× |
| Short run with both JITs disabled | 2.831× | 2.620× | 0.456× |

The CPU column adds user and system time across all threads. Elapsed time includes startup, compilation, execution and exit. The single-CPU trial pins every thread to one logical CPU. There Bubali finished sooner on Splay and Navier–Stokes. V8 can use multiple threads for background compilation and garbage collection in the four-CPU run.

## Fixed work by application

Each cell with two numbers shows **Bubali / d8**. Times are milliseconds and peak resident memory is MiB. Each number is a median of 11 fresh processes. The CPU ratio uses unrounded measurements. The [round counts](../bubali-v8-20261227/rounds.json) were set before this comparison.

| Application | CPU ms | CPU ratio | Elapsed ms | Peak MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| RayTrace | 160.6 / 82.3 | 1.951× | 160.7 / 57.8 | 8.1 / 32.9 | 0.246× |
| DeltaBlue | 159.4 / 88.9 | 1.793× | 159.5 / 53.4 | 9.4 / 34.7 | 0.273× |
| React | 89.3 / 53.4 | 1.672× | 89.4 / 33.1 | 9.7 / 35.3 | 0.274× |
| Handlebars | 117.6 / 73.6 | 1.598× | 117.7 / 64.1 | 11.3 / 34.6 | 0.327× |
| Babel | 472.8 / 301.3 | 1.569× | 473.0 / 176.7 | 47.3 / 75.6 | 0.625× |
| Acorn | 235.0 / 154.8 | 1.519× | 235.2 / 66.7 | 27.8 / 59.4 | 0.468× |
| Prettier | 312.4 / 206.4 | 1.513× | 313.0 / 109.5 | 28.2 / 56.5 | 0.500× |
| Marked | 168.3 / 113.5 | 1.483× | 168.6 / 66.9 | 12.5 / 39.8 | 0.313× |
| Lodash | 135.9 / 96.4 | 1.410× | 136.1 / 79.1 | 11.3 / 38.6 | 0.293× |
| pako | 175.3 / 124.7 | 1.406× | 175.5 / 85.0 | 12.2 / 57.7 | 0.212× |
| TypeScript | 395.9 / 315.9 | 1.253× | 396.0 / 169.7 | 64.0 / 77.5 | 0.826× |
| Richards | 274.9 / 227.2 | 1.210× | 275.1 / 213.8 | 7.1 / 31.4 | 0.225× |
| Mustache | 55.6 / 51.7 | 1.077× | 55.7 / 44.3 | 8.3 / 33.3 | 0.250× |
| Navier–Stokes | 100.2 / 168.7 | 0.594× | 100.2 / 145.1 | 8.8 / 34.2 | 0.258× |
| Splay | 147.8 / 278.6 | 0.531× | 148.2 / 113.3 | 62.8 / 146.9 | 0.428× |

### Cost of one run of each program

For a job that runs all 15 programs once apiece, the longer programs contribute more to the total. This table adds the individual time medians and takes the largest median peak. Each process exits before the next starts.

| Build | Sum of CPU times | Sum of elapsed times | Largest median peak |
| --- | ---: | ---: | ---: |
| Bubali | 3.001 s | 3.004 s | 64.0 MiB |
| Bubali `e7a207911266` | 3.060 s | 3.064 s | 64.8 MiB |
| V8 | 2.337 s | 1.478 s | 146.9 MiB |

The sum of CPU medians was 1.93% lower than in the previous Bubali build. The largest median peak was 1.28% lower.

Weighting also matters for the short runs. Bubali used less CPU on 10 of 15 programs with an equal-weight ratio of 0.712×. The short-run CPU medians summed to 1.017 s for Bubali and 0.919 s for d8.

## What changed in Bubali

The [JIT](../../inlining.md) can reuse one comparison frame during a sort, read the current closure’s key at a call site with several targets and inline updates to an existing group. Short chains of string additions can reuse a private buffer. A multiply-and-add loop over bytes can run several iterations at a time using SIMD. The [engine](../../engine.md) keeps less compiler scratch space between functions and handles tail calls on the first entry into a deferred strict function. Deferred functions use smaller capture records and resolve each free name once. Stable named property reads can check the holder’s revision directly. Each native backend moves instruction buffer growth into a separate routine to reduce code size. The measurements cover the changes together.

Compared with [Bubali at `e7a207911266`](https://github.com/edsiper/bubali/commit/e7a2079112660c0cc792640626f941b23be7f50e), the fixed batch used **2.77% less CPU**, took **2.79% less elapsed time** and used **1.57% less peak resident memory**. Both executables ran in this same comparison. CPU time fell on 12 applications, elapsed time on 13 and peak memory on 13. Peak memory rose by 2.97% on Marked and 2.45% on Mustache.

The largest CPU improvement was on Lodash at 12.0%. Each ratio in the table divides the current median by the previous median. Values above 1 indicate a higher cost.

<details>
<summary>Per-program ratios against the previous Bubali build</summary>

| Application | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Acorn | 0.996× | 0.996× | 0.986× |
| Babel | 0.983× | 0.982× | 0.980× |
| Handlebars | 0.911× | 0.911× | 0.963× |
| Lodash | 0.880× | 0.880× | 0.971× |
| Marked | 0.988× | 0.989× | 1.030× |
| Mustache | 0.912× | 0.911× | 1.025× |
| pako | 1.004× | 1.004× | 0.975× |
| Prettier | 0.997× | 0.999× | 0.990× |
| React | 0.969× | 0.970× | 0.996× |
| TypeScript | 0.991× | 0.989× | 0.987× |
| DeltaBlue | 0.987× | 0.987× | 0.945× |
| Navier–Stokes | 1.001× | 1.000× | 0.994× |
| RayTrace | 0.981× | 0.981× | 0.970× |
| Richards | 1.001× | 1.001× | 0.959× |
| Splay | 0.995× | 0.996× | 0.995× |

</details>

## Warmed execution

A separate replay measures the CPU used during three fixed batches, after validation and one full warm-up batch. It reads each child's process CPU clock at synchronized boundaries and checks results against the original runs. This includes background compiler and collector threads. For just these batches, Bubali used **2.202×** as much CPU as d8 and took **2.870×** as long. Compared with the previous Bubali build, it used **2.55% less CPU**.

A third run uses the [adaptive harness](../../../benchmarks/measure.js) with a 250 ms warm-up and seven timed samples. Splay and Navier–Stokes have fixed iteration counts because they carry state between calls. For the other programs the amount of work can vary by engine, so we compare elapsed time per call. Bubali took **3.034×** as long per call as d8 and **0.970×** as long as the previous Bubali build.

| Application | Three batches, CPU ms (Bubali / d8) | Warmed CPU | Warmed elapsed | Adaptive time per call |
| --- | ---: | ---: | ---: | ---: |
| React | 240.2 / 50.4 | 4.768× | 5.035× | 4.619× |
| Acorn | 435.0 / 94.5 | 4.603× | 6.818× | 7.875× |
| DeltaBlue | 426.5 / 105.1 | 4.059× | 4.312× | 4.380× |
| RayTrace | 447.2 / 114.7 | 3.900× | 4.001× | 4.119× |
| Marked | 455.4 / 137.5 | 3.312× | 3.726× | 3.744× |
| Babel | 820.6 / 331.9 | 2.472× | 3.956× | 7.813× |
| Prettier | 554.5 / 229.7 | 2.413× | 4.736× | 5.432× |
| pako | 450.0 / 200.6 | 2.243× | 2.503× | 2.448× |
| TypeScript | 513.2 / 236.6 | 2.169× | 5.392× | 6.382× |
| Handlebars | 306.9 / 147.6 | 2.079× | 2.189× | 2.188× |
| Lodash | 372.1 / 199.1 | 1.869× | 2.069× | 2.107× |
| Mustache | 155.4 / 102.7 | 1.513× | 1.604× | 1.598× |
| Richards | 793.7 / 605.8 | 1.310× | 1.326× | 1.314× |
| Navier–Stokes | 281.0 / 376.5 | 0.746× | 0.748× | 0.748× |
| Splay | 349.8 / 483.3 | 0.724× | 1.833× | 1.439× |

## Full string checks

The [library harness](../../../benchmarks/libraries.js) uses a multiply-and-add loop to checksum strings. That loop can benefit directly from the new SIMD code. The main results above keep the harness unchanged.

A [second replay](output_cpu.py) checks whether the improvement carries over when that checksum runs outside the timed batches. Babel, Handlebars, Lodash, Marked, Mustache, Prettier, React and TypeScript keep one reference string per input. Each timed call compares its entire output with that reference and adds its length to the batch total. After timing stops, the harness computes the original checksum from the last output for each input. The other seven workloads run unchanged. This still times the equality checks, and keeping the reference strings can affect memory use.

All 315 replays matched the original signatures and call counts. A separate untimed pass compared the complete strings across the three shells for all 16 inputs. The archive includes a digest of each output's UTF-16 code units.

Across the 15 programs, Bubali used **2.263×** as much CPU as d8 and took **2.961×** as long. Compared with the previous Bubali build, it used **1.83% less CPU** and took **1.83% less elapsed time**.

| Application | Three batches, CPU ms (Bubali / d8) | CPU vs d8 | Elapsed vs d8 | CPU vs previous Bubali |
| --- | ---: | ---: | ---: | ---: |
| React | 236.0 / 41.2 | 5.733× | 6.067× | 0.995× |
| Acorn | 424.9 / 96.9 | 4.386× | 6.655× | 1.010× |
| DeltaBlue | 422.3 / 104.9 | 4.024× | 4.275× | 0.985× |
| RayTrace | 450.1 / 115.0 | 3.913× | 4.013× | 0.989× |
| Marked | 455.2 / 137.0 | 3.323× | 3.846× | 0.991× |
| Babel | 830.9 / 327.4 | 2.538× | 4.042× | 0.992× |
| Handlebars | 300.9 / 120.8 | 2.491× | 2.687× | 0.935× |
| Prettier | 547.8 / 228.5 | 2.397× | 4.708× | 0.992× |
| pako | 450.4 / 202.0 | 2.229× | 2.495× | 1.013× |
| TypeScript | 488.5 / 232.9 | 2.097× | 5.175× | 0.996× |
| Lodash | 368.8 / 195.7 | 1.884× | 2.091× | 0.875× |
| Mustache | 152.7 / 87.6 | 1.742× | 1.868× | 0.958× |
| Richards | 794.3 / 607.7 | 1.307× | 1.318× | 0.999× |
| Navier–Stokes | 280.8 / 375.8 | 0.747× | 0.749× | 1.002× |
| Splay | 340.2 / 485.4 | 0.701× | 1.740× | 1.003× |

## Repeatability

These 95% intervals resample 11 paired trials within each program 5,000 times. They describe variation on this machine for this fixed set of programs. Different inputs or hosts can change the ranking.

| Fixed work relative to | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| `e7a207911266` | 0.969–0.975× | 0.969–0.975× | 0.979–0.990× |
| d8 | 1.295–1.310× | 1.990–2.023× | 0.336–0.344× |

## Machine and checks

- AMD Ryzen 9 9955HX, 16 cores and 32 hardware threads, 59.5 GiB of memory visible to Linux. Kernel `7.0.0-48-generic`, x86-64, `powersave` governor. CPUs 8–11 for the four-core run and CPU 10 for the single-CPU run. The AArch64 tests and diagnostic builds finished before timing began.
- Both Bubali shells used Zig 0.17.1 with `-Doptimize=fast`. The V8 executable was the standalone Linux x64 release of d8 16.2.68 with its startup files. These measurements cover the ordinary shell. Sandbox and embedding costs depend on the host.
- Each trial used a fresh process, a deterministic shuffle and matched executable copies. Linux child accounting supplied CPU time and peak RSS, including file-backed and shared pages. The separate memory check sampled anonymous, file-backed and shared memory in 135 replays without affecting the timing runs.
- All 2,703 primary process results, 315 warmed CPU replays and 135 memory replays passed the [offline verifier](../bubali-v8-20261229/verify.py). The archive includes hashes of source, inputs, benchmark driver, executable copies and raw measurements.

Measurements ran from 2026-12-30 07:43:12 to 08:03:53 UTC before the separate replays. The host activity check recorded 4 retries in the main run, 1 in the CPU replay and 1 in the full string replay. The archive retains every excluded attempt and the activity readings. The results use the first accepted run of each group.

### Engine verification

The same tree passed the [native and differential suites](../../testing.md).
Safe builds ran 1,219 tests on x86-64 and 1,218 on AArch64 under QEMU
10.2.1, including the tools. Debug builds passed 1,190 and 1,189 tests,
respectively. The sandbox fuzzer ran 6,077 inputs with no findings. On each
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
archive=docs/results/bubali-v8-20261230-3/runs.zip
python3 -B "$study/verify.py" "$archive" --check-source --intervals
python3 -B "$study/verify.py" "$archive" --details fixed
python3 -B "$study/verify.py" "$archive" --details batch-cpu
python3 -B docs/results/bubali-v8-20261230-3/output_cpu.py "$archive" --check-source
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
git archive e7a2079112660c0cc792640626f941b23be7f50e | tar -x -C "$run/previous"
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
python3 -B "docs/results/bubali-v8-20261230-3/output_cpu.py" "$run/results" --data "$run/data" --check-source
```
