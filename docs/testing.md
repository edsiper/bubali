# Verification and data

## Offline checks

```sh
zig build test --summary all
zig build test -Doptimize=safe --summary all
zig build embed
zig build -Doptimize=fast
./zig-out/bin/bubali --jit-stats --trace-jit examples/tiers.js
./zig-out/bin/bubali --jit=optimized examples/inline.js
./zig-out/bin/bubali --no-jit examples/inline.js
```

On Linux x86-64 and AArch64, prefer `zig build test` for a full debug run. Its [runner](../tools/test_runner.zig) lets Zig reuse temporary stack unwinding memory. It retains the standard test allocator, leak checks and source locations. A direct `zig test src/root.zig` uses Zig 0.17.1’s global debug arena, which can retain several GiB over the full suite.

To exercise the AArch64 backend on an x86-64 Linux host, put the user-mode emulator `qemu-aarch64` on `PATH`. The engine tests run under QEMU and the tool tests run on the host.

```sh
zig build test -j1 -Dtarget=aarch64-linux -fqemu --summary all
```

The [CI workflow](../.github/workflows/tests.yml) runs the engine tests in debug and safe builds, the differential checks, the sandbox tests and a short fuzzing run on native x86-64 and ARM64 machines. It starts on pushes to `main`, on pull requests and by hand. A nightly run fuzzes for longer.

## Sandbox

```sh
zig build test-sandbox
```

This runs scripts against each limit and permission. A second runner with the same isolation then makes forbidden system calls directly, as a compromised process would. It also runs every program in `tests/` inside the sandbox. It needs a Linux kernel with seccomp and Landlock, so it cannot run under QEMU user-mode emulation.

```sh
zig build fuzz-sandbox -- --seconds=600 --jobs=8
zig build fuzz-sandbox -- --kind=compare --seed=42
```

The [fuzzer](../tools/sandbox_fuzz.zig) runs random scripts inside the sandbox. `api` calls built-ins with awkward values, `mutate` changes programs from `tests/`, and `compare` generates programs and checks that the JIT and the interpreter agree. A quarter of the runs collect garbage constantly. Crashes, forbidden system calls, broken messages and different results are findings. Each one is saved in `fuzz-findings/` and names its seed. Memory, time and output limits are expected outcomes.

```sh
zig build fuzz-coverage
zig build fuzz-coverage --fuzz=100K
```

