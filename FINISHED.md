# Bubali 0.0.1 is ready for comparison

This is a record of a development milestone. Its builds and results predate the sandbox and the limits on work and memory. For the current state, see the [README](README.md) and [Security](SECURITY.md).

The first standalone Zig implementation with baseline and optimizing JITs is ready for benchmarking as of 2026-12-20 03:22 UTC. It defaults to automatic native tiering on Linux x86-64 and AArch64.

Build with Zig 0.17.1 using `zig build -Doptimize=fast`. Run `zig-out/bin/bubali`. The verified initial x86-64 binary is also available locally at `zig-out/release/bin/bubali`.

* Release binary SHA-256 is `f5b5aa5c4d6e9fc8ea6072b7cbe8edcaa1f61ce102c55122a1fb869a1e3f856c`.
* Initial engine source manifest SHA-256 is `966c0ea1b13428d637df74517cd56b5efa63c7ad9a726475e9b836840f4a4bd6`. Recompute with `find src -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum`.
* All 103,968 Test262 variants passed in each of the four execution modes. The fast build also passed both automatic and forced optimized runs with zero JavaScript interpreter fallbacks.

This milestone covers the first release. It does not claim compatibility with every V8 program or equal optimization performance. [Validation results](docs/validation.md) list the known differences and exclusions. [Benchmark instructions](docs/benchmarks.md) cover the separate Rust and d8 builds. See the [release comparison](docs/comparison.md), [second comparison](docs/comparison-rc2.md) and [third comparison](docs/comparison-rc3.md) for timings, memory use and JIT controls. The [third validation report](docs/validation-rc3.md) covers the newer build used in the [interactive results](docs/results/rc3/index.html). [Build 150](docs/results/verified-150/README.md) passed a later validation run.

The [fourth comparison](docs/comparison-rc4.md) uses [verified build 220](docs/results/verified-220/README.md), the Rust snapshot from 20 December at 23:43 UTC and standalone V8 16.2.68. See the [interactive chart](docs/results/rc4/index.html), [records](docs/results/rc4/README.md) and [compatibility results](docs/validation-rc4.md).

The [Build 819 verification](docs/results/verified-819/README.md) covers the feedback-driven graph inliner and both native backends. The [new measurements](docs/inlining-results.md) compare [Build 819](docs/results/verified-819/executables.sha256) with Build 220 and standalone V8 using the same inputs. The local Build 819 executable at `zig-out/hot819/bin/bubali` has SHA-256 `a69d64722a4b7821319db9eaec2a52359aa9827ae3759b048a30104c010f0093`.

The active shell at `zig-out/bin/bubali` is [Build 821](docs/results/verified-819/after/README.md), which corrects signed powers in stripped debug builds. The release machine code and data match Build 819 on both targets. The [current x86-64 release](docs/results/verified-819/after/executables.sha256) has SHA-256 `bf56daf07f81dc9f75ba40d3c980f8a102daf448a51cbe53aee78b3bdf72591e`.
