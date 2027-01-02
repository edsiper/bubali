# Where Bubali loses time to V8

January 1, 2027. An analysis of `db67830` with private instrumented builds. Item 3 with a new allocator was [merged afterwards](results/allocation/README.md). Nothing else here is implemented.

**Bubali's largest loss is in native helpers called from optimized code, followed by the quality of the optimized code itself.** Functions reach the optimizer early and stay there. Earlier tier-up could save at most 1.6%. Repeated deoptimization costs about 0.3%.

| Main-thread time, 15 applications added | Bubali ms | d8 ms | Share of the 1,263 ms gap |
| --- | ---: | ---: | ---: |
| Native helpers, builtins and runtime | 999 | 441 | **44%** |
| JIT code | 1,076 | 711 | **29%** |
| Compilation to machine code | 173 | 16 | 12% |
| Garbage collection | 259 | 108 | 12% |
| Parsing and bytecode | 190 | 185 | 0.5% |
| Startup and the rest | 28 | | 2% |

V8 does not need its top compiler to win. **With TurboFan off, d8 took 1.13× its default time and used 0.91× the CPU.** Bubali takes 1.63× as long as that configuration. Ordinary native code with good inline caches, calls and allocation would close most of the gap.

## CPU time and elapsed time

Bubali took 1.85× the elapsed time and 1.20× the CPU of d8 in this session. The [published run](results/bubali-v8-20261231-3/README.md) has 1.84× and 1.19×.

- **Bubali does not wait.** Over all 15 programs its elapsed and CPU times differ by 3 ms. It runs on one core, with compilation (5.1%) and garbage collection (9.0%) on the main thread.
- **d8 overlaps work.** It keeps 1.53 CPUs busy on average. Of the 1,263 ms gap, about 410 ms is extra CPU in Bubali and 850 ms is d8 work that runs at the same time as its main thread.

| Comparison | Elapsed | CPU |
| --- | ---: | ---: |
| Bubali / d8 | 1.848× | 1.203× |
| d8 `--single-threaded` / d8 | 1.441× | 0.909× |
| d8 without concurrent recompilation / d8 | 1.381× | 0.959× |
| **Bubali / d8 `--single-threaded`** | **1.282×** | 1.322× |
| Both on one CPU | 1.211× | 1.248× |
| Bubali `--jit-background` / d8 | 1.803× | 1.256× |

Threads explain a factor of 1.44 and slower main-thread work explains 1.28. Concurrent compilation accounts for most of the first factor. Bubali has less to gain from threads because it compiles less. Its background JIT saves 2.4%. Any main-thread improvement lowers CPU and elapsed time by the same percentage.

## Time by tier

Percentages of CPU samples, ordered by the published elapsed gap. Helpers are grouped by the tier of the frame that called them.

| Application | Gap | Optimized code | Helpers from optimized | Baseline and interpreter, with helpers | RegExp code | Compile | GC | Parse |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Acorn | 2.96× | 31.1 | 36.8 | 4.4 | 0.1 | 13.3 | 10.5 | 2.6 |
| Marked | 2.51× | 13.0 | 66.4 | 2.5 | 4.2 | 3.7 | 8.1 | 1.7 |
| DeltaBlue | 2.51× | 62.8 | 17.0 | 1.5 | | 8.9 | 8.9 | 0.6 |
| React | 2.50× | 31.1 | 52.3 | 2.7 | | 2.2 | 6.2 | 4.5 |
| Babel | 2.50× | 16.4 | 42.1 | 7.5 | | 7.0 | 14.2 | 11.3 |
| Prettier | 2.47× | 23.8 | 39.3 | 7.0 | | 7.5 | 11.7 | 9.4 |
| TypeScript | 2.19× | 20.1 | 23.5 | 9.4 | | 12.9 | 9.5 | 22.7 |
| RayTrace | 2.12× | 64.2 | 17.0 | 3.5 | | 5.8 | 8.9 | 0.4 |
| pako | 2.04× | 72.4 | 14.0 | 4.1 | | 5.0 | 1.5 | 2.5 |
| Handlebars | 1.86× | 17.6 | 61.3 | 4.2 | | 3.0 | 6.5 | 6.4 |
| Lodash | 1.37× | 37.4 | 45.9 | 1.5 | 0.2 | 1.7 | 8.1 | 4.2 |
| Richards | 1.28× | 96.3 | 1.6 | 0.2 | | 0.9 | 0.4 | 0.2 |
| Mustache | 1.27× | 33.4 | 56.9 | 2.3 | | 1.7 | 3.8 | 1.2 |
| Splay | 1.25× | 33.5 | 23.8 | 0.6 | | 1.8 | 35.9 | 0.5 |
| Navier–Stokes | 0.69× | 90.2 | 6.3 | 0.8 | | 1.5 | 0.2 | 0.7 |
| **Mean** | | **42.9** | **33.6** | **3.4** | **0.3** | **5.1** | **9.0** | **4.6** |

