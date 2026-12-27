# Bubali

Bubali is a standalone JavaScript engine and embeddable Zig module. Its parser, register bytecode compiler, interpreter, native code generators, garbage collector and JavaScript runtime are written in Zig. The build uses the Zig standard library and checked-in Unicode data. The resulting program runs independently of Node.js, V8, a system JavaScript library or a runtime compiler.

## Quick start

Use Zig 0.17.1 on Linux. The native backends target x86-64 and AArch64.

```sh
zig build -Doptimize=fast
./zig-out/bin/bubali -p 'Array.from({length: 6}, (_, i) => i * i).join(", ")'
./zig-out/bin/bubali --jit-stats examples/numeric.js
./zig-out/bin/bubali --trace-jit examples/tiers.js
./zig-out/bin/bubali examples/worker.js
./zig-out/bin/bubali --jit=optimized --jit-stats examples/wasm.mjs
zig build test
```

Launch `bubali` in a terminal for a REPL. Use `.help` for interactive commands. Redirecting stdin runs a script. A single invocation can run several files and `-e` snippets in the same realm. Supply JavaScript `arguments` after `--`. Files ending in `.mjs` run as modules. Use `--module` for another extension.

```sh
zig build run -- -p 'awaitValue = Promise.resolve(42)' -e 'awaitValue.then(print)'
./zig-out/bin/bubali -e 'print(arguments.join(" "))' -- hello world
./zig-out/bin/bubali --check examples/decorators.js
./zig-out/bin/bubali --dump-bytecode --no-jit examples/inline.js
./zig-out/bin/bubali --help
```

## V8 shell compatibility

