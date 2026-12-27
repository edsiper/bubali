# Validation of the fourth comparison build

Bubali build 220 and the Rust RC4 snapshot passed the same 103,968 Test262 variants. Each shell has features that the other lacks. In particular, the [expanded Rust developer-shell tests](results/rc4/extended.tsv) found 19 differences between Zig and d8. The [Zig tests](results/rc4/zig-fixtures.sha256) found two differences between Rust and d8. The two suites exercise different APIs and cannot establish a single compatibility ranking.

The [timing comparison](comparison-rc4.md) and [interactive chart](results/rc4/index.html) use the same builds. The [executables](results/rc4/inputs.sha256), [Zig sources](results/rc4/zig-source.sha256), [Rust sources](results/rc4/rust-source.sha256) and [harness](results/rc4/runner-source.sha256) are frozen for this comparison. The [test guide](testing.md) gives the pinned revisions, setup and commands. Later engine changes require separate results.

## Test262 and execution tiers

The [Test262 revision](https://github.com/tc39/test262/tree/2d7b22ad527737bf5017469aacffb5fa7ba19c60) produced 103,968 variants from 54,110 files. Each of the eight [runs](results/rc4/test262.txt) selected identical cases. The sorted lines starting with `RUN ` hashed to `e469b508cec7bbeda13d2d5ee86646ba142310e1bb5d6ce32969929c32c90420`. No files were skipped.

| Zig execution mode | Passed | Native entries | Optimized entries | Loop transfers | Deoptimizations |
|---|---:|---:|---:|---:|---:|
| Interpreter | 103,968 | 0 | 0 | 0 | 0 |
| Baseline | 103,968 | 135,934,121 | 0 | 0 | 0 |
| Automatic | 103,968 | 105,896,458 | 99,635,623 | 14,580 | 3,299 |
| Optimizing | 103,968 | 105,431,154 | 103,211,355 | 38,093 | 45,524 |
| Optimizing with frequent GC | 103,968 | 105,428,943 | 103,209,144 | 38,096 | 45,524 |

Zig used eight shards per mode, a safety-checked release runner, `--fuel=0` and `--no-inline-counters`. The stress run added `--gc-interval=64`. All 519,840 executions passed. Interpreter mode logged 135,932,256 entries. Each JIT run required native entry and recorded zero interpreter entries and zero compilation fallbacks. Native code can still call runtime helpers and deoptimize to another tier. The [build record](results/verified-220/README.md) includes [498 native tests](results/rc4/engine-tests.txt) on Linux x86-64 with Zig 0.17.1, including 479 engine tests and 19 tool tests. The same 479 engine tests passed on AArch64 under QEMU.

| External shell | Shards | Passed | Failed | Crashes or timeouts |
|---|---:|---:|---:|---:|
| Bump Rust | 6 | 103,968 | 0 | 0 |
| V8 16.2.68, default | 6 | 102,459 | 1,509 | 0 |
| V8 with selected proposal flags | 7 | 103,432 | 536 | 0 |

Each external variant ran in a fresh process. Both d8 runs reproduced the [earlier failure list](results/0.0.1/v8-test262.tsv) exactly. The [fresh failure list](results/rc4/v8-test262.tsv) distinguishes failures in preflight, runtime and asynchronous completion. The [adapter](../tools/external262.zig) selects flags by test metadata in the proposal run. Features, host APIs and the ability to separate module linking from evaluation affect these scores.

## Three-engine checks

The [scores](results/rc4/checks.tsv) and [individual differences](results/rc4/differences.tsv) cover overlapping suites. Each row has its own denominator. The [V8 tests](https://v8.dev/docs/test) include expectations about particular shell options and optimization choices.

| Suite | Bubali | Bump Rust | V8 16.2.68 |
|---|---:|---:|---:|
| Portable mjsunit | 633/634 | 633/634 | 633/634 |
| Additional mjsunit | 301/301 | 301/301 | 301/301 |
| Compiler | 268/268 | 268/268 | 268/268 |
| Optimizer | 35/35 | 35/35 | 35/35 |
| Tier changes | 237/237 | 237/237 | 237/237 |
| Runtime | 95/95 | 95/95 | 95/95 |
| Modules | 164/165 | 164/165 | 164/165 |
| [Lowering](../tests/mjsunit-lowering-16.2.68.txt) | 140/140 | 140/140 | 140/140 |
| [Optimization status](../tests/mjsunit-status-16.2.68.txt) | 296/297 | 297/297 | 290/297 |
| Built-in assumptions | 121/121 | 121/121 | 121/121 |
| Weak references | 64/64 | 64/64 | 64/64 |
| Regular expressions and precise summation | 30/30 | 30/30 | 30/30 |
| ES2016 through ES2018 cases | 54/54 | 54/54 | 54/54 |
| Object layouts | 55/55 | 55/55 | 55/55 |
| Values | 23/23 | 23/23 | 23/23 |
| Asynchronous execution | 15/15 | 15/15 | 15/15 |
| Buffers | 7/7 | 7/7 | 7/7 |
| ShadowRealm | 8/8 | 8/8 | 8/8 |
| Atomics | 9/9 | 9/9 | 9/9 |
| Intl | 318/319 | 318/319 | 319/319 |
| [Compatibility table](https://github.com/compat-table/compat-table/tree/0ad4479cc670fd98937044dc9273282d9ae94cfb) | 1,058/1,058 | 1,056/1,058 | 1,054/1,058 |
| Zig scripts compared with d8 | 780/780 | 193/195 | Reference |
| Rust scripts, original set | 22/23 | 23/23 | Reference |
| Rust scripts, expanded set including original | 26/45 | 45/45 | Reference |
| WebAssembly JS API without limits | 1,056/1,057 | 1,055/1,057 | 1,055/1,057 |

The portable difference is a test meant for a build without internationalization. All three include internationalization. Zig passed the JavaScript result checks in `turboshaft/extras-cped.js`. Its final assertion asks if V8's TurboFan compiled the function. Zig reports its own optimizing tier and leaves V8-specific backend bits clear. The reference d8 differed on seven other status tests. These results describe tier decisions and say little about speed.

The compatibility table used standard mode for Zig and the d8 dialect for Rust's shell APIs. Rust and d8 exhausted the stack on the two proper tail-call recursion tests. V8 also differed on a poisoned `Symbol.isConcatSpreadable` getter and the property reads of `RegExp.prototype.flags`.

## Developer-shell tests

Zig ran its 195 scripts in four modes, each with 239,942 lines of d8 output. Rust ran them once. Both Rust differences involve the text of TypeErrors in `function-reflection.js` and `null-access.js`.

The [Rust fixtures](results/rc4/rust-fixtures.sha256) use each engine's d8 dialect. The original selection has 19 files, 23 runs and 28,202 reference lines. The expanded selection covers all 37 scripts from the Rust snapshot's d8 comparisons. It counts each distinct combination of file, time zone and options once. Dates use five time zones. Stack frames and tiering hints each use three flag combinations. There are 35,416 reference lines in 45 runs.

Of Zig's 19 misses, four produced different output, seven exited with code 1, seven rejected a command-line switch and one timed out after 60 seconds. The [per-case results](results/rc4/extended.tsv) include standard output hashes from an independent cross-check. The sort timeout has no Zig output hash. The failures include unsupported diagnostic intrinsics, stack and console formatting, a Promise rejection, WebAssembly streaming and shell-specific APIs. The expanded tests cover behavior beyond standard ECMAScript.

The one mismatch on the original set was `Math.pow(0.5416618511080742, -521.493736950215)`. Zig returned `7.228532991316537e+138`. Rust and d8 returned `7.228532991316536e+138`. The [192-bit MPFR check](validation-rc2.md) rounded to Zig's value. A one-step difference still fails the entire output comparison.

## Module assertions and runner changes

The Rust snapshot accepts `--js-source-phase-imports`. The earlier driver omitted it and incorrectly reported two failures on valid WebAssembly imports. The [module update](results/rc4/module-options.patch) tests the two proposal switches independently. All three shells reran the full module selection with this driver. They encountered the same missing `assertStringContains` helper on the dynamic import of a missing source. d8 printed the error with a successful exit code. The runner counted it. A [control](results/rc4/module-control.tsv) supplied the missing helper through `assertContains(part, value)`. Each engine then passed with the original substring and failed with a deliberately wrong one.

The [extended fixture update](results/rc4/extended-fixtures.patch) adds `--extended` on top of the module update. Neither runner change affects the timed executables. To reproduce the two driver versions in a temporary tree, run

```sh
out=$PWD/docs/results/rc4
tree=$(mktemp -d)
tar -xzf zig-out/snapshots/bubali-220.tar.gz -C "$tree"
(
  cd "$tree"
  mkdir -p docs/results/rc4
  cp "$out/module-options.patch" "$out/extended-fixtures.patch" docs/results/rc4/
  patch -s -p1 <"$out/module-options.patch"
  cp tools/check_js.zig module-runner.zig
  sha256sum -c --quiet "$out/module-runner.sha256"
  patch -s -p1 <"$out/extended-fixtures.patch"
  sha256sum -c --quiet "$out/extended-runner.sha256"
)
```

## Intl timing

The main run of `overrides/caching.js` passed on d8. This file requires loops of 1,000 comparisons to finish in strict time order with millisecond resolution. In [51 repetitions](results/rc4/intl-repeat.tsv) per engine, d8 passed 11 times and Bubali and Bump Rust each passed zero times. A [separate probe](results/rc4/intl-timing.js) verified the answers and rotated the three operations. Each ran a warmup batch and five timed batches of at least 50 ms in each of six processes.

| Median microseconds per call | Bubali | Bump Rust | V8 |
|---|---:|---:|---:|
| Default `localeCompare` | 0.06341 | 0.52472 | 0.00304 |
| Explicit Serbian locale | 0.06816 | 1.80984 | 0.09375 |
| Reused `Intl.Collator` | 0.09159 | 0.78333 | 0.04632 |

These medians of per-process medians use [270 batches](results/rc4/intl-timing.tsv) during validation on a shared host. All three engines' default comparisons were faster than the reused collator for these short strings. This conflicts with the first timing assertion. Separately, [92,493 word and line boundary cases](results/verified-220/words.tsv) produced byte-identical results on d8 and both Zig architectures.

## WebAssembly

The [core runner](results/rc4/wasm-core.txt) passed all 116,885 executable checks per architecture on x86-64 and emulated AArch64. This includes 63,970 checks in 258 v3 files and 52,915 checks in 148 v2 files. It excluded 1,229 v3 and 1,091 v2 text-only modules. The [WebAssembly guide](wasm.md) explains interpreter use within the optimizing tier.

The [full Zig API run](results/rc4/wasm-api.txt) passed 1,192 of 1,200 tests across 48 files with zero harness errors. One case expects a different `WebAssembly.Exception.length`, three expect a single-memory limit and four expect a different failure phase for oversized tables. [Small independent probes](results/verified-220/wasm-embedding.txt) reproduced Zig's behavior on all three shells.

The common API comparison excludes `limits.any.js`. Earlier testing exhausted the memory available to the Rust process. In this smaller selection, Rust and V8 also differed on a call to a WebAssembly global setter without an argument. Zig's full run used about 4.2 GiB peak RSS.
