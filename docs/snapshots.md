# Heap limits and realm snapshots

## Live memory

Set `Options.max_heap_bytes` or pass `--max-heap-bytes=N`. Zero disables accounting. With a limit, `Engine.liveHeapBytes()` returns the current charge in bytes and `--jit-stats` reports it on stderr. With accounting disabled the API returns `null`. Each worker has its own heap and shares the limit with the engine that started it. Messages in transit count too.

The initial realm, built-ins and shell consume part of the budget. Charges include occupied pool slots, property and element capacity, string backing stores and indexes, BigInt limbs, closures, suspended registers, queued jobs, collections, retained program arenas, and buffer storage. Temporary storage for parsing, compilation and native operations counts above an allowance of 256 KiB. Shared backing stores are charged once per engine. Capacity stays charged while the engine keeps it for reuse. Unreachable objects continue to count until swept. Shrinking or releasing storage refunds the corresponding bytes.

Under pressure the engine requests a full collection at a safe boundary. A single allocation can exceed the remaining space before the next boundary. The engine refuses the request with `error.MemoryLimit`, including during initialization or restore. This is a host error. Earlier JavaScript side effects remain visible. Once back at an idle boundary, the host can release roots, call `collect()` and reuse the engine.

This limit covers the tracing heap. Process memory also includes unused pool slots, GC metadata, active stacks, native JIT images, host services, handles and snapshot buffers. Loading an image needs scratch space and a fresh engine. In-place restore keeps both engines alive until validation succeeds. Use separate process controls for a hard limit, such as those of [bubali-sandbox](../SECURITY.md).

## Zig API

```zig
const std = @import("std");
const bubali = @import("bubali");

pub fn main(init: std.process.Init) !void {
    const a = std.heap.smp_allocator;
    const options = bubali.Options{ .io = init.io, .max_heap_bytes = 8 * 1024 * 1024 };
    var vm = try bubali.Engine.init(a, options);
    defer vm.deinit();
    _ = try vm.eval("let n = 40; function next() { return ++n } next()", "start.js");

    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    var copy = try bubali.Engine.fromSnapshot(a, options, image);
    defer copy.deinit();
    const answer = try copy.eval("next()", "resume.js");
    if (!answer.is(bubali.Value.num(42))) return error.BadResult;
}
```

- `saveSnapshot(allocator)` performs a full collection. This can clear weak references and queue finalizers. The caller owns the returned bytes. Retain any host values you need across a collection.
- `Engine.fromSnapshot(allocator, options, image)` creates an independent engine. Keep the image immutable during the call. You can free it on return.
- `vm.restoreSnapshot(image)` replaces an idle engine using its allocator and options. Failure leaves the old engine and its handles usable. Success invalidates all old values, code pointers and realm handles. Reacquire values from the new realm. Saved retained roots are available in `vm.retained.items` in their original order.
- With a shell, use `shell.saveSnapshot(&vm, allocator)` and `fresh_shell.loadSnapshot(allocator, options, image)`. Configure the fresh shell as for `install`. Loading installs the callbacks. On success call `shell.deinit(&vm)` before `vm.deinit()`.

The loader takes the stricter nonzero heap and fuel limits from the image and the caller. Permissions come from the caller. An image with a global that the caller denies is incompatible. It subtracts fuel already spent from the resulting allowance. `run`, `call` and `drainJobs` use the remainder. As in a new engine, a top-level `eval` or `evalModule` starts a new fuel allowance. The CLI runs compiled inputs with `run`.

## Checkpoint boundaries

Save between calls on the engine's owning thread. A single realm can contain cyclic graphs, lexical bindings, closures, JavaScript modules, suspended generators and async functions, promises, pending jobs, weak collections, and private ArrayBuffers with multiple views. The loader restores the queue without invoking callbacks. Use `drainJobs()` for a microtask checkpoint. Restoring a pending promise preserves its reactions and any reachable resolver.

`SnapshotBusy` covers active execution, external waits such as `Atomics.waitAsync`, and shell timers. Let the host finish outstanding work before saving. A shell that has started a worker remains ineligible even after its last worker finishes. A snapshot cannot restore the worker group or its spent allowance. Bubali rejects additional realms, SharedArrayBuffers, live WebAssembly state, host and data modules, custom host callbacks or host data, and unsupported host or profiling state with `UnsupportedSnapshotState`. Active native stacks cannot be paused. An ordinary JavaScript promise can remain pending entirely within the realm.

With `--snapshot-out=FILE`, the CLI runs normal script microtasks and skips the shell event loop. It saves after the last script or on a clean REPL exit. A pending host timer therefore fails the save. The shell replaces the output file atomically after successful serialization. `--snapshot-in=FILE` restores before the first input and drains queued microtasks. The saved `arguments` remain available unless new arguments are supplied. See the [CLI example](shell.md#snapshots).

Use matching dialect, strict mode, rejection tracking and exposed built-ins, including shell capabilities such as `--expose-gc` and `--allow-write`. A mismatch returns `SnapshotIncompatible`. IO, directories, time sources, locale and time zone data come from the receiving host. JIT mode can change across the boundary.

## Format and trust

Version 3 starts with `BUBALI\0\0`, a little-endian 16-bit version, 16 reserved zero bits and a 32-bit payload length. The payload records configuration, program units, roots and a graph with one-based identifiers. A 32-byte HMAC-SHA256 covers the header and payload. The format limits images to 256 MiB and heap nodes and code records to 4,194,304 each. See `bubali.snapshot_version` and `bubali.snapshot_max_bytes`.

The default key is random and process-local. For persistence across processes, provide the same secret `Options.snapshot_key` in each engine. The CLI requires `--snapshot-key-file=FILE` containing exactly 32 raw bytes. Generate the key separately and restrict access. Authentication provides integrity. Images are readable in plaintext and can be replayed. Keep the producer and its key trusted. Only run trusted scripts in the shell since they can read files.

The loader checks the envelope and authentication tag before decoding. It validates lengths, references, types, suspended instruction positions and bytecode. It recompiles saved source to check the serialized instructions and reconstruct compiler metadata without executing the script. Native built-ins bind to fresh implementations. Native code and JIT feedback start empty and rebuild on demand. Unknown versions fail with `UnsupportedSnapshotVersion`, oversized images with `SnapshotTooLarge`, and damaged images or wrong keys with `InvalidSnapshot`.
