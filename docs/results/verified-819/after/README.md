# Verifying the stripped debug fix

After the [timed comparison](../../../inlining-results.md), a separate `zig test src/root.zig -fstrip` run exposed two signed-zero failures in `Math.pow`. The unmodified math routine dated back to Build 235. The failing configuration used Zig 0.17.1’s x86-64 backend in debug mode. Normal debug, safety-checked, fast and LLVM debug builds all passed the math test.

A separate Zig program reproduced the problem without the engine. When an equality result is reused in a short-circuit expression, the generated branch can read flags from the instruction that stores the boolean result. For example, an exponent of 3 could be classified as even. Commit `3df401d19c751ec04d18f0906d50e19b5dce171f` keeps [the integral check](../../../../src/math/elementary.zig) in its own function. The unit test now also checks odd powers of negative infinity and the last representable odd integer below 2⁵³.

## What the benchmark measures

The [source manifest](engine.sha256) for the follow-up, Build 821, differs from [Build 819](../engine.sha256) in one file, `src/math/elementary.zig`. We compared both fast shells and both safety-checked Test262 runners against their respective Build 819 binaries. Each pair had identical machine code, allocated sections, entry point and program headers. Removing symbols and debug metadata from copies of the completed binaries gave byte-identical files in each pair. The complete files have [different hashes](executables.sha256). Build paths and source line information can differ.

The [comparison records](images.tsv) contain the SHA-256 for each code section and for the copies made with LLVM 19.1.1. The reported times and traces use the original Build 819 binaries, with no new timing data from Build 821. The `-fstrip` flag used to reproduce the debug issue acts at compile time. The comparison here removes symbols after compilation.

To verify the archived binaries on the measurement machine, run this from the repository root in Bash.

```sh
set -euo pipefail
here=docs/results/verified-819/after
sha256sum --quiet -c "$here"/{engine,harness,executables}.sha256
work=$(mktemp -d)
while IFS=$'\t' read -r program arch before after size digest code
do
    if [[ $program == program ]]; then continue; fi
    cmp <(readelf -lW "$before") <(readelf -lW "$after")
    llvm-objcopy-19 --strip-all "$before" "$work/first"
    llvm-objcopy-19 --strip-all "$after" "$work/second"
    cmp "$work/first" "$work/second"
    test "$(wc -c < "$work/first")" -eq "$size"
    printf '%s  %s\n' "$digest" "$work/first" | sha256sum --quiet -c -
    llvm-objcopy-19 -O binary --only-section=.text "$after" "$work/code"
    printf '%s  %s\n' "$code" "$work/code" | sha256sum --quiet -c -
done < "$here/images.tsv"
rm -- "$work/first" "$work/second" "$work/code"
rmdir -- "$work"
```

## Native tests and d8

The 934 engine tests passed in the default debug configuration on [x86-64](unit-native.txt.gz) and [AArch64 under QEMU](unit-arm.txt.gz). These used the original groups of 50 tests. With `-fstrip` each full debug suite also passed in a single process on [x86-64](unit-native-strip.txt.gz) and [AArch64](unit-arm-strip.txt.gz). An [initial run with safety checks](test-safe.txt) reran all 934 engine tests and reused the [23 host tool tests](../test-safe.txt) from the earlier run. The full runs below used fresh caches.

The [repeat checks](repeat.tsv) matched Build 819. Each release shell passed 804 comparisons in `--d8` mode, 603 comparisons against its own interpreter and 6,149 generated inlining checks. The stripped x86-64 debug shell also passed all 804 d8 and 603 internal comparisons. Without `--d8` the default x86-64 shell differs from d8 in the [same 13 files](../dialect.txt) in each of four modes.

