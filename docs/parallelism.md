# What Bubali could run on other threads

January 1, 2027. An analysis with private prototypes, at `7b0fd02`. None of the prototypes is in the source tree. [Background compilation](background-jit.md) was built later from the design below.

**82% of Bubali's elapsed time on the 15 applications is JavaScript execution**, which these threads cannot shorten. Compilation, garbage collection, parsing, startup and exit make up the rest. If all of them cost nothing, the elapsed time would drop from 1.84× to about 1.50× that of d8.

One candidate is worth a design: compiling optimized code in the background. A simulation puts it at **3.1% less elapsed time for about 1.2% more CPU**. The cheap prototypes of a parallel sweep and early parsing did not pay for their threads.

## Where the gap comes from

The workloads, inputs and CPUs are those of the [published comparison](results/bubali-v8-20261231-3/README.md). Ratios are geometric means of per-application medians. Brackets hold 95% bootstrap intervals over processes.

| d8 setting | d8 elapsed against its default | d8 CPU against its default |
| --- | ---: | ---: |
| `--single-threaded` | 1.433× [1.419, 1.459] | 0.907× |
| Background compilation off | 1.400× [1.380, 1.414] | 0.951× |
| `--single-threaded-gc` | 1.064× [1.049, 1.079] | 0.975× |
| Default, pinned to one CPU | 1.515× [1.494, 1.532] | 0.949× |

- In its default mode d8 spends 37% of its CPU time outside the main thread, from 8% on Richards to 69% on Splay. Almost all the benefit comes from compiling in the background.
- **Against single-threaded d8, Bubali takes 1.284× as long** [1.272, 1.296]. Threads explain a factor of 1.43 and this remainder explains the rest of the 1.84×.
- Threads help d8 more than they could help Bubali, because d8 compiles much more. Bubali's optimizer takes 4.3% of its elapsed time.
- With both engines pinned to one CPU, this session measured 1.217×. The published run has 1.214×.

## Where Bubali's main thread spends its time

A private build read the time stamp counter at each phase change. Each column excludes nested phases. Its total time was within 0.3% of the ordinary build. Values are percentages of elapsed time. Page faults count toward the phase that caused them. Kernel time averages 3.1%.

- **Load** reads, parses and compiles whole scripts to bytecode. **Lazy** compiles functions on their first call.
- **Optimizer** includes installing machine code and compiling regular expressions.
- **Other** covers process startup, engine startup and exit.

| Application | ms | Load | Lazy | Baseline JIT | Optimizer | Minor GC | Major mark | Major sweep | Other | Execution |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Acorn | 203.4 | 1.7 | 1.2 | 0.2 | 12.7 | 2.4 | 1.5 | 1.0 | 1.3 | 78.0 |
| Babel | 443.0 | 9.3 | 3.0 | 0.1 | 7.6 | 4.4 | 2.9 | 0.9 | 1.3 | 70.6 |
| DeltaBlue | 132.3 | 0.5 | 0.3 | 0.1 | 8.2 | 5.4 | 0.5 | 0.3 | 1.1 | 83.7 |
| Handlebars | 120.0 | 2.0 | 4.0 | 0.1 | 1.9 | 4.2 | 0.5 | 0.3 | 1.3 | 85.7 |
| Lodash | 108.8 | 3.6 | 0.7 | 0.1 | 1.3 | 4.8 | 0.9 | 0.4 | 1.7 | 86.6 |
| Marked | 166.7 | 0.9 | 0.6 | 0.1 | 2.8 | 5.1 | 1.1 | 1.2 | 0.9 | 87.3 |
| Mustache | 56.0 | 1.5 | 0.6 | 0.2 | 1.4 | 3.2 | 0.3 | 0.2 | 1.8 | 90.8 |
| Navier–Stokes | 99.6 | 0.5 | 0.5 | 0.1 | 1.1 | 0.1 | 0.0 | 0.0 | 1.4 | 96.2 |
| Pako | 169.1 | 1.3 | 1.2 | 0.1 | 4.3 | 1.2 | 0.2 | 0.1 | 1.0 | 90.6 |
| Prettier | 270.2 | 4.5 | 5.9 | 0.2 | 7.0 | 4.4 | 2.0 | 1.0 | 1.2 | 73.7 |
| RayTrace | 119.5 | 0.6 | 0.4 | 0.1 | 4.8 | 5.7 | 0.9 | 0.4 | 1.2 | 86.1 |
| React | 81.3 | 3.4 | 0.9 | 0.1 | 2.0 | 3.6 | 1.0 | 1.1 | 1.7 | 86.2 |
| Richards | 273.2 | 0.2 | 0.1 | 0.0 | 0.9 | 0.2 | 0.0 | 0.0 | 0.5 | 98.1 |
| Splay | 129.2 | 0.4 | 0.3 | 0.1 | 1.7 | 4.4 | 16.0 | 14.3 | 4.6 | 58.2 |
| TypeScript | 379.3 | 21.1 | 3.4 | 0.1 | 14.2 | 2.0 | 3.2 | 1.0 | 2.1 | 53.0 |
| **Mean** | | **3.4** | **1.5** | **0.1** | **4.8** | **3.4** | **2.1** | **1.5** | **1.5** | **81.6** |