These [targets](../tools/coverage_fuzz.zig) use the coverage-guided fuzzer in Zig, which keeps inputs that reach new code. One builds scripts from tokens and compares the interpreter with the optimizing JIT. The other sends message streams to the [host's parser](../src/sandbox.zig). Both run inside the test process, without the sandbox. The first command only checks that the targets work. The number after `--fuzz` limits the runs per target. The accumulated inputs stay in `.zig-cache/`.

## Test262

The [runner](../tools/test262.zig) loads an external checkout and the harness bundled with it. Each variant uses a new engine. It reads metadata to select strict, default, raw and module tests. It checks parse and early errors at compilation, resolution errors at module linking and runtime errors by exception constructor. Async tests require a completion marker. The runner supplies `$262` host hooks, including multiple realms and [native agents](../tools/agents.zig).

The main Test262 agent and each worker have separate timer queues. A `setTimeout` callback runs in its original realm as a new task, with its arguments retained until delivery. The host checks pending Atomics notifications and timeouts between tasks. This allows a polling callback to yield while `Atomics.waitAsync` is pending. The harness and test source run unchanged.

```sh
git clone https://github.com/tc39/test262.git test262
git -C test262 checkout --detach 2d7b22ad527737bf5017469aacffb5fa7ba19c60
zig build test262-runner -Doptimize=safe
./zig-out/bin/bubali-test262 test262 language/expressions --limit=100 --verbose
./zig-out/bin/bubali-test262 test262 --jit=auto --fuel=0
```

For a full comparison repeat with `--jit=off`, `--jit=baseline` and `--jit=optimized`. Use `--no-inline-counters` to exercise the code emitted for ordinary shell runs. Entry counts and fallback detection remain available. Use `--shard=1/7` through `--shard=7/7` for disjoint sorted file sets. A shard number starts at one. Each shard reports files and variants independently. The runner defaults to five million calls and loop backedges per test. `--fuel=0` removes this limit and permits native loops which cannot poll each iteration. Use an external timeout when running an unfamiliar checkout. The runner excludes fixture files ending in `_FIXTURE.js`. A file without metadata is counted as skipped.

## Unicode tests

The [segmentation runner](../tools/segments_test.zig) reads grapheme, word, sentence and line break test files under `auxiliary/`. The [collation runner](../tools/collation_test.zig) exercises the default Unicode ordering in non-ignorable and shifted modes. [Locale data and reference checks](locale-data.md) covers the dictionary and tailored collation data and separate ICU comparisons.

```sh
zig run --dep segmentation -Mroot=tools/segments_test.zig -Msegmentation=src/segmentation.zig -- /path/to/ucd
zig run --dep collation -Mroot=tools/collation_test.zig -Mcollation=src/collation.zig -- /path/to/CollationTest
```

## Rebuilding the data tables

The normal build is offline. The following tools regenerate the files in [src/unicode](../src/unicode) when their input data is available. Run them from the repository root.

| Tool | Inputs |
| --- | --- |
| `zig run tools/unicode.zig -- UCD` | [Unicode 17.0.0](https://www.unicode.org/Public/17.0.0/ucd/), including `emoji/emoji-data.txt`. Copy `extracted/DerivedBinaryProperties.txt` to the UCD root and add [emoji sequences and ZWJ sequences](https://www.unicode.org/Public/17.0.0/emoji/) under `emoji/`. |
| `zig run tools/text_data.zig -- UCD` | The same UCD tree with auxiliary break properties, `LineBreak.txt`, `EastAsianWidth.txt` and the [default collation table](https://www.unicode.org/Public/17.0.0/uca/allkeys.txt) saved as `allkeys.txt` at the root. |
| `zig run tools/cldr.zig -O ReleaseFast -- CLDR49 CLDR48` | Extract the [CLDR](https://cldr.unicode.org/index/downloads) 49.0.0 npm packages below into directories named without `cldr-`, dropping each archive's top-level `package/`. |
| `zig run tools/calendars.zig -- ICU4X` | Month and year tables from the [ICU4X calendar data at this revision](https://github.com/unicode-org/icu4x/tree/0b53a2a1cbe7214c9b170e24e5157e0966c67bb0/components/calendar/src/cal). The tool extracts the data without compiling or linking ICU4X. |

The CLDR packages use the prefix `cldr-` with `core`, `bcp47`, `dates-full`, `numbers-full`, `localenames-full`, `units-full` and `misc-full`. Also include `cldr-cal-NAME-full` for Buddhist, Chinese, Coptic, Dangi, Ethiopic, Hebrew, Indian, Islamic, Japanese, Persian and ROC calendars, using lower-case names.

To include d8 compatibility data, extract the same packages at 48.0.0 in a second directory, omitting `bcp47` there. The files [cldr49.sha256](../tools/cldr49.sha256) and [cldr48.sha256](../tools/cldr48.sha256) identify the input archives, renamed without the `cldr-` prefix or version. [Locale data](locale-data.md) describes the embedded language inventory.

The table licenses are included alongside the data for [Unicode](../src/unicode/LICENSE.txt), [CLDR](../src/unicode/CLDR-LICENSE.txt) and [ICU4X](../src/unicode/ICU4X-LICENSE.txt). Time zone rules come from system TZif data. The JS runtime implements calendar conversion and formatting in Zig. Calendar estimates outside tabulated ranges, date pattern matching, collation tailoring and language-specific word boundaries can differ from an ICU-based engine.

## Shell-to-shell differential checks

The programs in [tests](../tests) exercise guarded native paths and the transitions back to generic code. The runner compares stdout byte for byte, detects unsuccessful processes and gives each script a 60-second timeout. The regular expression test enumerates flags, subjects and starting offsets. Its output includes capture groups, match indices and the updated `lastIndex`.

```sh
zig build differential
zig build differential -Doptimize=fast -- /path/to/d8
zig build differential -Doptimize=fast -- /path/to/d8 /path/to/other-engine
```

With no extra arguments the interpreter supplies expected results for baseline, automatic and optimized compilation and for automatic mode with `--jit-background`. With an external reference the runner checks all five Bubali modes. Two external paths compare the second executable to the first.

## V8 mjsunit selection

[The manifest](../tests/mjsunit-16.2.68.txt) freezes 634 portable cases from the [16.2.68 V8 test tree](https://chromium.googlesource.com/v8/v8/+/refs/tags/16.2.68/test/mjsunit/). This is a selection of JavaScript tests that can run under multiple shells. It excludes compiler-internal assertions, special V8 flags, explicit resource lists and stress configurations. Report the denominator with the pass count. A failure in the reference build is still a failure in the raw totals.

```sh
mkdir -p /tmp/mjsunit
curl -fsSL 'https://chromium.googlesource.com/v8/v8/+archive/refs/tags/16.2.68/test/mjsunit.tar.gz' -o /tmp/mjsunit.tar.gz
tar -xzf /tmp/mjsunit.tar.gz -C /tmp/mjsunit mjsunit.js -T tests/mjsunit-16.2.68.txt
TZ=UTC zig build mjsunit -Doptimize=fast -- /tmp/mjsunit
TZ=UTC zig build mjsunit -Doptimize=fast -- /tmp/mjsunit /path/to/d8
```

Each file runs in its own process with `mjsunit.js` loaded first. The command exits with a failure if any assertion fails. It uses the same manifest for the reference and every other engine. See [V8's testing guide](https://v8.dev/docs/test) for V8's full testing infrastructure.

The [extended manifest](../tests/mjsunit-extra-16.2.68.txt) includes 301 additional cases covering workers, language proposals, shared memory and WebAssembly. Extract the full tree under `test/mjsunit` in a separate root so helpers loaded by relative path are available. The [Intl manifest](../tests/intl-16.2.68.txt) contains 319 tests. The runner applies the listed locale settings and flags supported by each shell.

```sh
mkdir -p /tmp/more/test/mjsunit /tmp/intl
tar -xzf /tmp/mjsunit.tar.gz -C /tmp/more/test/mjsunit
curl -fsSL 'https://chromium.googlesource.com/v8/v8/+archive/refs/tags/16.2.68/test/intl.tar.gz' -o /tmp/intl.tar.gz
tar -xzf /tmp/intl.tar.gz -C /tmp/intl
TZ=UTC zig build mjsunit-extra -Doptimize=fast -- /tmp/more
TZ=UTC zig build v8-intl -Doptimize=fast -- /tmp/intl
```

The [compiler manifest](../tests/mjsunit-compiler-16.2.68.txt) adds 268 JavaScript cases from the top level of `compiler/` in that same archive. The selection excludes regression and stress files, dependencies on other test files or environment directives, and tests requiring unimplemented intrinsics or engine-specific compiler flags. The only per-file flags this runner admits are `--allow-natives-syntax` and `--expose-gc`. It leaves the JavaScript files unchanged and runs the original assertions.

```sh
tar -xzf /tmp/mjsunit.tar.gz -C /tmp/mjsunit -T tests/mjsunit-compiler-16.2.68.txt
TZ=UTC zig build mjsunit-compiler -Doptimize=fast -- /tmp/mjsunit --d8
TZ=UTC zig build mjsunit-compiler -Doptimize=fast -- /tmp/mjsunit /path/to/d8
```

The [optimizer manifest](../tests/mjsunit-optimizer-16.2.68.txt) adds 35 JavaScript tests from the Maglev, Turbolev and Turboshaft directories. These use `--allow-natives-syntax` and sometimes `--expose-gc`. They check observable behavior, including call argument forwarding, iterators, promises, typed arrays and generators. Use the full extracted tree under `test/mjsunit` for the WebAssembly helper.

```sh
TZ=UTC zig build mjsunit-optimizer -Doptimize=fast -- /tmp/more --d8
TZ=UTC zig build mjsunit-optimizer -Doptimize=fast -- /tmp/more /path/to/d8
```

The [tiering and GC manifest](../tests/mjsunit-tier-16.2.68.txt) covers 237 additional cases outside the compiler directory. They use the same two allowed flags. They include proxy prototype walks, realm navigation, deep recursion, iterator method changes, microtask checkpoints and detached buffers. Two dynamic import cases also require the module fixtures listed below.

```sh
tar -xzf /tmp/mjsunit.tar.gz -C /tmp/mjsunit -T tests/mjsunit-tier-16.2.68.txt harmony/modules-skip-11.mjs harmony/modules-skip-12.mjs
TZ=UTC zig build mjsunit-tier -Doptimize=fast -- /tmp/mjsunit --d8
TZ=UTC zig build mjsunit-tier -Doptimize=fast -- /tmp/mjsunit /path/to/d8
```

The [runtime manifest](../tests/mjsunit-runtime-16.2.68.txt) covers 95 further cases. It includes generator lifetimes, cross-realm stacks and microtasks, BigInt conversion, worker transfers, WebAssembly imports and profiling. It uses the same two per-file flags as the compiler suite. Run the cases from the root that contains `test/mjsunit`. The shell driver sets a 60-second deadline for each process.

```sh
TZ=UTC zig build mjsunit-runtime -Doptimize=fast -- /tmp/more --d8
TZ=UTC zig build mjsunit-runtime -Doptimize=fast -- /tmp/more /path/to/d8
```

The [compiler lowering manifest](../tests/mjsunit-lowering-16.2.68.txt) tests 140 more cases including on-stack replacement, BigInt operations, loops and property access. Its assertions check JavaScript results. The [optimization status manifest](../tests/mjsunit-status-16.2.68.txt) runs 297 cases with assertions about tier transitions and deoptimization. Keep those totals separate. A status failure may identify a compiler decision that differs from V8 even when all returned values agree. The reference d8 binary can also fail these assertions.

```sh
TZ=UTC zig build mjsunit-lowering -Doptimize=fast -- /tmp/more --d8
TZ=UTC zig build mjsunit-lowering -Doptimize=fast -- /tmp/more /path/to/d8
TZ=UTC zig build mjsunit-status -Doptimize=fast -- /tmp/more --d8
TZ=UTC zig build mjsunit-status -Doptimize=fast -- /tmp/more /path/to/d8
```

Both commands use the complete tree under `test/mjsunit`. They preserve the original JavaScript and assertions and pass the requested `--allow-natives-syntax` and `--expose-gc` flags to all three engines. Only d8 receives V8's backend selectors `--turbofan`, `--turbolev`, `--maglev` and `--use-osr`. The Bubali implementations exercise their own compiler tiers.

The [protector manifest](../tests/mjsunit-protectors-16.2.68.txt) adds 121 tests for the conditions under which V8 and Bubali can avoid looking up built-in methods. The cases use `--allow-natives-syntax` and run in fresh processes. They check both the results of JavaScript operations and which assumptions survive a mutation. The last command accepts a Rust shell built with d8 mode.

```sh
TZ=UTC zig build mjsunit-protectors -Doptimize=fast -- /tmp/more --d8
TZ=UTC zig build mjsunit-protectors -Doptimize=fast -- /tmp/more /path/to/d8
TZ=UTC zig build mjsunit-protectors -Doptimize=fast -- /tmp/more --rust=/path/to/rust/bump
```

The [weak reference manifest](../tests/mjsunit-weakrefs-16.2.68.txt) runs all 64 files in V8’s `test/mjsunit/weakrefs/` directory. Use the same complete tree as the previous commands. The harness passes `--expose-gc` and `--allow-natives-syntax` when requested. Only d8 receives collector-specific switches. One file, `minor-gc-finalizationregistry-old-to-new-dirty.js`, requests both `--no-scavenger-chaos-mode` and `--scavenger-chaos-mode`. The pinned d8 exits before executing the test with both flags. The driver keeps the last setting, including the separate threshold argument. The JavaScript and assertions are unchanged.

```sh
TZ=UTC zig build mjsunit-weakrefs -Doptimize=fast -- /tmp/more --d8
TZ=UTC zig build mjsunit-weakrefs -Doptimize=fast -- /tmp/more /path/to/d8
TZ=UTC zig build mjsunit-weakrefs -Doptimize=fast -- /tmp/more --rust=/path/to/rust/bump
```

The [built-in tests](../tests/mjsunit-builtins-16.2.68.txt) include all 20 precise summation and 10 regular expression cases from the corresponding mjsunit directories. The [language feature tests](../tests/mjsunit-es-16.2.68.txt) include all 54 files from `es7/`, `es8/` and `es9/`, including regression subdirectories. The driver honors the requested promise and asynchronous stack settings. Two ES2016 regression files request `--enable-slow-asserts`, a read-only flag in release d8 16.2.68. The driver omits that debug flag for all three engines. The original JavaScript assertions run in each case.

The [layout manifest](../tests/mjsunit-layouts-16.2.68.txt) adds 55 cases that inspect property layouts, indexed storage, numeric representations, transitions and other implementation details through V8 developer intrinsics. These tests include assertions about internal strategies beyond ECMAScript requirements. They run with the original JavaScript and require only `--allow-natives-syntax` and `--expose-gc` where requested.

The [value tests](../tests/mjsunit-values-16.2.68.txt) cover 23 more V8 scripts, including symbol keys, numeric conversions, BigInt formatting, callable and undetectable objects, and property attributes. Several scripts exercise V8 shell intrinsics, so plain JavaScript shells cannot run this set unchanged.

The [asynchronous tests](../tests/mjsunit-asynchronous-16.2.68.txt) run 15 scripts that inspect async stacks across realms, generators, microtask ordering and promises. The shell accepts `--async-stack-traces` and exposes the async-from-sync iterator adapter under `--allow-natives-syntax`.

The [buffer tests](../tests/mjsunit-buffers-16.2.68.txt) exercise typed-array constructors, range errors, detachment keys, transfers and shared buffers across seven V8 scripts. Maximum lengths in these scripts come from each engine's reported limit.

The [ShadowRealm tests](../tests/mjsunit-realms-16.2.68.txt) run eight V8 scripts for wrapped callables, cross-realm stack inspection, evaluation and module imports. Keep the `shadowrealm-skip-*.mjs` module fixtures alongside the scripts in `test/mjsunit/harmony/`. The runner passes `--harmony-shadow-realm` to Zig and d8. The Rust shell enables the feature by default.

The [Atomics tests](../tests/mjsunit-atomics-16.2.68.txt) cover synchronous workers, FIFO notification, timeouts and the interval between notification and promise resolution. Keep `atomics-waitasync-helpers.js` in `test/mjsunit/harmony/` for the worker tests.

```sh
for suite in mjsunit-builtins mjsunit-es mjsunit-layouts mjsunit-values mjsunit-asynchronous mjsunit-buffers mjsunit-realms mjsunit-atomics
do
    TZ=UTC zig build "$suite" -Doptimize=fast -- /tmp/more --d8
    TZ=UTC zig build "$suite" -Doptimize=fast -- /tmp/more /path/to/d8
    TZ=UTC zig build "$suite" -Doptimize=fast -- /tmp/more --rust=/path/to/rust/bump
done
```

One [separate native test](../src/root.zig) checks an inherited species getter against [TypedArraySpeciesCreate](https://tc39.es/ecma262/multipage/indexed-collections.html#sec-typedarrayspeciescreate) and [SpeciesConstructor](https://tc39.es/ecma262/multipage/abstract-operations.html#sec-speciesconstructor). In a fresh process d8 16.2.68 skips a changed getter on the shared typed array constructor until a concrete typed array also changes. Zig and the Rust RC3 snapshot both call the getter once and create a `Uint8Array` with values `253,4` in the following example. A fresh d8 returns an `Int16Array` with values `-3,260` and makes zero calls. This case has an explicit expected result in all four Zig modes and is outside the differential total.

```js
let calls = 0;
Object.defineProperty(Object.getPrototypeOf(Int16Array), Symbol.species, {
    get() { calls++; return Uint8Array; }
});
const result = new Int16Array([42, -3, 260]).slice(1);
print(result.constructor.name, result.join(), calls);
```

The [module manifest](../tests/mjsunit-modules-16.2.68.txt) adds 165 entry points. It covers circular dependencies, dynamic imports, import attributes, deferred namespaces, top-level await, resource disposal, and WebAssembly source imports. Extract the complete mjsunit tree as above so imported modules, the text and JSON fixtures, and `wasm/incrementer.wasm` are present. Each entry uses a fresh shell.

```sh
TZ=UTC zig build mjsunit-modules -Doptimize=fast -- /tmp/more --d8
TZ=UTC zig build mjsunit-modules -Doptimize=fast -- /tmp/more /path/to/d8
```

The module runner passes the declared import switches to d8 and Bubali. It probes Bump Rust once per switch before running the tests. With Rust RC4 it passes `--js-source-phase-imports` and relies on the built-in deferred import support. With RC3 it omits both switches. A probe can omit a switch only if the shell explicitly reports that option as unknown. The original scripts and assertions stay unchanged.

An asynchronous assertion in d8 can print a failure even when its process exits with status zero. The runner checks both output streams for exception headers from the mjsunit or Intl assertion library. The V8 16.2.68 module test `wasm/esm/module-import-source-dynamic-not-found.mjs` uses `assertStringContains`, which is missing from this revision of `mjsunit.js`. The unmodified suite counts the missing helper as a failure. For a separate diagnostic, run this from the directory containing `test/mjsunit`. Check for the printed confirmation and the absence of an exception. Replacing the expected string by an incorrect value should remove the confirmation and produce a failure.

```sh
/path/to/d8 --js-source-phase-imports test/mjsunit/mjsunit.js \
  -e 'globalThis.assertStringContains = (value, part) => { assertContains(part, value); print("ASSERT verified"); }' \
  test/mjsunit/wasm/esm/module-import-source-dynamic-not-found.mjs
```

For Bubali and Rust RC4, use `/path/to/bubali --d8 --js-source-phase-imports`. For Rust RC3, use `/path/to/bubali --d8`.

The mjsunit commands take an optional second engine path or `--rust=/path/to/rust/bump`. The Intl command accepts `--v8=/path/to/d8` or `--rust=/path/to/rust/bump`. Append `--d8` in place of an external candidate to test Bubali's own d8 mode. The Intl runner passes the per-test best-fit flag to that mode.

## Developer shell checks

```sh
TZ=UTC zig build differential -Doptimize=fast -- /path/to/d8 --d8
TZ=UTC zig build mjsunit -Doptimize=fast -- /tmp/mjsunit --d8
TZ=UTC zig build mjsunit-extra -Doptimize=fast -- /tmp/v8-root --d8
TZ=UTC zig build v8-intl -Doptimize=fast -- /tmp/intl --d8
zig build rust-fixtures -Doptimize=fast -- /path/to/bump-rust /path/to/d8 --d8
zig build rust-fixtures -Doptimize=fast -- /path/to/bump-rust /path/to/d8 --rust=/path/to/bump-rust/target/release/bump
zig build rust-fixtures -Doptimize=fast -- /path/to/bump-rust /path/to/d8 --d8 --extended
zig build rust-fixtures -Doptimize=fast -- /path/to/bump-rust /path/to/d8 --rust=/path/to/bump-rust/target/release/bump --extended
```

The Rust fixture driver compares a fixed subset of the sibling project's JS tests in fresh processes. The fixture flags activate experimental RegExp and diagnostic intrinsics where requested. Calendar output runs in five time zones. The original selection has 23 runs in 19 files. With `--extended`, the [fourth comparison](validation-rc4.md) ran the 45 distinct d8 cases in the Rust snapshot's differential driver across 37 scripts. This includes three flag combinations for stack frames and three for tiering hints. These switches target the d8 shell. A missing fixture, rejected switch or timeout fails the case. A difference of one binary64 step in a single math function still fails the entire corresponding fixture. Floating-point agreement with one shell and accuracy against a higher-precision reference measure different properties.

The V8 Intl selection contains a wall-clock test, `overrides/caching.js`. It compares millisecond durations of loops with 1,000 iterations. A tie fails the assertion. Keep the raw result and report repeatability separately when interpreting this file.

## External Test262 runs

The default automatic mode can gather feedback in the interpreter for scripts of at least 8 KiB, shell worker scripts, code created by `eval` or `Function`, and new entries while the engine holds at least 128 programs. To exercise automatic tiering with a native start, use `--jit=auto --baseline-first --require-native`. The last flag independently fails a run with interpreter entries or fallbacks, including those from worker agents. Run the default mode separately to exercise its normal entry policy. `--gc-interval=64` exercises frequent collection. Add `--verbose` to record the path and strictness of every variant before execution.

The [external adapters](../tools/external262.zig) use the same test selection and async completion rule with a fresh Linux process per variant. Uncaught exceptions in negative cases are checked against the shell's printed exception class and exit status. Rust supports separate parse and link preflights. For d8 modules a missing dependency inserted before all other imports checks whether parsing succeeds. The subsequent real module execution cannot separately establish the link and evaluation phases in d8. This is a difference from the in-process Zig checks. Neither external run uses a project skip or expected-failure list.

```sh
mkdir -p /tmp/v8-adapter
curl -fsSL 'https://chromium.googlesource.com/v8/v8/+archive/refs/tags/16.2.68/test/test262.tar.gz' -o /tmp/adapter.tar.gz
tar -xzf /tmp/adapter.tar.gz -C /tmp/v8-adapter
./zig-out/bin/bubali-test262 test262 --v8=/path/to/d8 --adapter=/tmp/v8-adapter
./zig-out/bin/bubali-test262 test262 --rust=/path/to/rust/bump
```

Default d8 runs use its default language features. For a second run with additional features, `--proposals` selects flags from each file's feature list. See the adapter for the flag mapping. The per-process timeout defaults to 45 seconds. `--timeout=N` sets this limit in seconds.

## Other JavaScript corpora

The [parser tests](https://github.com/tc39/test262-parser-tests) include historical grammar expectations. The runner compiles the inputs without evaluating them. Providing d8 and a browser build of Acorn enables a second check of rejected cases and tree differences. The [compatibility table](https://github.com/compat-table/compat-table) supplies executable tests for ES5, ES6, later editions and Intl. [The shell adapter](../tools/compat.js) sets a global alias and supplies deterministic timer order. Use `--native-timers` as a second argument to exercise host timers directly.

```sh
git clone https://github.com/tc39/test262-parser-tests.git /tmp/parser-tests
git -C /tmp/parser-tests checkout --detach 0e808c74fbec780646434cad17bb22dc52461003
zig build benchmark-data -- /tmp/bubali-fixtures
zig build parser-tests -- /tmp/parser-tests /path/to/d8 /tmp/bubali-fixtures/acorn.js
git clone https://github.com/compat-table/compat-table.git /tmp/compat-table
git -C /tmp/compat-table checkout --detach 0ad4479cc670fd98937044dc9273282d9ae94cfb
zig build compat -Doptimize=fast -- /tmp/compat-table
```

For binary module and Web Platform Test coverage, see [WebAssembly validation](wasm.md). See [benchmarking](benchmarks.md) for checked execution of application libraries and timed workloads.
