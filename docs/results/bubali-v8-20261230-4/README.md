# Bubali and standalone V8 on Linux, December 30, 2026

Across **15 applications**, Bubali used **1.28× the CPU time**, **1.97× the elapsed time** and **33.9% of the peak resident memory** of d8. Both engines ran the same work with their default JIT settings. The summary gives each application equal weight.

Bubali used less peak memory on **15 of 15** applications. It used less CPU on Splay and Navier–Stokes and finished sooner on Navier–Stokes. DeltaBlue and RayTrace had the largest CPU ratios.

[Download the samples](runs.zip) · [Verify or reproduce this run](#reproduction) · [Measurement protocol](../bubali-v8-20261229/method.md)

## How the workload changes the result

Each number divides Bubali by d8. A smaller ratio favors Bubali. Each row uses the geometric mean of per-program ratios of medians. The first two rows cover startup and first use. The other rows each cover all 15 programs.

| Work per fresh process | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Start a shell and print 42 | 0.216× | 0.120× | 0.275× |
| Load and use each of 10 libraries once | 0.790× | 1.047× | 0.420× |
| Validate and run one more round | 0.702× | 1.001× | 0.383× |
| **Validate and run the fixed batch** | 1.278× | 1.971× | 0.339× |
| Same fixed work on one logical CPU | 1.320× | 1.282× | 0.330× |
| Validate, warm up for one batch and time three batches | 1.752× | 2.424× | 0.275× |
| Short run with both JITs disabled | 2.912× | 2.670× | 0.454× |

The CPU column adds user and system time across all threads. Elapsed time includes startup, compilation, execution and exit. The single-CPU trial pins every thread to one logical CPU. There Bubali finished sooner on Splay and Navier–Stokes. V8 can use multiple threads for background compilation and garbage collection in the four-CPU run.

## Fixed work by application

Each cell with two numbers shows **Bubali / d8**. Times are milliseconds and peak resident memory is MiB. Each number is a median of 11 fresh processes. The CPU ratio uses unrounded measurements. The [round counts](../bubali-v8-20261227/rounds.json) were set before this comparison.

| Application | CPU ms | CPU ratio | Elapsed ms | Peak MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| DeltaBlue | 157.6 / 88.9 | 1.772× | 157.9 / 52.8 | 9.4 / 34.8 | 0.269× |
| RayTrace | 139.7 / 80.6 | 1.734× | 139.8 / 56.6 | 8.1 / 32.7 | 0.248× |
| React | 88.5 / 52.5 | 1.687× | 88.9 / 32.9 | 9.7 / 35.4 | 0.274× |
| Handlebars | 115.1 / 72.0 | 1.598× | 115.2 / 63.5 | 11.3 / 34.7 | 0.327× |
| Babel | 469.5 / 300.5 | 1.562× | 469.6 / 178.1 | 46.3 / 77.1 | 0.601× |
| Prettier | 303.7 / 204.2 | 1.487× | 303.8 / 109.1 | 26.9 / 57.0 | 0.471× |
| Marked | 165.8 / 111.6 | 1.485× | 166.1 / 65.5 | 12.0 / 39.7 | 0.303× |
| Acorn | 225.8 / 153.6 | 1.470× | 225.9 / 64.9 | 27.4 / 58.9 | 0.465× |
| pako | 174.0 / 123.3 | 1.411× | 174.1 / 84.7 | 12.0 / 57.5 | 0.209× |
| Lodash | 119.4 / 95.7 | 1.248× | 119.5 / 78.9 | 11.2 / 38.6 | 0.291× |
| TypeScript | 387.2 / 315.6 | 1.227× | 387.5 / 173.1 | 62.6 / 77.8 | 0.805× |
| Richards | 276.1 / 225.7 | 1.223× | 276.5 / 214.0 | 7.4 / 31.2 | 0.236× |
| Mustache | 56.8 / 50.3 | 1.128× | 56.9 / 43.7 | 8.1 / 32.8 | 0.247× |
| Navier–Stokes | 99.8 / 167.8 | 0.595× | 100.0 / 144.7 | 8.6 / 34.0 | 0.253× |
| Splay | 147.0 / 277.4 | 0.530× | 147.1 / 106.1 | 63.1 / 121.6 | 0.519× |

### Why the elapsed and CPU ratios differ

A process that keeps two CPUs busy for 50 ms uses 100 ms of CPU time. The ratio of CPU time to elapsed time estimates how many logical CPUs were busy on average. Across the four-CPU runs, the geometric mean of that ratio was **0.999 for Bubali** and **1.541 for d8**. Multiplying the CPU ratio by d8’s utilization and dividing by Bubali’s gives the elapsed ratio.

Adding the 15 medians, Bubali took **1,460.1 ms** longer. Of that difference, **606.1 ms** came from higher CPU time. Bubali’s elapsed time exceeded its CPU time by **2.9 ms** in total. For d8, CPU time exceeded elapsed time by **851.2 ms**. These net differences include process launch, scheduling and exit. They cannot isolate individual threads or predict how much faster another engine would run with helpers.

The table starts with the largest differences between the elapsed and CPU ratios. Each ratio compares Bubali with d8. The last column uses the separate run with all threads pinned to one logical CPU.

| Application | CPU | Elapsed | Bubali elapsed − CPU (ms) | d8 CPU / elapsed | d8 CPU − elapsed (ms) | Elapsed on one CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Acorn | 1.470× | 3.479× | +0.10 | 2.37 | +88.71 | 1.486× |
| Prettier | 1.487× | 2.784× | +0.12 | 1.87 | +95.08 | 1.456× |
| DeltaBlue | 1.772× | 2.989× | +0.34 | 1.68 | +36.08 | 1.863× |
| Babel | 1.562× | 2.637× | +0.09 | 1.69 | +122.44 | 1.544× |
| Marked | 1.485× | 2.535× | +0.33 | 1.70 | +46.09 | 1.481× |
| React | 1.687× | 2.706× | +0.40 | 1.60 | +19.62 | 1.726× |
| TypeScript | 1.227× | 2.239× | +0.30 | 1.82 | +142.50 | 1.222× |
| Splay | 0.530× | 1.386× | +0.12 | 2.61 | +171.31 | 0.586× |
| RayTrace | 1.734× | 2.469× | +0.10 | 1.42 | +23.95 | 1.699× |
| pako | 1.411× | 2.056× | +0.11 | 1.46 | +38.65 | 1.391× |
| Lodash | 1.248× | 1.514× | +0.09 | 1.21 | +16.74 | 1.220× |
| Handlebars | 1.598× | 1.815× | +0.10 | 1.13 | +8.54 | 1.598× |
| Mustache | 1.128× | 1.300× | +0.09 | 1.15 | +6.58 | 1.079× |
| Navier–Stokes | 0.595× | 0.691× | +0.15 | 1.16 | +23.13 | 0.608× |
| Richards | 1.223× | 1.292× | +0.40 | 1.05 | +11.74 | 1.212× |
| **Geometric mean** | **1.278×** | **1.971×** | | **1.54** | | **1.282×** |

### Cost of one run of each program

For a job that runs all 15 programs once apiece, the longer programs contribute more to the total. This table adds the individual time medians and takes the largest median peak. Each process exits before the next starts.

| Build | Sum of CPU times | Sum of elapsed times | Largest median peak |
| --- | ---: | ---: | ---: |
| Bubali | 2.926 s | 2.929 s | 63.1 MiB |
| Bubali `c3c6ca1bace4` | 3.000 s | 3.002 s | 64.1 MiB |
| V8 | 2.320 s | 1.469 s | 121.6 MiB |

The sum of CPU medians was 2.47% lower than in the previous Bubali build. The largest median peak was 1.54% lower.

Weighting also matters for the short runs. Bubali used less CPU on 10 of 15 programs with an equal-weight ratio of 0.702×. The short-run CPU medians summed to 0.988 s for Bubali and 0.910 s for d8.

## What changed in Bubali

The [x86-64 JIT](../../../src/jit_x64.zig) now checks prototype revisions and initializes eligible records directly in the object pool. The [inliner](../../inlining.md) follows temporary values through local copies and can reuse a private callback after a successful call. Array sorting can keep one frame for a verified comparison wrapper until a guard fails or the result needs conversion.

The [compiler and runtime](../../engine.md) share placeholder instructions across deferred functions, pack source locations into one allocation and defer some property caches in large scripts until first use. The optimizer can also collect several related changes in object shape before recompiling a function. The measurements cover the changes together.

Compared with [Bubali at `c3c6ca1bace4`](https://github.com/edsiper/bubali/commit/c3c6ca1bace438b818c8eb1536c630b775b25d29), the fixed batch used **2.54% less CPU**, took **2.52% less elapsed time** and used **1.43% less peak resident memory**. Both executables ran in this same comparison. CPU time fell on 12 applications, elapsed time on 12 and peak memory on 12. Peak memory rose by 3.86% on Richards, 1.64% on React and 0.04% on Splay.

RayTrace had the largest drop in CPU time at 13.2%. Mustache had the largest increase at 2.0%. Each ratio in the table divides the current median by the previous median. Values above 1 indicate a higher cost.

<details>
<summary>Per-program ratios against the previous Bubali build</summary>

| Application | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Acorn | 0.971× | 0.971× | 0.985× |
| Babel | 0.982× | 0.982× | 0.978× |
| Handlebars | 0.986× | 0.986× | 0.994× |
| Lodash | 0.882× | 0.882× | 1.000× |
| Marked | 0.988× | 0.989× | 0.974× |
| Mustache | 1.020× | 1.018× | 0.973× |
| pako | 0.996× | 0.995× | 0.975× |
| Prettier | 0.978× | 0.978× | 0.946× |
| React | 0.999× | 1.001× | 1.016× |
| TypeScript | 0.972× | 0.973× | 0.976× |
| DeltaBlue | 0.985× | 0.986× | 0.985× |
| Navier–Stokes | 1.000× | 1.000× | 0.974× |
| RayTrace | 0.868× | 0.868× | 0.973× |
| Richards | 1.009× | 1.010× | 1.039× |
| Splay | 0.997× | 0.996× | 1.000× |

</details>

## Warmed execution

A separate replay measures the CPU used during three fixed batches, after validation and one full warm-up batch. It reads each child's process CPU clock at synchronized boundaries and checks results against the original runs. This includes background compiler and collector threads. For just these batches, Bubali used **2.117×** as much CPU as d8 and took **2.755×** as long. Compared with the previous Bubali build, it used **3.28% less CPU**.

A third run uses the [adaptive harness](../../../benchmarks/measure.js) with a 250 ms warm-up and seven timed samples. Splay and Navier–Stokes have fixed iteration counts because they carry state between calls. For the other programs the amount of work can vary by engine, so we compare elapsed time per call. Bubali took **3.094×** as long per call as d8 and **0.972×** as long as the previous Bubali build.

| Application | Three batches, CPU ms (Bubali / d8) | Warmed CPU | Warmed elapsed | Adaptive time per call |
| --- | ---: | ---: | ---: | ---: |
| React | 237.5 / 52.7 | 4.508× | 4.831× | 4.729× |
| Acorn | 413.0 / 93.9 | 4.397× | 6.606× | 7.762× |
| DeltaBlue | 420.8 / 103.3 | 4.072× | 4.295× | 4.280× |
| RayTrace | 382.0 / 115.4 | 3.312× | 3.397× | 3.551× |
| Marked | 449.1 / 137.3 | 3.271× | 3.746× | 3.654× |
| Babel | 777.0 / 326.2 | 2.382× | 3.726× | 7.344× |
| Prettier | 529.1 / 228.0 | 2.321× | 4.589× | 5.324× |
| pako | 449.3 / 198.9 | 2.259× | 2.503× | 2.429× |
| TypeScript | 479.2 / 231.7 | 2.068× | 5.141× | 6.201× |
| Handlebars | 297.6 / 149.8 | 1.987× | 2.096× | 2.151× |
| Lodash | 319.6 / 198.5 | 1.610× | 1.794× | 1.830× |
| Mustache | 155.2 / 101.4 | 1.530× | 1.605× | 1.618× |
| Richards | 801.1 / 609.9 | 1.313× | 1.329× | 1.337× |
| Navier–Stokes | 282.2 / 376.6 | 0.749× | 0.751× | 0.749× |
| Splay | 345.9 / 489.1 | 0.707× | 1.730× | 2.968× |

## Full string checks

The [library harness](../../../benchmarks/libraries.js) uses a multiply-and-add loop to checksum strings. The main comparison includes the cost of this loop.

A [second replay](output_cpu.py) checks whether the improvement carries over when that checksum runs outside the timed batches. Babel, Handlebars, Lodash, Marked, Mustache, Prettier, React and TypeScript keep one reference string per input. Each timed call compares its entire output with that reference and adds its length to the batch total. After timing stops, the harness computes the original checksum from the last output for each input. The other seven workloads run unchanged. This still times the equality checks, and keeping the reference strings can affect memory use.

All 315 replays matched the original signatures and call counts. A separate untimed pass compared the complete strings across the three shells for all 16 inputs. The archive includes a digest of each output's UTF-16 code units.

Across the 15 programs, Bubali used **2.200×** as much CPU as d8 and took **2.879×** as long. Compared with the previous Bubali build, it used **2.88% less CPU** and took **2.90% less elapsed time**.

| Application | Three batches, CPU ms (Bubali / d8) | CPU vs d8 | Elapsed vs d8 | CPU vs previous Bubali |
| --- | ---: | ---: | ---: | ---: |
| React | 238.1 / 41.5 | 5.738× | 6.115× | 1.017× |
| Acorn | 410.0 / 96.4 | 4.252× | 6.561× | 0.957× |
| DeltaBlue | 415.5 / 105.1 | 3.953× | 4.217× | 0.980× |
| RayTrace | 387.2 / 114.7 | 3.376× | 3.469× | 0.863× |
| Marked | 447.3 / 137.4 | 3.257× | 3.720× | 0.981× |
| Handlebars | 302.1 / 121.2 | 2.493× | 2.710× | 0.990× |
| Babel | 792.9 / 326.0 | 2.432× | 3.804× | 0.985× |
| Prettier | 529.5 / 227.0 | 2.332× | 4.637× | 0.980× |
| pako | 447.3 / 200.3 | 2.233× | 2.490× | 0.984× |
| TypeScript | 480.0 / 233.3 | 2.058× | 5.048× | 0.955× |
| Mustache | 155.5 / 87.5 | 1.777× | 1.909× | 1.014× |
| Lodash | 323.6 / 196.3 | 1.648× | 1.818× | 0.873× |
| Richards | 799.8 / 609.1 | 1.313× | 1.328× | 1.007× |
| Navier–Stokes | 281.0 / 375.8 | 0.748× | 0.749× | 1.003× |
| Splay | 323.7 / 469.0 | 0.690× | 1.709× | 0.996× |

## Repeatability

These 95% intervals resample 11 paired trials within each program 5,000 times. They describe variation on this machine for this fixed set of programs. Different inputs or hosts can change the ranking.

| Fixed work relative to | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| `c3c6ca1bace4` | 0.972–0.978× | 0.972–0.978× | 0.979–0.991× |
| d8 | 1.271–1.284× | 1.961–1.982× | 0.337–0.341× |

## Machine and checks

- AMD Ryzen 9 9955HX, 16 cores and 32 hardware threads, 59.5 GiB of memory visible to Linux. Kernel `7.0.0-48-generic`, x86-64, `powersave` governor. CPUs 8–11 for the four-core run and CPU 10 for the single-CPU run. The AArch64 tests and diagnostic builds finished before timing began.
- Both Bubali shells used Zig 0.17.1 with `-Doptimize=fast`. The V8 executable was the standalone Linux x64 release of d8 16.2.68 with its startup files. These measurements cover the ordinary shell. Sandbox and embedding costs depend on the host.
- Each trial used a fresh process, a deterministic shuffle and matched executable copies. Linux child accounting supplied CPU time and peak RSS, including file-backed and shared pages. The separate memory check sampled anonymous, file-backed and shared memory in 135 replays without affecting the timing runs.
- All 2,703 primary process results, 315 warmed CPU replays and 135 memory replays passed the [offline verifier](../bubali-v8-20261229/verify.py). The archive includes hashes of source, inputs, benchmark driver, executable copies and raw measurements.

Measurements ran from 2026-12-30 18:33:02 to 18:50:08 UTC before the separate replays. The host activity check recorded 4 retries in the main run, 0 in the CPU replay and 0 in the full string replay. The archive retains every excluded attempt and the activity readings. The results use the first accepted run of each group.

### Engine verification

The same tree passed the [native and differential suites](../../testing.md).
Safe builds ran 1,225 tests on x86-64 and 1,224 on AArch64 under QEMU
10.2.1, including the tools. Debug builds passed 1,196 and 1,195 tests,
respectively. The sandbox fuzzer ran 8,975 inputs with no findings. On each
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
archive=docs/results/bubali-v8-20261230-4/runs.zip
python3 -B "$study/verify.py" "$archive" --check-source --intervals
python3 -B "$study/verify.py" "$archive" --details fixed
python3 -B "$study/verify.py" "$archive" --details batch-cpu
python3 -B docs/results/bubali-v8-20261230-4/output_cpu.py "$archive" --check-source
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
git archive c3c6ca1bace438b818c8eb1536c630b775b25d29 | tar -x -C "$run/previous"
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
python3 -B "docs/results/bubali-v8-20261230-4/output_cpu.py" "$run/results" --data "$run/data" --check-source
```