### Tier-up

- Functions spend 1.6% of the time in lower tiers before their first optimized version. Prettier has the most, 3.9%. This is the ceiling for a faster tier-up.
- Functions that are never optimized take 1.1%. Most of it is the large initializers in TypeScript (5.7%) and Babel (3.9%), which run once.
- The functions behind 90% of the optimized time were compiled in the first 14% of the run in 11 of 15 programs. TypeScript, pako, Prettier and Babel took 29–43% because their work moves through phases.

### Deoptimization and recompilation

| Application | Side exits per run | Main site | Recompiled images | Recompilation, % of time |
| --- | ---: | --- | ---: | ---: |
| Acorn | 308 | `finishNodeAt` field writes and several calls | 89 of 234 | **8.3** |
| DeltaBlue | 262 | Constructor calls inlined in `UnaryConstraint`, `chainTest` and `projectionTest` | 27 of 81 | **4.4** |
| RayTrace | 641 | Constructors in `testIntersection` and `intersect`, inlined in `rayTrace` | 6 of 46 | **4.1** |
| TypeScript | 325 | Spread over many functions | 172 of 1,137 | 3.7 |
| Babel | 249 | Spread. One function of 473 instructions was compiled 24 times | 227 of 910 | 2.5 |
| Prettier | 516 | `getValue` in `G`, 322 times | 104 of 602 | 2.1 |
| pako | 90 | `fill_window` in `deflate_slow` | 36 of 103 | 2.0 |
| Handlebars | 1,851 | Computed read in `lookupProperty`, 375 times at each of several call sites | 20 of 73 | 1.1 |
| Lodash | 850 | One computed read | 8 of 70 | 0.1 |
| Mustache | 492 | `lookup` in `escapedValue` and `renderSection` | 5 of 27 | 0.3 |

The rest of the call runs in a lower tier after a side exit. That takes 1.1% on RayTrace and Handlebars and under 0.7% elsewhere. Recompilation costs more, 2.0% on average. The main triggers are a new receiver shape at an already optimized read and a repeated side exit from an inlined call.

## What the helpers do

| Group | Bubali, mean % | Bubali ms | d8 ms | Most affected |
| --- | ---: | ---: | ---: | --- |
| Property access | 6.8 | 211 | 83 | Handlebars 18.5, Babel 15.9, Prettier 11.2, Mustache 10.8, Marked 10.7 |
| JS calls | 6.0 | 180 | 31 | React 18.4, Acorn 13.1, Prettier 10.5, Lodash 9.4, Babel 9.3 |
| Allocation and initialization | 5.9 | 151 | 23 | Splay 13.4, DeltaBlue 10.6, RayTrace 10.4, Mustache 8.7 |
| Strings | 5.2 | 102 | 34 | Handlebars 17.5, Mustache 17.4, Marked 10.4, React 8.0 |
| Other builtins | 4.6 | 125 | 30 | Lodash 16.5, Marked 10.9, Babel 7.9 |
| RegExp | 3.4 | 67 | 30 | Marked 24.4, Mustache 11.4, Handlebars 10.1 |
| Generic opcode handlers | 2.1 | 77 | | Prettier 6.6, Babel 5.8 |
| Comparisons and type tests | 1.1 | 30 | 4 | React 4.8 |
| Fixed native loops | 1.1 | 23 | | pako 10.7, Navier–Stokes 4.3 |
| Backedge polls | 0.5 | 11 | | Mustache 2.3 |

