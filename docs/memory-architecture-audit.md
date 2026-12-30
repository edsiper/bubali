# Memory architecture audit

Date: 2026-12-29. Scope: the working tree on `main` at `36d7b81` **plus the uncommitted changes** (144 modified files, +10,543/−1,896, and the new files). Line numbers refer to that tree and will drift.

This is a review only. No source file was changed. All builds, reproducers and measurements ran on a copy outside the repository.

**How claims are marked**

- **[Ran]** reproduced or measured during this audit.
- **[Read]** established by reading the cited source, not by running it.
- **[Assumed]** a judgement or projection. Treat it as an opinion.
- External claims link to a primary source.

**Conflict of interest.** This report was written by Claude, made by Anthropic. Anthropic acquired Bun in December 2025, and the brief asks for lessons from Bun's move to Rust. Weigh the Zig versus Rust section accordingly. It rests on the defects found here, so you can check it without trusting the author.

---

## 1. Executive summary

**The collector is a good foundation. The layer between the collector and native code does not exist yet, and an async runtime is mostly made of that layer.**

The heap core held up well. 1,470 GC-stress runs and 735 more with the debug barrier verifier matched the reference output, and all 1,139 project tests passed **[Ran]**. Neither the JIT review nor the manual review found a missing write barrier or an unrooted JIT value in the paths read.

Five problems should be fixed whatever you decide about the runtime:

| | Finding | Evidence |
| --- | --- | --- |
| F1 | **Native code holds unrooted values across calls into JS, a use after free that plain script can reach.** Three sites confirmed. | A short script with no explicit `gc()` segfaults the fast build and panics the safe build. **[Ran]** |
| F2 | **One failed allocation during marking corrupts the heap.** The next successful collection frees reachable objects. | Fast build: 9,004 of 60,000 reachable elements silently wrong. Safe build: crash. **[Ran]** |
| F3 | **Collection is off while JS runs under a constructor, getter, `new Promise` executor, `sort` comparator, `fn.call`, bound function or `for…of` generator body.** | The same loop uses 8 MB when called directly and 664 MB inside a constructor. With a 64 MB cap it dies with `MemoryLimit`. **[Ran]** |
| F4 | **The microtask queue never shrinks while it drains.** Memory is linear and time quadratic in the number of jobs. | 5M awaits: 11.7 s and 201 MB. With a macrotask break every 10k: 0.39 s and 8 MB. **[Ran]** |
| F5 | **In an embedded engine, one throwing microtask discards every job queued behind it.** | 1 of 6 promise reactions ran. The rest never did. **[Ran]** |

**Security note.** F1 is memory corruption triggered by script. `SECURITY.md` already assumes such bugs exist and puts containment in the sandbox process, so this does not break its stated guarantees. The runner contained the F1 crash and reported it as an outcome **[Ran]**. It does matter to anyone embedding the engine.

Beyond these, four building blocks are missing: a native resource type with a destructor, checked persistent handles, buffers that can be pinned during I/O, and an operation registry with cancellation and shutdown.

**Answers in brief**

- **Is it sustainable?** The heap core, yes. The current conventions for native code, no. They work because the engine has few native resources and a small number of careful authors.
- **Is it ready for an async runtime?** Not yet. Nine P0 items stand in the way. The first three are small fixes.
- **Zig or Rust?** Stay with Zig. Rust would have prevented few of the defects found here, with F1 the main possible exception. It would help more with the runtime code you have **not written yet**, so section 14 sets measurable conditions for revisiting the decision.

---

## 2. Current memory management architecture

### 2.1 Ownership and allocators

One `Engine` (`src/vm.zig`) owns everything, on one thread at a time. There are five ownership regimes:

| Regime | Used for | Freed by |
| --- | --- | --- |
| GC heap (`src/heap.zig`) | Objects, strings, cells, BigInts | Sweep |
| GC-attached payloads | Properties, elements, buffers, generator frames, Wasm records | One central switch, `Object.deinit` (`heap.zig:1574`) |
| Program arenas | Bytecode, literals, feedback | When a major collection finds the unit unreachable (`markAndSweep`, end) |
| Engine arena (`vm.storage`) | Realms, module records, host function names, filenames | `Engine.deinit` only |
| Reference counts | Shared buffer blocks (`shared.zig`), RegExp owners (`pattern_cache.zig`) | Last release |

`Heap` offers three allocator classes, payload, program and working (`heap.zig:1744-1756`), so a budget can stop JS data before it starves code. `vm.temp()` is a scratch arena reset at safepoints.

### 2.2 The collector

- Non-moving, stop-the-world, generational mark and sweep. Cells live in pools of 32 KiB pages, with an index ordered by allocation time.
- **Allocation never collects.** Collection happens only at `safepoint()` (`vm.zig:1675`), and only when `gc_block == 0`.
- Roots are enumerated by hand in `markAndSweep` (`vm.zig:1567-1640`): realms, frames, `retained`, jobs, waiters, native roots and tail frames.
- Old-to-young edges use a per-owner `clean` flag and a list of owners. If the list cannot grow, it sets an overflow flag and rescans (`heap.zig:794`, `2902-2912`). The barrier itself cannot fail.
- Weak collections run to a fixpoint. Weak caches are cleared before storage is reused.
- A major collection follows at least every 8 minors, or up to 24 under some conditions (`heap.zig:2858-2872`).

### 2.3 Native boundary

- `HostFunction` is `fn(*Engine, V, []const V) Error!V` (`vm.zig:20`). It has no per-function user pointer. An engine has one `host_data`, which `Shell` takes.
- Native calls raise `gc_block` (`execution.zig:1659`), so local values are safe while nothing can be collected. Some paths into JS do not raise it (F1).
- `callRooted` (`vm.zig:1169`) lifts the block for direct same-realm callbacks from a plain call site (`forEach`, `map`, `reduce`, `apply`).
- `retain`/`release` (`vm.zig:1452-1461`) append to and linearly search one list.

