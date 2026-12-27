# Starting a JavaScript process

[Zig build 189](../verified-189/README.md) started fastest in all four runs. Its median elapsed time fell **10.8% to 16.9%** from build 188 across the four runs. It finished first in 360 of 404 paired trials against 188, 403 of 404 against Rust RC3 and 404 of 404 against d8. These measurements cover shell initialization, execution of `print(6 * 7)` and process exit. For longer programs see the [three-way comparison](../../comparison-rc3.md).

## Median elapsed time in milliseconds

Each row includes 101 fresh launches per build. The [driver](../../../tools/bench.zig) randomized execution order within each group of four. It checked that all 1,616 processes exited successfully and printed 42. All used logical CPU 4 on the [same host](../rc3/README.md) on 20 December 2026 UTC.

| Run and schedule seed | Zig 189 | Zig 188 | Rust RC3 | d8 16.2.68 | Zig 189 before 188 | Source |
|---|---:|---:|---:|---:|---:|---|
| [28739](28739.tsv) | 1.719 | 2.070 | 5.948 | 10.875 | 88/101 | [Raw](28739.jsonl.gz) |
| [15871](15871.tsv) | 1.788 | 2.150 | 6.133 | 11.151 | 86/101 | [Raw](15871.jsonl.gz) |
| [4367](4367.tsv) | 1.223 | 1.371 | 3.555 | 8.943 | 96/101 | [Raw](4367.jsonl.gz) |
| [19937](19937.tsv) | 1.218 | 1.368 | 3.534 | 8.884 | 90/101 | [Raw](19937.jsonl.gz) |

The last two runs took place after the Test262 validation workers finished. Every engine started faster in those runs. Compare builds within the same row because system load varied. Each link in the first column includes median absolute deviation, peak resident memory, process CPU time and paired trial counts.

Both Zig builds used Zig 0.17.1 in fast mode. The main change in 189 placed the initial `name` and `length` descriptors of native functions in the same allocation as each function. The [188 source hashes](engine-188.sha256), [189 source hashes](../verified-189/engine.sha256), [executable hashes](inputs.sha256) and [data hashes](results.sha256) identify the measured artifacts.

## Repeat the experiment

Provide paths to the four executables. Use the same machine and CPU for each engine. The commands below use the local archived builds.

```sh
export TZ=UTC LC_ALL=C
zig build benchmark-runner -Doptimize=fast --prefix zig-out/compare
for seed in 28739 15871 4367 19937
do
    taskset -c 4 zig-out/compare/bin/bubali-compare zig-out/hot189/bin/bubali \
        --previous=zig-out/hot188/bin/bubali --rust=/tmp/bump-rust-rc3/bump \
        --v8=/tmp/bubali-v8/d8 --filter=startup/ --startup=101 --seed="$seed" \
        > "startup-$seed.jsonl"
    zig build report -- "startup-$seed.jsonl" > "startup-$seed.tsv"
done
```

Replaying each recorded file with `--resume` reproduced all scheduled engine positions and trial numbers. A separate check verified the measured medians and the paired counts directly from the JSON Lines files.
