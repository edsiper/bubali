# Security

Run untrusted scripts with `bubali-sandbox`, or with `bubali.sandbox.run` from Zig. Each script gets a process of its own, which the Linux kernel cuts off from files, the network and other processes before it receives the script.

The `bubali` command and an engine embedded in your program run a script inside the caller's process, with the caller's rights. Use them for scripts you trust.

## Ways to run a script

| | `bubali`, or an embedded engine | `Options.untrusted` in your process | `bubali-sandbox` |
| --- | --- | --- | --- |
| For | Trusted scripts | Trusted scripts that might run away | Untrusted scripts |
| Files, network, processes | The shell can read files | None offered to the script | Denied by the kernel |
| Time | No limit by default | Fuel | Wall clock, processor time, optional fuel |
| Memory | No limit by default | JavaScript heap | JavaScript heap and address space |
| An attacker who exploits an engine bug holds | Your process | Your process | An empty process |

## What the sandbox guarantees

On Linux, on x86-64 and ARM64, each of these has a test that tries to break it:

- The process cannot open files, create sockets, start programs, or signal or trace other processes. Any such attempt ends it. This holds for native code running in the process, not only for JavaScript.
- The script is not sent unless the system call filter, Landlock and the resource limits are all in place.
- The host kills the process at its timeout, whatever the script does. It does not depend on the engine's cooperation. Only a host function that is still running can delay `run` from returning.
- Address space, processor time, output and host calls stay within their limits.
- A crash inside the process becomes an outcome. The host rejects malformed messages, and keeps no process or descriptor behind, even if the task that called `run` is canceled.
- JavaScript has no clock, random numbers, `eval`, Wasm, workers or host functions unless the host grants them.