d8 also spent 169 ms in C++ code that its profiler does not divide into these groups, so its rows are lower bounds.

**Property access.** Each site keeps up to four prototype paths, and own fields also have a small table per site. Nothing is shared between sites. Past those limits, or with a receiver in dictionary mode, a helper often searches by name. Adding a property to a function object is never cached. Handlebars does that for every block, in a function that takes 14% of its time.

| Application | Slow reads per run | Prototype cache full | Receiver in dictionary mode |
| --- | ---: | ---: | ---: |
| Babel | 1,389,000 | 22% | 35% |
| Prettier | 772,000 | 20% | 23% |
| Acorn | 327,000 | 35% | 29% |
| Marked | 318,000 | 33% | 33% |
| TypeScript | 212,000 | 2% | 35% |

**JS calls.** Calls that are not inlined enter [`enterKnown`](../src/execution.zig), a Zig function that checks state, clears registers and fills a frame before jumping to the callee. React makes 1.07 million of these calls per run, Babel 2.5 million and TypeScript 2.3 million. Each takes about 13–16 ns without the callee's own work.

**Allocation.** Constructors, literals, arrays and closures usually call a helper even when a free slot is available.

**RegExp.** Patterns the native matcher rejects run in the backtracking interpreter. It takes about 9% of Marked.

## What the optimized code does

Only inlined regions and certain loops use SSA form and registers. **Other bytecode is compiled one instruction at a time, with values stored in the frame in memory.** That template code takes 24.2% of the time and inlined regions take 18.7%. In the library applications, template code usually dominates.

Instruction samples in optimized code, as a percentage of all time. A sample can land one instruction late.

| Kind | % | What it shows |
| --- | ---: | --- |
| Branches, including compare-and-branch pairs | 11.7 | Long comparison chains, mostly in Richards, DeltaBlue and pako |
| Register moves | 6.1 | Values move between general and floating-point registers |
| Frame and spill memory | 6.9 | Template code stores each result in the frame |
| Guards | 4.4 | Shape and type checks repeated between template instructions |
| Heap loads and stores | 5.4 | Useful work in Navier–Stokes, mostly |
| Tags and constants | 2.4 | The object tag is subtracted again before each field access |
| Integer and double conversion | 0.7 | Numbers are always doubles, so `x & 1` converts both ways. pako 4.0 |

Hot code in Richards shows the SSA side of this. Object pointers stay in floating-point registers, and each use moves one back and removes its tag.

## Microbenchmarks

Best of five batches on one pinned CPU, in nanoseconds per operation including the loop. They test the explanations above and are not a result for whole programs.

| Operation | Bubali | d8 | d8 without TurboFan |
| --- | ---: | ---: | ---: |
| `s += a[i & 15].x`, one shape | 4.4 | 0.5 | 1.1 |
| The same with 16 shapes | 7.6 | 2.0 | 2.5 |
| Prototype read, 2 prototypes | 6.4 | 0.4 | 0.8 |
| Prototype read, 16 prototypes | **33.0** | 4.1 | 4.3 |
| Own read, 16 dictionary objects | **29.5** | 1.1 | 2.0 |
| JS call in a recursive tree walk | 11.9 | 2.1 | 1.9 |
| Allocate `{a, b, c}` | 15.2 | 4.0 | 4.4 |
| Allocate `[x, y, z]` | 19.3 | 4.9 | 4.8 |
| Allocate a closure and its variable | **35.6** | 5.4 | 6.1 |
| Two integer field updates | 6.6 | 1.1 | 1.1 |
| Append to a string | 23.4 | 2.1 | 2.4 |

