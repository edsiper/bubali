# Reproducing the comparison

The [results](README.md) cover ten [library workloads](../../../benchmarks/libraries.js)
and five [Octane workloads](../../../tools/benchmarks.txt). The primary measure
uses a fixed amount of work. Each application has equal weight in the summary.

## Verify a run offline

Run from the repository root with Python 3.10 or newer. No engine or network
access is needed to recompute the [archived data](runs.zip).

```sh
study=docs/results/bubali-v8-20261229
python3 -B "$study/verify.py"
python3 -B "$study/verify.py" --phase fixed --intervals
python3 -B "$study/verify.py" --details fixed
python3 -B "$study/verify.py" --phase steady --details batch-cpu
python3 -B "$study/verify.py" --details residency
```

[The verifier](verify.py) checks the engine and input manifests, raw file
digests, program list, trial numbers, order positions, exit status, result
signatures and batch sizes. It rejects missing or repeated results. Pass
`--check-source` to check the local Zig source and benchmark files against
the recorded digests. That check is optional so archived measurements can
still be analyzed after development continues.

## Reproduce the measurements

Use Linux, Zig 0.17.1 and the standalone x64 release of d8 16.2.68. Keep
`icudtl.dat` and `snapshot_blob.bin` with the V8 executable. The data step
downloads the [pinned fixtures](../../../tools/benchmarks.txt). An existing
copy of all 19 inputs works too. Choose available logical CPUs on the host.
Use a new output directory for each comparison. Allow about 3 GiB for
executable copies in addition to the builds, their caches and the inputs.

```bash
set -eu
export LC_ALL=C TZ=UTC
study=docs/results/bubali-v8-20261229
d8=/absolute/path/to/d8
mkdir -p zig-out
run=$(mktemp -d "$PWD/zig-out/comparison.XXXXXXXX")
mkdir "$run/previous"
git archive 36d7b8170b6d4e0337e42153db410e2b7e75b73f | tar -x -C "$run/previous"
(cd "$run/previous" && zig build -Doptimize=fast --prefix "$run/stock" install)
zig build -Doptimize=fast --prefix "$run/build" install benchmark-runner
zig build benchmark-data -- "$run/data"
python3 -B "$study/compare.py" \
  --driver "$run/build/bin/bubali-compare" --current "$run/build/bin/bubali" \
  --stock "$run/stock/bin/bubali" --d8 "$d8" --data "$run/data" \
  --quiet-host --cpus 8-11 --single 10 --out "$run/results"
python3 -B "$study/batch_cpu.py" "$run/results" --data "$run/data"
python3 -B "$study/residency.py" "$run/results" --data "$run/data"
python3 -B "$study/verify.py" "$run/results" --check-source --intervals
```

For a quicker comparison add `--phase fixed` to both `compare.py` and
`verify.py` and skip `batch_cpu.py`. Repeat the option for multiple groups.
The CPU replay needs the steady phase. Memory sampling needs the fixed
phase. Leave the output files in place until verification finishes.
The portable archive contains `environment.json`, `binaries.json`, the
phase JSONL files, any `*attempt-*.jsonl` files for repeated groups,
`batch-cpu.js`, `batch-cpu.jsonl` and `residency.csv`. The archive
excludes the binaries and third-party inputs.

For an independent check of measurement noise, use the current executable
for both `--current` and `--stock` in a new output directory. Run the fixed
phase and compare the two Bubali columns. They have separate copies and
the same code.

## What each trial runs

[compare.py](compare.py) prepares eleven independent files per executable
and one copy of each V8 startup data file. In a pilot, two copies of the same
Bubali executable repeatedly differed by more than 10% on RayTrace, even on
one pinned CPU. We could reproduce the difference without changing the code.
The cause is unresolved.

The script rotates the write order, uses the same buffering, flushes each
file, requests eviction of those private pages, then reads it back one page
at a time and verifies its digest. The OS can retain cached pages.
With `--copies=11` trial 1 uses `PATH`, trials 2 through 11 use `PATH.2`
through `PATH.11`, then the sequence repeats. All engines use the same copy
number in each trial. The verifier checks the `executable_copy` in every row
and the file digests in the manifest.

Each engine invocation starts a fresh process. The
[driver](../../../tools/bench.zig) uses deterministic seeds to shuffle
workloads and engine order and runs one child at a time. The JSONL engine
names are `zig` for the current build, `zig-previous` for the starting commit
and `v8` for d8. Default runs use each shell's normal JIT settings. There is
no profiling inside a timed process.

The driver and separate RSS measurements start the engines with exactly
`PATH=/usr/bin:/bin`, `LC_ALL=C` and `TZ=UTC`. The manifest records these
values. A pilot on Lodash showed that changing only the inherited
environment could change anonymous memory by several MiB in the same
binary. Use the same environment when checking individual programs.

