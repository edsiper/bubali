# Verified Zig build 150

Verified on 20 December 2026 with Zig 0.17.1. This snapshot passed the same Test262 selection as [the third benchmark](../../validation-rc3.md). It matched 291 of 297 V8 optimization-status checks, up from 252. Timing data in [the comparison](../../comparison-rc3.md) belongs to build 110.

## JavaScript checks

The [native test run](unit.txt) passed all 365 engine and 16 tool tests on Linux x86-64. All 365 engine tests also passed in the Linux AArch64 build under QEMU. The [155 JavaScript fixtures](fixtures.sha256) produced 208,344 reference lines in d8. All [620 runs](differential.txt) matched across the four execution modes.

Each [Test262 run](test262.txt) used eight shards and the same safety-checked runner with unlimited fuel and inline counters disabled. The stress run used `--gc-interval=64`. All five runs covered 54,110 files and 103,968 variants, with zero skips, failures or compilation fallbacks. Every JIT run reported zero interpreter entries. Native code can call runtime helpers and deoptimize to a lower tier.

| Mode | Passed | Native entries | Optimized entries | Loop transfers | Deoptimizations |
|---|---:|---:|---:|---:|---:|
| Interpreter | 103,968 | 0 | 0 | 0 | 0 |
| Baseline | 103,968 | 151,998,407 | 0 | 0 | 0 |
| Automatic | 103,968 | 123,479,802 | 117,216,693 | 14,574 | 3,348 |
| Optimizing | 103,968 | 123,527,389 | 121,307,590 | 38,089 | 45,524 |
| Optimizing with frequent GC | 103,968 | 108,270,342 | 106,050,543 | 38,090 | 45,524 |

The [additional checks](checks.txt) include 1,058/1,058 compatibility-table cases, 140/140 V8 lowering cases and six optimization-status differences. The portable, module and Intl suites each have one difference, the same tests discussed in the [third validation report](../../validation-rc3.md). The sole mismatch on the Rust fixtures remains the previously checked one-step `Math.pow` difference. These suites overlap. Optimization status measures decisions at selected points during execution and gives no overall speed ranking.

## WebAssembly

Both architectures passed [all executable core checks](wasm-core.txt) in the two pinned suites. Each ran 52,915 version 2 checks and 63,970 version 3 checks. The counts exclude text-only modules.

The [full JavaScript API suite](wasm-api.txt) passed 1,192/1,200 with no harness errors. A [separate probe](../../../tests/wasm-embedding.js) ran under build 150 and [the pinned Rust and d8 binaries](../rc3/inputs.sha256). All three produced the [same output](wasm-embedding.txt). The probe compiles small modules without allocating large tables.

| API observation | Pinned suite expects | Zig, Rust and V8 observed |
|---|---|---|
| `WebAssembly.Exception.length` | 1 | 2 |
| Two memories in one module | Compilation fails | Compilation succeeds |
| Table with initial length 10,000,001 | Compilation succeeds and instantiation fails | Validation and compilation fail |

These three behaviors explain the eight failing checks, including the synchronous and asynchronous variants. The small probe does not replace the full suite. The Rust and d8 runs here cover only the probe.

## Reproducing the snapshot

The [test guide](../../testing.md) identifies the external inputs and runner options. The [binary and archive hashes](inputs.sha256) identify local artifacts. To check the [engine](engine.sha256), [tools](harness.sha256) and [fixtures](fixtures.sha256) in the frozen source archive from the project directory, run

```sh
out=$PWD/docs/results/verified-150
sha256sum -c --quiet "$out/inputs.sha256"
tree=$(mktemp -d)
tar -xzf zig-out/snapshots/bubali-150.tar.gz -C "$tree"
(cd "$tree" && sha256sum -c --quiet "$out/engine.sha256" "$out/harness.sha256" "$out/fixtures.sha256")
zig-out/hot150/bin/bubali --d8 tests/wasm-embedding.js
```

The embedding probe was added after the source snapshot. Run it from the working tree. Later source changes require their own validation.

