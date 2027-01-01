# Allocation in machine code and a new command-line allocator, January 1, 2027

The optimizing JIT now creates small records, short arrays and constructor receivers in machine code on both architectures, and the command line has a new allocator. Across 15 applications this lowered CPU time and elapsed time by **2.1%**. Peak memory is practically unchanged. Anonymous memory fell by 0.4%. The total rose by 0.35%, because about 0.08 MiB more of the executable file is resident. The file has 42 KB more code.

## Summary

Each number is a geometric mean over 15 applications of ratios of medians, with a 95% bootstrap interval. Below 1 favors the first build. "Previous" is Bubali at `db67830`. d8 is version 16.2.68 with its default settings.

| Ratio | Elapsed | CPU | Peak memory | Anonymous memory |
| --- | ---: | ---: | ---: | ---: |
| **This change / previous** | **0.979 [0.978, 0.981]** | **0.979 [0.978, 0.981]** | 1.0035 [1.0031, 1.0041] | 0.996 [0.995, 0.997] |
| Previous / d8 | 1.846× | 1.193× | 0.329× | 0.440× |
| This change / d8 | 1.808× | 1.169× | 0.330× | 0.439× |

## By application

Times are in milliseconds and memory is in MiB. An arrow goes from the previous build to this one.

| Application | Elapsed | Ratio | d8 | CPU | Ratio | d8 | Peak | Ratio | d8 | Anonymous | Ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| React | 80.6 → 75.5 | 0.936× | 32.1 | 80.5 → 75.3 | 0.936× | 51.5 | 10.3 → 10.5 | 1.015× | 38.4 | 4.8 → 4.9 | 1.025× |
| Splay | 128.7 → 122.2 | 0.950× | 105.2 | 128.5 → 122.0 | 0.949× | 277.7 | 64.2 → 64.4 | 1.003× | 126.3 | 58.8 → 58.8 | 1.000× |
| DeltaBlue | 132.4 → 127.5 | 0.963× | 52.4 | 132.3 → 127.2 | 0.962× | 86.1 | 9.6 → 9.8 | 1.023× | 37.5 | 4.2 → 4.3 | 1.029× |
| Handlebars | 116.4 → 113.4 | 0.975× | 62.6 | 116.1 → 113.2 | 0.975× | 71.0 | 11.7 → 11.7 | 1.005× | 37.5 | 6.2 → 6.2 | 0.993× |
| Marked | 164.8 → 161.0 | 0.977× | 65.7 | 164.6 → 160.8 | 0.977× | 113.0 | 13.0 → 12.4 | 0.953× | 42.6 | 7.4 → 6.8 | 0.921× |
| TypeScript | 370.3 → 363.6 | 0.982× | 170.8 | 369.9 → 363.2 | 0.982× | 315.8 | 63.9 → 63.9 | 1.001× | 80.7 | 58.4 → 58.4 | 1.001× |
| pako | 166.2 → 163.4 | 0.983× | 83.0 | 165.9 → 163.2 | 0.983× | 122.6 | 10.9 → 11.1 | 1.021× | 60.6 | 5.4 → 5.5 | 1.024× |
| Prettier | 268.3 → 264.0 | 0.984× | 108.0 | 267.9 → 263.5 | 0.983× | 203.6 | 28.7 → 28.2 | 0.982× | 60.2 | 23.2 → 22.7 | 0.979× |
| RayTrace | 119.1 → 117.2 | 0.984× | 55.8 | 119.0 → 117.1 | 0.984× | 79.5 | 8.9 → 9.0 | 1.012× | 36.0 | 3.4 → 3.5 | 1.002× |
| Babel | 438.8 → 432.8 | 0.986× | 176.4 | 438.3 → 432.2 | 0.986× | 299.6 | 46.6 → 46.5 | 0.998× | 78.9 | 41.0 → 40.8 | 0.993× |
| Mustache | 55.6 → 54.8 | 0.986× | 43.8 | 55.5 → 54.7 | 0.986× | 50.4 | 8.7 → 8.4 | 0.969× | 36.2 | 3.2 → 2.8 | 0.903× |
| Acorn | 199.2 → 197.5 | 0.992× | 64.7 | 199.0 → 197.3 | 0.992× | 150.4 | 28.3 → 28.5 | 1.007× | 61.9 | 22.8 → 23.0 | 1.007× |
| Lodash | 107.4 → 106.9 | 0.996× | 78.0 | 107.3 → 106.7 | 0.995× | 95.1 | 12.0 → 12.1 | 1.008× | 41.5 | 6.4 → 6.4 | 1.000× |
| Navier–Stokes | 99.2 → 99.1 | 0.999× | 143.5 | 99.0 → 99.0 | 0.999× | 166.8 | 8.6 → 8.9 | 1.034× | 37.1 | 3.3 → 3.4 | 1.040× |
| Richards | 272.4 → 272.2 | 0.999× | 213.2 | 272.2 → 272.0 | 0.999× | 226.3 | 8.0 → 8.2 | 1.025× | 34.2 | 2.6 → 2.7 | 1.040× |

