# Bubali and standalone V8 on Linux, December 31, 2026

Across **15 applications**, Bubali used **1.25× the CPU time**, **1.92× the elapsed time** and **33.6% of the peak resident memory** of d8. Both engines ran the same work with their default JIT settings. The summary gives each application equal weight.

Bubali used less peak memory on **15 of 15** applications. It used less CPU on Splay and Navier–Stokes and finished sooner on Navier–Stokes. DeltaBlue and React had the largest CPU ratios.

[Download the samples](runs.zip) · [Verify or reproduce this run](#reproduction) · [Measurement protocol](../bubali-v8-20261229/method.md)

## How the workload changes the result

Each number divides Bubali by d8. A smaller ratio favors Bubali. Each row uses the geometric mean of per-program ratios of medians. The first two rows cover startup and first use. The other rows each cover all 15 programs.

| Work per fresh process | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Start a shell and print 42 | 0.220× | 0.116× | 0.260× |
| Load and use each of 10 libraries once | 0.794× | 1.059× | 0.421× |
| Validate and run one more round | 0.698× | 1.000× | 0.380× |
| **Validate and run the fixed batch** | 1.253× | 1.919× | 0.336× |
| Same fixed work on one logical CPU | 1.290× | 1.250× | 0.327× |
| Validate, warm up for one batch and time three batches | 1.694× | 2.336× | 0.272× |
| Short run with both JITs disabled | 2.890× | 2.656× | 0.453× |

The CPU column adds user and system time across all threads. Elapsed time includes startup, compilation, execution and exit. The single-CPU trial pins every thread to one logical CPU. There Bubali finished sooner on Splay and Navier–Stokes. V8 can use multiple threads for background compilation and garbage collection in the four-CPU run.

## Fixed work by application

Each cell with two measurements shows **Bubali / d8**. Times are milliseconds and peak resident memory is MiB. Each number is a median of 11 fresh processes. The CPU ratio uses unrounded measurements. The [round counts](../bubali-v8-20261227/rounds.json) were set before this comparison.

| Application | CPU ms | CPU ratio | Elapsed ms | Peak MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| DeltaBlue | 145.9 / 85.5 | 1.705× | 146.0 / 52.8 | 9.2 / 35.4 | 0.259× |
| React | 86.4 / 52.8 | 1.637× | 86.6 / 33.0 | 9.6 / 35.5 | 0.270× |
| Handlebars | 119.0 / 73.1 | 1.628× | 119.1 / 64.8 | 11.1 / 34.7 | 0.321× |
| RayTrace | 129.6 / 81.0 | 1.599× | 129.7 / 57.3 | 8.1 / 32.4 | 0.250× |
| Babel | 478.4 / 310.8 | 1.540× | 478.6 / 185.7 | 46.5 / 76.0 | 0.612× |
| Marked | 167.2 / 113.8 | 1.469× | 167.3 / 67.6 | 12.0 / 39.9 | 0.302× |
| Prettier | 297.5 / 211.4 | 1.407× | 298.0 / 113.0 | 26.9 / 57.3 | 0.469× |
| pako | 172.7 / 124.6 | 1.387× | 172.9 / 85.2 | 12.1 / 57.7 | 0.209× |
| Acorn | 212.7 / 156.6 | 1.358× | 212.8 / 67.3 | 27.4 / 60.0 | 0.456× |
| TypeScript | 398.9 / 321.1 | 1.243× | 399.1 / 177.1 | 62.6 / 77.3 | 0.809× |
| Richards | 275.7 / 224.4 | 1.228× | 275.8 / 213.1 | 7.4 / 31.3 | 0.235× |
| Lodash | 117.8 / 97.1 | 1.213× | 117.9 / 79.9 | 11.1 / 38.6 | 0.287× |
| Mustache | 58.1 / 51.8 | 1.122× | 58.3 / 44.7 | 8.1 / 33.1 | 0.245× |
| Navier–Stokes | 100.2 / 165.6 | 0.605× | 100.2 / 144.3 | 8.6 / 34.3 | 0.252× |
| Splay | 148.7 / 277.8 | 0.535× | 148.8 / 107.5 | 62.6 / 122.4 | 0.512× |

### Why the elapsed and CPU ratios differ

A process that keeps two CPUs busy for 50 ms uses 100 ms of CPU time. The ratio of CPU time to elapsed time estimates how many logical CPUs were busy on average. Across the four-CPU runs, the geometric mean of that ratio was **0.999 for Bubali** and **1.530 for d8**. Multiplying the CPU ratio by d8’s utilization and dividing by Bubali’s gives the elapsed ratio.

Adding the 15 medians, Bubali took **1,417.8 ms** longer. Of that difference, **561.4 ms** came from higher CPU time. The remaining **856.4 ms** reflects how much CPU work overlapped and how much time the processes spent off CPU. Bubali’s elapsed time exceeded its CPU time by **2.3 ms** in total. For d8, CPU time exceeded elapsed time by **854.1 ms**. These net differences include process launch, scheduling and exit. They cannot isolate individual threads or predict how much faster another engine would run with helpers.

With all threads pinned to one logical CPU, the elapsed ratio was **1.250×**. Compared with its own four-CPU time, Bubali took 0.3% longer and d8 took 54.0% longer. Acorn had the largest difference between ratios. Bubali used 1.36× as much CPU as d8 and took 3.16× as long on four CPUs, compared with 1.37× as long on one.

The table starts with the largest differences between the elapsed and CPU ratios. Each ratio compares Bubali with d8. The last column uses the separate run with all threads pinned to one logical CPU.

| Application | CPU | Elapsed | Bubali elapsed − CPU (ms) | d8 CPU / elapsed | d8 CPU − elapsed (ms) | Elapsed on one CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Acorn | 1.358× | 3.163× | +0.13 | 2.33 | +89.37 | 1.374× |
| Prettier | 1.407× | 2.636× | +0.45 | 1.87 | +98.38 | 1.388× |
| DeltaBlue | 1.705× | 2.766× | +0.10 | 1.62 | +32.77 | 1.714× |
| Babel | 1.540× | 2.577× | +0.20 | 1.67 | +125.05 | 1.535× |
| TypeScript | 1.243× | 2.254× | +0.17 | 1.81 | +143.94 | 1.241× |
| Marked | 1.469× | 2.474× | +0.15 | 1.68 | +46.16 | 1.505× |
| React | 1.637× | 2.626× | +0.13 | 1.60 | +19.84 | 1.599× |
| Splay | 0.535× | 1.384× | +0.08 | 2.58 | +170.31 | 0.561× |
| RayTrace | 1.599× | 2.265× | +0.18 | 1.41 | +23.74 | 1.610× |
| pako | 1.387× | 2.030× | +0.12 | 1.46 | +39.42 | 1.376× |
| Lodash | 1.213× | 1.475× | +0.15 | 1.21 | +17.14 | 1.194× |
| Handlebars | 1.628× | 1.838× | +0.12 | 1.13 | +8.28 | 1.593× |
| Mustache | 1.122× | 1.303× | +0.13 | 1.16 | +7.11 | 1.101× |
| Navier–Stokes | 0.605× | 0.695× | +0.06 | 1.15 | +21.31 | 0.606× |
| Richards | 1.228× | 1.294× | +0.10 | 1.05 | +11.30 | 1.205× |
| **Geometric mean** | **1.253×** | **1.919×** | | **1.53** | | **1.250×** |

### Cost of one run of each program

For a job that runs all 15 programs once apiece, the longer programs contribute more to the total. This table adds the individual time medians and takes the largest median peak. Each process exits before the next starts.

| Build | Sum of CPU times | Sum of elapsed times | Largest median peak |
| --- | ---: | ---: | ---: |
| Bubali | 2.909 s | 2.911 s | 62.6 MiB |
| Bubali `75372b2d3a9f` | 2.979 s | 2.982 s | 62.9 MiB |
| V8 | 2.347 s | 1.493 s | 122.4 MiB |

The sum of CPU medians was 2.37% lower than in the previous Bubali build. The largest median peak was 0.39% lower.

Weighting also matters for the short runs. Bubali used less CPU on 10 of 15 programs with an equal-weight ratio of 0.698×. The short-run CPU medians summed to 0.973 s for Bubali and 0.908 s for d8.

## What changed in Bubali

Both JIT backends can [add a field](../../../src/jit_transition.zig) in spare object storage after checking the receiver, its prototype chain and the destination layout. A numeric slot also needs a compatible value. For a computed write, generated code can compare a short property name with the name in each candidate layout. A failed check leaves the object unchanged for the runtime. Constructors can keep the current layout when the only field without a static type starts at positive zero.

The [array builtins](../../../src/jit_builtin.zig) can remove a present last element from a writable packed array and recognize arrays by their layout. Holes and possible proxies still go through the runtime. Inlined character reads can reuse the same 256-unit UTF-16 window as ordinary native calls, including the [extra unit used to finish a surrogate pair](../../engine.md). The measurements cover the changes together.

Compared with [Bubali at `75372b2d3a9f`](https://github.com/edsiper/bubali/commit/75372b2d3a9f857e827dc410e3492c8f77b7cbb8), the fixed batch used **2.28% less CPU**, took **2.32% less elapsed time** and used **0.50% less peak resident memory**. Both executables ran in this same comparison. CPU time fell on 12 applications, elapsed time on 12 and peak memory on 6. The largest peak increase was 0.64% on Babel, from 46.22 to 46.52 MiB.

The largest CPU improvement was on DeltaBlue at 7.7%. CPU time rose on Handlebars (1.65%), Mustache (1.02%) and Marked (0.27%). Each ratio in the table divides the current median by the previous median. Values above 1 indicate a higher cost.

<details>
<summary>Per-program ratios against the previous Bubali build</summary>

| Application | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Acorn | 0.926× | 0.926× | 0.999× |
| Babel | 0.987× | 0.987× | 1.006× |
| Handlebars | 1.017× | 1.017× | 0.983× |
| Lodash | 0.981× | 0.981× | 0.981× |
| Marked | 1.003× | 1.003× | 1.001× |
| Mustache | 1.010× | 1.007× | 1.001× |
| pako | 0.990× | 0.990× | 1.001× |
| Prettier | 0.956× | 0.957× | 1.002× |
| React | 0.968× | 0.968× | 0.988× |
| TypeScript | 0.987× | 0.985× | 1.001× |
| DeltaBlue | 0.923× | 0.922× | 0.964× |
| Navier–Stokes | 1.000× | 0.999× | 1.001× |
| RayTrace | 0.927× | 0.927× | 1.001× |
| Richards | 0.996× | 0.996× | 1.001× |
| Splay | 0.995× | 0.995× | 0.996× |

</details>

## Warmed execution

A separate replay measures the CPU used during three fixed batches, after validation and one full warm-up batch. It reads each child's process CPU clock at synchronized boundaries and checks results against the original runs. This includes background compiler and collector threads. For just these batches, Bubali used **2.039×** as much CPU as d8 and took **2.673×** as long. Compared with the previous Bubali build, it used **2.53% less CPU**.

A third run uses the [adaptive harness](../../../benchmarks/measure.js) with a 250 ms warm-up and seven timed samples. Splay and Navier–Stokes have fixed iteration counts because they carry state between calls. For the other programs the amount of work can vary by engine, so we compare elapsed time per call. Bubali took **2.858×** as long per call as d8 and **0.971×** as long as the previous Bubali build.

| Application | Three batches, CPU ms (Bubali / d8) | Warmed CPU | Warmed elapsed | Adaptive time per call |
| --- | ---: | ---: | ---: | ---: |
| React | 227.6 / 51.8 | 4.392× | 4.727× | 4.402× |
| Acorn | 360.4 / 97.5 | 3.694× | 5.596× | 6.751× |
| DeltaBlue | 388.7 / 105.7 | 3.678× | 3.945× | 4.027× |
| Marked | 452.0 / 138.3 | 3.269× | 3.769× | 3.735× |
| RayTrace | 357.8 / 114.8 | 3.117× | 3.206× | 3.277× |
| Babel | 749.9 / 324.8 | 2.309× | 3.648× | 7.263× |
| pako | 439.7 / 198.9 | 2.210× | 2.458× | 2.410× |
| Prettier | 505.9 / 229.3 | 2.206× | 4.392× | 5.088× |
| Handlebars | 304.7 / 150.0 | 2.032× | 2.158× | 2.245× |
| TypeScript | 455.0 / 229.3 | 1.984× | 4.909× | 6.340× |
| Lodash | 314.2 / 197.4 | 1.591× | 1.773× | 1.786× |
| Mustache | 158.3 / 102.4 | 1.547× | 1.637× | 1.649× |
| Richards | 797.1 / 605.7 | 1.316× | 1.332× | 1.323× |
| Navier–Stokes | 281.0 / 375.5 | 0.748× | 0.750× | 0.750× |
| Splay | 326.6 / 497.8 | 0.656× | 1.668× | 1.276× |

## Full string checks

The [library harness](../../../benchmarks/libraries.js) uses a multiply-and-add loop to checksum strings. The main comparison includes the cost of this loop.

A [second replay](output_cpu.py) checks whether the improvement carries over when that checksum runs outside the timed batches. Babel, Handlebars, Lodash, Marked, Mustache, Prettier, React and TypeScript keep one reference string per input. Each timed call compares its entire output with that reference and adds its length to the batch total. After timing stops, the harness computes the original checksum from the last output for each input. The other seven workloads run unchanged. This still times the equality checks, and keeping the reference strings can affect memory use.

All 315 replays matched the original signatures and call counts. A separate untimed pass compared the complete strings across the three shells for all 16 inputs. The archive includes a digest of each output's UTF-16 code units.

Across the 15 programs, Bubali used **2.160×** as much CPU as d8 and took **2.814×** as long. Compared with the previous Bubali build, it used **2.19% less CPU** and took **2.19% less elapsed time**.

| Application | Three batches, CPU ms (Bubali / d8) | CPU vs d8 | Elapsed vs d8 | CPU vs previous Bubali |
| --- | ---: | ---: | ---: | ---: |
| React | 227.4 / 41.9 | 5.427× | 5.749× | 0.957× |
| Acorn | 368.2 / 94.0 | 3.915× | 5.946× | 0.904× |
| DeltaBlue | 391.3 / 104.5 | 3.744× | 3.984× | 0.939× |
| Marked | 456.6 / 136.0 | 3.358× | 3.831× | 1.016× |
| RayTrace | 355.1 / 115.0 | 3.088× | 3.167× | 0.934× |
| Handlebars | 308.3 / 118.9 | 2.593× | 2.812× | 1.029× |
| Babel | 752.9 / 329.2 | 2.287× | 3.601× | 0.962× |
| Prettier | 506.1 / 228.3 | 2.216× | 4.408× | 0.963× |
| pako | 441.4 / 200.3 | 2.203× | 2.458× | 0.992× |
| TypeScript | 471.1 / 230.7 | 2.042× | 4.924× | 0.997× |
| Mustache | 157.9 / 88.2 | 1.791× | 1.929× | 1.017× |
| Lodash | 318.3 / 196.8 | 1.618× | 1.798× | 0.982× |
| Richards | 800.0 / 607.0 | 1.318× | 1.333× | 0.998× |
| Navier–Stokes | 281.4 / 376.2 | 0.748× | 0.749× | 0.999× |
| Splay | 349.0 / 467.8 | 0.746× | 1.777× | 0.992× |

## Repeatability

These 95% intervals resample 11 paired trials within each program 5,000 times. They describe variation on this machine for this fixed set of programs. Different inputs or hosts can change the ranking.

| Fixed work relative to | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| `75372b2d3a9f` | 0.975–0.982× | 0.974–0.982× | 0.990–1.000× |
| d8 | 1.245–1.261× | 1.902–1.930× | 0.331–0.338× |

## Machine and checks

- AMD Ryzen 9 9955HX, 16 cores and 32 hardware threads, 59.5 GiB of memory visible to Linux. Kernel `7.0.0-48-generic`, x86-64, `powersave` governor. CPUs 8–11 for the four-CPU run and CPU 10 for the single-CPU run. The AArch64 tests and diagnostic builds finished before timing began.
- Both Bubali shells used Zig 0.17.1 with `-Doptimize=fast`. The V8 executable was the standalone Linux x64 release of d8 16.2.68 with its startup files. These measurements cover the ordinary shell. Sandbox and embedding costs depend on the host.
- Each trial used a fresh process, a deterministic shuffle and matched executable copies. Linux child accounting supplied CPU time and peak RSS, including file-backed and shared pages. The separate memory check sampled anonymous, file-backed and shared memory in 135 replays without affecting the timing runs.
- All 2,703 primary process results, 315 warmed CPU replays and 135 memory replays passed the [offline verifier](../bubali-v8-20261229/verify.py). The archive includes hashes of source, inputs, benchmark driver, executable copies and raw measurements.

Measurements ran from 2026-12-31 01:32:26 to 01:48:35 UTC before the separate replays. The host activity check recorded 6 retries in the main run, 3 in the CPU replay and 1 in the full string replay. The archive retains every excluded attempt and the activity readings. The results use the first accepted run of each group.

### Engine verification

The same tree passed the [native and differential suites](../../testing.md).
Safe builds ran 1,227 tests on x86-64 and 1,226 on AArch64 under QEMU
10.2.1, including the tools. Debug builds passed 1,198 and 1,197 tests,
respectively. The sandbox fuzzer ran 8,740 inputs with no findings. On each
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
archive=docs/results/bubali-v8-20261231/runs.zip
python3 -B "$study/verify.py" "$archive" --check-source --intervals
python3 -B "$study/verify.py" "$archive" --details fixed
python3 -B "$study/verify.py" "$archive" --details batch-cpu
python3 -B docs/results/bubali-v8-20261231/output_cpu.py "$archive" --check-source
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
git archive 75372b2d3a9f857e827dc410e3492c8f77b7cbb8 | tar -x -C "$run/previous"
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
python3 -B "docs/results/bubali-v8-20261231/output_cpu.py" "$run/results" --data "$run/data" --check-source
```