### 2.4 JIT

- The register file in memory is the canonical root set. `Frame.scratch` is explicitly not a root (`vm.zig:520`).
- Optimized code may keep values only in machine registers. Helpers called from it return a "retry" value when a collection is due, and frames are rebuilt before any safepoint **[Read]**.
- Machine code is mapped RW, copied, then sealed RX (`publish`, `jit.zig:1224`). It is never writable and executable together.
- Superseded code is freed on a later entry when no activation remains (`execution.zig:571`).

### 2.5 Documentation against implementation

The GC and embedding sections of `docs/engine.md` match the code where checked, including the native collection block and the 24-minor bound. These consequences are not documented: what F3 costs, that an engine should not be used after `error.OutOfMemory` from a collection (F2), and that a job error discards the queue (F5).

---

## 3. Architecture diagrams

### Today

```mermaid
flowchart TB
  subgraph Engine["Engine (one thread)"]
    F[Frames and registers] -->|roots| H
    J[jobs list] -->|roots, rescanned in full| H
    R["retained list (retain/release)"] -->|roots| H
    T[Timers] -->|retain| R
    H[(GC heap)] -->|sweep| D["Object.deinit switch"]
    D --> B[Buffer bytes]
    D --> P[Payloads]
    A["vm.storage arena"] --> RM[Realms, modules, host names]
    X[JIT images] -.->|outside every limit| OS[(mmap)]
  end
  N[Host function] -->|"raises gc_block: no GC until it returns"| H
  N -->|raw slice, no pin| B
  W[Worker engine] <-->|serialized packets| Engine
  W <-->|atomic refcount| S[Shared Block]
```

### Proposed

```mermaid
flowchart TB
  subgraph Loop["Loop thread"]
    H[(GC heap)]
    PH["Persistent handles: slot + generation"] -->|roots| H
    RS["Root scopes in host calls"] -->|roots| H
    HO[Host object] -->|resource id| RT
    RT["Resource table: owner of every fd and socket"]
    OP["Operation table: in-flight work"] -->|holds| PH
    OP -->|holds| PIN["Pinned BackingStore"]
    OP -->|uses| RT
    CQ[Completion queue] --> OP
  end
  H -->|sweep: queue close, never run JS| RT
  K[Kernel or thread pool] -->|writes into| PIN
  K -->|"operation id only, never a V"| CQ
```

### Lifecycle of one operation

```mermaid
stateDiagram-v2
  [*] --> Submitted: pin buffer, root promise
  Submitted --> Completed: result arrives
  Submitted --> Cancelling: abort, close or shutdown
  Cancelling --> Completed: result or ECANCELED arrives
  Completed --> [*]: unpin, unroot, then settle promise
  note right of Cancelling
    Buffer stays pinned until
    the kernel has answered
  end note
```

---

## 4. Strengths

1. **Allocation never collects.** This removes the most common rooting bug in engines, where an innocent allocation invalidates a local value. Keep it.
2. **A non-moving heap.** Host code never has to re-read a value after a collection. It only has to keep it alive. That makes handles simpler and cheaper than V8's or SpiderMonkey's.
3. **Failure-aware order of operations.** `reserve` before `create`, then `publish` (`heap.zig:1826-1845`), so a failed allocation leaves no half-published object.
4. **An infallible write barrier** with an overflow fallback, and `verifyOld` checking it in debug builds (`heap.zig:2952`).
5. **Explicit accounting.** Budgets assert on underflow and are split by purpose.
6. **No GC heap shared between threads.** Workers exchange serialized packets that hold ordinals, not pointers. Bun reported a race between a mutator and JSC's concurrent marker; that class cannot occur here.
7. **Containment assumes the engine has bugs.** `SECURITY.md` states that Zig does not prevent use after free, and the sandbox is designed around that.
8. **Careful error cleanup.** Failing each of 2,298 allocations in a broad script, once singly and once permanently, gave no leak and no double free. The only crash was F2 **[Ran]**.
9. **Memory returns to the system** after idle periods and explicit collections (`pool.zig`).

---

## 5. Limitations and maintainability concerns

### 5.1 Defects

**F1. Values held in native locals across a call into JS [Ran].**
Safety depends on either `gc_block` being raised or the value being reachable some other way. Three sites have neither:

| Site | What goes wrong | Result |
| --- | --- | --- |
| `runExecutor` (`promises.zig:270-277`), run from a thenable job | `reject_fn` is rooted only through the callee's arguments. A strict-mode **tail call** replaces that frame. If the new callee collects and then throws, a freed function is called | Fast: segfault. Safe: panic. Script only, with or without the JIT |
| `runScript` (`vm.zig:1440-1447`) | The result is rooted only by `vm.last_result` while jobs drain. A nested `run` or `load` overwrites it | Returns an unrelated object in both builds |
| `proxy.get` (`proxy.zig:84-85`), when an embedder calls `vm.get` directly | The trap's result is a local while a second trap runs | Returns an unrelated object |

```js
'use strict';
function boom() {
  let k; for (let i = 0; i < 400000; i++) k = {a: i, b: [i]};   // enough to collect
  globalThis.z = []; for (let i = 0; i < 5000; i++) z.push((() => {}).bind(null), {t: i});
  throw new Error('expected');
}
Promise.resolve({then(r, j) { return boom(); }}).then(null, e => print(e.message));
```