The [boundaries](#boundaries) say what lies outside these guarantees.

## Threat model

The attacker writes the script and chooses its input. They know the source of this engine and can run the script many times.

We want to protect:

- The host's files, network, environment, credentials and other processes.
- Data of other clients. Never run two clients in one process.
- The host's processor time and memory.

The sandbox assumes that the engine has exploitable bugs. It is written in Zig, which checks bounds and overflow in `safe` builds, but does not prevent use after free, and compiled JavaScript has only the checks that the compiler emits. Containment therefore depends on these parts:

- The Linux kernel, its seccomp filter and Landlock.
- The host side in `src/sandbox.zig`. It parses messages from a process that may be hostile.
- The functions that the host offers. A handler that opens any path it is given returns the file system to the attacker.

### Boundaries

- **The kernel.** It enforces the isolation, so a kernel bug reachable through the permitted calls is outside our control. The filter keeps those calls few and their arguments narrow. For tenants who are hostile to each other, run the sandbox in a virtual machine.
- **Side channels**, including Spectre and cache timing. The runner asks the processor to limit speculation, and denies clocks and shared memory to JavaScript by default. Native code in a compromised process can always read the time. That makes measurement harder and does not remove the channel. Keep secrets out of the process.
- **The meaning of a result.** Output comes from the script. A compromised process can report success. Check results like any other input. The command line escapes control codes on a terminal, and `sandbox.printable` does it for your own logs. For a web page, also escape HTML.
- **Host functions.** They run with your rights. The deadline in each request tells them when to stop, and nothing forces them to.
- **Many runs at once.** Limits are per run. `sandbox.Pool` bounds how many there are.
- **Everything outside the sandbox.** The `bubali` command, its d8 mode, snapshots and the test tools are for trusted input.

## The isolated runner

```sh
zig build sandbox
./zig-out/bin/bubali-sandbox script.js
./zig-out/bin/bubali-sandbox --level=strict --timeout-ms=500 --report script.js
```

The build always uses `safe` for the runner and its engine, whatever `-Doptimize` says. Other modes that remove checks do not compile.

The host starts one process per script with an empty environment and two pipes. Before asking for the source, the process:

1. Closes every other descriptor, disables core dumps and tracing, volunteers to go first if the machine runs out of memory, and arranges to die with the host's thread.
2. Reserves an 8 MiB stack and sets limits on address space, processor time, descriptors, file size, locked memory and, without workers, processes. With workers, step 3 adds a thread limit if the process got its own user namespace. Without one, a compromised process with workers can start threads without end. Use a cgroup with `pids.max` there, or grant no workers.
3. Moves to new user, network, IPC and host name namespaces if the system allows it, and drops all capabilities.
4. Turns off speculative features of the processor, where it can.
5. Applies a Landlock ruleset that allows nothing.
6. Applies a seccomp filter. It allows private memory, simple waiting, the system clocks, reading from one pipe and writing to the other, each with only the arguments that the runtime uses. Any other call ends the process.

If a required step fails, the script is never sent. `--report` shows which layers applied. Two are optional: namespaces, which many distributions deny to ordinary users, and speculation control, which depends on the processor. The filter denies the same operations with or without namespaces.

| Level | JIT | Fuel | Executable memory |
| --- | --- | --- | --- |
| `isolated` (default) | On | Off, optional | A page is writable first and executable later, never both |
| `strict` | `--jit=off` | 10,000,000 | Never |

An attacker who controls an `isolated` process can produce machine code in it, as the JIT does. The process still has no access to anything. Choose `strict` to remove that step. It is also slower.

Defaults: 5 seconds of wall clock and of processor time, 64 MiB of JavaScript heap, 256 MiB of address space beyond the program, 1 MiB of output, 1,000 host calls and no workers. The host enforces the wall clock and output limits with `SIGKILL`, so they hold even if the engine never checks anything. The process also gets a stack of 8 MiB, which does not count towards the 256 MiB.

### Capabilities

A script starts with `print` and `console`. The host can grant `eval`, a system or constant clock, `Math.random` with a seed drawn by the host, Wasm, and a number of workers. There is no permission for files or network. The host does that work and returns text:

```zig
fn lookup(_: ?*anyopaque, _: std.mem.Allocator, request: bubali.sandbox.Request) ![]const u8 {
    // Name and argument come from the script. Check them as you would a request.
    return if (std.mem.eql(u8, request.argument, "color")) "blue" else error.NotFound;
}

// Shared by all callers: at most 8 runs at once, and 100 callers waiting.
var pool = bubali.sandbox.Pool.init(8, 100);

var result = try pool.run(allocator, io, .{
    .exe = "/usr/lib/bubali/bubali-sandbox",
    .handler = .{ .names = &.{"lookup"}, .call = lookup },
}, "print(host.call('lookup', 'color'))");
defer result.deinit(allocator);
```

`Pool.run` returns `error.Overloaded` when 8 scripts run and 100 callers wait. `bubali.sandbox.run` takes the same arguments without a pool.

The script sees a failed handler as an exception without its cause. The wall clock runs while a handler works, but cannot interrupt it. The process is killed once the handler returns, and until then can use its processor time. A handler should stop by `request.deadline`. The process dies with the thread that called `run`, so keep that thread alive until it returns. The host must not ignore SIGCHLD, since the kernel would then discard the exit status that `run` waits for.

## Limits inside the engine

`Options.untrusted` denies all permissions, turns the JIT off and sets every limit. Use it as a starting point for engines that run in your process. It stops runaway scripts. It is not a security boundary, since the engine shares your memory.

- **Permissions.** `Options.permissions` covers `eval` and its equivalents, the clock, random numbers, time zone data, Wasm, shared memory and workers. Workers and snapshots cannot regain a denied one.
- **Fuel.** A call or loop iteration costs one unit. Native work costs one unit for roughly each 64 bytes or steps. This covers parsing and compiling, BigInt, searches, JSON, sorting, normalization, regular expressions, block copies and allocation. These operations also check `Options.interrupt`. The amounts are estimates of time. They can change between versions.
- **Memory.** `max_heap_bytes` covers live objects and the engine's temporary storage, such as syntax trees, compiler data and intermediate strings, apart from a fixed 256 KiB. Machine code, stacks and collector metadata are outside. Only the sandbox's address space limit covers those.
- **Workers.** A worker spends its parent's remaining fuel and memory, including messages in transit. `max_workers` counts all workers ever started, by any of them.

One native step between two checks can still be long. The largest we know of are a block copy or a sort of numbers of up to 128 MiB, and a full collection. Use the sandbox if you need a firm deadline.

## Verification

| Command | What it checks |
| --- | --- |
| `zig build test-sandbox` | Limits, permissions and outcomes. A second runner with the same isolation makes forbidden system calls directly, as a compromised process would. All programs in `tests/` run inside the sandbox, and 1,200 runs check that nothing accumulates in the host. |
| `zig build fuzz-sandbox -- --seconds=60` | Random calls of built-ins, mutated programs, and generated programs compared with and without the JIT. It fails on a crash, a forbidden call, a broken message or a different result. A finding prints its seed. |
| `zig build fuzz-coverage --fuzz=100K` | Scripts and message streams guided by the code they reach. |
| `zig build test` | Permissions, fuel, memory, shared limits and random message streams. |

The [CI workflow](.github/workflows/tests.yml) runs all but the coverage-guided search on native x86-64 and ARM64 machines. The sandbox tests need a real kernel: QEMU user-mode emulation has no Landlock, and the runner refuses to start scripts there.

The evidence is these tests and a [review by an AI model](docs/sandbox-roadmap.md#found-by-the-review-of-december-31-2026). An independent audit has not taken place. The [roadmap](docs/sandbox-roadmap.md) lists what we have done, what comes next and what an engine cannot close alone.

## Reporting a vulnerability

Report it privately through the repository's security advisory page, if it is enabled, or to the maintainer directly. Please do not open a public issue with a working exploit. Include the version, the platform, the options and the script.
