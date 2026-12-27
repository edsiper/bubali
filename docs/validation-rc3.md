# Validation of the third comparison build

The [three-engine comparison](comparison-rc3.md) uses these builds. The [frozen Zig sources](results/rc3/zig-source.sha256) passed all 103,968 Test262 variants in each of five configurations. A [separate Rust build](results/rc3/rust-source.sha256) passed the same variants. The projects differed on developer-shell behavior, performance tests and optimization decisions.

[Build identifiers](results/rc3/inputs.sha256) identify the executables used here. The [testing guide](testing.md) gives setup commands and test revisions. Later changes in the working tree require a fresh run.

## JavaScript

All [308 native tests](results/rc3/engine-tests.txt) passed on Linux x86-64 with Zig 0.17.1. This includes 295 engine tests and 13 tests for the tools. The same 295 engine tests passed in the Linux AArch64 build under QEMU. Emulation exercises the generated AArch64 instructions. All performance measurements use x86-64.

The [Test262 revision](https://github.com/tc39/test262/tree/2d7b22ad527737bf5017469aacffb5fa7ba19c60) contained 54,110 files in the selected test tree. The runner generated 103,968 variants. Each of the five Zig runs used eight shards, the safety-checked release runner, `--fuel=0` and `--no-inline-counters`. Every JIT run required native entry. The stress run used `--gc-interval=64`.

| Zig execution mode | Passed | Native entries | Optimized entries | Loop transfers | Deoptimizations |
|---|---:|---:|---:|---:|---:|
| Interpreter | 103,968 | 0 | 0 | 0 | 0 |
| Baseline JIT | 103,968 | 152,340,028 | 0 | 0 | 0 |
| Automatic JIT | 103,968 | 124,204,760 | 120,044,478 | 14,310 | 1,548 |
| Optimizing JIT | 103,968 | 123,318,815 | 121,100,952 | 38,078 | 43,600 |
| Optimizing JIT with frequent GC | 103,968 | 108,359,688 | 106,141,825 | 38,075 | 43,600 |

The [run summaries](results/rc3/test262.txt) show 519,840 passes, zero skipped files and zero failures across the five Zig runs. Interpreter mode logged 150,180,734 entries. All JIT modes reported zero interpreter entries and zero compilation fallbacks. A native frame can still call a Zig helper for JavaScript semantics or switch to another compiled tier when a guard fails.

The Rust run used three shards and a fresh external process per variant. No test timed out or crashed. The sorted lines starting with `RUN ` hashed to `e469b508cec7bbeda13d2d5ee86646ba142310e1bb5d6ce32969929c32c90420` in each Zig and Rust run.

The [previously measured V8 counts](results/0.0.1/v8-test262.tsv) use the same standalone d8 executable and selection. V8 passed 102,459 variants by default and 103,432 with the tested proposal flags. These results are carried forward. The harness, proposal set and host APIs can all affect the counts.

## Three-engine checks

The [machine-readable scores](results/rc3/checks.tsv) and [list of differences](results/rc3/differences.tsv) cover the same three engines used for timing. The first ten rows below use [V8 test files](https://v8.dev/docs/test) with the pinned manifests. Each row has its own test selection. Adding them together would count some behavior more than once.

| Suite | Bubali | Bump Rust | V8 16.2.68 |
|---|---:|---:|---:|
| Portable mjsunit | 633/634 | 632/634 | 633/634 |
| Additional mjsunit | 301/301 | 277/301 | 301/301 |
| Compiler | 268/268 | 268/268 | 268/268 |
| Optimizer | 35/35 | 35/35 | 35/35 |
| Tier changes | 237/237 | 237/237 | 237/237 |
| Runtime | 95/95 | 94/95 | 95/95 |
| Modules | 164/165 | 162/165 | 164/165 |
| [Lowering](../tests/mjsunit-lowering-16.2.68.txt) | 140/140 | 140/140 | 140/140 |
| [Optimization status](../tests/mjsunit-status-16.2.68.txt) | 252/297 | 294/297 | 290/297 |
| Intl | 318/319 | 318/319 | 318/319 |
| [Compatibility table](https://github.com/compat-table/compat-table/tree/0ad4479cc670fd98937044dc9273282d9ae94cfb) | 1,058/1,058 | 1,056/1,058 | 1,054/1,058 |
| [Zig scripts](results/rc3/zig-fixtures.sha256) compared with d8 | 492/492 | 115/123 | Reference |
| [Rust scripts](results/rc3/rust-fixtures.sha256) compared with d8 | 22/23 | 23/23 | Reference |
| WebAssembly JS API without limits | 1,056/1,057 | 1,055/1,057 | 1,055/1,057 |

The optimization-status cases check whether a function has optimized code at a particular point. Rust matched the largest number of these expectations. The pinned d8 configuration itself differed from seven expectations. These are engine-specific decisions. The tests do not establish a speed ranking or conformance with the ECMAScript standard.

* All three engines failed the same portable test for a build without internationalization. The engines in this comparison include internationalization support.
* Zig ran the compatibility table in its standard mode, which supports proper tail calls. Rust used its d8 shell for file and timer APIs. Rust and V8 both failed the two tail-call recursion checks.
* The Zig fixtures produced 191,821 reference lines across 123 scripts. Zig ran those in four modes. Rust ran them once. Both engines used their d8 dialect. The Rust fixtures produced 27,502 reference lines across 19 scripts, including five time zones for the date script.
* The only Zig difference on the Rust fixtures was `Math.pow(0.5416618511080742, -521.493736950215)`. Zig returned `7.228532991316537e+138`. Rust and d8 returned `7.228532991316536e+138`. A [192-bit MPFR check from the second comparison](validation-rc2.md) rounded to Zig's value. The difference of one binary64 step remains in the score.

### Module assertion

All three engines encountered an undefined `assertStringContains` helper when testing a missing WebAssembly source import. The driver counted d8's printed exception even though d8 exited successfully. For a [separate check](results/rc3/module-control.tsv) the missing helper called `assertContains(part, value)`. All three engines passed the original message check and failed a deliberately incorrect substring. Rust also failed two tests with valid WebAssembly source imports. The table retains the original scores.

### Intl timing

Every engine failed `overrides/caching.js` in the main run. This test requires three loops of 1,000 comparisons to finish in a strict order, using millisecond `Date` measurements. In [51 fresh processes per engine](results/rc3/intl-repeat.tsv) V8 passed 18 times, Zig and Rust zero. A separate [timing probe](results/rc3/intl-timing.js) checked the comparison results and rotated the operation order. Each operation had a warmup batch and five timed batches of at least 50 ms per process.

| Median microseconds per call, six processes | Zig | Rust | V8 |
|---|---:|---:|---:|
| Default `localeCompare` | 0.0550 | 0.4311 | 0.0027 |
| Explicit Serbian locale | 0.0590 | 1.5562 | 0.0819 |
| Reused `Intl.Collator` | 0.0745 | 0.6458 | 0.0411 |

The [270 measured batches](results/rc3/intl-timing.tsv) put the default comparison ahead of a reused collator on all three engines for these short strings. This ordering conflicts with the first timing assertion. The figures are medians of the per-process medians.

## WebAssembly

The [executable core tests](results/rc3/wasm-core.txt) passed on both x86-64 and emulated AArch64 with the optimizing tier enabled. These tests include module checks and runtime actions. Each architecture passed 63,970 checks in 258 v3 files and 52,915 checks in 148 v2 files. The binary runner excluded 1,229 v3 and 1,091 v2 text-only modules. The [WebAssembly guide](wasm.md) explains the scope of the runner and which operations can return to its interpreter.

The [full Zig JavaScript API run](results/rc3/wasm-api.txt) passed 1,192 of 1,200 checks in 48 files with zero harness errors. The test for `WebAssembly.Exception.length` expects 1 and Zig reports 2. Three tests expect a single-memory limit. Four expect oversized tables to pass validation and compilation before failing at instantiation. Zig rejects those tables earlier.

The common comparison excluded `limits.any.js` from all three runs because it can require several gigabytes and exhausted the Rust process's available memory in earlier testing. Rust and V8 also differed on calling the WebAssembly global setter without an argument. The Zig-only full run used about 4.3 GiB peak RSS.
