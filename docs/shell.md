# Command reference

This page covers the options and built-in services of the `bubali` command. Start with the [user guide](guide.md) if you are new to it. `bubali --help` lists every option.

`bubali` is for scripts you trust. They run with your rights: they can read local files, start threads and use as much time and memory as they like. The limits below catch mistakes and do not isolate a script. Use the [sandbox](guide.md#run-untrusted-scripts) for untrusted scripts.

## Inputs

One invocation can run several files and `-e` snippets, in order and in the same realm. Text after `--` becomes the script's `arguments`. A `.mjs` file runs as a module, and `--module` does the same for another extension. With no input, `bubali` reads a script from redirected stdin or opens a REPL in a terminal.

```sh
bubali setup.js -e 'print(arguments.join(" "))' -- hello world
bubali --check script.js
bubali --dump-bytecode --no-jit examples/inline.js
```

## Shell services

The shell supplies `print`, `console`, timers, `performance`, `Realm`, `Worker`, `structuredClone`, `read` and selected d8 helpers. There is no Node.js standard library and no browser DOM.

- A worker has its own thread, engine and heap. Send structured values with `postMessage`, and receive them with `onmessage` or the blocking `getMessage`. The shell joins finished threads as workers are created, read or processed by the event loop. Pending replies stay available until read. Once the queue is drained the shell releases its reference to the worker. An alias can still read its handler, call `terminateAndWait()` again or get `undefined` from `getMessage()`. Cleanup leaves the total worker count charged.
  With no heap byte limit the shell can lend each running worker a 1 MiB startup buffer for its private allocations. It keeps at most one spare per parent shell for subsequent workers. Larger allocations fall back to the usual allocator. Messages and shared buffers have independent storage.
- Scripts can read files relative to the working directory. `writeFile` exists only with `--allow-write`.
- `gc()` exists only with `--expose-gc`.

## Limits

| Option | Effect |
| --- | --- |
| `--fuel=N` | Stop after roughly N calls and loop iterations. Native work such as parsing, sorting or BigInt arithmetic also counts. Fuel disables most optimized code, so it makes hot loops much slower. |
| `--max-heap-bytes=N` | Cap JavaScript objects and the engine's temporary storage. |
| `--max-workers=N` | Cap the number of workers started in total. |

All are unlimited by default. Workers share the fuel and memory of the engine that started them. A script that exceeds a limit stops with `ExecutionLimit` or `MemoryLimit` and exit status 1.

## Execution modes

| Mode | Behavior |
| --- | --- |
| `--jit=auto` | Compile baseline machine code on first execution, then optimize hot functions and transfer running loops. This is the default. |
| `--jit=baseline` | Run baseline machine code with runtime helpers for dynamic operations. |
| `--jit=optimized` | Request optimizing compilation immediately. Speculation can still fail and resume in baseline code. |
| `--jit=off` or `--no-jit` | Run register bytecode in the interpreter. |

`--jit-background` lets `auto` compile optimized code on two helper threads while the script keeps running. It is off by default and needs Linux on x86-64 or ARM64. Functions stay in their current tier until their code is ready, so timing can change which tier runs, but never a result. Fuel, a heap limit, `--profile` and workers keep compilation on the script's own thread. See [background compilation](background-jit.md).

The default heat threshold is 32 calls or loop backedges. Automatic tiering can collect initial feedback in the interpreter for scripts of at least 8 KiB, shell worker scripts, code created by `eval` or `Function`, and new entries while the engine holds at least 128 programs. Use `--baseline-first` to require a native start on supported targets. On that path, functions longer than 256 bytecode instructions use a higher initial threshold of 64, 96 or 128 depending on [body size](engine.md). Automatic tiering can defer the first loop transfer in a function with more than 4,096 instructions to avoid compiling a large body for a short loop. Set `--jit-threshold=N` to choose a fixed threshold. `--jit-stats` sends counters to stderr. In particular, `native_entries` counts entries into generated code, `osr` counts transfers of active loops and `deopts` counts side exits to baseline code. `register_loop_entries` tracks execution of loops compiled with values held in native registers. See [the engine guide](engine.md) for guards, memory ownership and embedding.

## Snapshots

Save an idle realm and resume it in a new process with the same private 32-byte key. This example prints `42`.

```sh
work=$(mktemp -d)
head -c 32 /dev/urandom > "$work/key"
./zig-out/bin/bubali --max-heap-bytes=8388608 --snapshot-key-file="$work/key" \
  --snapshot-out="$work/state" -e 'let n = 40; function next() { return ++n } next()'
./zig-out/bin/bubali --snapshot-key-file="$work/key" --snapshot-in="$work/state" -p 'next()'
```

The [snapshot guide](snapshots.md) covers the Zig API, memory accounting, supported state and file format. A snapshot contains code and application data. Keep the key separate and load images from trusted producers.

## V8 shell compatibility

Use `--d8` to select the [d8](https://v8.dev/docs/d8) compatibility mode. It changes observable behavior for some legacy declarations, assigned property keys, stack frames, iterators, Base64 streaming, internationalization and Wasm module prototypes. The regular CLI uses the same defaults as the Test262 runner. [Testing](testing.md) explains how to check both modes.

The optional `--allow-natives-syntax` flag accepts a subset of developer intrinsics, including [explicit tier changes](engine.md#testing-tier-changes). The experimental linear RegExp flag `l` requires `--enable-experimental-regexp-engine`. Add `--experimental-regexp-engine-capture-group-opt` to enable lookaround capture handling. These flags can be selected separately.

In `--d8` mode, JavaScript modules can also come from `data:text/javascript,` URLs. `--js-source-phase-imports` selects the source module prototype chain for WebAssembly. Deferred imports are enabled by default, and the shell also accepts `--js-defer-import-eval` for compatibility with d8 test commands.

Immutable ArrayBuffer methods are available by default in the regular shell. With `--d8` add `--js-immutable-arraybuffer` to enable them.

In `--d8` mode, timers enter the shell task queue immediately. They ignore delay values and extra arguments. The default shell honors millisecond delays and passes extra arguments to callbacks.

The [timer queue](../src/shell_timers.zig) keeps callbacks in a deque while
deadlines and IDs arrive in order. Earlier deadlines and reused interval IDs
can enter a priority queue. The shell compares both fronts before firing a
timer. Cancellation looks up consecutive IDs directly and searches gaps by
binary search. It scans the priority queue for out-of-order timers.

The collector traces pending callbacks and their arguments in the queues.
Once a task starts, the shell roots it through the callback and any error
handler. It transfers a repeating timer back to the queue before draining
microtasks, so a microtask can safely cancel it.
