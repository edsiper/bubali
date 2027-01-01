# Background compilation, January 1, 2027

[`--jit-background`](../../background-jit.md) moves the optimizing JIT to two helper threads. Across 15 applications it lowered elapsed time by **2.5%**. It used **4.4% more CPU time** and **16% more peak memory**. The option is off by default, and with it off the engine ran as fast as the previous build.

## Summary

Each number is a geometric mean over 15 applications of ratios of medians, with a 95% bootstrap interval. Below 1 favors the first build. "Previous" is Bubali at `1815abd`, before this change. d8 is version 16.2.68 with its default settings.

| Ratio | Elapsed | CPU | Peak memory |
| --- | ---: | ---: | ---: |
| Option off / previous | 1.000 [0.998, 1.002] | 1.000 [0.998, 1.002] | see below |
| **Option on / previous** | **0.975 [0.973, 0.977]** | **1.044 [1.041, 1.046]** | 1.132 [1.128, 1.137] |
| Option on / off | 0.975 [0.973, 0.977] | 1.044 [1.040, 1.046] | **1.159 [1.153, 1.163]** |
| Option off / d8 | 1.841× | 1.190× | 0.343× |
| Option on / d8 | 1.795× | 1.243× | 0.398× |

Pinned to one logical CPU, the option made programs **4.4% slower** (1.044 [1.038, 1.047]). The helpers then compete with the script, so leave it off on a single CPU.

With the option off, the new build measured 2.3% less peak memory than the previous one, about 0.3 MiB in most programs. Nothing in this change should save memory. Resident pages of the executable file can differ between two builds, so treat this as noise. The comparison of on and off uses one executable and does not have this problem.

## By application

Times are in milliseconds and memory is in MiB. An arrow goes from the option off to on.

| Application | Elapsed | Ratio | CPU | Ratio | Peak | Ratio | d8 elapsed | d8 CPU | d8 peak |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| TypeScript | 369.3 → 332.5 | 0.900× | 368.8 → 397.2 | 1.077× | 63.5 → 72.8 | 1.147× | 169.9 | 314.7 | 77.6 |
| Acorn | 198.8 → 180.6 | 0.909× | 198.6 → 214.2 | 1.079× | 28.0 → 33.0 | 1.181× | 65.0 | 152.0 | 59.3 |
| Prettier | 267.9 → 257.3 | 0.960× | 267.6 → 279.0 | 1.043× | 28.4 → 32.4 | 1.142× | 109.1 | 208.3 | 56.3 |
| DeltaBlue | 132.9 → 129.2 | 0.972× | 132.6 → 143.1 | 1.079× | 9.4 → 12.0 | 1.273× | 52.0 | 85.2 | 34.9 |
| pako | 166.3 → 162.6 | 0.978× | 166.1 → 171.7 | 1.034× | 10.7 → 12.6 | 1.175× | 83.5 | 123.1 | 57.7 |
| RayTrace | 119.0 → 116.8 | 0.982× | 118.7 → 124.1 | 1.046× | 8.7 → 10.6 | 1.222× | 56.7 | 79.8 | 32.7 |
| Babel | 437.9 → 430.4 | 0.983× | 437.6 → 505.5 | 1.155× | 46.3 → 61.2 | 1.322× | 177.4 | 300.6 | 76.2 |
| Handlebars | 116.2 → 114.6 | 0.986× | 116.0 → 118.3 | 1.020× | 11.4 → 12.7 | 1.116× | 62.5 | 71.2 | 34.8 |
| Richards | 272.4 → 269.0 | 0.987× | 271.9 → 272.1 | 1.001× | 7.8 → 9.3 | 1.183× | 212.3 | 225.7 | 31.7 |
| Lodash | 107.9 → 106.6 | 0.988× | 107.7 → 108.7 | 1.009× | 11.8 → 12.6 | 1.063× | 78.1 | 95.2 | 38.8 |
| React | 80.7 → 79.7 | 0.988× | 80.3 → 82.2 | 1.023× | 10.0 → 11.4 | 1.140× | 32.2 | 51.9 | 35.6 |
| Marked | 164.6 → 163.5 | 0.993× | 164.5 → 166.7 | 1.014× | 12.7 → 14.2 | 1.123× | 66.1 | 112.8 | 40.0 |
| Mustache | 54.9 → 54.9 | 0.999× | 54.7 → 56.0 | 1.024× | 8.1 → 9.5 | 1.171× | 43.1 | 49.2 | 33.0 |
| Splay | 127.8 → 127.9 | 1.001× | 127.6 → 132.2 | 1.036× | 63.9 → 64.8 | 1.014× | 105.4 | 275.9 | 122.6 |
| Navier–Stokes | 99.0 → 99.6 | 1.006× | 98.8 → 101.8 | 1.030× | 8.2 → 9.4 | 1.145× | 143.9 | 167.1 | 34.2 |

Most of the gain comes from TypeScript, Acorn and Prettier, which compile many functions. The others change by less than 3%. Babel pays the most, with 15% more CPU and 32% more memory for 1.7% less time.

The extra CPU includes copying the inputs of each compilation, compiling on other cores and running the baseline tier for longer. The extra memory holds the copies, the helpers' working memory and their stacks.

## Method

- The inputs, batch sizes and harness are those of the [V8 comparison](../bubali-v8-20261229/method.md). Every run is a fresh process that checks a result signature. All of them agreed.
- Fixed work used 22 processes per program and engine on four logical CPUs. The single-CPU run used 11. The order was random and each build rotated through 11 copies of its executable. The counts were set before the run.
- Peak memory comes from 11 separate runs. Linux includes the launching process in a child's peak until the child's own use exceeds it. The first run started programs from Python and reported 84.8 MiB for almost all of them, so its memory column was discarded. The memory run uses GNU time as a small launcher.
- The machine has an AMD Ryzen 9 9955HX and runs Linux.

`python3 docs/results/background-jit/measure.py report docs/results/background-jit` checks the samples and prints every table, including the single-CPU run and startup. [measure.py](measure.py) also repeats the measurement. The samples are in [samples.jsonl](samples.jsonl) and [memory.jsonl](memory.jsonl).

## Checks

| Check | Result |
| --- | --- |
| Zig tests, x86-64, safe and debug | 1,220 of 1,220 engine tests in each |
| Zig tests, AArch64 under QEMU, safe and debug | 1,219 of 1,219 engine tests in each |
| Test262, `auto` and `optimized` | 103,968 variants each, no failures |
| Test262, `auto` with `--jit-background` | 103,968 variants, no failures |
| The same with a tier threshold of 2 | 103,968 variants, no failures |
| JavaScript tests against d8, five modes | 1,435 of 1,435 |
| JavaScript tests on AArch64 with the option, against d8 | 287 of 287 |
| Machine code from a copy against direct compilation | 3,471 of 3,472 identical in the applications, 8,224 of 8,225 in the tests |
| ThreadSanitizer, 287 tests and 8 applications | no data races |

The two functions whose code differs inline a different number of calls, because a copy stops at eight call levels. Both versions are valid and give the same results.