### Competing CPU activity

With `--quiet-host`, [the observer](activity.py) samples Linux
`/proc/stat` about once a second. It measures average activity on CPUs
outside the assigned set and also checks each unassigned sibling sharing
a physical core with a measured CPU. A final window shorter than 250 ms
is too short to classify and is skipped.

On the assigned CPUs the observer also compares busy time with the CPU
time charged to the driver and its child processes. It subtracts
two scheduler ticks per assigned CPU for rounding, then divides any
remaining excess by elapsed time. This estimates how much of a single
logical CPU other work used over the whole group. The driver runs alone
as the observer's child so `RUSAGE_CHILDREN` includes only that group.

If either outside measurement exceeds 25% in any window, or excess time
on the assigned CPUs exceeds 25% of one CPU for the group, the script retains
that invocation's raw rows and repeats the **whole group** after a quiet
second. A group includes every engine, all trials and every workload
selected by one driver filter, such as `libraries/` in the fixed phase.
The order, inputs and copy numbers stay the same. Engine performance has
no role in this decision. The environment manifest records the peaks,
raw timing counters, sample count and decision for every attempt. The verifier checks the
schedule, cutoff and hashes of excluded files.

This check estimates contention. It leaves some sources of noise unmeasured.
Shared caches, power limits and short bursts can still affect timings.
Omit the option for an uninterrupted run on a busy machine.

| Phase | Trials per engine and input program | Work per process |
| --- | ---: | --- |
| `startup` | 41 | Start a shell, evaluate `print(6 * 7)` and exit. |
| `load` | 11 | Load a library and run every input once, including the final result check. |
| `short` | 11 | Run all inputs once for validation, then time a single additional round. |
| `interpreted` | 7 | Repeat the short workload using `--jit=off` on both Bubali versions and `--jitless` on d8. These engine names end in `-off`. |
| `fixed` | 11 | Run one check round and the original [fixed number of rounds](../bubali-v8-20261227/rounds.json). |
| `single` | 7 | Repeat the fixed amount of work with all child threads restricted to one logical CPU. |
| `steady` | 7 | After validation, warm up for one fixed batch, then time three more batches of the same size. |
| `warm` | 7 | Run the repository's [adaptive harness](../../../benchmarks/measure.js) with 250 ms warm-up and seven samples targeting 100 ms each. Stateful Splay and Navier–Stokes use fixed iteration counts. |

A round visits every input in order. Equal work includes the validation
calls, setup, checksum and teardown. For Acorn the final tree is traversed
outside the timed parsing loop. Stateful results reflect the number of
updates, so the verifier compares those signatures only across matching
amounts of work. A matching signature checks the observed result. The
[engine test suites](../../testing.md) provide broader behavioral checks.

## Reading the figures

- **CPU** adds user and system time for all threads in the child. **Elapsed**
  covers process launch through exit. Multiple compiler threads can spend
  more CPU in less elapsed time.
- **Warmed CPU** uses a [separate replay](batch_cpu.py) of every steady
  trial with the same affinity, engine copy, inputs and running order. After
  the validation call and one warm-up batch, both shells print a marker and
  wait on stdin. The parent reads the child's process CPU clock just before
  releasing it and again when it receives the second marker after the three
  timed batches. The clock includes all worker threads, even those compiling
  or collecting garbage during these batches. The interval includes pipe
  synchronization and excludes the final signature check and teardown.
  A monotonic clock measures elapsed time across the same boundaries.
  The replay checks signatures and call counts against the steady run.
  Under `--quiet-host`, each replay checks host activity after every process
  and repeats the full library or Octane group on interference. The primary
  process and JS timings still come from the original harness.
- **Peak RSS** is the resident high-water mark from Linux child accounting.
  It includes file-backed and shared pages. The [independent sampler](residency.py)
  reruns the first three fixed trials per application and engine, reading
  `/proc/PID/status` about once a millisecond. It records anonymous, file-backed
  and shared memory together at the highest observed total. Sampling may miss
  a peak. These runs contribute no timing data.
- **Batch time** measures elapsed time per complete JS call inside the
  harness. Each process contributes its median across timed batches. Only this normalized metric is compared for adaptive runs since the
  amount of work can vary between engines.
- Use the median per program and engine, then divide Bubali's median by the
  comparison engine's median. Smaller ratios favor Bubali. The group result
  is the geometric mean of the individual ratios. A win count records ratios
  below one, including differences within measurement noise.
- The optional intervals use 5,000 bootstrap draws with replacement, pairing
  all three engines by trial within each program. The 2.5th and 97.5th
  percentiles describe repeatability on this machine and set of programs.
  They do not predict performance on a new workload, CPU or engine version.
