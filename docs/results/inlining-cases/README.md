# Inlining and bailout checks against d8

## See one bailout

Run the [short example](recovery.js) in automatic mode so the JIT can observe the calls before it specializes them.

```sh
file=docs/results/inlining-cases/recovery.js
zig-out/bin/bubali --expose-gc --jit=auto --jit-stats "$file"
/path/to/d8 --expose-gc "$file"
```

Both shells print the following lines on standard output.

```text
8500 1000
second read 1001 1002 2
```

During warmup the loop calls `twice`, which calls `read` twice with the same array and index. The optimizer can reuse the indexed values and their checked bounds. The two increments of `visits` remain observable.

Installing the getter makes the next field access miss after the increment. The JIT restores `read` at the field access and `twice` at the first call. The getter collects garbage and observes visit 1,001. The second call collects again and throws on visit 1,002. Replaying the first increment or missing a call would change the second line.

Build 819 on x86-64 and AArch64 recorded one compiled region, three inlined calls, nine eliminated loads, eleven eliminated guards and four eliminated bounds checks. Its 469 successful region executions were followed by one bailout and two reconstructed frames. All 32 combinations of architecture, execution mode, counters on or off, and GC interval 0 or 64 matched d8. The counters above are for automatic mode.

## Forcing less common exits

The [recovery probe](forced/README.md) redirects existing guard checks in a disposable build. Each architecture took 156,736 forced exits, including 96 that restored nine JavaScript frames. All 500 processes on each target matched their reference output.

## Replay the generated programs

The [single-file regression suite](../../../tests/ssa-recovery.js) runs in the ordinary differential check. This larger set varies the inputs to the [inliner](../../inlining.md) in 36 groups. It covers changes after warmup, deep and tail calls, aliasing, writes before an exit, loop-carried values, receiver layouts, holes, typed views, numeric conversions and scaled indices.

The [archive](generated.tar.gz) contains 2,072 generated JavaScript programs. The [manifest](generated.tsv) records each file’s SHA-256, the SHA-256 of its standard output under d8, the execution modes and the number of reference output lines. Each program runs in a fresh process. The reference shell was V8 16.2.68 for Linux x86-64 with executable SHA-256 `0620b70f08b9ef67b8f98680c43759aabb8d0976792e40df6592af643b3b838f`.

Run the [replay script](check-generated.sh) from the repository root on Linux with Bash, tar, gzip, diff and GNU coreutils installed.

```sh
zig build -Doptimize=fast
bash docs/results/inlining-cases/check-generated.sh zig-out/bin/bubali /path/to/d8
```

All 2,072 programs run in automatic and forced optimizing mode. For 2,005 of them the script also runs a third pass with `--jit=optimized --gc-interval=127`. A suffix of `.0` in the manifest denotes the default GC interval. Both the reference and the JIT runs for the three-pass cases enable `--expose-gc`. The two-pass cases use the default shell options for GC.

The script checks the exact reference output before comparing the JIT results byte for byte. Success requires 6,149 JIT executions and 88,927 output lines across those executions. For the AArch64 cross-check, pass a wrapper that runs the AArch64 Bubali shell under QEMU and keep the same native d8 reference.