## Ranked improvements

**Gains are estimates.** Each range assumes the fraction of its measured time in the fourth column can be removed. Those fractions are judgments. The ceiling is the geometric mean saving if that time cost nothing. Elapsed time and CPU would fall equally, since all of it is on the main thread.

The order weighs gain against effort and risk.

| # | Improvement | Time and CPU | Fraction assumed | Ceiling | Effort | Risk | Helps most, midpoint estimate |
| ---: | --- | ---: | ---: | ---: | --- | --- | --- |
| 1 | **Shared cache for megamorphic reads and writes**, including prototypes and dictionary objects | **−2.3 to −4.3%** | 30–55% | 7.9% | Medium | Medium | Handlebars 8%, Babel 8%, Prettier 6%, Marked 5%, Mustache 5% |
| 2 | **Enter known JS functions directly from machine code** | **−1.7 to −3.0%** | 40–70% | 4.4% | Medium to large | Medium to high | React 8%, Acorn 6%, Prettier 4%, TypeScript 4%, Babel 3% |
| 3 | **Allocate records, short arrays, closures and variable cells in machine code** | **−1.5 to −3.0%** | 25–50% | 6.0% | Medium | Medium | Splay 5%, DeltaBlue 4%, RayTrace 4%, Mustache 3%, Marked 3% |
| 4 | Fewer recompilations: batch new shapes, limit repeats per function | −0.6 to −1.2% | 30–60% | 2.1% | Small to medium | Low | Acorn 4%, DeltaBlue 2%, RayTrace 2%, TypeScript 2% |
| 5 | **SSA and register allocation for whole functions** | **−2.6 to −6.1%** | 15–35% | 17.5% | Very large | High | React 7%, Navier–Stokes 7%, Mustache 6%, Acorn 6%, RayTrace 6% |
| 6 | Better SSA code: 32-bit integers, untagged pointers in general registers, simpler branches | −1.9 to −4.9% | 10–25% | 29.2% | Large | High | Richards 17%, DeltaBlue 9%, RayTrace 7% |
| 7 | Garbage collector: mark bits outside objects and page-level sweeping | −1.4 to −2.7% | 15–30% | 9.4% | Large | High | Splay 8%, Babel 3%, Prettier 3%, Acorn 2% |
| 8 | Fast paths for common builtins, type tests and generic opcodes | −1.1 to −2.5% | 15–35% | 7.2% | Medium, in small steps | Low | Lodash 5%, Marked 3%, React 3%, Babel 3% |
| 9 | Cheaper short strings and appends | −0.8 to −1.8% | 15–35% | 5.3% | Medium | Medium | Handlebars 4%, Mustache 4%, Marked 3% |
| 10 | RegExp: compile more patterns, cheaper calls to `replace` and `test` | −0.7 to −1.6% | 20–45% | 3.7% | Medium | Medium | Marked 8%, Mustache 4%, Handlebars 3% |
| 11 | Faster inline graph construction | −0.5 to −0.9% | 15–30% | 3.1% | Medium | Low | TypeScript 2%, Prettier 1%, Acorn 1% |
| 12 | Earlier tier-up | under −0.5% | | 1.6% | Small | Low | Not worth pursuing. Twelve variants were already measured without a gain |

### Measured result for item 1

**The estimate for item 1 was wrong. A prototype saved 0.1% of CPU time, with a 95% interval of −0.5% to +0.2%.** Nothing was merged. The comparison used the same build method, 15 applications and nine runs per application. Peak memory grew by 1.8%.

