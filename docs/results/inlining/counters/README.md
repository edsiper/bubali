# What the inliner removed

These runs used `--jit-stats`. They explain the work done during equal numbers of iterations. The [timed comparison](../README.md) used the regular shell without counters.

Each process ran the workload’s initial result check, a fixed warmup, then either [two batches](two-batches.tsv) or [four batches](four-batches.tsv). For each build and program we subtracted the shorter process’s totals from the longer process’s totals. The [differences](additional.tsv) include any extra compilation or retries that occurred in those two additional batches. Both builds agreed on signature and call counts at each length. All 60 runs reported zero interpreter entries.

| Program | Extra iterations | Direct calls in 220 | Direct calls in 819 | Reduction | Inline bailouts | Frames reconstructed | Inlined constructors |
|---|---:|---:|---:|---:|---:|---:|---:|
| Richards | 64 | 1,100,352 | 1,344 | 99.88% | 0 | 0 | 576 |
| RayTrace | 12 | 855,648 | 14,773 | 98.27% | 192 | 318 | 635,866 |
| DeltaBlue | 52 | 475,553 | 2,726 | 99.43% | 12 | 47 | 59,041 |

In Richards, the direct call count dropped from 17,193 to 21 per iteration. Over all 64 extra iterations, method caches hit 420,288 times and the JIT emitted zero additional bytes. During the longer RayTrace and DeltaBlue runs, new code still appeared. Constructor inlining currently creates a real object. The counts above show opportunities to investigate escape analysis. They do not establish how many objects can be removed.

## Checks eliminated during compilation

In a [two-batch replay with automatic tiering](replay-host-counted.tsv), the compiler recorded the following eliminations. These totals include startup and warmup. A loop can execute a compiled operation many times. A recompilation can also remove a check again. These numbers count compiler decisions, so they cannot be converted to dynamic instructions or time saved.

| Program | Inlined calls | Guards removed | Bounds checks removed | Loads removed |
|---|---:|---:|---:|---:|
| Richards | 284 | 1,770 | 2 | 242 |
| RayTrace | 1,304 | 3,871 | 10 | 2,107 |
| DeltaBlue | 3,121 | 11,089 | 13 | 2,948 |
| All 15 warmed programs | 14,663 | 40,688 | 162 | 13,183 |

