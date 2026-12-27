# Checking possible slowdowns

These repeats compare Build 819, Build 220 and V8. They are separate from the [primary results](../programs.md). Each [run](data/runs.tsv) used the same binaries, fixtures, CPU affinity, batch checks and matched launch protocol. A seed determines the order. Every process started fresh.

* The [first four checks](pilot.tsv) preceded the primary run. They followed up on earlier development results.
* The [later checks](extra.tsv) cover startup and every program with either a ratio of medians or a paired median speedup below 1 in the primary results. We also tracked `rust/json`, `text-fold` and `word-fold` after the first seed, and `construct` after the [separate inliner control](../control/README.md).
* Each program ran 51 times per engine with 250 ms of warmup and seven batches targeting 131 ms each. Startup had 6,001 matched trios and no warmup. A cold library load, if selected, times the entire process. Neither cold measure repeats inside a process.
* A speedup above 1 favors Build 819. The `speedup` column divides the Build 220 median by the Build 819 median. The `paired` column takes the median of those ratios within matched trios. The two-sided 95% sign intervals cover the paired statistic. `wins` counts trios in which Build 819 was faster than Build 220. The last two columns count trios with more than 10% non-idle ticks on the sibling CPU or any process below 90% CPU time relative to wall time. All trios count toward the results.

## Program results

Seven of the 59 main programs had higher median times in the primary run. Each had a slightly lower median in the 51-trial repeats. All seven repeat intervals include 1×. The eighth main case, `wasm/stencil`, qualified for retesting because of its paired ratio. It also had an interval spanning 1×.

The largest primary slowdown was `rust/json`. Its paired speedup was 0.9864× over 33 trials and 0.9947× in the repeat. These results remain compatible with a small slowdown.

Among the focused JIT cases, `word-fold` was 0.40% slower by the paired median in the repeat. The earlier pilot also gave an interval below 1×. At about 1.77 µs per operation the primary difference was 7.1 ns. The [fixed-count run](../counters/jit-counts.tsv) recorded two compiled SSA sites and no graph hits or inline bailouts. The comparison cannot identify the cause of this small difference. The `construct` repeat checked a separate finding in the [graph-disabled comparison](../control/README.md). Against Build 220, Build 819 won 50 of the 51 new pairs.

| Program | Primary speedup | Repeat speedup | Repeat paired (95% interval) | Repeat wins |
|---|---:|---:|---:|---:|
| `rust/branches` | 0.9963× | 1.0010× | 1.0052× (0.9763–1.0211) | 27/51 |
| `rust/json` | 0.9801× | 1.0014× | 0.9947× (0.9884–1.0016) | 20/51 |
| `rust/regexp` | 0.9973× | 1.0034× | 1.0007× (0.9955–1.0095) | 26/51 |
| `rust/strings` | 0.9948× | 1.0008× | 0.9990× (0.9962–1.0040) | 23/51 |
| `wasm/oscillator` | 0.9994× | 1.0054× | 1.0007× (0.9982–1.0026) | 28/51 |
| `wasm/recursion` | 0.9891× | 1.0000× | 1.0020× (0.9969–1.0111) | 28/51 |
| `wasm/simd` | 0.9993× | 1.0020× | 1.0024× (0.9991–1.0034) | 30/51 |
| `wasm/stencil` | 1.0024× | 0.9988× | 0.9989× (0.9972–1.0011) | 20/51 |
| `guarded/text-fold` | 0.9989× | 0.9992× | 1.0009× (0.9992–1.0029) | 29/51 |
| `guarded/word-fold` | 0.9960× | 0.9966× | 0.9960× (0.9938–0.9990) | 17/51 |
| `guarded/word-offsets` | 1.0021× | 0.9994× | 0.9954× (0.9900–1.0052) | 23/51 |
| `guarded/construct` | 1.5478× | 1.5788× | 1.5828× (1.5676–1.5943) | 50/51 |

### JSON records

We ran `rust/json` with the [fixed driver](../counters/fixed.js) to check the execution path. Its [counters](json-counters.tsv) cover Builds 220, 236 and 819 and the graph-disabled variant labelled 820. Both the two- and four-batch runs matched d8’s results. Counts include the first eight input checks and 256 warmup calls.

The additional 256 calls had the same counts in all four executables. There were 256 JSON template hits, 82,728 property hits, 256 direct calls, eight collections and 33,538 reclaimed heap entries. The regular and control versions of Build 819 compiled zero SSA sites in these runs. They emitted 35,805 bytes of JIT code each, compared with 36,218 in the earlier builds. These counts identify the path taken in the fixed run. They do not measure the time spent cloning and serializing records.

### Reproduction

Use the [primary command](../README.md#reproduction) with each row’s seed and `--filter=` followed by the exact suite and program name. Include `--guarded` for focused JIT cases. For the 51-trial checks use `--trials=51 --samples=7 --warmup=250 --ms=131`. For the cold shell check use `--filter=startup/print --startup=6001 --trials=1`. The [executable hashes](data/executables.sha256) identify the two Zig shells, the driver and d8.

The following commands collect the extra JSON counters. Set `shell` to the relevant Zig shell, `workloads` to the pinned JavaScript file and use d8 without `--jit-stats` as the reference.

```sh
for batches in 2 4
do
    "$shell" --jit-stats "$workloads" docs/results/inlining/counters/fixed.js \
        -- rust json 1 1 "$batches"
done
```

## Cold startup

The primary experiment put the two Zig executables within 1.1 µs of each other at the median. The repeat took place at a different time on the same shared system. It showed a small improvement for Build 819, including after giving each of the six possible launch orders equal weight.

| Experiment | Trios | 220 µs | 819 µs | d8 µs | Speedup | Paired speedup (95% interval) | Paired, equal order weights |
|---|---:|---:|---:|---:|---:|---:|---:|
| Primary | 603 | 1,464.147 | 1,463.067 | 9,063.711 | 1.0007× | 1.0093× (0.9994–1.0226) | 1.0027× |
| Repeat | 6,001 | 1,673.898 | 1,657.186 | 9,305.281 | 1.0101× | 1.0124× (1.0093–1.0156) | 1.0126× |

Launch order matters at this scale. In the primary run, the paired speedup was 1.0385× if Build 220 ran first among the Zig binaries, and 0.9695× if Build 819 ran first. The repeat gave 1.0342× and 0.9892× in the same two groups.

The [startup table](startup.tsv) gives wall-clock and process CPU times in microseconds. Its first three rows of each metric correspond to the original seeds. `pooled` contains the same 603 trios together. The 6,001 new trios form the `repeat` row. A is Build 220 and B is Build 819. The 90th percentile uses linear interpolation on the sorted times, including both endpoints. Wall time includes process creation and exit. Process CPU time is a diagnostic.

The [position table](positions.tsv) separates the first, second and third launches in a trio. A [second analysis](startup-order.tsv) compares the two Zig shells within each of the six possible launch orders. V denotes V8. The equal-weight rows take the geometric mean of the six order-specific speedups. They retain every launch and prevent an imbalance in the number of trios per order from favoring one executable.