The prototype kept one weak table per engine for inherited, absent, accessor and dictionary reads, inherited setters and properties added to arrays. Handlebars used 9% less CPU time and Babel 2% less. TypeScript and Acorn gained about 1%. Mustache took 6% longer, Pako 2% and Prettier 1%. A second version with a short entry point for reads cut a read across 16 prototypes from 32 to 12 ns and a read across 16 dictionary objects from 30 to 14 ns, with no further gain in the applications.

Time sampled in property code hardly fell, except in Handlebars and Babel. It moved from the old helpers to the new ones. The ceiling in the table counted all that time as removable, but much of it remains when the lookup is shorter. Cache misses on the first access to an object are a likely cause and were not measured.

The prototype also showed that **JavaScript getters are never inlined**. A getter that tests one field costs about 60 ns even with a single receiver layout. The same test in a method costs 4 ns, and d8 needs 0.2 ns. Babel reads getters about 280,000 times per run and Acorn about 96,000 times. Estimates for the other items rest on similar judgments, so each needs a small prototype before the full work.

### Measured result for item 2

**Item 2 does not reach 2% either. The best prototype that keeps the collection, limit and tiering checks saved 0.45% of CPU time, with a 95% interval of 0.25% to 0.73%.** Nothing was merged. The comparison used the same build method, 15 applications and nine runs per application, on x86-64 only.

The prototype enters a known function, arrow function or function with tail calls from a fixed machine-code stub. The stub loads the callee's entry point from data, checks it, builds the same visible frame and returns to the existing code after any exit that is not a plain return. The direct port changed CPU time by −0.2% (−0.4% to +0.3%), which is within noise. Removing the statistics, grouping the option checks and setting up tail transfers inline gave the 0.45%. React gained 2.4%, Deltablue 2.2% and Acorn 1.4%. Pako lost 1.8% and TypeScript 1.2%. That version assumes the options cannot change while code runs, so it was a bound and not a candidate.

The old stub was already compiled to tight code. Most of the cost is work that a visible frame requires: clearing registers for the collector, filling the frame and checking limits. Repeating that work once more per call added 6.2% CPU, so saving 2% would mean removing about a third of it. A call took about 22.5 ns instead of 24.2 ns in a test of mutual recursion, including the callee's own work, and d8 takes 0.9 ns, probably because it inlines.

Getters do not close the gap. Babel calls them 286,000 times per run, Acorn 97,000 and Marked 16,000, and the other applications almost never. Even if each one became nearly free, the average would fall by about 0.45%. This is an estimate from counts and the cost of 57 ns per getter, not a measurement.

### Measured result for item 3

**Alone, item 3 saves about 1% of CPU time, not 2%, and raises peak memory by about 2%.** This prototype was not merged. The comparison used the same build method and 15 applications on x86-64. The full prototype measured −0.75% (−1.11% to −0.50%) over nine runs and −1.17% (−1.44% to −0.72%) over seven more.

Much of this item already existed: the x86-64 backend creates plain records for literals and constructors in machine code. The prototype added captured variable cells, arrays of up to four elements, `Array(n)` with a small length, closures with up to four captures, literals in inlined code, and constructor receivers and nested pairs. Each site copies a prebuilt template into a free slot, fills the live values and only then reaches an exit. It uses the same slot order and heap counts as the helpers and falls back before the first write.

Helper allocations in these applications fell from 8.5 to 2.5 million per run. Single allocations got 6 to 12 ns cheaper in a loop, for example 13 ns instead of 19 ns for an empty array, where d8 takes 4 ns. Splay gained 5% and React 4%. Most others stayed within 1%. Raytrace gained nothing although 1.5 million of its records moved, because its helper already created two per call. The last 2.5 million would add about 0.4% at the same rate.

The helper call is the smaller part of an allocation. The rest is initializing wide objects, registering each one with the heap and collecting it later. Smaller objects and cheaper registration or sweeping would address that, and they apply to both backends.