Use `--d8` to select the [d8](https://v8.dev/docs/d8) compatibility mode. It changes observable behavior for some legacy declarations, assigned property keys, stack frames, iterators, Base64 streaming, internationalization and Wasm module prototypes. The regular CLI uses the same defaults as the Test262 runner. [Testing](docs/testing.md) explains how to check both modes.

The optional `--allow-natives-syntax` flag accepts a subset of developer intrinsics, including [explicit tier changes](docs/engine.md#testing-tier-changes). The experimental linear RegExp flag `l` requires `--enable-experimental-regexp-engine`. Add `--experimental-regexp-engine-capture-group-opt` to enable lookaround capture handling. These flags can be selected separately.

In `--d8` mode, JavaScript modules can also come from `data:text/javascript,` URLs. `--js-source-phase-imports` selects the source module prototype chain for WebAssembly. Deferred imports are enabled by default, and the shell also accepts `--js-defer-import-eval` for compatibility with d8 test commands.

Immutable ArrayBuffer methods are available by default in the regular shell. With `--d8` add `--js-immutable-arraybuffer` to enable them.

In `--d8` mode, timers enter the shell task queue immediately. They ignore delay values and extra arguments. The default shell honors millisecond delays and passes extra arguments to callbacks.

## Native execution

| Mode | Behavior |
| --- | --- |
| `--jit=auto` | Compile baseline machine code on first execution, then optimize hot functions and transfer running loops. This is the default. |
| `--jit=baseline` | Run baseline machine code with runtime helpers for dynamic operations. |
| `--jit=optimized` | Request optimizing compilation immediately. Speculation can still fail and resume in baseline code. |
| `--jit=off` or `--no-jit` | Run register bytecode in the interpreter. |

The default heat threshold is 32 calls or loop backedges. Automatic tiering can defer the first loop transfer in a function with more than 4,096 instructions to avoid compiling a large body for a short loop. Set `--jit-threshold=N` to choose a fixed threshold. `--jit-stats` sends counters to stderr. In particular, `native_entries` counts entries into generated code, `osr` counts transfers of active loops and `deopts` counts side exits to baseline code. `register_loop_entries` tracks execution of loops compiled with values held in native registers. See [the engine guide](docs/engine.md) for guards, memory ownership and embedding.

## JavaScript and shell

The language implementation covers scripts and cyclic modules, lexical environments, strict and sloppy execution, classes, proxies, generators, asynchronous iteration, promises, typed arrays, shared memory, atomics, BigInt, regular expressions, weak references, explicit resource management, Temporal and Intl. It also includes features under development in TC39, including decorators and ShadowRealm. Tests against a pinned [Test262](https://github.com/tc39/test262) checkout measure compatibility with that revision.

A separate [WebAssembly compiler and runtime](docs/wasm.md) validates and executes binary modules, including SIMD, exception handling and garbage-collected types. JavaScript can instantiate modules from buffers, import their exports, or use source phase imports. The Wasm runtime uses its own counters for native regions and interpreter steps.

The optional shell supplies `print`, `console`, timers, `performance`, `Realm`, `Worker`, `structuredClone` and selected d8 helpers. A worker has a separate OS thread, engine and heap. Use `postMessage` to send structured values and transfer buffers, `getMessage` for blocking receives or `onmessage` for events. The shell reads scripts and data files relative to its working directory and exposes `writeFile` only with `--allow-write`. Use `--expose-gc` to provide `gc()`.

Run trusted scripts. The shell can read local files, start threads and allocate native memory. `--fuel=N` limits calls and loop backedges. It does not impose a wall clock, process memory or filesystem limit. Embedded engines start without shell services and without a module directory.

## Heap limits and snapshots

Use `--max-heap-bytes=N` to cap live heap storage per engine. The collector returns space to the budget as it frees objects. The default is unlimited. A request that exceeds the budget fails with `MemoryLimit`.

Save an idle realm and resume it in a new process with the same private 32-byte key. This example prints `42`.

```sh
work=$(mktemp -d)
head -c 32 /dev/urandom > "$work/key"
./zig-out/bin/bubali --max-heap-bytes=8388608 --snapshot-key-file="$work/key" \
  --snapshot-out="$work/state" -e 'let n = 40; function next() { return ++n } next()'
./zig-out/bin/bubali --snapshot-key-file="$work/key" --snapshot-in="$work/state" -p 'next()'
```

The [snapshot guide](docs/snapshots.md) covers the Zig API, memory accounting, supported state and file format. A snapshot contains code and application data. Keep the key separate and load images from trusted producers.

## Build and verify

```sh
zig build test --summary all
zig build embed
zig build bench -Doptimize=fast
zig build -Dtarget=aarch64-linux --prefix zig-out/arm64
zig build test262 -Doptimize=safe -- /path/to/test262 language/expressions --jit=auto
```

The [inlining results](docs/inlining-results.md) compare Build 819 with Build 220 and standalone V8. Across 33 matched trials, all 15 warmed libraries and Octane cases improved, with a geometric mean speedup of 1.6036× over Build 220. The [interactive chart](docs/results/inlining/index.html) and [per-program tables](docs/results/inlining/programs.md) cover those programs, all 59 main workloads, the 35 focused JIT cases and cold startup. See [verification](docs/results/verified-819/README.md) and the [two-frame recovery example](docs/results/inlining-cases/README.md#see-one-bailout).

The offline tests include interpreter and native execution, optimized code invalidation, GC, modules, async jobs and shell workers. [Release results](docs/validation.md) give the exact test revisions, counts and known differences. [Verification and data](docs/testing.md) describes the external suites, sharding and how to regenerate tables. [The fourth three-engine comparison](docs/comparison-rc4.md) and [interactive chart](docs/results/rc4/index.html) cover Bubali, Bump Rust and standalone V8. The [validation report](docs/validation-rc4.md) covers Test262, developer-shell behavior and WebAssembly on those builds. Earlier results are in the [first](docs/comparison.md), [second](docs/comparison-rc2.md) and [third](docs/comparison-rc3.md) comparisons. [Benchmarking](docs/benchmarks.md) explains how to run it again on the same inputs.

The [build 236 verification](docs/results/verified-236/README.md) covers five Test262 runs, 296 of 297 V8 optimization checks, and comparisons of built-ins, weak references and WebAssembly behavior across three engines. Earlier reports cover [build 220](docs/results/verified-220/README.md), [build 206](docs/results/verified-206/README.md), [build 200](docs/results/verified-200/README.md), [build 198](docs/results/verified-198/README.md), [build 195](docs/results/verified-195/README.md), [build 189](docs/results/verified-189/README.md), [build 185](docs/results/verified-185/README.md), [build 180](docs/results/verified-180/README.md), [build 173](docs/results/verified-173/README.md) and [build 150](docs/results/verified-150/README.md).

A [separate benchmark of 35 operations](docs/results/guarded/README.md) compares two Zig builds with Rust and V8. The [interactive chart](docs/results/guarded/index.html) shows the two runs, paired wins and peak memory.

The [array search comparison](docs/results/searches/README.md) covers five sparse searches and five controls. Its [chart](docs/results/searches/index.html) includes builds 198 and 195 alongside Rust and V8.

## Scope

Bubali is an independent engine with its own object model, compiler tiers and API. V8 serves as a compatibility and performance reference. Test results apply to the named versions, cases and machines. Passing a suite cannot establish universal ECMAScript equivalence or equal optimization quality. In particular, locale-specific tailoring, calendar extrapolation, host services, implementation limits and diagnostics can differ. There is no Node.js standard library, browser DOM, V8 C++ ABI or Chrome DevTools protocol in the shell.

## License

Bubali is available under the [Apache License 2.0](LICENSE). The checked-in Unicode, CLDR, ICU and ICU4X data keep their own licenses, which are in [src/unicode](src/unicode).
