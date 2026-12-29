# Bubali and standalone V8 on Linux, December 29, 2026

Across **15 applications**, Bubali used **1.43× the CPU time**, **2.20× the elapsed time** and **35.6% of the peak resident memory** of d8. Both engines ran the same work with their default JIT settings. The summary gives each application equal weight.

Bubali used less memory on **15 of 15** applications. Its CPU time was lower on Navier–Stokes and Splay, and it finished sooner on Navier–Stokes. RayTrace and DeltaBlue had the largest CPU gaps. Compared with the previous Bubali build, CPU and elapsed time fell on all 15 applications.

[Reproduce the measurements](method.md) · [Download the samples](runs.zip) · [Check the results offline](method.md#verify-a-run-offline)

## How the workload changes the result

Each number divides Bubali by d8. A smaller ratio favors Bubali. Each row uses the geometric mean of per-program ratios of medians. The first two rows cover startup and first use. The other rows each cover all 15 programs.

| Work per fresh process | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Start a shell and print 42 | 0.225× | 0.122× | 0.273× |
| Load and use each of 10 libraries once | 0.816× | 1.103× | 0.446× |
| Validate and run one more round | 0.729× | 1.043× | 0.402× |
| **Validate and run the fixed batch** | 1.429× | 2.199× | 0.356× |
| Same fixed work on one logical CPU | 1.496× | 1.449× | 0.349× |
| Validate, warm up for one batch and time three batches | 1.947× | 2.715× | 0.289× |
| Short run with both JITs disabled | 2.911× | 2.703× | 0.459× |

The CPU column adds user and system time across all threads. Elapsed time includes startup, compilation, execution and exit. The single-CPU trial pins **every** thread to the same logical CPU. There Bubali finished sooner on both Splay and Navier–Stokes. On four logical CPUs V8 could do more work concurrently, including compiling code.

## Fixed work by application

Each cell with two numbers shows **Bubali / d8**. Times are milliseconds and peak resident memory is MiB. Each number is a median of 11 fresh processes. The CPU ratio uses unrounded measurements. The [round counts](../bubali-v8-20261227/rounds.json) were set before this comparison.

| Application | CPU ms | CPU ratio | Elapsed ms | Peak MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| RayTrace | 194.4 / 81.0 | 2.400× | 194.6 / 57.9 | 8.6 / 32.8 | 0.262× |
| DeltaBlue | 207.0 / 88.5 | 2.338× | 207.4 / 54.1 | 10.5 / 34.7 | 0.304× |
| React | 99.6 / 53.9 | 1.846× | 99.8 / 34.2 | 11.0 / 35.6 | 0.309× |
| Handlebars | 133.1 / 72.5 | 1.835× | 133.2 / 64.0 | 11.5 / 34.6 | 0.331× |
| Lodash | 176.8 / 97.2 | 1.819× | 176.9 / 80.0 | 11.4 / 38.4 | 0.296× |
| Babel | 504.4 / 304.7 | 1.655× | 504.7 / 180.3 | 48.2 / 77.0 | 0.626× |
| Prettier | 334.5 / 207.3 | 1.613× | 334.6 / 110.5 | 29.6 / 57.6 | 0.513× |
| Acorn | 247.2 / 154.0 | 1.605× | 247.4 / 67.2 | 28.4 / 59.3 | 0.480× |
| Marked | 175.0 / 113.2 | 1.546× | 175.1 / 67.0 | 12.3 / 40.1 | 0.307× |
| pako | 177.7 / 124.1 | 1.432× | 177.9 / 85.4 | 12.7 / 57.6 | 0.221× |
| TypeScript | 415.2 / 317.5 | 1.308× | 415.5 / 174.2 | 66.2 / 77.6 | 0.852× |
| Richards | 285.7 / 225.2 | 1.269× | 286.0 / 212.8 | 7.8 / 31.4 | 0.250× |
| Mustache | 64.6 / 51.7 | 1.251× | 64.7 / 44.0 | 8.6 / 33.5 | 0.257× |
| Navier–Stokes | 100.5 / 167.6 | 0.600× | 100.7 / 144.2 | 9.1 / 34.1 | 0.267× |
| Splay | 151.1 / 290.2 | 0.521× | 151.2 / 107.6 | 63.1 / 122.1 | 0.517× |

### Cost of one run of each program

For a job that runs all 15 programs once apiece, the longer programs contribute more to the total. This table adds the individual time medians and takes the largest median peak. Each process exits before the next starts.

| Build | Sum of CPU times | Sum of elapsed times | Largest median peak |
| --- | ---: | ---: | ---: |
| Bubali | 3.267 s | 3.270 s | 66.2 MiB |
| Bubali `36d7b8170b6d` | 5.211 s | 5.215 s | 144.0 MiB |
| V8 | 2.349 s | 1.483 s | 122.1 MiB |

Weighting also matters for the short runs. Bubali used less CPU on 10 of 15 programs with an equal-weight ratio of 0.729×. The short-run CPU medians summed to 1.064 s for Bubali and 0.937 s for d8.

## What changed in Bubali

Relative to [the previous commit](https://github.com/edsiper/bubali/commit/36d7b8170b6d4e0337e42153db410e2b7e75b73f), fixed-work CPU dropped **41.5%**, elapsed time dropped **41.4%** and peak memory dropped **33.7%** by geometric mean. Both versions were built and measured on the same machine. The [earlier report](../bubali-v8-20261227/README.md) used different hardware.

Peak memory fell on 13 programs. It rose from 8.5 to 9.1 MiB for Navier–Stokes and from 7.3 to 7.8 MiB for Richards. Startup alone also cost a little more. Median time to print 42 went from 0.73 to 0.76 ms. The d8 median was 6.22 ms.

<details>
<summary>Per-program ratios against the previous Bubali build</summary>

| Application | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| Acorn | 0.748× | 0.748× | 0.843× |
| Babel | 0.635× | 0.634× | 0.352× |
| Handlebars | 0.537× | 0.537× | 0.765× |
| Lodash | 0.685× | 0.685× | 0.732× |
| Marked | 0.584× | 0.584× | 0.682× |
| Mustache | 0.247× | 0.247× | 0.928× |
| pako | 0.723× | 0.723× | 0.455× |
| Prettier | 0.721× | 0.721× | 0.374× |
| React | 0.456× | 0.457× | 0.744× |
| TypeScript | 0.703× | 0.703× | 0.631× |
| DeltaBlue | 0.803× | 0.804× | 0.923× |
| Navier–Stokes | 0.394× | 0.394× | 1.069× |
| RayTrace | 0.712× | 0.712× | 0.529× |
| Richards | 0.901× | 0.902× | 1.081× |
| Splay | 0.381× | 0.381× | 0.438× |

</details>

## Warmed execution

A separate replay measures the CPU used during three fixed batches, after validation and one full warm-up batch. It reads each child's process CPU clock at synchronized boundaries and checks results against the original runs. This includes background compiler and collector threads. The warmed CPU ratio was **2.387×** and the corresponding elapsed ratio was **3.124×**.

The adaptive run measures elapsed time per call after a time-based warm-up. The amount of work can vary by engine, so only per-call time is comparable. The geometric mean was **3.384×**.

| Application | Three batches, CPU ms (Bubali / d8) | Warmed CPU | Warmed elapsed | Adaptive time per call |
| --- | ---: | ---: | ---: | ---: |
| DeltaBlue | 562.1 / 103.8 | 5.414× | 5.770× | 5.774× |
| React | 265.9 / 50.9 | 5.229× | 5.542× | 5.272× |
| RayTrace | 546.7 / 114.7 | 4.768× | 4.892× | 4.992× |
| Acorn | 446.9 / 96.6 | 4.624× | 6.999× | 8.343× |
| Marked | 470.8 / 138.8 | 3.391× | 3.875× | 3.893× |
| Prettier | 581.1 / 229.4 | 2.533× | 4.987× | 5.799× |
| Babel | 823.5 / 326.0 | 2.526× | 3.998× | 7.990× |
| Lodash | 485.1 / 198.0 | 2.450× | 2.733× | 2.749× |
| Handlebars | 349.3 / 147.1 | 2.375× | 2.525× | 2.560× |
| pako | 447.8 / 200.7 | 2.231× | 2.497× | 2.450× |
| TypeScript | 498.7 / 232.8 | 2.143× | 5.341× | 6.576× |
| Mustache | 177.7 / 102.2 | 1.738× | 1.855× | 1.830× |
| Richards | 826.8 / 605.9 | 1.365× | 1.380× | 1.375× |
| Navier–Stokes | 281.5 / 376.4 | 0.748× | 0.750× | 0.750× |
| Splay | 331.7 / 475.7 | 0.697× | 1.766× | 1.790× |

## Repeatability

These 95% intervals resample 11 paired trials within each program 5,000 times. They describe variation on this machine for this fixed set of programs. Different inputs or hosts can change the ranking.

| Fixed work relative to | CPU | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: |
| `36d7b8170b6d` | 0.583–0.587× | 0.583–0.588× | 0.658–0.665× |
| d8 | 1.422–1.437× | 2.173–2.209× | 0.350–0.358× |

## Machine and checks

- AMD Ryzen 9 9955HX, 16 cores and 32 hardware threads, 59.5 GiB of memory visible to Linux. Kernel `7.0.0-48-generic`, x86-64, `powersave` governor. CPUs 8–11 for the four-core run and CPU 10 for the single-CPU run. An AArch64 debug test ran under QEMU on CPUs 0–1, separate from the measured cores and their SMT siblings.
- Both Bubali shells used Zig 0.17.1 with `-Doptimize=fast`. The V8 executable was the standalone Linux x64 release of d8 16.2.68 with its startup files. These measurements cover the ordinary shell. Sandbox and embedding costs depend on the host.
- Each trial used a fresh process, a deterministic shuffle and matched executable copies. Linux child accounting supplied CPU time and peak RSS, including file-backed and shared pages. The separate memory check sampled anonymous, file-backed and shared memory in 135 replays without affecting the timing runs.
- All 2,703 primary process results, 315 warmed CPU replays and 135 memory replays passed the [offline verifier](verify.py). The archive includes hashes of source, inputs, benchmark driver, executable copies and raw measurements.

Measurements ran from 2026-12-29 21:46:01 to 22:04:18 UTC before the separate replays. The host activity check repeated 2 whole groups in the main run and 0 in the CPU replay. The archive retains every excluded attempt and the activity readings. The results use the first accepted run of each group.

### Engine verification

The same tree passed the [native and differential suites](../../testing.md).
Safe builds ran 1,212 tests on x86-64 and 1,211 on AArch64 under QEMU
10.2.1, including the tools. Both debug builds passed as well. On each
architecture all four execution modes matched d8 on 282 files, for
1,128 comparisons. The optimized release used for timing ran on x86-64.

Test262 at `2d7b22ad527737bf5017469aacffb5fa7ba19c60` ran in ten shards.
The runner used a read-only copy of the zone database with the legacy
`CST6CDT` alias for `America/Chicago`. Each mode passed all 103,968 variants
across 54,110 files with no skips. The forced run required native execution
and recorded no interpreter entries or fallbacks.

```sh
zig build test262-runner -Doptimize=safe
zig-out/bin/bubali-test262 /path/to/test262 --jit=auto --fuel=0
zig-out/bin/bubali-test262 /path/to/test262 --jit=optimized --require-native --fuel=0
```