Each fix is a few lines. The pattern matters more than the three sites: **nothing in the code shows that a function relies on its caller having blocked GC.** 1,470 stress runs missed all three, because no test combines these features. Other public entry points (`set`, `string`, `number`, `construct`) also lack a block and were not tested.

**F2. A failed mark phase corrupts the heap [Ran].**
`markValue` can fail when the gray stack grows (`heap.zig:2582-2586`). Mark bits are cleared only in `reclaim` (`heap.zig:3183`), which the error skips. The next cycle sees those objects as already visited and never traces their children, so it frees children that are still reachable. A failed major has also already emptied the remembered set (`heap.zig:2898`); the minor path has an `errdefer` for this and the major path does not **[Read]**.

*Limits:* it needs a real allocation failure during marking. The gray stack uses the raw allocator, so `--max-heap-bytes` does not cause it. It also needs continued use of the engine. My first two reproducers, with smaller or differently shaped heaps, did not trigger it. The sandbox runner exits on out of memory, so it is not exposed. A server that catches the error and carries on is.

**F3. GC is disabled across much ordinary JS [Ran].**
Every opcode outside the short list handled earlier in `execute` runs with `gc_block` raised (`execution.zig:2751`), as do native, bound and proxy calls (`execution.zig:1659`, `1707`, `1716`). The block is dynamic: all JS nested below inherits it.

| Same loop, 3M iterations | Peak RSS | Collections |
| --- | --- | --- |
| Plain call, `forEach`, `.then`, after `await`, `setTimeout`, `for…of` loop body | 7–8 MB | 1,302 minor, 163 major |
| Constructor, `new Promise(executor)`, getter, `valueOf`, proxy trap, `sort`, `Map.forEach`, `replace` callback, JSON reviver, `fn.call`, `Reflect.apply`, bound function, indirect `eval`, body of a dynamic `import()` | about 650 to 664 MB | 0 |
| `for…of` over a generator that does the work | 664 MB | 1, after the loop |

This matters more in a runtime than in benchmarks. The bundle wrapper `(function(){…}).call(this)` is enough to disable collection for a whole program's startup. `new Server()`, a promise executor, or any host callback such as a request handler invoked from native code would hold all garbage until it returned.

**F4. The microtask queue grows without bound inside a drain [Ran].**
`drainImpl` overwrites finished entries but clears the list only on exit (`promises.zig:568`), and each collection marks all of `vm.jobs.items` (`vm.zig:1636`). Cost is about 40 bytes per job, and total time is quadratic.

**F5. An error exit clears unrelated jobs [Ran].**
The same `defer` runs on error. `report_microtask_error` is only installed by the shell in `--d8` mode (`shell.zig:70`). In other configurations a throwing `queueMicrotask` callback returns at `promises.zig:585`, and every queued reaction is lost. Their promises stay pending forever. The same path applies to `MemoryLimit` and `Terminated` **[Read]**.

### 5.2 Missing building blocks

**F6. No native resource type [Read].** The `Data` union has no variant that a host can define with its own destructor, trace function or size. `api_object` (`heap.zig:342`) is a diagnostic tag. Today, each new native type means editing the central union, `deinit` and `trace`.

**F7. `retain`/`release` cannot detect misuse [Read, cost Ran].** There is no handle, so a double release silently drops someone else's root for the same value, and releasing something never retained does nothing. Nothing reports what is still held at shutdown. Release is a linear search: 80,000 timers took 380 ms against 27 ms for 20,000.

**F8. Buffers cannot be pinned [Read].** `Buffer` (`heap.zig:251`) has no pin or reference count unless it is shared. `detachWithKey` frees the bytes at once (`buffers.zig:178`), and `resize` may move them. If the kernel or a pool thread held that pointer, this would be a use after free. No current code does so. Any async read or write would.

**F9. No event loop for I/O [Read].** `runEvents` (`shell.zig:626`) sleeps until the next timer and polls every 1 ms while workers are pending. There is no poller, operation record, cancellation or ordered shutdown.

### 5.3 Growth over long runs

| | Finding | Evidence |
| --- | --- | --- |
| F10 | **Major collection frequency does not scale with the heap.** The 8 to 24 minor cap applies at any size. | Same garbage, live heap of 2M objects: 60 majors, 2.1 s, longest 44 ms. At 5M: 71 majors, 5.9 s, longest 105 ms **[Ran]** |
| F11 | **Large Maps are rescanned at every minor.** Collections are not `trackable` (`heap.zig:1032`). | 1M entries: 1.28 s of 1.30 s minor time is root scanning, longest 9 ms **[Ran]** |
| F12 | **The shape table fills permanently** at 65,536 transitions (`shapes.zig:18`, `375`). | After 33,000 distinct JSON key sets, creating objects of new classes is about 6.7 times slower for the life of the engine. Another loop was 52 times slower. **A client can cause this with request bodies** **[Ran]** |
| F13 | **Machine code is outside every limit**, at one mapping of at least a page per image. | 10,000 small live functions: 117 MB of code mappings, 178 MB RSS against 40 MB with the JIT off **[Ran]** |
| F14 | **Finished workers and disposed realms are kept** until shutdown. | About 0.5 MB each. 500 finished workers: 258 MB RSS and 8.4 GB of address space **[Ran]** |

Smaller growth of the same kind **[Ran]**: unique module URLs (about 9 KB each), failed imports that are retried, `Symbol.for` with generated keys (192 MB per million) and `hostFunction` names (19 MB per million).

F14 is documented for realms. F12 to F14 are harmless in a command line tool and serious in a server that runs for weeks.

### 5.4 Maintainability

