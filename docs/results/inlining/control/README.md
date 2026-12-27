# Which gains came from the graph inliner?

We compiled a temporary variant of Build 819 with [one source diff](disable.patch) in `src/jit.zig`. It bypasses the graph analysis paths for ordinary calls and `Function.prototype.call` and keeps the earlier forwarding specialization available. Other call stubs, smaller specializations, numeric optimizations and runtime changes remain. This measures the effect of enabling graph inlining in the current engine. The [primary comparison](../README.md) measures all changes since Build 220.

The variant passed [804 differential checks](d8.txt) in d8 shell mode. An independent [fixed-count probe](../counters/control.tsv) confirmed zero graph sites and zero graph hits on every warm program in the variant labelled 820. With inlining enabled, all 15 programs executed graph regions. The [input signatures](../counters/README.md) and iteration counts matched each time.

## Time per operation

| Program or group | Trials per program | Speedup with inlining | Median paired speedup | Faster medians | Faster trials |
|---|---:|---:|---:|---:|---:|
| Richards | 15 | 9.9834× | 9.9438× | 1/1 | 15/15 |
| RayTrace | 15 | 3.4589× | 3.4603× | 1/1 | 15/15 |
| DeltaBlue | 15 | 3.1042× | 3.1343× | 1/1 | 15/15 |
| All five Octane programs | 15 | 2.5934× | 2.5893× | 4/5 | 69/75 |
| Ten libraries | 15 | 1.1259× | 1.1209× | 10/10 | 140/150 |
| Warm programs | 15 | 1.4869× | 1.4817× | 14/15 | 209/225 |
| JIT cases | 15 | 2.3041× | 2.3055× | 29/35 | 444/525 |

For an individual program the first ratio divides the control median by the regular Build 819 median. The paired column takes the median of that ratio within trials. Each group reports the geometric mean of the corresponding per-program ratios. [All 50 programs](programs.tsv) include both times, V8, peak RSS and paired intervals. The control data form a separate experiment and contribute no launches to the primary results.

NavierStokes was the only warm program with a higher median time in the regular build. Its speedup was 0.9852× by ratio of medians and 1.0025× by paired median, with a paired interval of 0.9869–1.0074×.

The [fixed-count JIT diagnostics](../counters/README.md#focused-jit-cases) found successful graph executions in 26 of the 35 cases. All 26 had lower median times with graph inlining enabled, with a geometric mean speedup of 3.0907×. The other nine averaged 0.9863×, with three lower medians.

The six higher JIT medians were `construct`, `gaps`, `iterators`, `math-map`, `math-reduce` and `word-fold`. Only `construct` had a paired interval entirely below one. Its ratio of medians was 0.9232× and its paired median was 0.9160× with a 0.9104–0.9357× interval. The regular binary won 1 of 15 pairs. The fixed runs of `construct` recorded zero graph hits and zero inline bailouts. Compiling a second executable can also affect code layout and allocation. This experiment cannot determine the cause of that difference.

## Reproduction

Use the [same host settings, inputs, driver and release flags](../README.md#reproduction). Run the following in a disposable copy of the Build 819 source at commit `f9d66b8`, with `patch_file` set to the absolute path of `disable.patch`. Keep the unmodified binary under `after`.

```sh
patch -p1 < "$patch_file"
zig build -Doptimize=fast --prefix zig-out/control
control=$PWD/zig-out/control/bin/bubali
```

The [run list](data/runs.tsv) records the three seeds and SHA-256 values of the uncompressed records. The [binary hashes](data/executables.sha256) include the variant. The [CPU log](host.tsv.gz) covers all 750 matched trios. The [raw files](data) contain the 2,250 process results. No launches failed. The label `zig-previous` denotes the temporary control only in this directory.

```sh
set -eu
export TZ=UTC LC_ALL=C
set -- "$after" "--previous=$control" "--v8=$d8" \
    --trials=15 --samples=7 --warmup=250 --ms=100 --startup=31 --timeout=240
taskset -c 6 "$runner" "$@" "--octane=$inputs" --filter=octane/ \
    --seed=87390 > h819-graph-octane-87390.jsonl
taskset -c 6 "$runner" "$@" "--libraries=$inputs" --filter=libraries/ \
    --seed=87391 > h819-graph-libraries-87391.jsonl
taskset -c 6 "$runner" "$@" --guarded --filter=guarded/ \
    --seed=87392 > h819-graph-jit-87392.jsonl
```
