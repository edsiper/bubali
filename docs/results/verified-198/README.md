# Verified Zig build 198

Verified on 20 December 2026 with Zig 0.17.1. These results cover a snapshot newer than the [three-way performance comparison](../../comparison-rc3.md), which measured Zig build 110. The snapshot passed the five Test262 configurations and matched d8 on all 185 JavaScript fixtures. One V8 optimization-status check and eight WebAssembly API checks remain open.

## JavaScript checks

The [native run](unit.txt) passed all 449 engine tests and 19 tool tests on Linux x86-64. All 449 engine tests passed in the AArch64 build under QEMU. The [JavaScript fixtures](fixtures.sha256) produced 237,083 reference lines in d8. All [740 comparisons](differential.txt) matched across the four execution modes.

Each [Test262 run](test262.txt) used eight shards and the same safety-checked runner with unlimited fuel and inline counters disabled. The stress run used `--gc-interval=64`. All five runs covered 54,110 files and 103,968 variants, with zero skips, failures or compilation fallbacks. Every JIT run reported zero interpreter entries. Native code can call runtime helpers and deoptimize to a lower tier.

| Mode | Passed | Native entries | Optimized entries | Loop transfers | Deoptimizations |
|---|---:|---:|---:|---:|---:|
| Interpreter | 103,968 | 0 | 0 | 0 | 0 |
| Baseline | 103,968 | 151,282,164 | 0 | 0 | 0 |
| Automatic | 103,968 | 125,339,566 | 119,076,112 | 14,580 | 3,358 |
| Optimizing | 103,968 | 121,536,221 | 119,316,422 | 38,101 | 45,524 |
| Optimizing with frequent GC | 103,968 | 108,674,636 | 106,454,837 | 38,092 | 45,524 |

The [additional checks](checks.txt) include 1,058/1,058 compatibility cases, 140/140 compiler result checks, 121/121 tests of built-in assumptions and 64/64 weak reference tests. The Rust RC3 snapshot and d8 also passed all 64 weak reference tests. The [test guide](../../testing.md) records how the harness resolves conflicting collector flags.

The engine passed 296/297 optimization-status tests. In the remaining test, `turboshaft/extras-cped.js`, result checks succeed and the final assertion asks if V8’s TurboFan compiled the function. Bubali reports its own optimizing tier and leaves V8’s backend-specific status bits clear. An optimization-status score does not measure throughput.

All three shells passed the 30 regular expression and precise summation cases and the 54 ES2016 through ES2018 feature cases. Two upstream regression files request a read-only debugging flag. All three runs omit that flag and retain the JavaScript assertions.

Zig passed all [55 object layout and element tests](layouts.txt) on x86-64 and AArch64 under QEMU. Rust RC3 and d8 passed all 55 on x86-64. [Build 195](../verified-195/README.md) had three failures and a timeout under emulation. This build includes the [layout cache regression](../../../tests/layout-branches.js) and [sparse array searches](../../../tests/sparse-search.js). The [search benchmark](../searches/README.md) compares the two Zig builds with those Rust and d8 binaries.

The portable, module and Intl checks each have one difference. The [third validation report](../../validation-rc3.md) describes the no-Intl expectation, missing module harness helper and timing assertion. The Rust fixtures match in 22 of 23 checks. One `Math.pow` result differs from d8 by one representable step. The suites overlap.

## WebAssembly

Both architectures passed [all executable core checks](wasm-core.txt) in the two pinned suites. Each ran 52,915 version 2 checks and 63,970 version 3 checks. The counts exclude text-only modules.

The [full JavaScript API suite](wasm-api.txt) passed 1,192/1,200 with no harness errors. A [separate probe](../../../tests/wasm-embedding.js) ran under build 198 and [the pinned Rust and d8 binaries](../rc3/inputs.sha256). All three produced the [same output](wasm-embedding.txt). The probe compiles small modules without allocating large tables.

| API observation | Pinned suite expects | Zig, Rust and V8 observed |
|---|---|---|
| `WebAssembly.Exception.length` | 1 | 2 |
| Two memories in one module | Compilation fails | Compilation succeeds |
| Table with initial length 10,000,001 | Compilation succeeds and instantiation fails | Validation and compilation fail |

These three behaviors explain the eight failing checks, including the synchronous and asynchronous variants. The small probe does not replace the full suite. The Rust and d8 runs here cover only the probe.

## Reproducing the snapshot

The [test guide](../../testing.md) identifies the external inputs and runner options. The [binary and archive hashes](inputs.sha256) identify local artifacts. To check the [engine](engine.sha256), [tools](harness.sha256) and [fixtures](fixtures.sha256) in the frozen source archive from the project directory, run

```sh
out=$PWD/docs/results/verified-198
sha256sum -c --quiet "$out/inputs.sha256"
tree=$(mktemp -d)
tar -xzf zig-out/snapshots/bubali-198.tar.gz -C "$tree"
(cd "$tree" && sha256sum -c --quiet "$out/engine.sha256" "$out/harness.sha256" "$out/fixtures.sha256")
zig-out/hot198/bin/bubali --d8 tests/wasm-embedding.js
```

The fixture manifest covers the embedding probe. The comparison uses the same pinned Rust and d8 binaries as the third benchmark. Later engine changes require separate validation.
