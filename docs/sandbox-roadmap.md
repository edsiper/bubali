# Roadmap for untrusted scripts

The goal: a host can hand `bubali-sandbox` any script, and the worst that happens is a failed run with a clear outcome. Untrusted scripts always belong in the sandbox. The `bubali` command and an embedded engine share the caller's process.

Items are in order of what they would block. A gap in containment comes before a gap in availability, and that comes before evidence and convenience. [Security](../SECURITY.md) describes the resulting design.

## Done before this roadmap

| Item | Checked by |
| --- | --- |
| One process per script, with seccomp, Landlock, no descriptors, no environment. The source is sent only after these are in place | `zig build test-sandbox` |
| Wall clock and output cut by the host; processor time and address space cut by the kernel | `zig build test-sandbox` |
| Permissions denied by default, finite limits, one allowance shared by workers | `zig build test` |
| Fuel, interrupts and memory accounting in native work and the compiler | `zig build test` |
| Safety-checked builds only | A compile error in other modes |

## Built for this roadmap

| Priority | Gap | Now | Checked by |
| --- | --- | --- | --- |
| 1. Containment | The filter allowed every form of the permitted system calls. Priority and requeue futexes, fixed and huge mappings, and clocks of other processes reached more kernel code than needed. | Each call accepts only the arguments that the runtime uses. | A direct attack for each rule |
| 1. Containment | A new user namespace, or a host running as root, left the process with capabilities. | All are dropped before the filter applies. | A check without the filter |
| 1. Containment | A process that already had the source could report that setup failed, which tells the host that nothing was sent. Random messages found this. | The host treats that as a broken message. | Unit test |
| 2. Containment | Processor mitigations depended on the system's defaults. | Indirect branch speculation is turned off for the process. The strict level also turns off speculative store bypass. `--report` says whether the system allowed it. | Reported per run |
| 3. Reliability | Deep recursion with little memory left ended in a crash, and the stack depended on the host's `ulimit`. The fuzzer found this. | The stack is reserved at a fixed 8 MiB before the limits apply. | Recursion tests under tight limits |
| 3. Reliability | Writing to a process that had just died could send the host SIGPIPE. | The host blocks and discards that signal around the write. | Unit test with the default signal action |
| 4. Availability | Nothing bounded many runs at once. | `sandbox.Pool` limits runs and callers, and fails with `Overloaded`. The kernel also picks a sandbox process first when the machine runs out of memory. | Pool test |
| 4. Availability | A host function did not know when its caller would be gone. | Each request carries its deadline. | API |
| 5. Output | The command line wrote a script's control codes to the terminal. | They are escaped on a terminal, and always in error text. `sandbox.printable` does the same for embedders. | Unit test |
| 6. Evidence | No search for unknown failures. | `zig build fuzz-sandbox` runs random calls of built-ins, mutated programs, and generated programs that must give the same result with and without the JIT. Part of the runs collect garbage constantly. | CI, on every change and nightly |
| 6. Evidence | A stricter filter could break ordinary scripts unnoticed. | All programs in `tests/` run inside the sandbox. | `zig build test-sandbox` |
| 6. Evidence | Messages from the process were tested by hand-picked cases. | 20,000 random message streams per test run. | `zig build test` |

## Next

1. **ARM64 isolation.** The code builds and the engine's tests pass under QEMU, which has no Landlock. The CI job for a native ARM64 runner is ready and has to pass before we list ARM64 isolation as tested.
2. **Independent review** of the runner, its filter and the message parser.
3. **Fuzzing with coverage feedback.** The current fuzzer generates inputs without knowing which code they reach.

These would improve the engine and are not needed for containment: interrupt checks inside optimized code, so that fuel and the JIT work together at full speed; pausing a script and resuming it later; and confining heap pointers to a reserved range, as a further obstacle inside the process.

## What the engine cannot close alone

| Boundary | Why | What to do |
| --- | --- | --- |
| A kernel bug reachable through a permitted call | The kernel enforces the isolation. | Keep it updated. Run the sandbox in a virtual machine when tenants are hostile to each other. |
| Side channels in shared hardware | Software in one process cannot control the caches and predictors it shares. | Keep secrets out of the script's process. Give hostile tenants separate machines or cores. |
| Whether a script's answer is true | The script chooses its output. | Check results as you would any request. |
| What a host function does | It is the host's code with the host's rights. | Validate its arguments, bound its time and grant few of them. |
| Total load on the machine | Only the caller knows its capacity. | Use `sandbox.Pool`, and a cgroup for a hard total. |
| Isolation inside one process | An engine embedded in a process has the same memory and rights as that process. | Use the sandbox. |
