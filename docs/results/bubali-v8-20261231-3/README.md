# Bubali and standalone V8 on Linux, December 31, 2026

Across **15 applications**, Bubali used **1.19× the CPU time**, **1.84× the elapsed time** and **33.1% of the peak resident memory** of d8. Both engines ran the same work with their default JIT settings. The summary gives each application equal weight.

Bubali used less peak memory on **15 of 15** applications. It used less CPU on Splay and Navier–Stokes and finished sooner on Navier–Stokes. Handlebars and React had the largest CPU ratios.

[Download the samples](runs.zip) · [Verify or reproduce this run](#reproduction) · [Measurement protocol](../bubali-v8-20261229/method.md)

## How the workload changes the result

Each number divides Bubali by d8. A smaller ratio favors Bubali. Each row uses the geometric mean of per-program ratios of medians. The first two rows cover startup and first use. The other rows each cover all 15 programs.

| Work per fresh process | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Start a shell and print 42 | 0.224× | 0.126× | 0.272× |
| Load and use each of 10 libraries once | 0.749× | 0.998× | 0.418× |
| Validate and run one more round | 0.670× | 0.954× | 0.379× |
| **Validate and run the fixed batch** | 1.189× | 1.844× | 0.331× |
| Same fixed work on one logical CPU | 1.251× | 1.214× | 0.323× |
| Validate, warm up for one batch and time three batches | 1.623× | 2.260× | 0.270× |
| Short run with both JITs disabled | 2.921× | 2.688× | 0.453× |

The CPU column adds user and system time across all threads. Elapsed time includes startup, compilation, execution and exit. The single-CPU trial pins every thread to one logical CPU. There Bubali finished sooner on Splay and Navier–Stokes. V8 can use multiple threads for background compilation and garbage collection in the four-CPU run.

## Fixed work by application

Each cell with two measurements shows **Bubali / d8**. Times are milliseconds and peak resident memory is MiB. Each number is a median of 11 fresh processes. The CPU ratio uses unrounded measurements. The [round counts](../bubali-v8-20261227/rounds.json) were set before this comparison.

| Application | CPU ms | CPU ratio | Elapsed ms | Peak MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| Handlebars | 116.0 / 71.3 | 1.629× | 116.1 / 62.5 | 11.0 / 34.7 | 0.319× |
| React | 79.5 / 52.1 | 1.524× | 79.6 / 31.8 | 9.6 / 35.4 | 0.272× |
| DeltaBlue | 129.1 / 86.3 | 1.497× | 129.2 / 51.6 | 8.9 / 34.5 | 0.259× |
| RayTrace | 119.0 / 79.7 | 1.494× | 119.1 / 56.2 | 8.1 / 32.8 | 0.246× |
| Babel | 438.4 / 299.3 | 1.465× | 438.7 / 175.4 | 45.9 / 76.2 | 0.603× |
| Marked | 165.2 / 113.1 | 1.461× | 165.3 / 65.8 | 12.2 / 40.2 | 0.304× |
| pako | 167.8 / 122.5 | 1.370× | 168.2 / 82.5 | 10.4 / 57.8 | 0.180× |
| Prettier | 268.9 / 202.9 | 1.325× | 269.0 / 108.9 | 28.2 / 57.1 | 0.493× |
| Acorn | 197.3 / 153.8 | 1.283× | 197.5 / 66.7 | 27.6 / 59.8 | 0.461× |
| Richards | 272.0 / 226.5 | 1.201× | 272.1 / 212.9 | 7.3 / 31.6 | 0.231× |
| TypeScript | 368.9 / 314.9 | 1.172× | 369.2 / 168.8 | 63.1 / 78.1 | 0.808× |
| Lodash | 107.9 / 95.3 | 1.132× | 108.0 / 79.0 | 11.3 / 39.1 | 0.289× |
| Mustache | 54.8 / 50.3 | 1.089× | 55.0 / 43.4 | 7.8 / 33.4 | 0.234× |
| Navier–Stokes | 99.0 / 166.7 | 0.593× | 99.1 / 143.5 | 8.0 / 34.2 | 0.234× |
| Splay | 128.5 / 271.6 | 0.473× | 128.7 / 103.1 | 63.7 / 122.1 | 0.522× |

### Why the elapsed and CPU ratios differ

A process that keeps two CPUs busy for 50 ms uses 100 ms of CPU time. The ratio of CPU time to elapsed time estimates how many logical CPUs were busy on average. Across the four-CPU runs, the geometric mean of that ratio was **0.999 for Bubali** and **1.548 for d8**. Multiplying the CPU ratio by d8’s utilization and dividing by Bubali’s gives the elapsed ratio.

Adding the 15 medians, Bubali took **1,262.7 ms** longer. Of that difference, **406.0 ms** came from higher CPU time. The remaining **856.7 ms** reflects how much CPU work overlapped and how much time the processes spent off CPU. Bubali’s elapsed time exceeded its CPU time by **2.4 ms** in total. For d8, CPU time exceeded elapsed time by **854.3 ms**. These net differences include process launch, scheduling and exit. They cannot isolate individual threads or predict how much faster another engine would run with helpers.

With all threads pinned to one logical CPU, the elapsed ratio was **1.214×**. Compared with its own four-CPU time, Bubali took 0.7% shorter and d8 took 50.8% longer. Acorn had the largest difference between ratios. Bubali used 1.28× as much CPU as d8 and took 2.96× as long on four CPUs, compared with 1.32× as long on one.

The table starts with the largest differences between the elapsed and CPU ratios. Each ratio compares Bubali with d8. The last column uses the separate run with all threads pinned to one logical CPU.

| Application | CPU | Elapsed | Bubali elapsed − CPU (ms) | d8 CPU / elapsed | d8 CPU − elapsed (ms) | Elapsed on one CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Acorn | 1.283× | 2.962× | +0.14 | 2.31 | +87.12 | 1.318× |
| Prettier | 1.325× | 2.470× | +0.14 | 1.86 | +94.01 | 1.312× |
| Marked | 1.461× | 2.514× | +0.11 | 1.72 | +47.34 | 1.502× |
| Babel | 1.465× | 2.501× | +0.32 | 1.71 | +123.93 | 1.524× |
| TypeScript | 1.172× | 2.188× | +0.27 | 1.87 | +146.13 | 1.184× |
| DeltaBlue | 1.497× | 2.505× | +0.11 | 1.67 | +34.67 | 1.513× |
| React | 1.524× | 2.502× | +0.10 | 1.64 | +20.33 | 1.588× |
| Splay | 0.473× | 1.248× | +0.13 | 2.63 | +168.48 | 0.537× |
| pako | 1.370× | 2.039× | +0.34 | 1.49 | +40.05 | 1.437× |
| RayTrace | 1.494× | 2.119× | +0.09 | 1.42 | +23.43 | 1.483× |
| Lodash | 1.132× | 1.367× | +0.14 | 1.21 | +16.30 | 1.117× |
| Handlebars | 1.629× | 1.857× | +0.07 | 1.14 | +8.72 | 1.622× |
| Mustache | 1.089× | 1.268× | +0.25 | 1.16 | +6.89 | 1.083× |
| Navier–Stokes | 0.593× | 0.690× | +0.11 | 1.16 | +23.26 | 0.608× |
| Richards | 1.201× | 1.278× | +0.11 | 1.06 | +13.63 | 1.200× |
| **Geometric mean** | **1.189×** | **1.844×** | | **1.55** | | **1.214×** |

### Cost of one run of each program

For a job that runs all 15 programs once apiece, the longer programs contribute more to the total. This table adds the individual time medians and takes the largest median peak. Each process exits before the next starts.

| Build | Sum of CPU times | Sum of elapsed times | Largest median peak |
| --- | ---: | ---: | ---: |
| Bubali | 2.712 s | 2.715 s | 63.7 MiB |
| Bubali `4fd19fe140b7` | 2.771 s | 2.773 s | 62.4 MiB |
| V8 | 2.306 s | 1.452 s | 122.1 MiB |

The sum of CPU medians was 2.11% lower than in the previous Bubali build. The largest median peak was 2.17% higher.

Weighting also matters for the short runs. Bubali used less CPU on 10 of 15 programs with an equal-weight ratio of 0.670×. The short-run CPU medians summed to 0.912 s for Bubali and 0.908 s for d8.

## What changed in Bubali

The [collector](../../../src/heap.zig) keeps first-time survivors young for one more cycle on every minor collection of a small heap. Fewer short-lived objects reach the old generation, so full collections can wait longer. Minor collections are further apart on medium heaps. A limit on the elements read again from old owners keeps [large old arrays](../../../tests/old-array-aging.js) from staying on the remembered list. Pages come from the allocator in growing blocks. Past 16 MiB the command line asks Linux for [transparent huge pages](../../../src/pool.zig).

An inlined constructor that wraps another new record or an empty array can [reserve the related objects together](../../../src/jit_construct.zig), after checking both layouts and prototypes. If any check fails it starts the ordinary construction from the beginning. A `for-in` loop can start over in an [exhausted private iterator](../../../src/iterator.zig) of the same realm. [Automatic tiering](../../../src/execution.zig) can wait for the calls after a first hot loop to run before it optimizes the whole function. It also stops retrying an inlined region that fails on its first runs. The measurements cover the changes together.

Compared with [Bubali at `4fd19fe140b7`](https://github.com/edsiper/bubali/commit/4fd19fe140b7a2d9baa103f360e52e56398a90de), the fixed batch used **2.26% less CPU**, took **2.25% less elapsed time** and used **1.06% less peak resident memory**. Both executables ran in this same comparison. CPU time fell on 11 applications, elapsed time on 10 and peak memory on 9. The largest peak increase was 5.44% on Prettier, from 26.71 to 28.16 MiB.

The largest CPU improvement was on DeltaBlue at 10.9%. CPU time rose on Acorn (0.88%), Marked (0.47%), Handlebars (0.44%) and Lodash (0.40%). Each ratio in the table divides the current median by the previous median. Values above 1 indicate a higher cost.

<details>
<summary>Per-program ratios against the previous Bubali build</summary>

| Application | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Acorn | 1.009× | 1.009× | 1.006× |
| Babel | 0.980× | 0.980× | 1.000× |
| Handlebars | 1.004× | 1.004× | 0.996× |
| Lodash | 1.004× | 1.004× | 0.996× |
| Marked | 1.005× | 1.005× | 1.018× |
| Mustache | 0.972× | 0.974× | 0.963× |
| pako | 0.999× | 1.001× | 0.896× |
| Prettier | 0.939× | 0.939× | 1.054× |
| React | 0.971× | 0.969× | 1.009× |
| TypeScript | 0.993× | 0.993× | 1.012× |
| DeltaBlue | 0.891× | 0.891× | 0.990× |
| Navier–Stokes | 0.998× | 0.998× | 0.901× |
| RayTrace | 0.964× | 0.963× | 0.994× |
| Richards | 0.998× | 0.997× | 0.994× |
| Splay | 0.943× | 0.942× | 1.026× |

</details>

## Warmed execution

A separate replay measures the CPU used during three fixed batches, after validation and one full warm-up batch. It reads each child's process CPU clock at synchronized boundaries and checks results against the original runs. This includes background compiler and collector threads. For just these batches, Bubali used **1.969×** as much CPU as d8 and took **2.568×** as long. Compared with the previous Bubali build, it used **1.37% less CPU**.

A third run uses the [adaptive harness](../../../benchmarks/measure.js) with a 250 ms warm-up and seven timed samples. Splay and Navier–Stokes have fixed iteration counts because they carry state between calls. For the other programs the amount of work can vary by engine, so we compare elapsed time per call. Bubali took **2.730×** as long per call as d8 and **0.983×** as long as the previous Bubali build.

| Application | Three batches, CPU ms (Bubali / d8) | Warmed CPU | Warmed elapsed | Adaptive time per call |
| --- | ---: | ---: | ---: | ---: |
| React | 209.8 / 52.0 | 4.033× | 4.250× | 4.108× |
| Acorn | 358.9 / 97.2 | 3.692× | 5.610× | 6.690× |
| Marked | 447.3 / 137.1 | 3.263× | 3.740× | 3.712× |
| DeltaBlue | 342.8 / 105.3 | 3.256× | 3.461× | 3.583× |
| RayTrace | 319.4 / 114.4 | 2.792× | 2.863× | 2.947× |
| Babel | 737.4 / 323.6 | 2.278× | 3.593× | 7.374× |
| pako | 430.0 / 199.3 | 2.157× | 2.409× | 2.359× |
| Prettier | 479.6 / 226.9 | 2.114× | 4.198× | 4.804× |
| Handlebars | 300.9 / 146.4 | 2.055× | 2.182× | 2.212× |
| TypeScript | 442.0 / 232.3 | 1.903× | 4.808× | 5.951× |
| Mustache | 150.8 / 102.0 | 1.478× | 1.574× | 1.574× |
| Lodash | 286.9 / 197.5 | 1.453× | 1.609× | 1.634× |
| Richards | 786.9 / 607.8 | 1.295× | 1.308× | 1.306× |
| Navier–Stokes | 279.7 / 376.2 | 0.744× | 0.745× | 0.746× |
| Splay | 314.5 / 450.2 | 0.699× | 1.673× | 1.171× |

## Full string checks

The [library harness](../../../benchmarks/libraries.js) uses a multiply-and-add loop to checksum strings. The main comparison includes the cost of this loop.

A [second replay](output_cpu.py) checks whether the improvement carries over when that checksum runs outside the timed batches. Babel, Handlebars, Lodash, Marked, Mustache, Prettier, React and TypeScript keep one reference string per input. Each timed call compares its entire output with that reference and adds its length to the batch total. After timing stops, the harness computes the original checksum from the last output for each input. The other seven workloads run unchanged. This still times the equality checks, and keeping the reference strings can affect memory use.

All 315 replays matched the original signatures and call counts. A separate untimed pass compared the complete strings across the three shells for all 16 inputs. The archive includes a digest of each output's UTF-16 code units.

Across the 15 programs, Bubali used **2.044×** as much CPU as d8 and took **2.677×** as long. Compared with the previous Bubali build, it used **1.48% less CPU** and took **1.49% less elapsed time**.

| Application | Three batches, CPU ms (Bubali / d8) | CPU vs d8 | Elapsed vs d8 | CPU vs previous Bubali |
| --- | ---: | ---: | ---: | ---: |
| React | 210.3 / 42.2 | 4.986× | 5.295× | 0.970× |
| Acorn | 359.8 / 95.0 | 3.785× | 5.671× | 1.016× |
| DeltaBlue | 344.1 / 104.8 | 3.283× | 3.495× | 0.897× |
| Marked | 447.9 / 138.0 | 3.245× | 3.717× | 1.002× |
| RayTrace | 320.9 / 114.6 | 2.801× | 2.872× | 0.943× |
| Handlebars | 302.7 / 118.1 | 2.563× | 2.771× | 1.012× |
| Babel | 736.9 / 324.4 | 2.271× | 3.582× | 0.998× |
| pako | 432.4 / 199.3 | 2.170× | 2.417× | 0.994× |
| Prettier | 479.8 / 229.7 | 2.089× | 4.193× | 0.985× |
| TypeScript | 439.6 / 230.6 | 1.906× | 4.780× | 1.002× |
| Mustache | 150.3 / 88.1 | 1.707× | 1.839× | 0.974× |
| Lodash | 286.3 / 198.0 | 1.446× | 1.613× | 0.991× |
| Richards | 788.0 / 612.3 | 1.287× | 1.302× | 0.998× |
| Navier–Stokes | 279.3 / 376.1 | 0.743× | 0.744× | 0.999× |
| Splay | 315.2 / 462.2 | 0.682× | 1.679× | 1.002× |

## Repeatability

These 95% intervals resample 11 paired trials within each program 5,000 times. They describe variation on this machine for this fixed set of programs. Different inputs or hosts can change the ranking.

| Fixed work relative to | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| `4fd19fe140b7` | 0.975–0.980× | 0.975–0.980× | 0.985–0.994× |
| d8 | 1.185–1.195× | 1.831–1.851× | 0.327–0.333× |

## Machine and checks

- AMD Ryzen 9 9955HX, 16 cores and 32 hardware threads, 59.5 GiB of memory visible to Linux. Kernel `7.0.0-48-generic`, x86-64, `powersave` governor. CPUs 8–11 for the four-CPU run and CPU 10 for the single-CPU run. The AArch64 tests and diagnostic builds finished before timing began.
- Both Bubali shells used Zig 0.17.1 with `-Doptimize=fast`. The V8 executable was the standalone Linux x64 release of d8 16.2.68 with its startup files. These measurements cover the ordinary shell. Sandbox and embedding costs depend on the host.
- Each trial used a fresh process, a deterministic shuffle and matched executable copies. Linux child accounting supplied CPU time and peak RSS, including file-backed and shared pages. The separate memory check sampled anonymous, file-backed and shared memory in 135 replays without affecting the timing runs.
- All 2,703 primary process results, 315 warmed CPU replays and 135 memory replays passed the [offline verifier](../bubali-v8-20261229/verify.py). The archive includes hashes of source, inputs, benchmark driver, executable copies and raw measurements.

Measurements ran from 2026-12-31 22:40:08 to 22:51:35 UTC before the separate replays. Every group passed the host activity check on the first attempt. The archive includes the activity readings.

### Engine verification

The same tree passed the [native and differential suites](../../testing.md).
Safe builds ran 1,236 tests on x86-64 and 1,235 on AArch64 under QEMU
10.2.1, including the tools. Debug builds passed 1,207 and 1,206 tests,
respectively. The sandbox fuzzer ran 9,224 inputs with no findings. On each
architecture all four execution modes matched d8 on 286 files, for
1,144 comparisons. The optimized release used for timing ran on x86-64.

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
archive=docs/results/bubali-v8-20261231-3/runs.zip
python3 -B "$study/verify.py" "$archive" --check-source --intervals
python3 -B "$study/verify.py" "$archive" --details fixed
python3 -B "$study/verify.py" "$archive" --details batch-cpu
python3 -B docs/results/bubali-v8-20261231-3/output_cpu.py "$archive" --check-source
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
git archive 4fd19fe140b7a2d9baa103f360e52e56398a90de | tar -x -C "$run/previous"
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
python3 -B "docs/results/bubali-v8-20261231-3/output_cpu.py" "$run/results" --data "$run/data" --check-source
```
