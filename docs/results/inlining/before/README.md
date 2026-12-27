# Comparison with the last build before inlining

The [primary experiment](../README.md) uses the requested Build 220 baseline. This cross-check compares the same Build 819 with [Build 236](../../verified-236/README.md), which fixed the four regressions found during Build 235 verification. It measures all changes since the start of the inlining work. The [graph-disabled control](../control/README.md) separately measures the change from enabling graph inlining within Build 819.

We kept the [same protocols](../README.md), driver, V8 binary, input files, CPU affinity and host observer. Each seed ran the 59 main programs seven times and cold startup 201 times. The three runs completed all 5,526 launches. None contribute to the primary results.

| Program or group | Speedup over 236 | Paired speedup |
|---|---:|---:|
| Richards | 10.0306× | 10.0262× |
| RayTrace | 4.3872× | 4.5568× |
| DeltaBlue | 3.1896× | 3.1779× |
| 15 warmed libraries and Octane programs | 1.6147× | 1.6135× |
| 59 main programs | 1.2828× | 1.2808× |
| Cold startup | 0.9958× | 0.9913× |

Each of the 15 warmed programs improved. Across the 59 main programs, 48 had lower medians. The remaining 11 each had a paired interval that included 1× or lay entirely above it. None had an interval entirely below 1×. These are individual, unadjusted intervals.

Startup varied with launch order. The three main seeds gave paired speedups of 0.9368×, 1.0210× and 1.0645×. The combined interval was 0.9835–1.0078× over 603 trios. An additional 6,003 startup trios in three runs measured 1.0425× by ratio of medians and 1.0449× by paired median. Giving each launch order the same weight gave 1.0429× for the latter. The startup results did not show a consistent slowdown.

The [time table](startup.tsv) and [orders](startup-order.tsv) use A for Build 236, B for Build 819 and V for d8. See also [launch positions](positions.tsv) and the [method](../repeat/README.md#cold-startup). These additional runs used `--filter=startup/print --startup=2001 --trials=1` with seeds 88043, 88044 and 88045. The six run logs together contain 23,535 checked launches.

See [per-program medians](combined.tsv), [groups](groups.tsv), [matched ratios and intervals](paired.tsv), [host activity](host.tsv.gz), [checked raw inputs](data/runs.tsv) and [binaries](data/executables.sha256). In the matched table `zig-previous` refers to Build 236.

To reproduce, use the [main comparison setup](../README.md#reproduction), with `prior` pointing to the verified Build 236 shell.

```sh
set -eu
export LC_ALL=C TZ=UTC
for seed in 88039 88040 88041
do
    taskset -c 6 "$runner" "$after" "--previous=$prior" "--v8=$d8" \
        "--seed=$seed" --trials=7 --samples=7 --warmup=250 --ms=100 --startup=201 \
        --timeout=240 --cold "--libraries=$inputs" --wasm "--octane=$inputs" \
        "--workloads=$workloads" > "h819-main-$seed.jsonl"
done
```