**F15. The rules are sound but the compiler does not know them.**
- `trace` and `deinit` both end in `else => {}` (`heap.zig:2754`, `1599`). Add a payload that holds a `V`, forget `trace`, and it compiles into a use after free. Zig can make this a compile error for free by listing every case.
- 22 places raise `gc_block` by hand. Nothing marks a helper as "must not collect".
- Whether a `V` in a local variable is safe depends on the dynamic call path, not on anything visible in the function.
- Optimized images keep some `*Code` pointers alive only through call-site feedback plus a same-program rule (`jit_inline.zig:758`). It holds today and is easy to break.

This matters for AI-assisted work in particular. An agent reads the local function and gets feedback from the compiler and tests. A rule that lives in `AGENTS.md` gives neither. Every rule moved into a type or an assertion is one that contributors, human or not, cannot forget.

---

## 6. Comparison with other engines and runtimes

| System | How native code keeps values alive | Native resources | Relevant lesson |
| --- | --- | --- | --- |
| **V8** | [Handle scopes and persistent handles](https://v8.dev/docs/embed) | [cppgc](https://raw.githubusercontent.com/v8/v8/main/include/cppgc/README.md), [refcounted `BackingStore` with deleter](https://raw.githubusercontent.com/v8/v8/main/include/v8-array-buffer.h) | Copy the backing store model. Weak callbacks [carry no guarantee](https://raw.githubusercontent.com/v8/v8/main/include/v8-persistent-handle.h) of when they run. |
| **JavaScriptCore** | Conservative stack scan, `Strong<>` | Destructible cells, [extra memory reports](https://raw.githubusercontent.com/WebKit/WebKit/main/Source/JavaScriptCore/heap/Heap.h) | Convenient for native code. Values stored off the stack still need care. |
| **SpiderMonkey** | [`Rooted`/`Handle` types](https://raw.githubusercontent.com/mozilla-firefox/firefox/main/js/public/RootingAPI.h) | Class finalizers | C++ types were not enough. It adds a [static hazard analysis in CI](https://firefox-source-docs.mozilla.org/js/HazardAnalysis/index.html). |
| **QuickJS** | [Manual reference counts](https://bellard.org/quickjs/quickjs.html) | Class with `finalizer` and `gc_mark` | The small class table is the right size of API. It asserts at shutdown that nothing leaked. |
| **Node** | [`BaseObject`, strong while a request is active](https://raw.githubusercontent.com/nodejs/node/main/src/README.md) | libuv handles | [Request memory must stay valid until the callback](https://raw.githubusercontent.com/libuv/libuv/v1.x/docs/src/request.rst), even after cancel. |
| **Deno** | rusty_v8 scopes | [Resource table of ids](https://raw.githubusercontent.com/denoland/deno/main/libs/core/io/resource_table.rs) | Closing a resource cancels its operations. Its buffer slice type is [documented as likely violating Rust's rules](https://raw.githubusercontent.com/denoland/deno/main/libs/serde_v8/magic/v8slice.rs). |
| **Bun** | JSC, plus its own [`JSRef`](https://raw.githubusercontent.com/oven-sh/bun/bun-v1.3.5/src/bun.js/bindings/JSRef.zig) | Previously manual in Zig | See below. |
| **TigerBeetle** | No GC | [No allocation after startup](https://raw.githubusercontent.com/tigerbeetle/tigerbeetle/main/docs/TIGER_STYLE.md), [simulation testing](https://raw.githubusercontent.com/tigerbeetle/tigerbeetle/main/docs/internals/vopr.md) | Zig can be made very reliable, by constraining the design and testing it hard. |
| **Ghostty** | No GC | Pools | A [leak reached 37 GB](https://mitchellh.com/writing/ghostty-memory-leak-fix) despite leak-checking allocators and Valgrind. Tests missed the triggering path. |

### What Bun's experience says, and does not say

From [Bun's article](https://bun.com/blog/bun-in-rust): the authors blame Zig's lack of destructors, with cleanup written at every call site, and the mix of GC values with manually managed memory. The listed bugs are mainly in **native API bindings**, such as zlib, HTTP/2, sockets and file watching. They considered smart pointers in Zig and judged them "worse ergonomics than Rust, with none of the guarantees".

**Applies directly.** You are about to write the same kind of code. Per-call-site cleanup will not scale, and leaks on error paths will be the commonest bug.

**Applies less.** Bun embeds a C++ engine with a concurrent marker and conservative scanning that it does not control. You own both sides. You can add a destructor hook to the heap, forbid cross-thread access to values, and have the engine report leaks. After the port about 4% of Bun's Rust lines were still in `unsafe` blocks.

**Does not follow.** The article compares a port to its predecessor. The port was also a full review of the code, so its 128 fixed bugs cannot all be credited to the language.

### Which techniques fit Bubali

| Technique | Verdict |
| --- | --- |
| Generation-checked persistent handles | **Adopt.** Cheap, and catches double release. |
| Resource table and typed ids | **Adopt** for file descriptors, sockets and operations. Not for ordinary objects. |
| Refcounted, pinnable backing stores | **Adopt.** No sound async I/O without it. |
| Scoped roots | **Adopt at the host API** and where native code calls back into JS. Not on every internal value. |
| Structured lifetimes for operations | **Adopt.** Every operation belongs to a resource or a scope that can cancel it. |
| Arenas | **Keep** for programs and scratch. Never for anything a server creates repeatedly. |
| Conservative stack scanning | **Do not adopt first.** The non-moving heap makes it possible, but values in `vm.temp()` slices and native lists would still need precise roots. |
| Refcounted JS values | **Reject.** Cost on every copy, plus a cycle collector. |
| Moving nursery | **Reject.** It would give up strength 2 and force re-reads across all native and JIT code. |
| A second GC for native objects, like cppgc | **Reject.** One heap and a trace hook are enough. |

---

## 7. Async runtime readiness

| Area | State | Gap |
| --- | --- | --- |
| Promises and suspension | Good. Suspended frames are traced; 400,000 abandoned awaits peaked at 9.5 MB **[Ran]** | F4, F5 |
| Event loop | Timers, workers and `Atomics` waits only | No poller, 1 ms polling, F9 |
| Pending callbacks | Rooted through `retain` | F7. Nothing to inspect when one leaks |
| Native resources | None | F6 |
| Buffers in flight | Not supported | F8. `transfer` copies then detaches (`buffers.zig:303-314`) |
| Cancellation | Whole-engine interrupt only | Per operation cancel |
| Shutdown | `Shell.deinit` terminates and joins workers | No ordered drain, no leak report |
| Threads | Strong isolation | A rule for handing completions back to the loop thread |
| Long uptime | Pages are returned when idle | F10 to F14 |

**Verdict: not ready for networking, but close to being ready for the work that comes before it.** Nothing found here requires replacing the heap, the value representation or the JIT.

---

## 8. Recommended ownership model

Seven rules. Each has an owner, and each can be checked by a type, an assertion or a test.

1. **Every byte has one owner:** the GC heap, a program, an operation, a resource, or the engine. Anything created repeatedly must not be owned by the engine arena.
2. **A `V` never leaves the loop thread.** Other threads see operation ids and pinned bytes only.
3. **Native code holds a `V` past its return only through a `Persistent`.**
4. **Native code holds a byte pointer past its return only through a pinned `BackingStore`.**
5. **An operating system resource lives in the resource table.** JS objects hold its id. `close()` is the normal way to end it, and the finalizer is a safety net.
6. **An operation owns everything it touches** until its completion is processed, including after cancellation.
7. **Finalizers never run JS, never block and never fail.** They queue a close.

Rule 5 needs care. Finalizers run when memory pressure demands it, and file descriptors do not create memory pressure. Relying on GC to close sockets will exhaust descriptors first.

---

## 9. Proposed native resource architecture

Illustrative Zig. The names are suggestions.

```zig
/// One static descriptor per native class.
pub const HostClass = struct {
    name: []const u8,
    /// Runs during sweep. Cannot fail, allocate or call JS.
    finalize: *const fn (*FinalizeContext, *anyopaque) void,
    /// Null means "holds no JS values". The choice is explicit.
    trace: ?*const fn (*Tracer, *anyopaque) TraceError!void,
    externalBytes: ?*const fn (*const anyopaque) usize = null,
};

/// A distinct type for each resource, so a TcpId is not a FileId.
pub fn Id(comptime T: type) type {
    return packed struct(u64) { slot: u32, generation: u32, const Resource = T; };
}
```

**Resource table.** Slots hold the pointer, class, generation, state (`open`, `closing`, `closed`) and a list of active operations. A stale id gives a clean "already closed" error. A slot whose generation would wrap is retired.

**Persistent handles.** The same slot design holds a `V`. In checked builds each slot also records its creation site. `Engine.deinit` lists the live ones, which turns a leak into a file and line. Weak handles share the table and are cleared before sweep.

**Operation record.** It holds the operation id, resource id, persistent promise, pinned stores, async context and cancel state. One function, `complete`, releases all of it. Because release happens in a single place, forgetting it on one error path stops being possible. This is your substitute for destructors.

**BackingStore.** Split `Buffer.bytes` into a refcounted record: pointer, length, deleter and pin count.

- While pinned, `detach` and `transfer` move the *store* away from the old buffer at once, as JS requires. The bytes are freed when the last pin ends.
- `resize` cannot move a pinned store. Reserve address space up to `maximum` so growth never moves it, and delay returning pages on shrink.
- `transfer` becomes a pointer move, which also removes a copy.
- JIT code continues to read the pointer from the `Buffer`. The current detach guards remain valid.

**Shutdown order.** Stop accepting work, cancel all operations, process completions until none remain or a deadline passes, close resources, terminate and join workers, free the heap, then report leftovers. If the deadline passes with the kernel still holding a buffer, leak that buffer deliberately. Freeing it is the unsafe option.

---

## 10. Proposed GC and native binding integration

**Let GC run under native frames (F3), in stages:**

1. **Opcodes whose inputs are already in frame registers.** Construct, getters, iterator steps and `super()` mostly qualify. The nested call can use the mechanism of `callRooted`. This should fix the constructor, executor, getter and generator cases.
2. **Native calls at a proven call site.** Extend `canRootCall` to `fn.call`, bound functions, `Map.forEach` and `sort`.
3. **Host callbacks.** A root scope makes collection the default:

```zig
var scope = vm.openScope();
defer scope.close();
const list = try scope.root(try vm.array(&.{}));
_ = try vm.call(callback, V.undef, &.{list.value()}); // GC may run here
```

Because the heap does not move, `root` just writes to a side stack. Everything not yet converted keeps `gc_block`, so this can proceed one site at a time with no flag day.

**Mind the order.** `gc_block` currently hides unrooted locals. Every place that lifts it can expose another F1. Before lifting one, audit the native frames above it, and add a checked-build assertion: a native helper that calls JS must either hold a `noGc` guard or have an open root scope.

**Make the block visible.** Replace the manual counter with `const guard = vm.noGc(@src()); defer guard.end();`. In checked builds, warn when a guard spans more than, say, 16 MB of allocation. That would have found F3.

**Make tracing exhaustive.** List every case in `trace` and `deinit`. For native structs, add a `comptime` check that walks the fields and rejects a `V` that the class does not declare.

**Make collection failure safe (F2).** Either reserve the gray stack before marking, or on error clear all marks, restore the remembered set and force a major next. The second is simpler. If a collection cannot complete at all, mark the engine unusable rather than returning an ordinary error.

---

## 11. Recommended testing and validation

**What exists is above average:** 1,139 tests, four-mode differential checks, a sandbox fuzzer and native CI on two architectures.

**What is missing**

| Gap | Detail |
| --- | --- |
| Re-entry combinations are not generated | Stress runs only find a bad root if a test reaches it. F1 needed a thenable, a tail call and a throw together. |
| GC stress is not in the CI differential | `tests.yml` runs it with default collection only. My 1,470 runs took **6 seconds** on 32 cores. |
| Stress disables the code it should test | `gc_interval != 0` turns off at least five fast paths, including `execution.zig:2596`, `jit_dense_sum.zig:166`, `jit_string_loop.zig:155` and `jit_string_map.zig:223`. Several are new in the uncommitted changes. |
| Allocation failure tests are targeted | About a dozen uses of `FailingAllocator`. I found none that continues using the engine after a failed mark, which is why F2 survived. |
| No leak or soak job | F4, F12, F13 and F14 all show up as growth, not as failures. |
| No address or thread sanitizer job | Zig 0.17.1 has a thread sanitizer and Valgrind support but no address sanitizer **[Read]**. |

**Recommended gates**

1. **Every commit:** the differential at `--gc-interval` 1 and 7, and once in debug with `verifyOld`.
2. **Every commit:** an allocation-failure sweep. For each of a few scripts, fail allocation *k*, restore memory, **keep using the engine**, collect twice and verify the heap.
3. **Every commit:** shutdown asserts zero persistents, operations, resources, pins and budget bytes.
4. **Stress mode split in two:** one flag forces collections, and a separate one disables fast paths.
5. **Nightly:** soak tests that fail on slope. Run N and 2N iterations and compare RSS, heap, code bytes, shapes and handles.
6. **Nightly:** the fuzzer with random collection points, plus thread sanitizer on worker and shared-memory tests.
7. **Nightly:** generated scripts that combine each native re-entry point (thenable, proxy trap, getter, conversion, iterator, comparator) with tail calls, throws, nested evaluation and a collection. Compare with collection off.
8. **With the first I/O code:** a simulated completion source that reorders, delays, cancels and fails operations from a seed. This is the TigerBeetle idea at small scale, and the best available test for lifetime bugs in async code.

For checked builds, quarantine freed cells and fill them with a pattern instead of reusing them at once. It recovers much of what an address sanitizer would give for heap objects.

---

## 12. Performance and memory overhead

| Change | Hot path cost | Memory |
| --- | --- | --- |
| Persistent handles | None. Release becomes O(1) | About 16 bytes per handle |
| Root scopes | One store per rooted value, in native calls only | One small stack |
| BackingStore | None for JIT reads if the pointer stays in `Buffer` | About 32–48 bytes per buffer. Keep small buffers inline |
| Operation table | One slot per I/O, small next to a system call | Bounded by a concurrency limit |
| GC under constructors | One due check, as for calls today | **Large saving** (664 MB to about 8 MB in the test) |
| Proportional major trigger | Fewer majors | **Higher peak.** Needs a cap |
| Collection barrier for Maps | One flag test per write | None |

The estimates in this table are **[Assumed]**. Measure them with the project's comparison tools before accepting them.

**For long-running, high-throughput, low-memory servers:**

- **Size majors by growth.** V8 varies its [growing factor](https://raw.githubusercontent.com/v8/v8/main/src/heap/heap-controller.cc) with heap size. Something like 1.5 to 2 times the live size after the last major, with a lower factor near a budget, fits here.
- **Do not give each idle connection a buffer.** Take one from a pool when data is ready. At 100,000 connections, 16 KB each is 1.6 GB.
- **Apply backpressure in bytes**, for each connection and in total.
- **Count external bytes** (buffers, code, native objects) as GC pressure, through a public API.
- **Prefer several small isolated engines to one large heap** when tail latency matters. Pause time follows live size: 11 ms at 500,000 objects, 105 ms at 5M **[Ran]**.
- Incremental marking is the next step after that. It needs a new barrier in both JIT backends, so defer it until a real workload demands it.

---

## 13. Prioritized roadmap

Complexity is relative: **S** local change, **M** one subsystem, **L** several subsystems.

### P0: before any runtime expansion

**P0-1. Root the three F1 sites and audit the rest** (F1). **Now. S for the fixes, M for the audit.**
*Why:* script-triggered use after free. *Benefit:* removes a known memory corruption, and maps the sites P0-5 will expose. Cover every `vm.call` in native code and every public entry point. Add the reproducers as tests. *Performance:* negligible. *Compatibility:* local changes.

**P0-2. Make a failed collection safe** (F2). **Now. S.**
*Why:* silent corruption of reachable data. *Benefit:* out of memory becomes recoverable, or at least a clean stop. *Performance:* none on success. *Compatibility:* internal to `heap.zig` and `markAndSweep`.

**P0-3. Fix the microtask queue** (F4, F5). **Now. S.**
*Why:* quadratic time, and lost promises after one error. *Benefit:* constant memory per drain, and jobs survive an error. Use a ring buffer, or compact the consumed prefix at safepoints. On error keep the unrun tail. *Performance:* neutral for short drains, large gain for long ones. *Compatibility:* snapshots and async stack recovery read `jobs` and `active_job`, so check both.

**P0-4. Validation gates 1 to 4** (F15). **Now. S to M.**
*Why:* everything below changes lifetimes. *Benefit:* you find out on the commit that broke it. Also make `trace` and `deinit` exhaustive. *Performance:* CI only. *Compatibility:* full.

**P0-5. Allow GC during nested JS** (F3). **Now, stage 1 first. L overall, M for stage 1.**
*Why:* unbounded memory in ordinary code, and false `MemoryLimit` errors. *Benefit:* memory follows live data. *Performance:* a due check per nested call. Watch constructor benchmarks. *Compatibility:* incremental, but both JIT backends call these paths. Do it after P0-4.

**P0-6. Persistent handles** (F7). **Now. S to M.**
*Why:* every pending callback depends on this. *Benefit:* O(1) release, misuse detected, leaks named. *Performance:* better. *Compatibility:* keep `retain`/`release` as a wrapper for now.

**P0-7. Host classes and the resource table** (F6). **Before the first native API. M.**
*Why:* without it each API invents its own cleanup. *Benefit:* one tested cleanup path. Include a user pointer for each host function. *Performance:* none for other objects. *Compatibility:* one new `Data` variant. Snapshots must reject or serialize it.

**P0-8. Pinned backing stores** (F8). **Before async I/O. M to L.**
*Why:* async reads into JS buffers are otherwise a use after free. *Benefit:* zero-copy I/O and transfer. *Performance:* one extra allocation per large buffer. *Compatibility:* touches typed array guards, Wasm memory, clone and `resize`.

**P0-9. Operation table, completion queue and shutdown** (F9). **With the first I/O feature. L.**
*Why:* it defines cancellation and teardown for every later API. *Benefit:* uniform behavior and a testable simulator. *Performance:* removes 1 ms polling. *Compatibility:* replaces the wait at the end of `runEvents`.

Design P0-9 for completions even if the first backend is `epoll`. A readiness backend can satisfy a completion contract, but not the reverse. Do not depend on `std.Io.Uring` yet: the [0.16 notes](https://ziglang.org/download/0.16.0/release-notes.html) describe it as a proof of concept without networking.

### P1: important architectural improvements

| Item | Why and benefit | Complexity | Performance | Compatibility | When |
| --- | --- | --- | --- | --- | --- |
| **P1-1** Size majors by heap growth (F10) | Major cost stops dominating large heaps | S | Large gain, higher peak | Policy only | Soon after P0 |
| **P1-2** Shape table that recovers (F12) | Removes a client-triggered slowdown. Send one-off JSON keys to dictionaries, or reclaim unused shapes at majors | S for the first, L for the second | Neutral | JIT embeds shape ids, so reclaiming must invalidate images | **Before serving untrusted JSON** |
| **P1-3** Account for code and evict it (F13) | Bounds memory. Pack small images into shared regions | M | Small recompile cost | Keep RX rules and deferred retirement | Before long-running servers |
| **P1-4** Write barrier for Map and Set (F11) | Minor time stops following Map size | M | One test per write | Inline collection paths in both backends | Next |
| **P1-5** Public external memory accounting | Native memory creates GC pressure | S | Negligible | Extends `resized` | With P0-7 |
| **P1-6** Reclaim workers and realms (F14), index timers by id | Removes per-instance leaks | S for workers and timers, L for realms | Gain | Realms sit in the engine arena | Workers now, realms later |
| **P1-7** `noGc` guards with a source location | Finds the next F3 | S | Checked builds only | Mechanical, 22 sites | With P0-5 |
| **P1-8** Soak and simulation jobs | Catches growth | M | CI only | Full | With P0-9 |

### P2: medium term

| Item | Why and benefit | Complexity | Performance | Compatibility | When |
| --- | --- | --- | --- | --- | --- |
| **P2-1** Incremental marking | Shorter pauses on large heaps | L | Some throughput loss | New barrier in both backends | When a workload shows the need |
| **P2-2** Explicit dependency list per JIT image | Replaces an implicit keep-alive rule | M | Negligible | JIT only | Before broader inlining |
| **P2-3** Public native API with thread-safe callbacks | Third-party modules, and a route to Node-API | L | Boundary cost | Builds on P0-6 to P0-9 | After internal use proves the model |
| **P2-4** Recycle object revisions | The `u32` counter never resets (`heap.zig:1861`). Exhaustion is safe but permanently slower | M | None | Cache invalidation | When telemetry shows it |
| **P2-5** Quarantine and poisoning in checked builds | Earlier detection of use after free | S | Checked builds only | Full | Any time |

### P3: optional

| Item | Why and benefit | Complexity | Performance | Compatibility | When |
| --- | --- | --- | --- | --- | --- |
| **P3-1** Parallel or background sweep | Shorter majors | L | Gain on many cores | Finalizers must be thread-safe | Later, if ever |
| **P3-2** `io_uring` backend | Fewer system calls | M | Gain under load | Same contract as P0-9 | After `epoll` works |
| **P3-3** Static rooting check, like SpiderMonkey's | Finds hazards without running them | L | None | External tool | Only if stress tests miss real bugs |
| **P3-4** Moving nursery, concurrent marking | Throughput | Very large | Uncertain | Breaks core assumptions | **Not recommended** |

---

## 14. Final recommendation: Zig versus Rust

**Stay with Zig. Build the ownership layer before the APIs. Agree now on what would change your mind.**

### Would Rust have prevented what was found?

| Finding | Rust? | Reason |
| --- | --- | --- |
| F1 unrooted locals | **Possibly** | Rust can tie a value to a scope with a lifetime, as rusty_v8 does, and reject this code. Zig cannot. It requires that design throughout the engine, and other Rust engines did not achieve it safely |
| F2 failed mark | No | A state error inside the collector, which would be `unsafe` code |
| F3 blocked GC | No | A policy choice |
| F4, F5 microtasks | No | Logic |
| F6 resource cleanup | **Yes, largely** | `Drop` runs on every path |
| F7 handles | **Yes, largely** | Owned handle types prevent double release |
| F8 buffers in flight | **Partly** | Ownership helps. The kernel and JS aliasing still need `unsafe` |
| F9 event loop | No | Missing feature |
| F10 to F14 growth | No | Policy and retention |
| F15 exhaustive switches | Equal | Zig checks this once the `else` is removed |

Rust also does not prove GC rooting by itself. Boa's [`Trace`](https://raw.githubusercontent.com/boa-dev/boa/main/core/gc/src/trace.rs) is an unsafe trait. Nova [requires manual bind and unbind discipline](https://trynova.dev/blog/guide-to-nova-gc). Servo relied on a [custom lint](https://blog.mozilla.org/research/2014/08/26/javascript-servos-only-garbage-collector/).

**The strongest argument against my recommendation:** this table is biased toward Zig. It covers the engine you have, where Rust helps least. The three native API rows (F6 to F8) are exactly the code you are about to write in volume. Bun's experience is direct evidence that this code goes wrong in Zig at scale.

### Why not a hybrid now

A Rust runtime layer over a Zig engine would add a C boundary at the busiest interface, a second toolchain, and hand-written `unsafe` wrappers for `V`, handles and buffers. The guarantees would stop where the hardest lifetimes begin. It would also end the offline, dependency-free build. A Rust *leaf library* with a plain bytes-in, bytes-out interface, such as TLS, is a reasonable exception. Judge it like any other dependency.

### When to reconsider

Decide after the first three substantial native APIs, for example TCP, files and HTTP:

1. More than about a third of defects in the native API layer are lifetime errors **that got past** the P0 types and gates.
2. The central types are routinely bypassed, because they are too awkward to use.
3. Soak tests keep finding leaks in new code after two rounds of fixes.

If two of these hold, consider Rust for the **runtime layer only**. Porting the collector and JIT would cost most and gain least. The thresholds are **[Assumed]**. Choose your own, but choose them before you start.

### The ten strategic questions

1. **Sustainable as the project grows?** The heap core, yes. The native-code conventions, no, until section 8 is enforced by types.
2. **Suitable foundation for a production async runtime?** Yes, after P0. Nothing found needs a redesign.
3. **What first, before networking and native APIs?** P0-1 to P0-8, in that order. P0-9 arrives with the first I/O feature.
4. **Which Bun experience applies?** Cleanup at call sites does not scale, native bindings are where bugs gather, and fuzzing only after merge is too late. The pain of a foreign concurrent GC does not apply.
5. **Does owning the engine and GC give real advantages?** Yes: destructor hooks, exact accounting, leak reports by source line, collection only at chosen points, and no cross-thread marking. Today these are mostly potential, because the hooks do not exist.
6. **Strong guarantees entirely in Zig?** Strong *detection*, yes. Compile-time *proof* of memory safety, no. Zig can enforce exhaustive tracing, typed ids and distinct handle types. It cannot stop someone keeping a stale pointer, and F1 is an example.
7. **Would a Zig and Rust hybrid be justified?** Not now.
8. **Is there a compelling architectural reason to migrate?** No. There is a plausible *process* reason, which is what the conditions above test.
9. **How to design for long-running, high-throughput, low-memory use?** Section 12. In one line: size GC by growth, account for everything, pool buffers, bound every queue, and make growth fail a test.
10. **Which decisions today avoid expensive changes later?** Values never leave the loop thread. Completion-based operations. Pinned stores behind `Buffer`. Typed ids in every public API. A native API that never exposes a raw `V` for storage. Realms and workers that can be reclaimed. All are cheap before there are API users and expensive after.

---

## Appendix: method and limits

**Ran** (Linux x86-64, 32 cores, Zig 0.17.1):

- `zig build test -Doptimize=safe`: 1,139 of 1,139 passed.
- 245 `tests/*.js` × 3 modes (`off`, `baseline`, `optimized`) × `--gc-interval` 1 and 7, safe build: 1,470 of 1,470 matched. The same files at interval 5 in a debug build with `verifyOld`: 735 of 735.
- Zig embedders for F1, F2 and F5, and JS scripts for F1 and the growth figures.
- Two automated reviewers examined the JIT and native code separately. F1, F2 and the main growth figures were then re-run by hand. The proxy trap, JSON reviver, `replace`, `eval` and `import()` rows of F3, the 52 times figure, the smaller growth items and the 2,298-point failure sweep come from their runs. Most measurements are single runs, so read them for scale, not for precision.

**F2 reproducer** (shortened):

```zig
var fail = std.testing.FailingAllocator.init(std.heap.smp_allocator, .{});
var vm = try bubali.Engine.init(fail.allocator(), .{ .jit = .off });
_ = try vm.eval("globalThis.a=[]; for(let i=0;i<60000;i++) a.push({v:i}); 0", "a.js");
fail.fail_index = fail.alloc_index;          // fail the next allocation
fail.resize_fail_index = fail.resize_index;
vm.collect() catch {};                       // OutOfMemory
fail.fail_index = std.math.maxInt(usize);    // memory is back
fail.resize_fail_index = std.math.maxInt(usize);
try vm.collect();                            // succeeds, frees live objects
```

**F3 reproducer:** `function churn(){let x; for(let i=0;i<3e6;i++) x={a:i,b:[i,i+1]}; return x}`, then compare `churn()` with `class A{constructor(){churn()}} new A()` under `--gc-stats`.

**Not covered**

- ARM64 code was read at barrier sites only and never run.
- Most of the inliner, the vector and series loops, Wasm internals and the snapshot format were skimmed at best. "No missing barrier found" applies to the paths read and the tests run.
- No real server workload exists to measure, so readiness is judged from design and synthetic tests.
- The sandbox fuzzer was not run.
