# Feedback-driven inlining in Build 819

Build 819 ran all 15 warmed programs faster than [Build 220](results/verified-220/README.md) and won 487 of 495 matched trials. Across those programs the geometric mean speedup was **1.6036×**. V8 was faster on all 15. Among the warmed programs, Richards improved the most. One iteration dropped from 635.123 to 61.300 µs. V8 took 44.201 µs.

[Per-program results](results/inlining/programs.md) · [Interactive chart](results/inlining/index.html) · [Method and raw data](results/inlining/README.md) · [Correctness checks](results/verified-819/README.md)

[Build 821](results/verified-819/after/README.md) fixes the sign of odd powers in stripped debug builds. It is now the local shell. Its fast executables and Test262 runners on both architectures have the same machine code and data as Build 819. All timings below use Build 819.

## Performance

A speedup above 1 favors Build 819 over Build 220. The last two columns give Zig time divided by V8 time. Lower is better there. For example, RayTrace took 6.66 times as long as V8 in Build 819. The [older 29.94× gap](comparison-rc4.md) measured Build 220 in another run. The same binary measured 29.66× here.

| Program or group | Trial wins vs 220 | Speedup | 220 ÷ V8 | 819 ÷ V8 |
|---|---:|---:|---:|---:|
| Richards | 33/33 | 10.3608× | 14.3689× | 1.3868× |
| RayTrace | 33/33 | 4.4565× | 29.6611× | 6.6557× |
| DeltaBlue | 33/33 | 3.1458× | 23.4271× | 7.4470× |
| [Ten warmed libraries and five Octane cases](results/inlining/programs.md#warm-libraries-and-octane) | 487/495 | 1.6036× | 9.8143× | 6.1200× |
| [Focused JIT cases](results/inlining/programs.md#focused-jit-cases) | 1,081/1,155 | 2.6684× | 3.9957× | 1.4974× |
| All main programs | 1,640/1,947 | 1.2734× | 0.8553× | 0.6717× |
| Main programs without two integer sums | 1,574/1,881 | 1.2463× | 1.0463× | 0.8395× |
| Cold library loads | 313/330 | 1.1848× | 1.4164× | 1.1955× |
| Cold startup | 324/603 | 1.0007× | 0.1615× | 0.1614× |

The [11,115 launches](results/inlining/data/runs.tsv) on Linux x86-64 used automatic tiering, the same fixed inputs and a single logical CPU. Each program ran in 33 randomized trios across three seeds. Cold startup had 603 trios. Every launch passed its result checks. For each program we divided median process results, then took the geometric mean across programs. The [matched ratios](results/inlining/overview.tsv) give 1.5894× for the warmed group and 2.6661× for the JIT cases. All three highlighted programs beat Build 220 in every trial.

Two exact integer reductions, `zig/sum` and `rust/sumSquares`, have an outsized effect on the comparison with V8. Both stay in the 59. V8 won 28 of the 59 main programs and 23 of the 35 JIT cases. The [warmed results](results/inlining/block-summary.tsv) were faster than Build 220 on every complete pass, ranging from 1.4764× to 1.6466×. Restricting the comparison to [low sibling activity](results/inlining/sensitivity.tsv) gave 1.5991×.

## Startup and regressions

Cold startup was effectively even at 1.464 ms for Build 220 and 1.463 ms for Build 819. A further 6,001 matched trios gave a 1.0101× speedup by ratio of medians and 1.0126× by paired median after weighting all six launch orders equally.

Build 819 had lower medians on **52 of 59** main programs. The remaining seven were up to 2.03% slower in the primary run. In [51-trial follow-ups](results/inlining/repeat/README.md), each had a slightly faster median and a paired interval covering 1×. Small regressions remain possible.

Of 35 focused JIT cases, 33 were faster at the median. `text-fold` and `word-fold` were slower by 0.11% and 0.40%. The repeated `word-fold` comparison also showed a small slowdown, with a paired speedup of 0.9960× and a 95% interval of 0.9938–0.9990×. Neither program recorded a successful SSA execution in the separate [counter runs](results/inlining/counters/README.md#focused-jit-cases).

The [comparison against Build 236](results/inlining/before/README.md), the last build before the inlining work, gave 1.6147× on the warm group and 1.2828× on the full main suite. None of the 59 paired intervals was entirely below 1×.

Peak memory rose slightly. The geometric mean of median process RSS was 1.23% higher than Build 220 for the warmed group, 3.44% higher on the focused JIT cases and 2.82% higher on the main suite. Startup RSS rose from 4,080 to 4,312 KiB. The [main](results/inlining/main-combined.tsv) and [JIT](results/inlining/jit-combined.tsv) tables include all three executables.

## What changed

The [inliner](inlining.md) uses observed call targets and receiver layouts to build bounded SSA graphs. Hot chains can span nine JavaScript frames. The optimizer forwards results across calls and shares shape, slot and bounds checks while their assumptions hold. Aliasing stores, calls with unknown effects and other invalidations limit that reuse. In the [two-batch replay](results/inlining/counters/README.md#checks-eliminated-during-compilation), the compiler removed 40,688 guards, 162 bounds checks and 13,183 loads across the 15 warmed programs. Those are compile-time counts.

A guard failure can occur after a visible mutation. The [recovery code](../src/jit_resume.zig) restores live values and the suspended callers so baseline execution can continue at the failing operation. The [two-frame example](results/inlining-cases/README.md#see-one-bailout) demonstrates a getter that collects garbage and throws. Each increment runs exactly once. The [forced exits](results/inlining-cases/forced/README.md) covered all nine depths on both architectures, including 96 exits at the nine-frame limit on each.

A [control build](results/inlining/control/README.md) disabled the graph inliner while retaining the other changes. Enabling it improved the warmed group by 1.4869× and the JIT group by 2.3041×. Of the 35 JIT cases, 26 recorded successful graph executions during fixed-count runs. All 26 had lower medians in the timed control comparison.

## Richards profile

The original 26.9% call-stub and 22.1% property-read figures came from Build 204. We [sampled Builds 220 and 819 again](results/inlining/profile/README.md) in seven alternating pairs.

| CPU sample category | 220 share | 819 share | 220 µs per iteration, estimated | 819 µs per iteration, estimated |
|---|---:|---:|---:|---:|
| Known and polymorphic call stubs | 25.0990% | 0.2688% | 155.213 | 0.165 |
| Generated property and indexed reads | 28.7922% | 34.7572% | 179.504 | 21.196 |

The estimated time in emitted reads fell **88.19%**. Their share rose because other work fell even faster. The sampler uses emitted read ranges since a single outer bytecode offset can now span an entire inlined loop. The [fixed-count runs](results/inlining/counters/README.md) measured 17,193 direct calls per iteration in Build 220 and 21 in Build 819.

## Correctness

Both x86-64 and emulated AArch64 passed 934 engine tests, 804 d8 comparisons in `--d8` mode and 6,149 generated inlining checks. On each architecture all 103,968 Test262 variants passed in [five configurations](results/verified-819/targets.md). The native JavaScript tiers recorded no interpreter entries. The [verification record](results/verified-819/README.md) separates these results from existing differences in the default shell dialect, mjsunit, Intl, WebAssembly JS APIs and one last-bit math result.

In [fixed-input replays](results/inlining/counters/README.md#replaying-the-workloads-on-both-architectures), all 95 programs matched d8 on both targets. Automatic, optimizing and baseline counters matched across architectures for each program. Automatic tiering restored 6,243 frames on 4,083 inline exits. Another 6,974 restorations made native tail-call wrappers visible to callbacks.

The [warmed recovery checks](results/inlining-cases/forced/warm.md) forced 342,070 exits across 15 programs in each x86-64 build. On Richards, RayTrace and DeltaBlue, every directed run matched across x86-64 safety and release modes and AArch64 safety mode. These probes ran in disposable builds.

## Next step

The inliner is ready to support **cross-call escape analysis and scalar replacement**. General constructor results still allocate real objects. The first target should be short-lived records in RayTrace. In 12 extra renders, Build 819 executed 635,866 inlined constructions and triggered the [same 195 collections](results/inlining/counters/collection-counts.tsv) as Build 220. This measures allocation activity. It does not imply that all these objects can be eliminated.

Start with records whose identity stays local to a region. A bailout must materialize a shared record only once, preserve its field values at that point and pass the same identity to every restored frame. Recheck the existing throw, aliasing and GC cases before extending virtual objects to loops.
