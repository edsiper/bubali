<p align="center">
  <img src="docs/assets/bubali-logo.svg" alt="Bubali logo: a pink flamingo wading in a lagoon" width="180">
</p>

# Bubali

Bubali is a JavaScript engine written in Zig. It runs scripts from the command line and embeds in Zig programs. It has its own parser, interpreter, JIT compiler and garbage collector, and depends only on the Zig standard library and the Unicode data in this repository.

The name comes from Bubali, a place in Aruba known for its birds: egrets and herons [nest at its lagoon](https://edepot.wur.nl/384655), the Bubali Plas, and flamingos have been [recorded there](https://www.gbif.org/occurrence/search?taxon_key=9691034&country=AW&decimal_latitude=12.55,12.572&decimal_longitude=-70.06,-70.04).

There are two ways to run a script:

- **Trusted scripts:** the `bubali` command, or an engine embedded in your program. Both run the script inside the caller's process, with the caller's rights.
- **Untrusted scripts:** [`bubali-sandbox`](#untrusted-scripts), which runs each script in a separate process without access to files, the network or other programs.

## Status

Bubali is at version 0.0.1 and builds from source. There are no binary releases yet.

| Platform | Engine and JIT | Sandbox |
| --- | --- | --- |
| Linux x86-64 | Tested | Tested |
| Linux ARM64 | Tested | Tested |

The [CI workflow](.github/workflows/tests.yml) runs both on native x86-64 and ARM64 machines. Other systems are not tested.

## Quick start

You need [Zig 0.17.1](https://ziglang.org/download/#release-0.17.1) on Linux.

```sh
git clone https://github.com/edsiper/bubali.git
cd bubali
zig build -Doptimize=fast
./zig-out/bin/bubali -p '[1, 2, 3].map(x => x * 2).join()'
./zig-out/bin/bubali examples/worker.js
```

Run `./zig-out/bin/bubali` in a terminal for an interactive session. The [user guide](docs/guide.md) covers installation, scripts, modules, the sandbox and common errors.

The default automatic mode gathers early feedback in the interpreter for scripts of at least 8 KiB, shell worker scripts, code created by `eval` or `Function`, and new entries while the engine holds at least 128 programs. Hot functions and loops can still compile to native code. Use `--baseline-first` to start in the baseline JIT on supported CPUs. See [execution tiers](docs/engine.md#the-jit).

## Untrusted scripts

`bubali-sandbox` starts a process for each script. The Linux kernel denies that process files, the network and other programs before it receives the script. The host ends it at the time limit, and the kernel enforces memory and processor limits. The JIT stays on.

```sh
zig build sandbox
./zig-out/bin/bubali-sandbox --timeout-ms=1000 script.js
```

Tests attack these protections directly with native system calls, and a fuzzer looks for crashes and wrong results. The isolation rests on the Linux kernel, and it does not remove hardware side channels. [Security](SECURITY.md) lists the guarantees, how each is tested, and the boundaries.

## Embedding

Add the `bubali` module to your Zig build and create an engine:

```zig
var vm = try bubali.Engine.init(allocator, .{ .io = io });
defer vm.deinit();
const value = try vm.eval("[2, 3, 5].reduce((a, b) => a + b)", "sum.js");
```

[examples/embed.zig](examples/embed.zig) is a complete program that also adds a host function. Run it with `zig build embed`. An embedded engine starts without file access, timers or workers. It shares your process and its rights, so use it for scripts you trust. `Options.untrusted` adds limits for runaway scripts and does not isolate them. To run an untrusted script from Zig, call [`bubali.sandbox.run`](SECURITY.md#capabilities).

## What it supports

- **Language:** scripts, modules, classes, generators, async functions, proxies, typed arrays, BigInt, regular expressions, Temporal, Intl and some proposals under development, such as decorators and ShadowRealm.
- **WebAssembly:** binary modules, including SIMD, exceptions and garbage-collected types.
- **Execution:** a JIT with baseline and optimizing tiers on x86-64 and ARM64, or an interpreter with `--jit=off`.
- **Command line:** timers, workers, `console`, limits on work and memory, and snapshots of a running realm.

Bubali provides its own embedding API and shell. It has no Node.js library or browser DOM.

## Performance

On [15 JavaScript workloads](docs/results/bubali-v8-20261230-4/README.md), Bubali used **1.28× the CPU time**, **1.97× the elapsed time** and **33.9% of the peak resident memory** of standalone V8 (d8 16.2.68). Peak memory was lower on all 15 workloads. Bubali used less CPU on Splay and Navier–Stokes and finished sooner on Navier–Stokes.

Each engine ran the same fixed work in 11 fresh processes per application with default JIT settings on an AMD Ryzen 9 9955HX under Linux. The figures are geometric means of ratios of per-application medians. The [report](docs/results/bubali-v8-20261230-4/README.md) separates startup, short runs and warmed execution. It also [checks full string outputs](docs/results/bubali-v8-20261230-4/README.md#full-string-checks) to measure how much the checksum loop affects the comparison.

With four logical CPUs available, Bubali used the equivalent of 1.00 CPU on average and d8 used 1.54. [Pinned to one logical CPU](docs/results/bubali-v8-20261230-4/README.md#why-the-elapsed-and-cpu-ratios-differ), Bubali took 1.28× as long as d8.

## Documentation

| For | Read |
| --- | --- |
| Installing and running scripts | [User guide](docs/guide.md) |
| Options, shell services and snapshots | [Command reference](docs/shell.md), [Snapshots](docs/snapshots.md) |
| Running untrusted scripts | [Security](SECURITY.md), [Sandbox roadmap](docs/sandbox-roadmap.md) |
| How the engine works | [Inside Bubali](docs/engine.md), [Inlining](docs/inlining.md), [WebAssembly](docs/wasm.md) |
| Tests, conformance suites and data tables | [Testing](docs/testing.md), [Locale data](docs/locale-data.md) |
| Speed and memory | [Benchmarking](docs/benchmarks.md), [Measurements](docs/results/README.md) |

## Tests

```sh
zig build test --summary all
zig build test-sandbox
zig build fuzz-sandbox -- --seconds=60
zig build differential
```

The first runs the engine and tool tests. The second attacks the sandbox, and the third runs random scripts in it. Both need a Linux kernel with Landlock. The last compares the interpreter with each JIT mode on the programs in `tests/`.

## License

[Apache License 2.0](LICENSE). The Unicode, CLDR and ICU4X data in [src/unicode](src/unicode) keep their own licenses.
