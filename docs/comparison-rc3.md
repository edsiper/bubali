# Which engine ran these programs fastest?

**V8 led all ten warm libraries and all five Octane workloads. Between Bubali and Bump Rust, Zig beat Rust on the same 45 of 59 workloads in both single-CPU runs.** Each run gave V8 29 wins, Zig 18 and Rust 12.

The choice depends on which work matters.

* For repeated use of JavaScript libraries, V8 was 11.04× faster than Zig by geometric mean. Zig was 7.15× faster than Rust.
* For short scripts, Zig started in 1.78 ms, Rust in 4.17 ms and V8 in 9.36 ms. Zig had the lowest median peak memory on 51 of 59 workloads. V8 still led seven of ten library loads when the first operation was included.
* Rust led both recursive JavaScript tests, both sums and the object field update loop. It also had the best geometric mean on the six WebAssembly cases.

[Open the interactive comparison](results/rc3/index.html) to see all three engines together or choose a pair. The [raw records, build identifiers and method](results/rc3/README.md) identify the snapshots. Bubali and Bump Rust were both in development on 20 December 2026. The Rust snapshot was taken at 14:22 UTC. The V8 shell was standalone [d8](https://v8.dev/docs/d8) 16.2.68.

## Performance by workload

The main table uses the [first run on CPU 2](results/rc3/pinned.tsv), which had lower median variation than the [repeat](results/rc3/repeat.tsv) for all three engines. Each ratio names the faster engine and gives the geometric mean of the per-workload speed ratios. A speed ratio of 2× means the faster engine took half the time. Startup is separate. The rows for smaller selections overlap the full microbenchmark row.

| Group | Cases | Fastest Zig / Rust / V8 | Zig vs Rust | Zig vs V8 |
| --- | ---: | ---: | ---: | ---: |
| Zig microbenchmarks | 15 | 8 / 6 / 1 | Zig 1.13× | Zig 4.44× |
| Rust microbenchmarks | 13 | 6 / 4 / 3 | Zig 1.07× | Zig 2.23× |
| All microbenchmarks | 28 | 14 / 10 / 4 | Zig 1.10× | Zig 3.23× |
| Excluding both sums | 26 | 14 / 8 / 4 | Zig 1.17× | Zig 2.28× |
| Also excluding the arithmetic callback | 25 | 13 / 8 / 4 | Zig 1.11× | Zig 1.92× |
| Also excluding temporary allocation, property updates and both recursive cases | 21 | 12 / 5 / 4 | Zig 1.42× | Zig 1.84× |
| Warm libraries | 10 | 0 / 0 / 10 | Zig 7.15× | V8 11.04× |
| Library load and first use | 10 | 3 / 0 / 7 | Zig 3.38× | V8 1.33× |
| Octane subset | 5 | 0 / 0 / 5 | Zig 3.29× | V8 11.17× |
| WebAssembly | 6 | 1 / 2 / 3 | Rust 1.33× | V8 1.10× |

The microbenchmarks show what happens when a compiler recognizes a particular loop or call pattern. For example, Bubali can [sum a polynomial exactly](engine.md) without visiting each iteration. The arithmetic callback took 154 ns on Zig, 763 ns on Rust and 25,271 ns on V8. The opposite result appears in the recursive JavaScript case, where Rust took 746 ns and Zig took 14,514 ns. The smaller selections show how strongly those patterns affect the average.

With all 59 cases weighted equally, V8 was 1.12× faster than Zig and Zig was 1.93× faster than Rust. Small tests account for 28 of the 59 cases and warm libraries for ten. For services that parse, transform or render data, the library rows are more informative.

## Selected median times

| Operation | Zig | Rust | V8 |
| --- | ---: | ---: | ---: |
| Launch, print and exit | 1.78 ms | 4.17 ms | 9.36 ms |
| Load Mustache and render once | 10.17 ms | 44.60 ms | 16.58 ms |
| Mustache after warmup | 1.74 ms | 9.32 ms | 0.16 ms |
| Marked after warmup | 5.11 ms | 40.30 ms | 0.64 ms |
| Acorn after warmup | 68.94 ms | 720.47 ms | 4.02 ms |
| Pako after warmup | 5.10 ms | 70.86 ms | 0.86 ms |
| TypeScript after warmup | 66.44 ms | 349.80 ms | 6.56 ms |
| Richards | 729.98 µs | 2,718.95 µs | 42.52 µs |
| Mixed Map keys | 18.85 µs | 66.67 µs | 22.56 µs |
| JSON on Zig's workload | 18.70 µs | 24.67 µs | 29.43 µs |
| JSON on Rust's workload | 8.50 µs | 18.87 µs | 13.23 µs |
| Property updates | 20.36 µs | 1.45 µs | 26.69 µs |
| WebAssembly recursion | 9.37 µs | 5.56 µs | 4.74 µs |
| JavaScript and WebAssembly calls | 1.63 µs | 0.64 µs | 2.23 µs |

Zig led the first use of Marked, Mustache and Pako. V8 overtook Zig on all three once the libraries were loaded. Rust won WebAssembly SIMD and calls between JavaScript and WebAssembly. V8 won WebAssembly integer arithmetic, the stencil and recursion. The oscillator result was close enough to depend on how the trials were summarized.

## Repeatability and memory

The two pinned runs agreed on 57 of 59 time leaders. Zig and V8 traded places on `rust/bitwise` and `rust/denseArray`. Both first-run gaps were under 1%. Requiring the runner-up to take at least 5% longer in both runs left 51 clear leads across the two runs, with 25 for V8, 16 for Zig and ten for Rust. This is a descriptive threshold.

The oscillator illustrates the value of the [paired trial counts](results/rc3/pinned.tsv). Zig had the lowest median time at 103.30 µs. V8 had a higher median of 105.77 µs, yet ran faster than Zig in five of the seven paired trials. The overall median for one engine can come from a different trial than the median for another engine.

The typical median absolute deviation as a share of the median time was 1.05% for Zig, 1.00% for Rust and 0.99% for V8 on the first run. It rose to 3.15%, 3.25% and 2.62% on the repeat. The [first sensitivity check](results/rc3/pinned-sensitivity.tsv) and [second check](results/rc3/repeat-sensitivity.tsv) excluded an entire matched trial when any of the three warm processes took more than 1.2 times its process CPU time. Removing five of 343 triples in the first run and 12 in the second changed no head-to-head winner. The main tables retain every trial.

The two pinned runs agreed on the lowest peak resident memory for all 59 workloads. Zig led 51 cases, Rust five and V8 three. At startup the median peaks were 4.34 MiB, 13.82 MiB and 16.54 MiB, respectively. Peak RSS measures the entire process, including code, libraries and heap.

## What changed with all CPUs available?

In the [unrestricted run](results/rc3/all.tsv), V8 led 33 workloads, Zig 14 and Rust 12. V8 was 1.22× faster than Zig across all 59 cases. Zig was 1.92× faster than Rust. Startup took 2.48 ms for Zig, 4.33 ms for Rust and 9.62 ms for V8.

| Group | Fastest Zig / Rust / V8 | Zig vs Rust | Zig vs V8 |
| --- | ---: | ---: | ---: |
| All microbenchmarks | 13 / 10 / 5 | Zig 1.10× | Zig 3.27× |
| Same 21-case selection as above | 11 / 5 / 5 | Zig 1.42× | Zig 1.89× |
| Warm libraries | 0 / 0 / 10 | Zig 7.29× | V8 13.23× |
| Library load and first use | 1 / 0 / 9 | Zig 3.21× | V8 1.89× |
| Octane subset | 0 / 0 / 5 | Zig 3.28× | V8 11.76× |
| WebAssembly | 0 / 2 / 4 | Rust 1.33× | V8 1.10× |

The biggest shifts in first use were Marked and Pako. V8 finished Pako in 25.57 ms with all CPUs available, compared with 46.23 ms and 47.75 ms on one CPU. Zig took 40.83 ms, 38.73 ms and 41.58 ms in those same runs. Zig still finished Mustache first. For warm TypeScript, V8 went from 6.56 ms and 6.72 ms to 3.16 ms. Zig took between 66.44 and 67.33 ms in all three runs. The comparison allows worker threads to use more cores and also changes the scheduling environment.

The [three-run check](results/rc3/repeatability.tsv) found the same time leader for **54 of 59 workloads**. V8 led 28 consistently, Zig 14 and Rust 12. On 49 of those workloads the runner-up took at least 5% longer in every run. Zig beat Rust in 44 cases across all three runs, and Rust beat Zig in 14. Only the oscillator changed their order. All three engines finished that test within 0.7% of each other with all CPUs available.

Zig used the least peak memory in the same 50 cases across the three runs. Splay was the only workload to change memory leaders, with V8 using 154,640 KiB and Zig using 155,356 KiB on the unrestricted run.

## Temporary arrays and retained objects

The [allocation experiment](results/rc3/allocations.tsv) builds 512 records and adds their coordinates. The first three cases let the engine compute the sum without keeping an array. The last publishes the array globally and checks that successive calls produce distinct records. Each number is the median time in microseconds per complete call.

| Consumer | Zig | Rust | V8 |
| --- | ---: | ---: | ---: |
| Immediate `for…of` loop | **0.179** | 3.587 | 2.139 |
| Immediate indexed loop | **0.155** | 3.120 | 1.707 |
| Fractional coordinates | **0.644** | 3.590 | 2.209 |
| Keep the array accessible | 5.738 | 306.235 | **2.306** |

Zig's [optimizer](../src/jit_fusion.zig) can replace temporary records with arithmetic. Once the records had to remain accessible, Zig's time grew by 32× and V8 led by 2.49×. All 84 launches passed. The earlier [allocation experiment](results/allocations/README.md) found the same change in ranking.

## Array searches

The [five search controls](results/rc3/searches.tsv) alternate a hit with a miss on arrays created before timing. Each of the 105 launches checked both results. The first four cases search 4,096 entries. The last uses seven mixed values and a negative starting index. Median times below are in nanoseconds per search.

| Search | Zig | Rust | V8 |
| --- | ---: | ---: | ---: |
| Numbers with `indexOf` | **298.83** | 23,400.35 | 1,649.21 |
| Object identity with `lastIndexOf` | **294.59** | 213,102.18 | 8,018.19 |
| Undefined and NaN with `includes` | **434.87** | 27,573.66 | 1,232.70 |
| Strings with `indexOf` | **3,087.50** | 25,964.74 | 14,834.82 |
| Short mixed array with `indexOf` | 43.22 | 432.13 | **4.85** |

Zig led the four long searches, with the biggest gap on reverse identity search. V8 led the short search by 8.91× over Zig. The [search implementation](../src/array_search.zig) uses vector comparisons for numbers and identities. At seven elements there is much less work over which to spread the call and argument checks. These five cases are separate from the 59-workload results.

## JIT controls

[All 942 control launches](results/rc3/jit.tsv) passed. Each engine's normal configuration beat its own interpreter configuration on all 28 microbenchmarks by median time. In paired trials Zig and Rust each won 140 of 140 with JIT enabled. V8 won 139 of 140.

| Selection | Zig speedup | Rust speedup | V8 speedup |
| --- | ---: | ---: | ---: |
| All 28 microbenchmarks | 249.63× | 531.58× | 8.70× |
| Excluding both sums | 161.65× | 329.76× | 8.20× |
| Also excluding the arithmetic callback | 127.24× | 276.22× | 7.75× |
| Also excluding temporary allocation, property updates and both recursive cases | 110.68× | 183.54× | 7.08× |

These ratios divide interpreter time by normal time within each engine. A large ratio can reflect a slower interpreter or a shortcut in the optimized version. For example, the speedup on Zig's sum workload was 127,447× for Bubali and 599,144× for Bump Rust. The direct measurements of the optimized versions were 126 ns and 48 ns per operation in the main run.

## What changed since the previous comparison?

Rust closed several large gaps from the [second comparison](comparison-rc2.md), taking the lead on both sums, both recursive JavaScript workloads and property updates. On the [same pinned workloads](results/rc2/repeat.tsv), its median time for Zig's recursive case fell by a factor of 85. Zig's arithmetic callback improved by a factor of 215 and its temporary object workload by a factor of 78. Across the warm library suite V8's advantage over Zig narrowed from 13.14× to 11.04×.

These comparisons span separate builds and times on a shared machine. V8 used the same executable throughout, yet its own timings also varied. The [earlier results](comparison.md) remain available so each result can be traced back to its inputs.

## Correctness and scope

The [validation report](validation-rc3.md) covers all three versions. The Bubali and Bump Rust snapshots both passed the same 103,968 Test262 variants. Zig repeated the suite across five configurations including frequent collection with optimization. It passed all 519,840 executions. Each of its JIT configurations recorded zero interpreter entries and zero compilation fallbacks.

The optimization-status suite matched 252 of 297 expectations for the measured Zig build, 294 for Rust and 290 for d8. These tests observe when an engine chooses to compile or discard optimized code. They are distinct from the correctness checks and time measurements. Later development builds can make different decisions.

The host was a shared Linux x86-64 system with an AMD Ryzen 9 7940HS and 16 hardware threads. All 5,217 launches passed across the six experiments, which recorded 27,132 timed batches in fresh processes. The driver randomized their order, checked output signatures and took the median of process medians. Each warm process used at least 250 ms of warmup and seven timed batches targeting 100 ms each. Startup used 41 fresh processes per engine, and each main workload used seven. See [how to reproduce the comparison](benchmarks.md) for the exact commands, data sources and treatment of time and memory.

The [Octane subset](https://github.com/chromium/octane) measures five classic JavaScript programs. V8 [retired Octane](https://v8.dev/blog/retiring-octane) as a broad indicator of web performance. These results describe the tested scripts on this host. They cannot establish universal conformance, performance on arbitrary applications or parity with all V8 optimizations.
