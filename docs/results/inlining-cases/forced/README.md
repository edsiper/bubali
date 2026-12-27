# Forcing exits through existing recovery points

A real guard failure is rare once a call site has stable feedback. This test asks what happens if a hot operation has to resume in baseline code even while its inputs still match.

The [probe patch](force-exit.patch) applies to a disposable checkout of Build 819. It adds one optional jump per selected operation using the regular assembler. There are no changes to the [frame reconstruction implementation](../../../../src/jit_resume.zig). The benchmarked release contains no probe.

## Test design

* In each inlined region, the test numbers operations that have a saved state and generate at least one miss edge to the standard recovery path. It skips dispatch to an alternate candidate. Multiple checks for a single operation count as one position.
* A control run with no forced exits reports the largest number of eligible operations in any one region. Each later process chooses one zero-based position, independently within every graph compiled during that run. If a graph reaches the selected operation, it takes the existing miss handler before executing the operation. The relay counts this event by the depth of the saved JavaScript frame chain.
* Every process runs [the same fixture](../../../../tests/ssa-recovery.js) and must produce 415 lines. The [script](replay.sh) requires byte-for-byte equality on standard output. In `--d8` mode it uses d8 as the reference. In default mode it uses the unmodified interpreter. Both expose `gc()`. The two reference outputs differ at line 42 because an existing test reads `probe.arguments` after reassigning a parameter.
* We ran automatic and optimizing modes with ordinary GC and with a collection request every 64 allocations. A forced miss can change later feedback, tiering and the regions compiled during a process. A position can be compiled and never reached. The counts cover the exercised paths, with no claim that every possible frame state was tested.

## Results on the recovery fixture

All 500 processes on each target matched the reference. These include eight controls and 492 runs with a selected position. Of those 492 runs, 364 reached at least one forced exit. The [x86-64](native.tsv) and [emulated AArch64](arm64.tsv) records agreed on every reported counter. Each architecture exercised 156,736 forced exits with **234,358 JavaScript frames** to reconstruct, including 96 exits at the nine-frame limit. No JIT process entered the interpreter.

| Suspended JavaScript frames | Forced exits per architecture |
|---:|---:|
| 1 | 95,338 |
| 2 | 50,982 |
| 3 | 8,000 |
| 4 | 912 |
| 5 | 544 |
| 6 | 416 |
| 7 | 256 |
| 8 | 192 |
| 9 | 96 |

The [summary](summary.tsv) groups the runs by architecture, shell mode, tier and collection interval. `probe_max` is the largest eligible operation count in a single region for that process. `probe_sites` counts compiled probes. Each `probe_depth_N` counts only executions of the inserted jump at that depth. The ordinary `inline_bailouts` and `reconstructed_frames` counters also cover unforced activity. The latter includes wrappers restored for some successful tail calls into native code. The forced frame total is the sum of each `probe_depth_N` multiplied by `N`.

The [manifest](inputs.sha256) gives the shell and fixture hashes. The reference hashes use `d8.out` for d8 and `default.out` for the release interpreter.

The [warmed workload checks](warm.md) apply the same technique to all 15 library and Octane cases. The x86-64 probe built in fast mode also replayed these 500 fixture processes and matched every safety-checked counter. To reproduce that check, use the fast binary from the linked instructions in place of the native safety-checked shell.

## Reproduction

The [source manifest](../../verified-819/engine.sha256) identifies Build 819. Use Zig 0.17.1, Bash, GNU coreutils, patch, d8 16.2.68 and QEMU user-mode emulation. From the repository root, set `d8` to the pinned engine, `release` to the unmodified x86-64 Build 819 shell and `qemu` to `qemu-aarch64-static`.

```sh
set -eu
here=docs/results/inlining-cases/forced
work=$(mktemp -d)
mkdir "$work/tree"
git archive f9d66b8 src tools examples build.zig build.zig.zon | tar -xf - -C "$work/tree"
patch -s -d "$work/tree" -p1 < "$here/force-exit.patch"
(
    cd "$work/tree"
    zig build -j1 -Doptimize=safe --prefix "$work/native"
    zig build -j1 -Doptimize=safe -Dtarget=aarch64-linux --prefix "$work/arm64"
)
for dialect in default d8
do
    for tier in auto optimized
    do
        for interval in 0 64
        do
            run="$dialect-$tier-$interval"
            set -- "$d8" "$release" "$dialect" "$tier" "$interval"
            bash "$here/replay.sh" "$@" "$work/native/bin/bubali" > "$work/native-$run.tsv"
            bash "$here/replay.sh" "$@" "$qemu" "$work/arm64/bin/bubali" > "$work/arm64-$run.tsv"
        done
    done
done
```

The script exits on a mismatch, timeout, nonzero exit, missing counters or an interpreter entry during a JIT run. It reports the control and selected positions as TSV. Build hashes can depend on the paths used for the disposable checkout.
