# AArch64 checks for Build 819

The cross-compiled executables ran on Linux under QEMU user-mode emulation 8.2.2. The measurements in the [performance report](../../inlining-results.md) used native x86-64 processes. This page covers correctness. The [input hashes](inputs.sha256) identify the emulator, the [runner hashes](cross.sha256) identify the additional local binaries and the [engine manifest](engine.sha256) identifies the exact Zig sources.

## Comparing Test262 across architectures

The [shard records](test262-shards.tsv) contain the counts for both targets. Each `run_sha256` covers the lines beginning with `RUN `, including the relative path, strictness and newline. Each `log_sha256` also includes the final line with the counts. The [totals](test262-all.tsv) concatenate the `RUN ` lines in shard order for each configuration. Every run covered the same 103,968 distinct variants in 54,110 files. We checked that every shard had the same ordered list on both targets in all modes.

The [five AArch64 runs](test262-arm.txt) each passed all 103,968 variants with zero skipped files, harness failures, fuel exhaustion or fallbacks. The native JavaScript configurations recorded no interpreter entries. The counters shown below describe the emulated runs.

| Mode | Passed | Native entries | Optimized entries | Loop transfers | Deoptimizations |
|---|---:|---:|---:|---:|---:|
| Interpreter | 103,968 | 0 | 0 | 0 | 0 |
| Baseline | 103,968 | 135,881,741 | 0 | 0 | 0 |
| Automatic | 103,968 | 105,548,254 | 101,371,440 | 18,762 | 6,771 |
| Optimizing | 103,968 | 105,354,058 | 103,132,517 | 38,863 | 46,401 |
| Optimizing with frequent GC | 103,968 | 105,354,323 | 103,132,670 | 38,923 | 46,458 |

Some execution counts differ from [x86-64](README.md#test262). The full suite checks JavaScript behavior and includes timing-sensitive tests. We required the same cases, outcomes and native execution guarantees on each target. The [fixed benchmark replays](../inlining/counters/README.md#replaying-the-workloads-on-both-architectures) also matched the individual JIT counters across targets.

The reference corpus is Test262 commit `2d7b22ad527737bf5017469aacffb5fa7ba19c60`. The commands below reproduce all five AArch64 runs with Bash and Zig 0.17.1. Set `suite` to the corpus root and `qemu` to the emulator. Run from the repository root. The archived runs used eight concurrent shards. Running the loop sequentially gives each shard its own process with lower peak memory.

```sh
set -eu
export TZ=UTC LC_ALL=C
out=$(mktemp -d)
zig build test262-runner -j1 -Doptimize=safe -Dtarget=aarch64-linux --prefix "$out"
for mode in off baseline auto optimized stress
do
    case $mode in
        off) set -- --jit=off ;;
        stress) set -- --jit=optimized --require-native --gc-interval=64 ;;
        *) set -- --jit="$mode" --require-native ;;
    esac
    for shard in {1..8}
    do
        log="$out/$mode-$shard.log"
        "$qemu" "$out/bin/bubali-test262" "$suite" --shard="$shard/8" \
            --no-inline-counters --fuel=0 --verbose "$@" >"$log" 2>&1
        tail -1 "$log"
    done
    grep -h '^RUN ' "$out"/"$mode"-?.log | sha256sum
done
```

To check the x86-64 build, omit `-Dtarget=aarch64-linux` and `"$qemu"`. The engine tests, d8 comparisons, generated programs and known external differences are in the [verification summary](README.md).

## WebAssembly

Both targets passed the same [WebAssembly core assertions](wasm-core.txt) as [Build 236](../verified-236/wasm-core.txt). Version 2 passed 52,915 of 52,915 across 148 files and version 3 passed 63,970 of 63,970 across 258 files. The runner excludes 1,091 and 1,229 text-only modules respectively. A WebAssembly function can switch between native and interpreted operations. Its entry counts are independent of Test262’s JavaScript execution counters.

Use the [fixture preparation instructions](../../wasm.md#reproducing-core-tests) to set up `base`. The [fixture manifest](wasm-files.sha256.gz) covers all 13,224 files in `spec2` and `spec3`. The commands below use the same `out` and `qemu` as above.

```sh
gzip -dc docs/results/verified-819/wasm-files.sha256.gz | (cd "$base" && sha256sum --quiet -c -)
zig build wasm-runner -j1 -Doptimize=safe -Dtarget=aarch64-linux --prefix "$out"
"$qemu" "$out/bin/bubali-wasm-spec" "$base/spec2" --jit=optimized --v2
"$qemu" "$out/bin/bubali-wasm-spec" "$base/spec3" --jit=optimized
```

### JavaScript API

The [full API suite](wasm-api.txt) returned byte-identical assertion results on both architectures. The runner completed 48 files with no harness errors and 1,192 of 1,200 assertions passing. The eight failures match [Build 236](../verified-236/wasm-api.txt). One checks `WebAssembly.Exception.length`, three check the limit on memories per module and four check table limits. This suite exits with status 1 when run with those known failures.

The first AArch64 attempt lost its child process during `limits.any.js` under host memory pressure. A fresh run with more available memory completed the same file and all other tests. The recorded run under emulation peaked at about 4.3 GiB. Both architectures included the limits file.

Use the [JavaScript API setup](../../wasm.md#javascript-api-tests) to download the pinned test harness. For AArch64, set `arm` to the [cross-compiled Bubali shell](executables.sha256). The wrapper below lets the host runner start the emulated shell for each input file.

```sh
export BUBALI_QEMU="$qemu" BUBALI_ARM="$arm"
cat > "$out/run-arm" <<'EOF'
#!/bin/sh
exec "$BUBALI_QEMU" "$BUBALI_ARM" "$@"
EOF
chmod +x "$out/run-arm"
zig build wasm-api -Doptimize=fast -- "$base/v3/test/js-api" "$base/testharness.js" \
    --engine="$out/run-arm"
```
