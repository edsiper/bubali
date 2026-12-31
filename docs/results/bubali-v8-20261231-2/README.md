# Bubali and standalone V8 on Linux, December 31, 2026

Across **15 applications**, Bubali used **1.22× the CPU time**, **1.86× the elapsed time** and **33.7% of the peak resident memory** of d8. Both engines ran the same work with their default JIT settings. The summary gives each application equal weight.

Bubali used less peak memory on **15 of 15** applications. It used less CPU on Splay and Navier–Stokes and finished sooner on Navier–Stokes. DeltaBlue and Handlebars had the largest CPU ratios.

[Download the samples](runs.zip) · [Verify or reproduce this run](#reproduction) · [Measurement protocol](../bubali-v8-20261229/method.md)

## How the workload changes the result

Each number divides Bubali by d8. A smaller ratio favors Bubali. Each row uses the geometric mean of per-program ratios of medians. The first two rows cover startup and first use. The other rows each cover all 15 programs.

| Work per fresh process | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Start a shell and print 42 | 0.228× | 0.123× | 0.274× |
| Load and use each of 10 libraries once | 0.768× | 1.031× | 0.414× |
| Validate and run one more round | 0.685× | 0.973× | 0.383× |
| **Validate and run the fixed batch** | 1.217× | 1.863× | 0.337× |
| Same fixed work on one logical CPU | 1.260× | 1.225× | 0.329× |
| Validate, warm up for one batch and time three batches | 1.651× | 2.293× | 0.271× |
| Short run with both JITs disabled | 2.879× | 2.668× | 0.454× |

The CPU column adds user and system time across all threads. Elapsed time includes startup, compilation, execution and exit. The single-CPU trial pins every thread to one logical CPU. There Bubali finished sooner on Splay and Navier–Stokes. V8 can use multiple threads for background compilation and garbage collection in the four-CPU run.

## Fixed work by application

Each cell with two measurements shows **Bubali / d8**. Times are milliseconds and peak resident memory is MiB. Each number is a median of 11 fresh processes. The CPU ratio uses unrounded measurements. The [round counts](../bubali-v8-20261227/rounds.json) were set before this comparison.

| Application | CPU ms | CPU ratio | Elapsed ms | Peak MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| DeltaBlue | 145.0 / 87.3 | 1.660× | 145.1 / 54.1 | 9.3 / 34.8 | 0.267× |
| Handlebars | 116.9 / 73.1 | 1.598× | 117.1 / 64.2 | 11.0 / 34.6 | 0.318× |
| React | 81.8 / 52.9 | 1.547× | 81.9 / 33.7 | 9.7 / 35.2 | 0.275× |
| RayTrace | 123.5 / 80.6 | 1.532× | 123.6 / 57.7 | 8.1 / 32.6 | 0.249× |
| Babel | 460.5 / 304.1 | 1.514× | 460.6 / 179.8 | 45.9 / 76.4 | 0.601× |
| Marked | 166.2 / 112.9 | 1.473× | 166.3 / 66.3 | 12.0 / 40.0 | 0.301× |
| Prettier | 291.1 / 204.6 | 1.422× | 291.2 / 110.6 | 26.7 / 57.0 | 0.468× |
| pako | 169.3 / 125.3 | 1.351× | 169.4 / 85.3 | 11.6 / 57.6 | 0.202× |
| Acorn | 201.2 / 154.8 | 1.300× | 201.7 / 66.4 | 27.4 / 59.4 | 0.461× |
| TypeScript | 384.8 / 317.5 | 1.212× | 384.9 / 173.7 | 62.2 / 78.2 | 0.795× |
| Richards | 273.5 / 228.6 | 1.196× | 273.8 / 215.6 | 7.4 / 31.5 | 0.234× |
| Lodash | 108.1 / 96.1 | 1.125× | 108.2 / 79.7 | 11.4 / 38.5 | 0.296× |
| Mustache | 56.4 / 50.6 | 1.114× | 56.5 / 44.2 | 8.1 / 33.3 | 0.243× |
| Navier–Stokes | 99.8 / 164.8 | 0.606× | 100.0 / 145.2 | 8.9 / 34.2 | 0.259× |
| Splay | 141.8 / 286.9 | 0.494× | 141.9 / 109.9 | 62.1 / 122.4 | 0.508× |

### Why the elapsed and CPU ratios differ

A process that keeps two CPUs busy for 50 ms uses 100 ms of CPU time. The ratio of CPU time to elapsed time estimates how many logical CPUs were busy on average. Across the four-CPU runs, the geometric mean of that ratio was **0.999 for Bubali** and **1.529 for d8**. Multiplying the CPU ratio by d8’s utilization and dividing by Bubali’s gives the elapsed ratio.

Adding the 15 medians, Bubali took **1,336.0 ms** longer. Of that difference, **479.5 ms** came from higher CPU time. The remaining **856.5 ms** reflects how much CPU work overlapped and how much time the processes spent off CPU. Bubali’s elapsed time exceeded its CPU time by **2.5 ms** in total. For d8, CPU time exceeded elapsed time by **854.0 ms**. These net differences include process launch, scheduling and exit. They cannot isolate individual threads or predict how much faster another engine would run with helpers.

With all threads pinned to one logical CPU, the elapsed ratio was **1.225×**. Compared with its own four-CPU time, Bubali took 0.7% less time and d8 took 51.0% longer. Acorn had the largest difference between ratios. Bubali used 1.30× as much CPU as d8 and took 3.04× as long on four CPUs, compared with 1.33× as long on one.

The table starts with the largest differences between the elapsed and CPU ratios. Each ratio compares Bubali with d8. The last column uses the separate run with all threads pinned to one logical CPU.

| Application | CPU | Elapsed | Bubali elapsed − CPU (ms) | d8 CPU / elapsed | d8 CPU − elapsed (ms) | Elapsed on one CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Acorn | 1.300× | 3.036× | +0.47 | 2.33 | +88.39 | 1.331× |
| Prettier | 1.422× | 2.633× | +0.15 | 1.85 | +94.03 | 1.405× |
| Babel | 1.514× | 2.562× | +0.19 | 1.69 | +124.32 | 1.525× |
| Marked | 1.473× | 2.510× | +0.10 | 1.70 | +46.59 | 1.485× |
| DeltaBlue | 1.660× | 2.681× | +0.11 | 1.61 | +33.23 | 1.720× |
| TypeScript | 1.212× | 2.217× | +0.11 | 1.83 | +143.87 | 1.193× |
| React | 1.547× | 2.434× | +0.17 | 1.57 | +19.20 | 1.568× |
| Splay | 0.494× | 1.291× | +0.09 | 2.61 | +177.03 | 0.571× |
| pako | 1.351× | 1.987× | +0.13 | 1.47 | +40.07 | 1.348× |
| RayTrace | 1.532× | 2.140× | +0.10 | 1.40 | +22.84 | 1.518× |
| Lodash | 1.125× | 1.358× | +0.11 | 1.21 | +16.44 | 1.098× |
| Handlebars | 1.598× | 1.823× | +0.23 | 1.14 | +8.92 | 1.576× |
| Mustache | 1.114× | 1.277× | +0.12 | 1.14 | +6.36 | 1.062× |
| Navier–Stokes | 0.606× | 0.689× | +0.13 | 1.14 | +19.69 | 0.598× |
| Richards | 1.196× | 1.270× | +0.31 | 1.06 | +13.01 | 1.195× |
| **Geometric mean** | **1.217×** | **1.863×** | | **1.53** | | **1.225×** |

### Cost of one run of each program

For a job that runs all 15 programs once apiece, the longer programs contribute more to the total. This table adds the individual time medians and takes the largest median peak. Each process exits before the next starts.

| Build | Sum of CPU times | Sum of elapsed times | Largest median peak |
| --- | ---: | ---: | ---: |
| Bubali | 2.820 s | 2.822 s | 62.2 MiB |
| Bubali `1eecf21b507b` | 2.889 s | 2.891 s | 62.9 MiB |
| V8 | 2.340 s | 1.486 s | 122.4 MiB |

The sum of CPU medians was 2.38% lower than in the previous Bubali build. The largest median peak was 1.10% lower.

Weighting also matters for the short runs. Bubali used less CPU on 11 of 15 programs with an equal-weight ratio of 0.685×. The short-run CPU medians summed to 0.957 s for Bubali and 0.916 s for d8.

## What changed in Bubali

Both JIT backends can [branch on the result of an inlined comparison](../../inlining.md) without first storing a JavaScript boolean. They also check that a [numeric index](../../../tests/numeric-keys.js) is integral and in range before reading an array directly. On x86-64 an ordered comparison proves that both inputs are numbers. If the comparison is unordered, the generated code distinguishes NaN from a value that needs JavaScript conversion. The original operands remain available for that conversion.

The compiler limits repeated attempts to inline expensive call trees. A private callback can reuse its first parameter's binding cell if the compiler proves the closure cannot escape. When a guard fails in a large function, [automatic tiering](../../../src/execution.zig) can briefly collect feedback in the interpreter before building a baseline version.

[Property caches](../../../src/bytecode.zig) allocate entry arrays and less common feedback on demand. The [collector](../../../src/heap.zig) uses the number of young survivors to limit growth between major collections. [String searches](../../../src/array_search.zig) can rule out a match in a growing array by checking saved references and hashes. A possible hit still requires the ordinary ordered search. Repeated numeric powers can reuse one of [16 results](../../../src/math_ops.zig) after checking both operands bit for bit. The measurements cover the changes together.

Compared with [Bubali at `1eecf21b507b`](https://github.com/edsiper/bubali/commit/1eecf21b507b4a035e534eaef549d1c770aa6488), the fixed batch used **2.79% less CPU**, took **2.77% less elapsed time** and used **0.05% less peak resident memory**. Both executables ran in this same comparison. CPU time fell on 15 applications, elapsed time on 15 and peak memory on 8. The largest peak increase was 2.81% on Navier–Stokes, from 8.62 to 8.86 MiB.

The largest CPU improvement was on Lodash at 9.0%. Each ratio in the table divides the current median by the previous median. Values above 1 indicate a higher cost.

<details>
<summary>Per-program ratios against the previous Bubali build</summary>

| Application | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Acorn | 0.950× | 0.951× | 1.001× |
| Babel | 0.991× | 0.991× | 0.989× |
| Handlebars | 0.983× | 0.984× | 0.981× |
| Lodash | 0.910× | 0.910× | 1.010× |
| Marked | 0.996× | 0.996× | 1.001× |
| Mustache | 0.975× | 0.975× | 0.999× |
| pako | 0.981× | 0.981× | 0.969× |
| Prettier | 0.973× | 0.973× | 1.002× |
| React | 0.951× | 0.952× | 1.020× |
| TypeScript | 0.979× | 0.979× | 0.994× |
| DeltaBlue | 0.991× | 0.991× | 1.011× |
| Navier–Stokes | 0.995× | 0.995× | 1.028× |
| RayTrace | 0.946× | 0.946× | 0.999× |
| Richards | 0.989× | 0.989× | 0.999× |
| Splay | 0.975× | 0.975× | 0.988× |

</details>

## Warmed execution

A separate replay measures the CPU used during three fixed batches, after validation and one full warm-up batch. It reads each child's process CPU clock at synchronized boundaries and checks results against the original runs. This includes background compiler and collector threads. For just these batches, Bubali used **1.991×** as much CPU as d8 and took **2.603×** as long. Compared with the previous Bubali build, it used **2.39% less CPU**.

A third run uses the [adaptive harness](../../../benchmarks/measure.js) with a 250 ms warm-up and seven timed samples. Splay and Navier–Stokes have fixed iteration counts because they carry state between calls. For the other programs the amount of work can vary by engine, so we compare elapsed time per call. Bubali took **2.779×** as long per call as d8 and **0.974×** as long as the previous Bubali build.

| Application | Three batches, CPU ms (Bubali / d8) | Warmed CPU | Warmed elapsed | Adaptive time per call |
| --- | ---: | ---: | ---: | ---: |
| React | 218.0 / 52.8 | 4.131× | 4.361× | 4.313× |
| DeltaBlue | 385.9 / 103.7 | 3.723× | 3.963× | 4.005× |
| Acorn | 352.6 / 95.9 | 3.677× | 5.594× | 6.593× |
| Marked | 447.7 / 138.6 | 3.230× | 3.720× | 3.682× |
| RayTrace | 336.1 / 114.9 | 2.925× | 3.004× | 3.113× |
| Babel | 742.2 / 322.3 | 2.303× | 3.616× | 7.244× |
| pako | 430.8 / 199.3 | 2.162× | 2.411× | 2.379× |
| Prettier | 486.3 / 227.4 | 2.138× | 4.312× | 4.889× |
| Handlebars | 297.3 / 147.5 | 2.015× | 2.132× | 2.175× |
| TypeScript | 436.6 / 229.8 | 1.900× | 4.671× | 5.811× |
| Mustache | 154.7 / 102.5 | 1.510× | 1.611× | 1.621× |
| Lodash | 287.6 / 196.8 | 1.462× | 1.619× | 1.632× |
| Richards | 789.1 / 606.7 | 1.301× | 1.319× | 1.314× |
| Navier–Stokes | 279.3 / 375.6 | 0.744× | 0.745× | 0.745× |
| Splay | 317.0 / 479.9 | 0.661× | 1.651× | 1.263× |

## Full string checks

The [library harness](../../../benchmarks/libraries.js) uses a multiply-and-add loop to checksum strings. The main comparison includes the cost of this loop.

A [second replay](output_cpu.py) checks whether the improvement carries over when that checksum runs outside the timed batches. Babel, Handlebars, Lodash, Marked, Mustache, Prettier, React and TypeScript keep one reference string per input. Each timed call compares its entire output with that reference and adds its length to the batch total. After timing stops, the harness computes the original checksum from the last output for each input. The other seven workloads run unchanged. This still times the equality checks, and keeping the reference strings can affect memory use.

All 315 replays matched the original signatures and call counts. A separate untimed pass compared the complete strings across the three shells for all 16 inputs. The archive includes a digest of each output's UTF-16 code units.

Across the 15 programs, Bubali used **2.075×** as much CPU as d8 and took **2.707×** as long. Compared with the previous Bubali build, it used **2.33% less CPU** and took **2.32% less elapsed time**.

| Application | Three batches, CPU ms (Bubali / d8) | CPU vs d8 | Elapsed vs d8 | CPU vs previous Bubali |
| --- | ---: | ---: | ---: | ---: |
| React | 217.1 / 41.9 | 5.187× | 5.483× | 0.957× |
| Acorn | 357.6 / 96.3 | 3.711× | 5.657× | 0.985× |
| DeltaBlue | 384.8 / 105.1 | 3.661× | 3.898× | 0.989× |
| Marked | 453.2 / 138.2 | 3.280× | 3.772× | 1.001× |
| RayTrace | 335.3 / 114.2 | 2.936× | 3.010× | 0.945× |
| Handlebars | 296.4 / 121.8 | 2.434× | 2.624× | 0.974× |
| Babel | 743.8 / 326.9 | 2.275× | 3.613× | 0.996× |
| pako | 435.4 / 200.2 | 2.174× | 2.413× | 0.987× |
| Prettier | 486.7 / 229.9 | 2.117× | 4.204× | 0.968× |
| TypeScript | 441.5 / 232.0 | 1.903× | 4.667× | 0.984× |
| Mustache | 155.3 / 88.1 | 1.763× | 1.895× | 0.977× |
| Lodash | 288.5 / 197.5 | 1.461× | 1.624× | 0.916× |
| Richards | 792.9 / 608.0 | 1.304× | 1.317× | 0.993× |
| Navier–Stokes | 280.2 / 376.6 | 0.744× | 0.745× | 0.995× |
| Splay | 315.5 / 455.5 | 0.693× | 1.654× | 0.988× |

## Repeatability

These 95% intervals resample 11 paired trials within each program 5,000 times. They describe variation on this machine for this fixed set of programs. Different inputs or hosts can change the ranking.

| Fixed work relative to | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| `1eecf21b507b` | 0.968–0.975× | 0.968–0.976× | 0.994–1.005× |
| d8 | 1.212–1.227× | 1.849–1.876× | 0.331–0.339× |

## Machine and checks

- AMD Ryzen 9 9955HX, 16 cores and 32 hardware threads, 59.5 GiB of memory visible to Linux. Kernel `7.0.0-48-generic`, x86-64, `powersave` governor. CPUs 8–11 for the four-CPU run and CPU 10 for the single-CPU run. The AArch64 tests and diagnostic builds finished before timing began.
- Both Bubali shells used Zig 0.17.1 with `-Doptimize=fast`. The V8 executable was the standalone Linux x64 release of d8 16.2.68 with its startup files. These measurements cover the ordinary shell. Sandbox and embedding costs depend on the host.
- Each trial used a fresh process, a deterministic shuffle and matched executable copies. Linux child accounting supplied CPU time and peak RSS, including file-backed and shared pages. The separate memory check sampled anonymous, file-backed and shared memory in 135 replays without affecting the timing runs.
- All 2,703 primary process results, 315 warmed CPU replays and 135 memory replays passed the [offline verifier](../bubali-v8-20261229/verify.py). The archive includes hashes of source, inputs, benchmark driver, executable copies and raw measurements.

Measurements ran from 2026-12-31 10:38:09 to 10:51:31 UTC before the separate replays. The host activity check recorded 1 retry in the main run, none in the CPU replay and 4 in the full string replay. The archive retains every excluded attempt and the activity readings. The results use the first accepted run of each group.

### Engine verification

The same tree passed the [native and differential suites](../../testing.md).
Safe builds ran 1,233 tests on x86-64 and 1,232 on AArch64 under QEMU
10.2.1, including the tools. Debug builds passed 1,204 and 1,203 tests,
respectively. The sandbox fuzzer ran 8,417 inputs with no findings. On each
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
archive=docs/results/bubali-v8-20261231-2/runs.zip
python3 -B "$study/verify.py" "$archive" --check-source --intervals
python3 -B "$study/verify.py" "$archive" --details fixed
python3 -B "$study/verify.py" "$archive" --details batch-cpu
python3 -B docs/results/bubali-v8-20261231-2/output_cpu.py "$archive" --check-source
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
git archive 1eecf21b507b4a035e534eaef549d1c770aa6488 | tar -x -C "$run/previous"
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
python3 -B "docs/results/bubali-v8-20261231-2/output_cpu.py" "$run/results" --data "$run/data" --check-source
```