Removing a phase completely would give these elapsed ratios against d8. They are upper limits, not forecasts.

| Removed | Elapsed time saved | Ratio to d8 |
| --- | ---: | ---: |
| All compilation to machine code | 5.0% | 1.75× |
| All garbage collection | 7.4% | 1.71× |
| All parsing and bytecode | 5.2% | 1.75× |
| All of these, plus engine startup and teardown | 18.9% | 1.50× |

Most units of work are too small to hand to another thread:

- A minor collection marks for 1–132 µs and sweeps for 6–55 µs on average. Waking a thread costs a similar amount.
- An optimized compilation averages 17–124 µs. It can wait in a queue while the main thread runs on.
- Only Splay and TypeScript have major collections that mark for more than 1 ms on average.

## Candidates

"Measured" used a working prototype, with every result signature checked. "Simulated" and "estimated" did not run the real design.

| Candidate | Elapsed | CPU | Risk | Effort | Basis |
| --- | ---: | ---: | --- | --- | --- |
| Optimizing JIT in the background | −3.1% | +1.2% or more | High | Large | Simulated |
| Concurrent or parallel marking in major collections | −0.9% | + | High | Large | Estimated at half the mark time of five applications |
| Splitting the parse of one large script | −0.9% | + | Medium | Large | Estimated at half the parse time of three applications |
| Parsing later files early | −0.2% | +0.5% | Low | Small | Measured, within noise |
| Parallel sweep in major collections | **+1.3%** | **+2.4%** | Medium | Medium | Measured, slower |
| Parallel minor collections | none | + | High | Large | The pauses are too short |
| Background baseline JIT | under 0.2% | + | High | Large | The whole tier takes 0.1% |
| Skipping teardown at exit | 0.0% | 0.0% | Low | Small | Measured, no threads |
| Keeping freed 32 KiB–1 MiB blocks | 0.0% | 0.0% | Low | Small | Measured, no threads. Pako −2.9% |

The prototypes shared one executable with a switch for each feature, because moving code or fields changes some applications by several percent. Each setting ran seven times per application. That run had wide intervals of about ±2%, so it cannot resolve differences below 1%. For the sweep, only the CPU increase lies outside its interval.

### Optimizing JIT in the background

**How it was simulated.** When a function became hot, the build compiled it and discarded the result, and subtracted that time. The function then stayed in its lower tier for as long as the compilation had taken, with one job at a time and about 24 µs to wake a thread. The final compilation was also subtracted. Nine runs per application gave 0.969× [0.966, 0.972] of the elapsed time.