The 287 JavaScript tests gave the same output as the baseline in the default mode. The prototype did not go through the native, AArch64 or Test262 suites.

### Measured result for item 3 with a new allocator

**Together they save 2.1% of CPU time and elapsed time, with peak memory practically unchanged. This combination was merged.** The [full results](results/allocation/README.md) list every application, the memory figures and the checks. The comparison used `zig build` binaries, 24 runs per application and build, and commit db67830 as the baseline.

Against d8, elapsed time went from 1.85× to 1.81× and CPU time from 1.19× to 1.17×. React gained 6.4%, Splay 5.1% and DeltaBlue 3.8%. Lodash, Richards and Navier–Stokes did not change.

The merged version has no templates. Both backends build plain records, short arrays, records with a deferred array and constructor receivers directly, in ordinary and inlined code. Variable cells and closures were left out because removing them cost nothing in an ablation. The allocator for the command line serves one thread without atomic operations, and the arenas of the engine use none either.

A first prototype of the sum measured 1.99%. Its allocator never returned small blocks to the system and raised the peak of Acorn by 1.6 MB. The merged one returns empty slabs, keeps fewer large blocks and leaves the limit for huge pages where it was.

### Measured result for item 7

**Two small prototypes of item 7 saved nothing.** Nothing was merged. The comparison used the same build method, 15 applications on x86-64 and commit db67830 as the baseline. Figures come from 11 runs per application for the first prototype and 5 for the second.

| Prototype | CPU alone | CPU with item 3 and the allocator |
| --- | ---: | ---: |
| Mark bits at the end of each page, old survivors skipped by the sweep | **+0.8%** | −1.8% |
| Marks in the object, one table-driven path to free most objects | −0.1% | −1.9% |
| Item 3 and the allocator without item 7 | | −2.0% |

Collection takes 7.1% of CPU time on average: 2.7% for tracing, 3.8% for sweeping and 0.6% for roots and remembered objects. Splay alone spends 37%. Tracing has to read every object anyway, so a mark in the page header adds a second memory access. In five applications, tracing in major collections took 7 to 27% longer, and major sweeps hardly got faster.

A dead object costs 1.5 to 15 ns to release. Removing unpredictable branches did not lower that. Neither did other prefetch distances: a longer one saved 1.1 ms in Splay and lost 0.1 to 0.3 ms in Babel, TypeScript, Acorn and Prettier. Starting to prefetch during tracing on smaller heaps did not help either.

What remains is a larger redesign: sweep each page only when the allocator needs it, and stop registering every new object in one list. It would change the heap, the generations and allocation in both backends. At most it could remove the 3.8% of sweeping, and part of that work would only move to allocation. This was not prototyped.

Both prototypes passed the 15 application checks. The 287 JavaScript tests ran in the default mode on the first one, alone and combined, and on the second one combined. No other suite was run.

### Measured result for item 5

**A first working stage of item 5 saved nothing overall.** Nothing was merged. The baseline was commit ad2b5d1. Against d8 it takes 1.80× the elapsed time and 1.17× the CPU time, with 0.33× the peak memory (24 runs per application).

**Ceiling.** Building the ordinary optimized code with each register read, move, constant, argument and captured variable emitted twice cost 4.5% of CPU time. Doubling only the property reads cost 2.3%. Removing all of that work would therefore save about 4.5%, less than the 6.1% estimated above.

**Design.** The function's own body is compiled in SSA regions. A region ends before an operation that needs ordinary code, stores the registers that changed and continues in the ordinary code at the same instruction. A failed guard does the same, so it needs no lower tier and no rebuilt frame. The frame is complete whenever JavaScript or the collector runs.

All figures below are x86-64 CPU time against the baseline, with 4 to 6 runs per application.

