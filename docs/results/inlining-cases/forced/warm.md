# Forcing exits in warmed programs

The [same probe](README.md) can exercise real calls in the library and Octane programs. Each fresh process runs the [fixed two-batch driver](../../inlining/counters/measure.js) and checks the workload’s internal assertions, output signature and call counts against the [d8 reference](../../inlining/counters/replay-signatures.tsv). These runs test results only. They contribute no timing data to the [comparison](../../../inlining-results.md).

A control process first records the largest number of eligible operations in one region. Later processes force the first, second and subsequent eligible operations up to that count. The selection applies to every compiled region in that process. Some positions occur only on untaken paths. Changing tiering after one miss can cause an earlier or later exit in another part of the run. These checks cover the eligible positions observed in the control. They cannot guarantee coverage of every graph or execution path.

### The three target programs

All three configurations returned the expected results in 774 processes each, including one control for each program. The controls matched the unmodified release on native entries, successful graph executions, inline bailouts and frame restorations. All three configurations agreed on every counter in the directed runs.

| Program | Selected positions | Positions with at least one forced exit | Forced exits | Frames needed | Maximum frames per exit |
|---|---:|---:|---:|---:|---:|
| Richards | 168 | 167 | 56,535 | 105,812 | 6 |
| RayTrace | 119 | 118 | 8,320 | 12,632 | 3 |
| DeltaBlue | 484 | 443 | 45,719 | 182,419 | 9 |

These are counts **per configuration**. An exit can occur repeatedly at the same position. Only the inserted jumps contribute to these totals. DeltaBlue included 412 forced exits at the nine-frame limit. A position with no forced exit still had to produce the expected result.

### All 15 warmed programs

The [summary](warm.tsv) records the x86-64 safety-checked build as `native`, x86-64 release mode as `fast` and the safety-checked AArch64 build under QEMU as `arm64`. The per-process files cover [x86-64 safety checks](warm-native.tsv.gz), [x86-64 release mode](warm-fast.tsv.gz) and [AArch64 on the three target programs](warm-arm64.tsv.gz). Every process required a native entry and zero interpreter entries.

All 1,379 processes passed on each x86-64 build. The 15 control runs determined 1,364 positions to probe. Of those positions, 1,110 reached at least one forced exit. Each build exercised 342,070 forced exits with 598,389 frames to restore. The number of forced exits at each depth agreed for every program and position.

For each program, the [control comparison](warm-controls.tsv) checks four counts against the unmodified release. They are native entries, successful graph executions, inline bailouts and restored frames. The fast probe matched all 15 release controls. In the safety-checked build, Babel, Handlebars, Lodash and Prettier followed different paths. Across the control and directed processes for these four programs, 110 rows differed on at least one activity counter. The results and input schedules still matched. Use the unmodified release for timing and performance attribution.

### Reproducing the checks

Use the disposable checkout from the [recovery test](README.md#reproduction), including the patched safety-checked binaries. The following commands also build the x86-64 probe with release optimizations and without debug symbols. Set `inputs` to the [pinned fixtures](../../verified-819/inputs.sha256), and `qemu` to the AArch64 emulator. The [script](warm.sh) needs Bash, jq and GNU coreutils.

```sh
set -eu
here=docs/results/inlining-cases/forced
counters=docs/results/inlining/counters
mkdir -p "$work/fast/bin"
(
    cd "$work/tree"
    zig build-exe -O fast -fstrip --dep bubali -Mroot=src/main.zig \
        -O fast -fstrip -Mbubali=src/root.zig -femit-bin="$work/fast/bin/bubali"
)
for program in octane/{richards,raytrace,deltablue,navier-stokes,splay} \
    libraries/{acorn,babel,handlebars,lodash,marked,mustache,pako,prettier,react,typescript}
do
    name=${program#*/}
    for build in native fast
    do
        bash "$here/warm.sh" "$counters" "$inputs" "$program" \
            "$work/$build/bin/bubali" >"$work/$build-$name.tsv"
    done
    case $name in
        richards|raytrace|deltablue)
            bash "$here/warm.sh" "$counters" "$inputs" "$program" \
                "$qemu" "$work/arm64/bin/bubali" >"$work/arm64-$name.tsv"
            cmp "$work/native-$name.tsv" "$work/arm64-$name.tsv"
            cmp "$work/native-$name.tsv" "$work/fast-$name.tsv"
            ;;
    esac
done
```
