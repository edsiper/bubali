# Measurements and past verification

The [current comparison with V8](bubali-v8-20261231-3/README.md) measures 15 applications against standalone d8 and Bubali at `4fd19fe140b7`. It includes CPU time, elapsed time, peak resident memory and a [replay with full string checks](bubali-v8-20261231-3/README.md#full-string-checks).

The [allocation results](allocation/README.md) measure small allocations in machine code and the command-line allocator on the same 15 applications against `db67830` and d8.

The [background compilation results](background-jit/README.md) measure `--jit-background` on the same 15 applications against the default, the previous build and d8.

The [previous comparison with V8](bubali-v8-20261231-2/README.md) measures 15 applications against standalone d8 and Bubali at `1eecf21b507b`. It includes CPU time, elapsed time, peak resident memory and a [replay with full string checks](bubali-v8-20261231-2/README.md#full-string-checks). For the archived source, use [Bubali at `4fd19fe`](https://github.com/edsiper/bubali/commit/4fd19fe).

The [first December 31 comparison with V8](bubali-v8-20261231/README.md) measures 15 applications against standalone d8 and Bubali at `75372b2d3a9f`. It includes CPU time, elapsed time, peak resident memory and a [replay with full string checks](bubali-v8-20261231/README.md#full-string-checks). For the archived source, use [Bubali at `1eecf21b507b`](https://github.com/edsiper/bubali/commit/1eecf21b507b4a035e534eaef549d1c770aa6488).

The [fourth December 30 comparison with V8](bubali-v8-20261230-4/README.md) measures 15 applications against standalone d8 and Bubali at `c3c6ca1bace4`. It includes CPU time, elapsed time, peak resident memory and a [replay with full string checks](bubali-v8-20261230-4/README.md#full-string-checks). For the archived source, use [Bubali at `75372b2d3a9f`](https://github.com/edsiper/bubali/commit/75372b2d3a9f857e827dc410e3492c8f77b7cbb8).

The [third December 30 comparison with V8](bubali-v8-20261230-3/README.md) measures 15 applications against standalone d8 and Bubali at `e7a207911266`. It includes CPU time, elapsed time, peak resident memory and a [replay with full string checks](bubali-v8-20261230-3/README.md#full-string-checks). For the archived source, use [Bubali at `b97fc1984e7f`](https://github.com/edsiper/bubali/commit/b97fc1984e7fa6e76ec9f04c8c64db7c2321e72c).

The [second December 30 comparison with V8](bubali-v8-20261230-2/README.md) measures 15 applications against standalone d8 and Bubali at `97e4bbcfcbe4`. It includes CPU time, elapsed time, peak resident memory and links to the offline verifier.

The [first December 30 comparison with V8](bubali-v8-20261230/README.md) measures 15 applications against standalone d8 and Bubali at `e51f553aac42`. It includes CPU time, elapsed time, peak resident memory and links to the offline verifier.

The [December 29 comparison with V8](bubali-v8-20261229/README.md) measures 15 applications against both standalone d8 and Bubali at `36d7b8170b6d`. It includes the harness, results and offline checks.

The [earlier comparison of Bubali and V8](bubali-v8-20261227/README.md) measures time, memory and warmup on the same programs. The numbered builds below predate the first public commit and the later work on limits and sandboxing. "Bump Rust" is a separate engine that served as a reference.

The [inlining results](../inlining-results.md) compare Build 819 with Build 220 and standalone V8. Across 33 matched trials, all 15 warmed libraries and Octane cases improved, with a geometric mean speedup of 1.6036× over Build 220. The [interactive chart](inlining/index.html) and [per-program tables](inlining/programs.md) cover those programs, all 59 main workloads, the 35 focused JIT cases and cold startup. See [verification](verified-819/README.md) and the [two-frame recovery example](inlining-cases/README.md#see-one-bailout).

The offline tests include interpreter and native execution, optimized code invalidation, GC, modules, async jobs and shell workers. [Release results](../validation.md) give the exact test revisions, counts and known differences. [Verification and data](../testing.md) describes the external suites, sharding and how to regenerate tables. [The fourth three-engine comparison](../comparison-rc4.md) and [interactive chart](rc4/index.html) cover Bubali, Bump Rust and standalone V8. The [validation report](../validation-rc4.md) covers Test262, developer-shell behavior and WebAssembly on those builds. Earlier results are in the [first](../comparison.md), [second](../comparison-rc2.md) and [third](../comparison-rc3.md) comparisons. [Benchmarking](../benchmarks.md) explains how to run it again on the same inputs.

The [build 236 verification](verified-236/README.md) covers five Test262 runs, 296 of 297 V8 optimization checks, and comparisons of built-ins, weak references and WebAssembly behavior across three engines. Earlier reports cover [build 220](verified-220/README.md), [build 206](verified-206/README.md), [build 200](verified-200/README.md), [build 198](verified-198/README.md), [build 195](verified-195/README.md), [build 189](verified-189/README.md), [build 185](verified-185/README.md), [build 180](verified-180/README.md), [build 173](verified-173/README.md) and [build 150](verified-150/README.md).

A [separate benchmark of 35 operations](guarded/README.md) compares two Zig builds with Rust and V8. The [interactive chart](guarded/index.html) shows the two runs, paired wins and peak memory.

The [array search comparison](searches/README.md) covers five sparse searches and five controls. Its [chart](searches/index.html) includes builds 198 and 195 alongside Rust and V8.