| Variant | All 15 | Mustache | pako | RayTrace | TypeScript |
| --- | ---: | ---: | ---: | ---: | ---: |
| First version | +9.5% | +6% | −15% | +11% | +9% |
| Keeps native loops and in-place string appends | +2.1% | −15% | −14% | +12% | +11% |
| No calls inside regions, only regions that remove checks | +0.2% | +1% | −4% | +1% | +3% |
| Calls inside regions only in functions with loops | +0.4% | −13% | −13% | +6% | +4% |

Two applications gain 13 to 15% and Splay about 2%. Taking the best variant for each application afterwards would give about −2.4%, and that choice favors lucky runs. No single rule came near it.

- **Calls.** The existing inliner already handles small calls well. Regions that absorb them lose some of its work. RayTrace freed 5.5 million objects instead of 3.5 million because temporary objects were no longer removed.
- **Short regions.** Most regions end at a call or a variable that lives in a cell. They load and store the frame again after a few instructions.
- **Code size.** Machine code grew by 40 to 60% in Acorn and TypeScript with the first version, and compilation took longer. Peak memory rose by about 1.5%.

One variant seemed to save 5.5%. It was a compiler error: Splay no longer built its trees, and the benchmark's signature does not check them. The error is fixed in the saved prototype, [a new test](../tests/whole-function.js) covers it, and the table uses the corrected code.

The 289 JavaScript tests gave the same output as the interpreter in three modes with a safe build. The AArch64 code was written but never run, and the native and Test262 suites were not run.

A second attempt should start from the inliner instead: keep its results for each call, hold values in registers across calls that are not inlined, and allocate registers for the whole function. That is the large redesign this stage tried to avoid, and its ceiling stays near 4.5%.

The ranges cannot simply be added. Items 2, 5 and 6 overlap, and faster code exposes other limits. Without overlap, all of them would save 15–32%. That would put Bubali at about 1.26–1.57× the elapsed time of d8 and 0.82–1.02× its CPU. Parity in elapsed time would also need more work on other threads.

### Constraints

- **W^X.** Published code must never become writable again. Item 1 keeps its table in data memory, separate from code. Item 2 loads the callee's entry point from data and checks it, so calls need no patching.
- **Item 1** reaches the Handlebars estimate only if it also covers properties added to functions. It must invalidate entries on shape, prototype and descriptor changes, and clear weak entries during collection. It adds a fixed amount of memory per engine.
- **Item 2** must keep the frame visible to the collector, exceptions, stack traces, limits and deoptimization. Both backends need it.
- **Item 3** must keep heap accounting, the allocation order and write barriers, and allow no exit before all fields are set.
- **Items 5 and 6** change recovery after a failed guard. They need a design and a prototype first.

## Recommendation

1. **Item 1 was tried and did not pay off.** See the measured result above.
2. **Item 2 was tried and did not pay off.** Cheaper calls save little, so the gain has to come from avoiding calls through more inlining. That overlaps with item 5.
3. **Item 3 is merged together with a new allocator.** The sum saves 2.1%.
4. **Item 4** probably cannot pass the 2% rule alone.
5. **A first stage of item 5 was tried and did not pay off.** Its ceiling is about 4.5%, and reaching 2% needs the full redesign described above.

## Method and limits

- The workloads, rounds and inputs are those of the [published comparison](results/bubali-v8-20261231-3/README.md), on an AMD Ryzen 9 9955HX. Linux `perf` is disabled for users on this machine, and the setting was left alone.
- A private build sampled the main thread every millisecond of CPU time, 12 processes per application. Each sample kept the active frame, its tier, the machine code and the phase. That gives about 650 samples for Mustache and 6,000 for Babel. Differences of 2 points in a small application are within noise.
- Eight processes ran at once while sampling. Times and ratios come from separate serial runs with the normal binary, five per configuration.
- d8 was sampled with `--prof`, five processes per application. That adds overhead and covers only the main thread. Its milliseconds are its sample shares multiplied by its normal elapsed time.
- Side exits, recompilations and slow reads are counts from one run.
- Helper groups follow function names. A helper that does several things counts in one group.