The guard column includes receiver, shape, property path and operand checks. A separate counter tracks bounds proofs. All 15 programs reached at least one successful graph execution. The [recovery example](../../inlining-cases/README.md#see-one-bailout) shows how to trigger an exit after the JIT has reused a checked index.

## Collections during the extra iterations

The [heap counters](collection-counts.tsv) show why RayTrace is a useful test for scalar replacement. Twelve additional renders cost both builds 195 collections including 174 minor collections. The [collector](../../../../src/heap.zig) reclaimed 798,584 heap entries in Build 220 and 798,792 in Build 819. These counts cover every kind of heap entry. A particular freed entry cannot be attributed to an inlined constructor from these totals alone.

The additional DeltaBlue work triggered 32 collections in each build, including 28 minor collections. Neither build needed a collection during the extra Richards iterations.

## Reading the counters

* `direct_calls` counts entries through the [direct call path](../../../../src/execution.zig) after it installs a child frame. It omits other entry paths and counts calls, whereas the [Richards profile](../profile/README.md) counts samples of CPU time.
* `ssa_sites`, `ssa_calls`, `ssa_guards_removed`, `ssa_bounds_removed` and `ssa_loads_removed` describe compilation decisions. Recompilation can count a site more than once. `ssa_depth` is the maximum logical depth including charged builtin and forwarding frames. At most nine JavaScript frames need reconstruction.
* `ssa_hits` counts completed region executions. `inline_bailouts` counts exits to recovery. A single exit may reconstruct several JavaScript frames and terminal calls can restore a wrapper for stack inspection. `code_bytes` is cumulative generated code size.
* `ssa_constructors` counts executed construction steps. An initializer containing a literal can contribute to both `ssa_constructors` and `ssa_literals`. The two counters overlap. Empty fields mark counters unavailable in an older binary.
* A further [30 control runs](control.tsv) compared Build 819 with its [graph-disabled variant](../control/README.md), labelled 820 in this file. They used the shorter input sequence. Calls and signatures agreed. All 15 programs executed graph regions in Build 819 and recorded zero graph sites with the variant.

## Replay

The [fixed-count driver](measure.js) is the regular [benchmark driver](../../../../benchmarks/measure.js) with a fixed number of rounds for the ten libraries and five Octane inputs. NavierStokes and Splay keep their original stateful schedules. The libraries use four warmup rounds and three rounds per batch, Richards uses 64 and 32, RayTrace uses 8 and 6, and DeltaBlue uses 48 and 26. A round calls the workload once per input. The call counts in the tables exclude the initial result check.

From the repository root, set `shell` to either executable and `inputs` to the pinned external fixture directory.

```sh
driver=docs/results/inlining/counters/measure.js
for n in 2 4
do
    for app in richards raytrace deltablue navier-stokes splay
    do
        "$shell" --jit-stats "$inputs/base.js" "$inputs/$app.js" "$driver" -- octane "$app" 1 1 "$n"
    done
    for app in acorn babel handlebars lodash marked mustache pako prettier react typescript
    do
        set -- "$inputs/$app.js"
        case "$app" in
            acorn) set -- "$@" "$inputs/acorn-source.js" ;;
            prettier) set -- "$inputs/prettier2.js" "$inputs/parser-babel.js" ;;
            react) set -- "$@" "$inputs/render.js" ;;
        esac
        "$shell" --jit-stats benchmarks/host.js "$@" benchmarks/libraries.js "$driver" -- libraries "$app" 1 1 "$n"
    done
done
```

The shell prints batch counts and the checksum on standard output. The first standard-error line contains the counters. The last two numeric arguments before `"$n"` are ignored for these fixed workloads.

## Focused JIT cases

We also ran the 35 [guarded workloads](../../../../benchmarks/guarded.js) with a [fixed-count driver](guard-measure.js). Each of Build 220, Build 819, the graph-disabled control and d8 ran 256 warmup calls and two or four batches of 256 alternating calls. All 280 processes agreed on signatures and counts. The tables contain the [three Zig runs at each length](jit-counts.tsv) and the [512-call differences](jit-additional.tsv). The first argument after `--` selects the two-input protocol.

```sh
measure=docs/results/inlining/counters/guard-measure.js
for n in 2 4
do
    "$shell" --jit-stats benchmarks/guarded.js "$measure" -- zig field-read 1 1 "$n"
    "$d8" benchmarks/guarded.js "$measure" -- zig field-read 1 1 "$n"
done
```

Build 819 recorded additional completed graph executions on 26 of the 35 cases. On the remaining nine, neither length recorded a graph hit or inline bailout. These were `construct`, `gaps`, `iterators`, `math-map`, `math-reduce`, `text-fold`, `typed-fields`, `word-fold` and `word-offsets`. A compile-time site count alone would incorrectly classify them as using graph inlining. The timed shells ran without counters, so a timing difference between the two executables on one of these nine cases cannot establish an execution cost for an inlined region.

## Replaying the workloads on both architectures

The [replay script](replay.sh) checks all 95 rows with a deterministic schedule. It uses the same library, Octane and JIT drivers as the counter experiments above with two measured batches. The [driver for the other throughput cases](fixed.js) runs 32 warmup rounds and two batches of 16 rounds. The ten cold loads and the shell startup check run once per process. Each process checks its own results. The comparison ignores elapsed time and checks the final signature, warmup calls and both batch sizes against d8.

The [reference signatures](replay-signatures.tsv) cover the exact schedules in this check. Splay and NavierStokes depend on the number of state updates, so they have different signatures with two and seven batches. All other signatures also matched the primary trials. The emulated runs contribute no timing results.

All 95 programs matched the pinned d8 output in Build 220 on x86-64 and Build 819 on both architectures. Build 819 ran once without counters and once with counters in automatic mode, then with counters in optimizing and baseline modes. There were no interpreter entries in any counted run. Each pair of x86-64 and AArch64 logs agreed on all 19 columns. The [summary](replay-summary.tsv) also splits the results by workload group.

| Tier | x86-64 results | AArch64 results | Native entries | Programs with graph hits | Inline bailouts | Frames restored on bailout |
|---|---|---|---:|---:|---:|---:|
| Automatic | [host](replay-host-counted.tsv) | [ARM](replay-arm-counted.tsv) | 41,123,676 | 66 | 4,083 | 6,243 |
| Optimizing | [host](replay-host-opt.tsv) | [ARM](replay-arm-opt.tsv) | 52,471,207 | 43 | 988 | 1,226 |
| Baseline | [host](replay-host-baseline.tsv) | [ARM](replay-arm-baseline.tsv) | 101,499,523 | 0 | 0 | 0 |

Automatic tiering compiled graphs for the 15 warm cases after collecting feedback in baseline code. It recorded 9,102,949 successful region executions in that group alone. Forcing the optimizing tier can give a site less feedback when it first compiles. This explains why a higher optimization setting does not imply a bigger graph.

To reproduce, use Bash, jq, GNU coreutils and QEMU user-mode emulation. The [input hashes](../../verified-819/inputs.sha256) identify the programs and [shell binaries](../../verified-819/executables.sha256). Set `inputs`, `workloads`, `before`, `after` and `d8` as in the [benchmark guide](../README.md#reproduction). Set `arm` to the AArch64 shell and `qemu` to the emulator.

```sh
set -eu
script=docs/results/inlining/counters/replay.sh
work=$(mktemp -d)
replay() {
    local name=$1
    shift
    bash "$script" "$inputs" "$workloads" "$@" >"$work/$name.tsv"
    cut -f1-5 "$work/$name.tsv" >"$work/signatures.tsv"
    cmp "$work/signatures.tsv" docs/results/inlining/counters/replay-signatures.tsv
}
replay v8 "$d8"
replay previous "$before"
replay host "$after"
replay host-counted "$after" --jit-stats
replay arm "$qemu" "$arm"
replay arm-counted "$qemu" "$arm" --jit-stats
replay host-opt "$after" --jit=optimized --jit-stats
replay arm-opt "$qemu" "$arm" --jit=optimized --jit-stats
replay host-baseline "$after" --jit=baseline --jit-stats
replay arm-baseline "$qemu" "$arm" --jit=baseline --jit-stats
```

The [hashes](replay.sha256) cover the complete TSV files from the reported run. Only the first five columns are expected to be invariant across binaries and configurations.

### Counting frames on exits

The [recovery path](../../../../src/jit_resume.zig) also runs for a successful terminal call to a native function. It restores one JavaScript wrapper so a callback can observe it. Consequently `reconstructed_frames / inline_bailouts` can overstate the average number of suspended frames on a miss. We distinguished the two reasons for restoration in separate runs.

The [diagnostic patch](depth.patch) records the chain length at each inline bailout, and counts wrappers independently. The [per-program table](depth.tsv) and [totals](depth-totals.tsv) record these columns. For each row, the number of inline bailouts equals the sum of the nine counts. Weighting the counts by their depth gives the number of frames restored after a bailout. Adding the wrappers gives the original release counter. Each instrumented replay matched the corresponding release replay on all 19 original columns, including the signatures, entry counts and graph statistics.

Across all 95 cases, automatic tiering restored 6,243 frames on 4,083 exits and 6,974 wrappers on successful native transfers. All wrapper restorations came from Handlebars. The 21 exits in Richards restored 34 frames, the 323 in RayTrace restored 548 and the 32 in DeltaBlue restored 97. These counts include startup and warmup. The earlier subtraction isolates additional batches, which needed no further exits in Richards.

In automatic mode the deepest ordinary exit in this replay needed six JavaScript frames. The [directed probes](../../inlining-cases/forced/README.md) test rarer paths and include exits that require all nine frames.

Using the paths above, run the following in a temporary tree with the same revision, Bash, patch and Zig 0.17.1. The [hashes](depth.sha256) identify the extra outputs. Build paths can change binary hashes.

```sh
mkdir "$work/src"
git archive f9d66b8 src tools examples build.zig build.zig.zon | tar -xf - -C "$work/src"
patch -s -d "$work/src" -p1 < docs/results/inlining/counters/depth.patch
(
    cd "$work/src"
    zig build -j1 -Doptimize=fast --prefix "$work/native"
    mkdir -p "$work/arm64/bin"
    zig build-exe -O fast -fstrip -target aarch64-linux --dep bubali -Mroot=src/main.zig \
        -O fast -fstrip -target aarch64-linux -Mbubali=src/root.zig -femit-bin="$work/arm64/bin/bubali"
)
export BUBALI_REPLAY_DEPTH=1
for name in counted opt
do
    tier=auto
    if test "$name" = opt; then tier=optimized; fi
    replay "host-$name" "$work/native/bin/bubali" --jit-stats --jit="$tier"
    replay "arm-$name" "$qemu" "$work/arm64/bin/bubali" --jit-stats --jit="$tier"
    for arch in host arm
    do
        cut -f1-19 "$work/$arch-$name.tsv" > "$work/base.tsv"
        cmp "$work/base.tsv" "docs/results/inlining/counters/replay-$arch-$name.tsv"
    done
    cmp "$work/host-$name.tsv" "$work/arm-$name.tsv"
done
unset BUBALI_REPLAY_DEPTH
```
