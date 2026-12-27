# Validation of the second benchmark snapshot

The [Zig engine sources](results/rc2/zig-source.sha256) and [executables](results/rc2/inputs.sha256) identify this build. The snapshots use Zig 0.17.1 on Linux. All AArch64 checks use QEMU user-mode emulation and native code generated for AArch64. The timing comparisons use the x86-64 build. See the [test instructions](testing.md) for commands and suite revisions.

## JavaScript and JIT

The [native build](results/rc2/engine-tests.txt) passed all 231 offline tests, including 223 engine tests and eight tooling tests. The AArch64 build passed all 223 engine tests. Each of 84 Zig project scripts matched d8 output in four execution modes. The reference output spans 175,897 lines.

[Test262 at 2d7b22a](https://github.com/tc39/test262/tree/2d7b22ad527737bf5017469aacffb5fa7ba19c60) contributed 54,110 files and 103,968 script or module variants. Each mode ran eight shards in the safety-checked release build with `--fuel=0 --no-inline-counters`. The four JIT runs required native execution. Each [run summary](results/rc2/test262.txt) has zero skipped files and zero failures. The SHA-256 of the sorted `RUN ` lines in each log was `e469b508cec7bbeda13d2d5ee86646ba142310e1bb5d6ce32969929c32c90420`. This matches the independently checked selection from the [initial release](validation.md).

| Mode | Passed | Native entries | Optimized entries | Loop transfers | Deoptimizations |
|---|---:|---:|---:|---:|---:|
| Interpreter | 103,968 | 0 | 0 | 0 | 0 |
| Baseline JIT | 103,968 | 151,700,960 | 0 | 0 | 0 |
| Automatic JIT | 103,968 | 124,612,949 | 120,453,275 | 14,075 | 1,534 |
| Optimizing JIT | 103,968 | 125,038,472 | 122,821,189 | 37,970 | 43,022 |
| Optimizing JIT, GC interval 64 | 103,968 | 108,553,118 | 106,335,835 | 37,971 | 43,022 |

The interpreter recorded 149,980,917 entries. All JIT modes reported zero interpreter entries and zero compilation fallbacks. Generated code calls runtime helpers for operations with general JavaScript semantics. A deoptimization transfers control at a bytecode boundary when an assumption no longer holds.

The Rust snapshot also passed all 103,968 variants in an external two-shard run without timeouts or crashes. Its sorted case identifiers had the same SHA-256. The [V8 results from the first comparison](results/0.0.1/v8-test262.tsv) use the same executable, adapter and selection. With default flags d8 passed 102,459. Enabling the tested proposal flags raised that to 103,432. Those V8 counts are carried forward. Different host APIs, proposal settings and harness support can affect these comparisons.

## Three-way compatibility checks

The [counts](results/rc2/checks.tsv) and [individual differences](results/rc2/differences.tsv) refer to the saved Zig and Rust snapshots and standalone V8 16.2.68. V8 supplies the reference output for the two projects’ fixture sets. Each fixture suite has a different author and selection. These are additional checks beyond Test262.

| Check | Bubali | Bump Rust | V8 |
|---|---:|---:|---:|
| V8 mjsunit language | 633/634 | 632/634 | 633/634 |
| V8 mjsunit extended | 301/301 | 277/301 | 301/301 |
| V8 compiler | 268/268 | 267/268 | 268/268 |
| V8 optimizer, supplemental | 35/35 | 35/35 | 35/35 |
| V8 tier controls | 237/237 | 237/237 | 237/237 |
| V8 runtime | 95/95 | 93/95 | 95/95 |
| V8 Intl | 318/319 | 318/319 | 319/319 |
| V8 modules, supplemental | 101/165 | 162/165 | 164/165 |
| Compatibility table, d8 shell | 1,056/1,058 | 1,056/1,058 | 1,054/1,058 |
| Zig project fixtures, one mode | 84/84 | 76/84 | Reference |
| Rust project fixtures | 22/23 | 23/23 | Reference |
| WebAssembly JS API common subset | 1,056/1,057 | 1,055/1,057 | 1,055/1,057 |

* The [supplemental optimizer run](results/rc2/optimizer.tsv) used a [new test manifest and driver](results/rc2/optimizer.sha256) with the same frozen engines. These 35 tests check JavaScript behavior under tier changes.
* The same language case failed on all three engines. It expects Unicode ignore-case behavior in a build without internationalization.
* The V8 Intl timing check requires a strict ordering between three loops of 1,000 calls each, timed with `Date`. It varied even in d8. In [51 additional trials per engine](results/rc2/intl-repeat.tsv) the test passed zero times for Zig, once for Rust and 11 times for d8. All original failures remain in the counts.
* Bubali passed all 1,058 compatibility checks in its standard mode. Its optional d8 dialect disables proper tail calls. Rust needed its d8 host for file and timer APIs. All three d8 configurations failed the two proper tail call tests.
* The Rust fixture difference is one binary64 rounding step for `Math.pow(0.5416618511080742, -521.493736950215)`. Zig returned `7.228532991316537e+138` while d8 and Rust returned `7.228532991316536e+138`. A separate [MPFR](https://www.mpfr.org/mpfr-current/mpfr.html) computation at 192-bit precision rounded to Zig’s result. The output comparison counts this as a mismatch.
* The Rust executable aborted with a stack overflow on `big-object-literal.js` and `compiler/conditional-chain.js`. The test runner counted these as failed cases. All engines ran with the host's normal stack settings.

### Asynchronous failures and modules

The [revised runner](results/rc2/recheck.sha256) detects asynchronous assertion diagnostics printed by d8 even if the process returned zero. Rerunning the six mjsunit manifests and the Intl tests on these three executables produced [the same counts and failing cases](results/rc2/recheck.tsv). A separate [module manifest](../tests/mjsunit-modules-16.2.68.txt) includes imports, cycles and top-level await. Its [failures](results/rc2/modules.tsv) are counted by entry point, so one missing host feature can fail multiple cases.

Rust and d8 encounter a missing `assertStringContains` harness helper while checking a missing WebAssembly source import. d8 prints a `ReferenceError` and returns zero. The runner counts that result as a failure. In a [separate diagnostic](testing.md), providing the helper on the command line let the assertion complete on Rust and d8. A deliberately incorrect expectation produced a failure on both. The frozen Zig build rejects the `--js-source-phase-imports` switch before reaching this assertion. The table reports its original behavior on the unmodified tests.

### Intl timing follow-up

The [supplemental probe](results/rc2/intl-timing.js) used `performance.now()`, batches lasting at least 50 ms, a warmup batch and five measured batches. Six fresh processes per engine rotated the operation order. Entries are medians of the process medians in nanoseconds per comparison, based on [the raw batches](results/rc2/intl-timing.tsv). The inputs were the constant strings `"a"` and `"c"`. An optimizing engine may specialize for those inputs.

| Operation | Bubali | Bump Rust | V8 |
|---|---:|---:|---:|
| Default `localeCompare` | 86.07 | 656.91 | 3.08 |
| Explicit Serbian locale | 92.86 | 2,018.72 | 99.51 |
| Existing `Intl.Collator` | 109.94 | 821.24 | 52.94 |

All three engines ran the default case faster than the existing collator on this input. The original test expects the reverse.

## WebAssembly

| Corpus | x86-64 checks | AArch64 checks | Text-only modules excluded |
|---|---:|---:|---:|
| Core 2.0 | 52,915/52,915 | 52,915/52,915 | 1,091 |
| Core 3.0 | 63,970/63,970 | 63,970/63,970 | 1,229 |

These are binary module and action checks. The runner can execute some functions in the WebAssembly interpreter. For version 3.0, x86-64 recorded 11,939,097 native and 8,991 interpreter entries. AArch64 recorded 11,939,003 native and 18,911 interpreter entries.

The common JS API subset includes 47 files and excludes `limits.any.js` on all three engines. That file creates gigabyte-scale modules and previously exhausted the Rust process's available memory. The common subset completed with zero harness errors. The tentative `WebAssembly.Exception.length` test expected one, and all three engines returned two.

The [full Zig run](results/rc2/wasm-api.txt) passed **1,192 of 1,200 assertions** in 48 files with zero harness errors. Three additional failures expect a single-memory limit, and four expect an oversized table to fail at instantiation. Zig supports multiple memories and rejects oversized tables at validation. Both choices agree with the tested d8 binary. The [first release report](validation.md) describes those same differences.

Two earlier attempts hit virtual memory caps of 3,800,000 and 8,100,000 KiB. The completed run used a 17,400,000 KiB address-space limit with an independent memory monitor and reached 4,661,092 KiB peak RSS. It ran between timing sessions.

These test results cover the named versions, host settings, dialects and inputs. They leave open compatibility with untested programs and other implementations of proposed features.
