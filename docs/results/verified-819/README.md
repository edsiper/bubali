# Build 819 verification

The Linux x86-64 and AArch64 binaries use Zig 0.17.1 in fast mode. Both use the same [engine sources](engine.sha256) from local commit `f9d66b8b6c3a5127be4463cc2a6a006b34d3daa5`. The [tool and harness manifest](harness.sha256) includes the pooled reporter. The [binary hashes](executables.sha256) identify the local release, Test262 runner, AArch64 binaries, report tools and archived sources. The [benchmark inputs](inputs.sha256) include the archived Build 220 release and d8 16.2.68.

The [stripped debug fix](after/README.md) in Build 821 changed one math source file after the timed runs. The [comparison of executable images](after/images.tsv) verified that both releases have identical native code and data on each target. The safety-checked Test262 runners also match.

## Acceptance checks

| Check | x86-64 | AArch64 under QEMU |
|---|---:|---:|
| Debug engine tests | [934/934](unit-native.txt.gz) | [934/934](unit-arm.txt.gz) |
| [Tool tests](tool-tests.txt) on the host | 23/23 | — |
| [Safety-checked engine and tool tests](test-safe.txt) | 957/957 | — |
| [Forced bailout probes](../inlining-cases/forced/README.md) | 500/500 | 500/500 |
| [d8 differential](differential-d8.txt) in compatible shell mode | 804/804 | 804/804 |
| [Default JIT modes against the interpreter](differential-self.txt) | 603/603 | 603/603 |
| [Generated inlining and GC checks](../inlining-cases/README.md) | 6,149/6,149 | 6,149/6,149 |
| [Compatibility table](supplemental.txt) | 1,058/1,058 | 1,058/1,058 |

The debug engine tests ran in groups of 50 in fresh processes to bound memory use. Each process used Zig’s test server protocol with seed `0x460c0de`. The runner verified every test index and required zero failure, skip and leak flags. There are 933 common tests and one architecture-specific spill-address test for each backend. The host tool tests cover 16 benchmark and report cases, five JavaScript checks and two Test262 adapter cases. The safety-checked build ran all 934 engine tests in a single process and all 23 tool tests in five further processes.

The [directed runs](../inlining-cases/forced/warm.md) also passed on all 15 warmed programs in both x86-64 builds. They forced 342,070 guard exits per build. The AArch64 run covered the 774 processes for Richards, RayTrace and DeltaBlue. The checks required correct output and included exits with up to nine frames to restore.

The [201 differential fixtures](fixtures.sha256) produced 240,629 reference lines under d8. All four execution modes matched using `--d8`. The default shell produced 240,630 interpreter lines. Baseline, automatic and optimizing modes each reproduced every line. The [log hashes](differential.sha256) match across architectures for both comparisons. The [same replay result](generated.txt) on each architecture covers 2,072 programs with 88,927 output lines across the selected modes.

## Test262

Both x86-64 and [AArch64 under QEMU](targets.md) passed 103,968 variants per configuration. The [80 shard records](test262-shards.tsv) cover the same ordered set of cases in all ten runs. The [combined table](test262-all.tsv) includes the counters for both targets. The table below gives the x86-64 results.

Each x86-64 run used the safety-checked runner, eight shards, all 54,110 files at revision `2d7b22ad527737bf5017469aacffb5fa7ba19c60`, unlimited fuel and `--no-inline-counters`. Native modes used `--require-native`. Each run passed all 103,968 variants with zero skipped files, harness failures, exhausted fuel or interpreter fallbacks. The final run requested collection every 64 allocations. See [raw totals](test262.txt), the [counter table](test262-modes.tsv) and [commands](../../testing.md).

| Mode | Passed | Native entries | Optimized entries | Loop transfers | Deoptimizations |
|---|---:|---:|---:|---:|---:|
| Interpreter | 103,968 | 0 | 0 | 0 | 0 |
| Baseline | 103,968 | 135,886,221 | 0 | 0 | 0 |
| Automatic | 103,968 | 105,559,438 | 101,382,528 | 18,769 | 6,778 |
| Optimizing | 103,968 | 105,365,590 | 103,144,049 | 38,889 | 46,401 |
| Optimizing with frequent GC | 103,968 | 105,367,913 | 103,146,260 | 38,937 | 46,458 |

## Additional compatibility checks

The [supplemental results](supplemental.txt) retain expected differences outside the acceptance suites.

* With `--d8`, 2,555 of 2,558 selected V8 mjsunit tests passed. The three outstanding cases are a no-Intl expectation, a missing module harness helper and a TurboFan status assertion. The last is the only difference among 297 optimizer status tests. The V8 Intl selection passed 318 of 319 with the wall-clock test `overrides/caching.js` still failing. The default shell passed 311 of 319. Both sets of failed files match Build 236.
* Without `--d8`, the default shell and d8 differ in 13 files across all four modes, giving 752 of 804 matches. The [same cases](dialect.txt) also differ on Build 236 with the same inputs. They cover key conversion counts, legacy function reflection, shell formatting and error diagnostics. The default shell follows ECMAScript key conversion semantics for compound accesses. The d8 mode reproduces V8’s additional conversion.
* The [external Rust-project fixtures](external-fixtures.txt) matched d8 in 44 of 45 checks on both architectures. A `Math.pow` case retains the existing last-bit difference. The [WebAssembly JS API suite](wasm-api.txt) matched the [Build 236](../verified-236/README.md) result of 1,192 of 1,200 on both targets with the same eight failing assertions and zero harness failures. Both targets passed all [WebAssembly core assertions](wasm-core.txt) for versions 2 and 3 in the binary corpus.

## Reproduction

The [testing guide](../../testing.md) covers the external corpora. The first commands check the timed build’s source, harness and fixtures in a temporary directory. The next commands check and build the current source at the repository root. Supply the path to d8 16.2.68.

```sh
set -eu
archive=$(mktemp -d)
git archive f9d66b8b6c3a5127be4463cc2a6a006b34d3daa5 \
    build.zig build.zig.zon src tools examples tests benchmarks | tar -x -C "$archive"
v=$PWD/docs/results/verified-819
(cd "$archive" && sha256sum --quiet -c "$v/engine.sha256" "$v/harness.sha256" \
    "$v/fixtures.sha256" "$v/benchmark.sha256")

sha256sum --quiet -c "$v/after/engine.sha256" "$v/after/harness.sha256" \
    "$v/fixtures.sha256" "$v/benchmark.sha256"
zig build -Doptimize=fast
zig build test -j1 --summary all
zig build test -j1 -Doptimize=safe --summary all
zig build differential -Doptimize=fast
zig build differential -Doptimize=fast -- /path/to/d8 --d8
bash docs/results/inlining-cases/check-generated.sh zig-out/bin/bubali /path/to/d8
```

The [follow-up test runs](after/README.md#full-engine-and-tool-tests) cover debug, safety-checked and fast builds on both targets. Each ran the 934 engine tests in one process. The split runs above used `zig test src/root.zig --test-no-exec` on each target and fed each test index once to the resulting executable. The [architecture notes](../../inlining.md) describe the inliner and how execution resumes after a guard fails.