We reran the [95 fixed workloads](../../inlining/counters/README.md#replaying-the-workloads-on-both-architectures) under d8 and both fast shells. Every signature and call count matched. The complete per-program counters were identical to the Build 819 records in automatic, optimizing and baseline modes on both targets.

To repeat the stripped debug tests, set `qemu` to the AArch64 emulator and run the following.

```sh
set -eu
work=$(mktemp -d)
zig test src/root.zig -fstrip
zig test src/root.zig -target aarch64-linux -fstrip --test-no-exec \
    -femit-bin="$work/tests"
"$qemu" "$work/tests"
zig build test -j1 -Doptimize=safe --summary all
```

## Full engine and tool tests

Each build below used a fresh Zig cache and ran all 934 engine tests in one process. The 23 tool tests ran separately on the x86-64 host. These are tests of the engine at different Zig optimization levels. JavaScript tier selection is independent of those levels.

| Zig build | Linux x86-64 | AArch64 under QEMU |
|---|---:|---:|
| Debug with symbols | [957/957](test-debug.txt) | [957/957](test-debug-arm.txt) |
| Safety checks | [957/957](test-safe-native.txt) | [957/957](test-safe-arm.txt) |
| Fast | [957/957](test-fast-native.txt) | [957/957](test-fast-arm.txt) |

### Debug test memory

Zig 0.17.1 uses a global arena for temporary stack unwinding data. On x86-64, two single-process debug runs with the original runner were stopped when the host had less than 1 GiB available. The [build](../../../../build.zig) now selects a [small wrapper](../../../../tools/test_runner.zig) for debug engine tests on these two targets. It supplies `std.heap.smp_allocator` for debug information. Zig’s own runner still provides test selection, reporting, the checked test allocator and leak detection.

The new debug runs reported peak memory of 50 MB for the x86-64 engine process and 203 MB for the emulated one. Compiler memory is listed separately. Both runners returned the same test metadata as the grouped runs above. A separate two-test probe on each architecture reported one intentional leak and one failed assertion with the correct source locations.

The [current tools and build file](harness.sha256) differ from the [originals](../harness.sha256) only in `build.zig` and the added wrapper. Rebuilding both fast shells and both safety-checked Test262 runners reproduced the [same code and data](images.tsv). To repeat the full test runs, put `qemu-aarch64` on `PATH` and run these commands at the repository root.

```sh
set -eu
work=$(mktemp -d)
for mode in debug safe fast
do
    zig build test -j1 --summary all -Doptimize="$mode" --cache-dir "$work/native-$mode"
    zig build test -j1 --summary all -Doptimize="$mode" --cache-dir "$work/arm-$mode" \
        -Dtarget=aarch64-linux -fqemu
done
```

## Checking the changed path

The [power test](powers.js) first warms a call, then replaces a field read with a getter. It evaluates `Math.pow` and `**` on 243 base and exponent pairs after that change. It checks both results, the receiver’s call count and the getter count. Each implementation had to preserve the sign of zero and produce the 244 reference lines from d8. Each automatic run completed 469 graph executions and reconstructed 25 frames on 17 exits.

All [20 comparisons](powers.tsv) matched d8, including the stripped debug builds on x86-64 and emulated AArch64. We also replayed [1,561 Test262 variants](variants.txt.gz) in 852 files in each of the five modes on each target. These cover `Math.pow`, exponentiation, compound assignment, assignment targets and the unary exponentiation staging case. The [five pairs of logs](test262.tsv) were byte-identical across architectures, including the execution counters. The [full Test262 runs on both targets](../targets.md) used the original Build 819 runners.

A further [full x86-64 run](host-all.tsv) with the Build 821 runner passed all 103,968 variants in each of the five modes. Each of the [40 shards](host-shards.tsv) ran the same ordered list of variants as its Build 819 counterpart. No native mode entered the interpreter. The execution counts can vary on timing-sensitive tests. The commands in the [cross-target guide](../targets.md#comparing-test262-across-architectures) apply to x86-64 as well when both `-Dtarget=aarch64-linux` and the QEMU prefix are omitted.

Run the following with `d8` set to the pinned V8 executable, `suite` set to the Test262 checkout and `shell` and `runner` set to the chosen local binaries. For AArch64, replace `prefix=()` with `prefix=(qemu-aarch64-static)`.

```sh
set -euo pipefail
export TZ=UTC LC_ALL=C
here=docs/results/verified-819/after
prefix=()
work=$(mktemp -d)
"$d8" "$here/powers.js" >"$work/ref"
for mode in off baseline auto optimized stress
do
    native=(--require-native)
    case $mode in
        off) args=(--jit=off); native=() ;;
        stress) args=(--jit=optimized --gc-interval=64) ;;
        *) args=(--jit="$mode") ;;
    esac
    "${prefix[@]}" "$shell" "${args[@]}" --jit-stats "$here/powers.js" \
        >"$work/out" 2>"$work/stats"
    cmp "$work/ref" "$work/out"
    "${prefix[@]}" "$runner" "$suite" built-ins/Math/pow \
        language/expressions/{exponentiation,compound-assignment,assignmenttargettype} \
        staging/sm/expressions/exponentiation-unparenthesised-unary.js \
        --no-inline-counters --verbose --fuel=0 "${args[@]}" "${native[@]}" \
        >"$work/$mode.log" 2>&1
    tail -1 "$work/$mode.log"
done
```
