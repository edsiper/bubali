# Background compilation

`--jit-background`, or `Options.jit_background = .on`, moves the optimizing JIT to two helper threads. The script keeps running in the baseline tier until its optimized code is ready. The option is off by default.

It needs Linux on x86-64 or ARM64 and the `auto` mode. An embedder's allocator must be thread safe. These settings keep the ordinary compiler:

- a fuel limit, heap limit or interrupt flag
- profiling, coverage and the native testing syntax
- workers and the [sandbox](../SECURITY.md), which never start helper threads

Across 15 applications on four logical CPUs it [lowered elapsed time by 2.5%](results/background-jit/README.md). It used 4.4% more CPU time and 16% more peak memory. On a single CPU it is slower.

## How a function is compiled

1. **Copy.** When a function becomes hot, the engine's thread [copies](../src/jit_background.zig) everything one compilation can read: bytecode, feedback, property caches, layouts and the values of global numbers. It follows calls up to eight levels deep and skips bodies of more than 400 instructions. On the 15 benchmark applications the machine code matches direct compilation in all but one of 3,472 compilations.
2. **Compile.** A helper runs the unchanged compiler on the copy. Each job has its own address range, so a copied address is easy to recognize. Machine code and its data receive the live address instead.
3. **Install.** The next hot call or loop backedge of the function installs its code on the engine's thread. Looking for a free slot also installs every finished job.

There are eight slots. When all are in use, a function stays in its tier and asks again at its next hot entry. If the copy does not fit in 32 MiB, the function is compiled directly.

Each code page is writable only while the helper fills it. It becomes executable and read-only before the engine sees it and never changes back.

## Why the result is correct

An image built from a copy at one moment and installed later behaves like an image compiled at that first moment whose function did not run in between. Its guards handle changed shapes, targets and prototypes in the same way.

Some assumptions have no guard, because the engine retires the image when they change. These are checked again at installation:

- the representation of numeric fields
- global variables that became read-only, and global numbers compiled as constants
- detached buffers
- call targets from another program
- the current realm

A stale image is dropped and the function is compiled directly.

An active image is also replaced when a call site first sees a new target that could be inlined. That can happen in the lower tier while the function waits. The engine then copies the function again with the new feedback, at most twice, instead of installing the older code.

The heap does not move objects, and a copy holds no references that keep them alive. Programs own the constants and names that a helper reads. Before freeing a program, the engine cancels its queued jobs and waits for a running one.

## Testing

- `--jit-background=check` compiles each function twice on one thread, from a copy and directly, and compares the machine code. In debug builds it also fills the copy with an invalid pattern first and looks for copied addresses that were not replaced. `--jit-stats` prints the counts.
- [Native tests](../src/jit_background_test.zig) hold a job while they collect garbage, free programs, detach buffers and change globals and fields.
- The [differential checks](testing.md) run every JavaScript test with the option on.
- ThreadSanitizer builds use `zig build-exe -fsanitize-thread -lc`.
