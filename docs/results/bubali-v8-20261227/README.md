# Bubali and standalone V8 on Linux, December 27, 2026 UTC

Open the [interactive comparison](index.html) locally. It contains all plotted data and works offline. The [program medians](medians.csv) give absolute times, peak RSS and CPU occupancy. The [group ratios](ratios.csv) give comparisons and paired 95% intervals. A wall time ratio of 4 means the first engine took four times as long as the second.

## Results for the 15 application workloads

The ten [library tasks](../../../benchmarks/libraries.js) and five Octane programs each have equal weight. With four CPUs available, V8 finished all 15 fixed workloads faster. Bubali took **4.07×** as long and used **2.69×** the CPU time. Bubali occupied 1.00 CPU on average and V8 occupied 1.55. Each engine accrues CPU time on all its threads for the lifetime of the process.

With both engines restricted to a single CPU, V8 still finished first in all 15 cases. Bubali took **2.79×** as long (95% interval 2.78×–2.81×). The one-CPU run measured 99.9% occupancy in Bubali and 98.1% in V8.

After warmup, Bubali took **6.99×** as long per call on the same 15 programs. The ratios ranged from 1.42× on Richards to 16.87× on TypeScript. The library group measured 9.56× and the Octane group 3.74×.

Bubali's peak resident memory was **43.6% lower** by geometric mean. It was lower on 11 programs. The exceptions were Babel, TypeScript, Prettier and Splay. On Babel the medians were 165.5 MiB for Bubali and 78.1 MiB for V8. These larger workloads narrow the difference in absolute terms. The arithmetic average of the 15 program medians was 50.0 MiB for Bubali and 53.3 MiB for V8.

Enabling the 256 MiB live heap limit increased Bubali's elapsed time by 0.95% (95% interval 0.69%–1.28%) and CPU time by 0.96%. The peak RSS ratio was 1.000 (0.998–1.001). Both Bubali configurations used the same executable. This measures the cost of enabling the option in this build. The limit applies to live heap bytes, while peak RSS covers the whole process.

The other panels address different uses. A new process printing 42 took 1.43 ms in Bubali and 8.06 ms in d8. With a library load and first use included, Bubali took 1.70× as long across ten libraries. After warmup, Bubali ran 15 of 18 JavaScript microbenchmarks and 2 of 6 WebAssembly kernels faster. These groups are separate because individual compiler optimizations such as [closed-form evaluation](../../comparison-rc2.md) can dominate their results.

## What ran

* `zig` used the local sources based on `8425315`, including the live heap and snapshot changes. The build used Zig 0.17.1, fast optimization, automatic JIT selection and no user snapshot.
* `zig-256` used the same binary with `--max-heap-bytes=268435456`.
* `v8` used the standalone Linux x64 d8 16.2.68 release build with its bundled startup data and default flags.

The [environment record](environment.json) contains UTC times, CPU model, kernel, source and executable hashes, and checksums of the uncompressed logs. The main run shared four physical cores of a Ryzen 9 7940HS (logical CPUs 1, 2, 6 and 7). Only one benchmark process ran at a time. The host used its normal frequency governor. OS file caches could stay warm between processes.

The [runner](../../../tools/bench.zig) randomized the order of workloads per round and engines within a workload. It checked startup output, integer results, batch checksums and signatures. A temporary copy substitutes a command line flag for the runner's previous-build slot so it can spawn the capped engine directly. Each run has its own process. The [child monitor](../../../tools/child.zig) measures elapsed time from just before spawn through exit and collects Linux resource usage.

| Data | Cases | Processes | Measurement |
| --- | ---: | ---: | --- |
| [Fixed work](fixed.jsonl.gz) | 50 | 1,740 | Same input sequence and call counts for all engines, including load and minimal startup |
| [After warmup](warm.jsonl.gz) | 39 | 1,287 | Seven timed batches per process, excluding startup and cold library loads |
| [One CPU](single.jsonl.gz) | 15 | 495 | Same fixed application workloads repeated on CPU 1 |

The fixed run used 11 rounds per program and 41 for minimal startup. The [round counts](rounds.json) were frozen before measurement. A separate two-engine pilot targeted roughly 300 ms of work on the slower engine, with at least four rounds through the inputs. Navier–Stokes and Splay use 70 and 255 rounds respectively to match their state transitions in the warmed run. In the CSV, `fixed_calls` also counts the initial reference calls. Cold loads call each input once. Startup runs `print(6 * 7)`. The main fixed run used seed 27122601. The one-CPU control used 27122603 for libraries and 27122604 for Octane. Its rows have a `single/` prefix and stay out of the main panel.

The warmed run used seed 27122602 and the unchanged [timing harness](../../../benchmarks/measure.js). It targets 250 ms of warmup and 100 ms per batch, except for the two stateful cases which use fixed counts. Each batch time is divided by its call count. The median of those seven values represents the process. Adaptive runs perform different amounts of work, so all CPU and RSS comparisons come from the fixed runs.

The warmed run and the one-CPU library control were interrupted in rounds nine and ten respectively. The runner's `--resume` option checked the seeded schedule, signatures and sample counts of their first 960 and 288 records. These were complete groups of three engines. The resumed outputs preserved those prefixes byte for byte. The next group started afresh in each case. The environment record includes the resume times and prefix digests.

For each program the analysis takes the median across processes, then divides the two engine medians. The geometric mean of these ratios weights each program equally. CPU occupancy instead uses the sum of user and system CPU time divided by the sum of wall time, with 100% representing one busy CPU. Peak RSS is the median of per-process high-water marks in MiB. The 95% percentile intervals use 5,000 bootstrap draws of whole trial numbers with replacement. Each draw preserves engine pairing and the set of programs. The intervals describe repeatability on this host. Workload choice and other hardware can change the ranking.

## Reproduction

Verify the archived logs and rebuild the report using only Python 3.10 or newer. Run from the repository root with assertions enabled.

```sh
report=docs/results/bubali-v8-20261227
python3 -B "$report/analyze.py" --dest zig-out/verified-bubali-v8
cmp "$report/medians.csv" zig-out/verified-bubali-v8/medians.csv
cmp "$report/ratios.csv" zig-out/verified-bubali-v8/ratios.csv
```

For a fresh run, use the measured source tree and a new work directory. The fixture tool checks the inputs against the [versioned manifest](../../../tools/benchmarks.txt). The measurement script checks the V8 archive and executable. Choose CPUs available to the process on separate physical cores. The lowest numbered CPU is also used for the control.

```sh
set -eu
export TZ=UTC LC_ALL=C
report=docs/results/bubali-v8-20261227
mkdir -p zig-out
run=$(mktemp -d "$PWD/zig-out/bubali-v8.XXXXXXXX")
zig build -Doptimize=fast --prefix "$run/build" install benchmark-runner
zig build benchmark-data -- "$run/data"
curl -fSL https://storage.googleapis.com/chromium-v8/official/canary/v8-linux64-rel-16.2.68.zip -o "$run/v8.zip"
printf '%s  %s\n' e3cfafd57c5f4588d102b0b6059847197d77901fa6d5eb5dd22334de7cfffe2a "$run/v8.zip" | sha256sum -c -
unzip -q "$run/v8.zip" -d "$run/v8"
python3 -B "$report/measure.py" "$run" --cpus 1,2,6,7
python3 -B "$report/analyze.py" "$run" --dest "$run/report"
```