- TypeScript gained 10.5%, Acorn 6.8%, Prettier 5.3% and Babel 5.1%. Lodash, Marked and React stayed within 1%.
- Doubling the latency cut the gain to 1.6%.
- Lowering the optimization threshold from 32 to 8 brought it only to 3.7%, against 3.3% at the usual threshold in that run. Cheaper compilation does not open up much more optimization.
- The simulation leaves out copying state, synchronization, and contention for caches and memory. Expect less than 3.1%.

**Why it is not cheap.** [`jit.compile`](../src/jit.zig) alternates analysis and emission. It reads live bytecode feedback, property caches, shapes, prototypes and realm state, and it registers watchers. The main thread changes all of these. Building the [inline graphs](../src/jit_inline.zig) takes 43% of the optimizer's time, [lowering](../src/jit_inline_lower.zig) 12% and the rest of `compile` 45%. Moving only the lowering would save about 0.5%.

A safe version needs these parts:

1. A snapshot of the bytecode, feedback and heap facts that a compilation reads, taken on the main thread. Its cost decides whether the idea works.
2. A compiler that reads only the snapshot and allocates from its own arena. The graph builder already takes the engine as `*const`.
3. A check of every recorded revision, shape and protector on the main thread before installing the code. Stale results are dropped.
4. GC roots for values in a queued job, and a way to cancel jobs when a program or engine goes away.
5. A deterministic mode that compiles on the main thread, for tests, fuzzing and `--jit=optimized`.

### Garbage collection

The prototype divided the survivors of a major sweep among three threads. It left freeing to the main thread, because the pools have no locks. Splay's major sweeps went from about 19 to 27 ms. Splay frees 1.3 million objects in 11 major collections, so the serial part dominates, and sharing headers moves their cache lines between cores.

A concurrent sweep that helps would have to free whole pages without visiting each object. That needs mark bits outside the objects and a heap without the global allocation index. Such a change could also save CPU on one thread, so it deserves a study of its own. Concurrent marking also needs a write barrier for every store while marking runs, in both JIT backends.

### Parsing

The prototype parsed the second and later files on a helper thread. Prettier, with two large files, gained 3.5%. Most applications load one large file, and the main thread needs it immediately. The parser and bytecode compiler keep no global mutable state, so this was easy to separate. A release version would also have to notice when an earlier script rewrites a later file.

To split one file, helpers could check function bodies from guessed starting points, and the main thread would use a result only if its grammar context matched. Mainly TypeScript and Babel would benefit, with 58 and 27 ms of parsing.

## Sandbox and embedding

- A sandboxed script without workers cannot create threads. Allowing them would widen the [system call filter](../src/sandbox_main.zig) and expose the compiler to data races under attack. **Helper threads should stay off in the sandbox.**
- Engines with a fuel, heap or processor time limit should also stay single-threaded, so that their limits cover all the work.
- Embedders should opt in. Today one thread owns an engine and its allocator.
- Every shared structure needs testing with a race detector. The [differential checks](testing.md) cannot be relied on to find races.

## Recommendation

1. **Keep improving execution on the main thread.** It has 82% of the time. It is also the only route that helps on one CPU, in the sandbox and for CPU time.
2. **Measure the snapshot for background compilation** before building the rest. Record what a compilation reads and time the copy. Continue only if the copy costs less than a quarter of the compilation. Otherwise the expected gain falls toward 2%.
3. **Build background compilation** if that step passes, for the command line first and off by default until race testing is done.
4. **Study page-level sweeping with separate mark bits** as a single-threaded improvement. Decide on concurrent sweeping and marking afterwards.
5. **Do not pursue** parallel minor collections, a background baseline JIT, the parallel sweep tried here or early parsing of later files.

Background compilation alone would bring the elapsed ratio from 1.84× to about 1.79×. Parity needs faster generated code.

## Limits of this study

- One machine, an AMD Ryzen 9 9955HX, with CPUs 8–11 for the four-CPU runs. Shared caches and wake-up times differ elsewhere.
- Three to nine processes per setting, fewer than the 11 of a published comparison.
- The prototypes passed the result signatures of the 15 applications only. They did not run the test suites, Test262 or a race detector.
- d8's time outside the main thread was sampled from `/proc` every 0.5 ms.