The programs whose peak grew added at most 0.3 MiB, which is 3% in the smallest ones. Marked, Prettier and Mustache need 0.3 to 0.6 MiB less.

## What changed

- **Literals and receivers.** After its guards, machine code takes a free slot from the pool and stores the fields, without a runtime call. It covers object literals with up to seven fields, arrays of up to four elements, literals with a deferred array, and the receiver of an inlined constructor. x86-64 already did this for some records. AArch64 did not.
- **Command-line allocator.** The VM's thread takes blocks of up to 32 KiB from slabs without atomic operations. When Bubali returns idle heap pages, it also returns empty slabs to the system. In a test that drops 300,000 objects with 12 fields and calls `gc()`, the process shrank to 10 MiB. The previous build stayed at 48 MiB.
- **Arenas.** The engine and its compilers use an arena for one thread, without locked instructions.

Embedders keep their own allocator and the sandbox does not use the new one. Code pages are still written once and never become writable again.

The allocator keeps up to 256 KiB of freed large blocks and drops half of them before the heap grows. In pilot runs, keeping 512 KiB at all times saved about as much CPU time but raised peak memory by 2.2%. Keeping none lost about half of the gain. Asking for huge pages from 6 MiB of heap instead of 16 MiB saved about 1% in five larger programs but added 1.6 MiB to Acorn, so that limit did not change.

## Method

- The inputs, batch sizes and harness are those of the [V8 comparison](../bubali-v8-20261229/method.md). Every run is a fresh process that checks a result signature. All of them agreed.
- Time uses 24 processes per program and engine on four logical CPUs, in random order. Each build rotated through 8 copies of its executable.
- Peak memory comes from 8 separate processes per program and engine. **The peak that Linux reports, `ru_maxrss`, is unreliable at this scale.** It was below a sample of the same process in 342 of 360 runs, by up to 1.3 MiB. These runs read `/proc/PID/status` every millisecond instead. By `ru_maxrss` the change is 1.002 [1.000, 1.009]. Earlier results in this directory used `ru_maxrss`.
- Anonymous memory excludes the pages of the executable file, which processes share and the system can drop.
- The machine has an AMD Ryzen 9 9955HX and runs Linux.

`python3 docs/results/allocation/measure.py report docs/results/allocation` checks the samples and prints every table. [measure.py](measure.py) also repeats the measurement. The samples are in [samples.jsonl](samples.jsonl).

## Checks

| Check | Result |
| --- | --- |
| Zig tests, x86-64, safe and debug | 1,231 of 1,231 engine tests in each |
| Zig tests, AArch64 under QEMU, safe and debug | 1,230 of 1,230 engine tests in each |
| Allocator tests | 7 of 7 in each of the four configurations |
| Test262, `auto` and `optimized` with `--require-native` | 103,968 variants each, no failures, no interpreter entries when optimized |
| Test262, `auto` with `--jit-background`, also with a tier threshold of 2 | 103,968 variants each, no failures |
| JavaScript tests, four modes against the interpreter | 1,152 of 1,152 |
| JavaScript tests against d8, five modes | 1,440 of 1,440 |
| JavaScript tests on AArch64 against d8, four modes | 1,152 of 1,152 |
| The same with `--jit-background` and with `--jit-background=check` | 288 of 288 each |
| Sandbox tests and 120 seconds of fuzzing | no failures |
