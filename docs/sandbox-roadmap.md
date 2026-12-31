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
| 6. Evidence | The isolation had only been tested on x86-64. | The same tests and fuzzer pass on a native ARM64 kernel. | CI, on every change |

## Found by the review of December 31, 2026

An AI model that had not worked on this code reviewed the runner, its filter and the message parser by reading them against the threat model. It found no way out of the filter and no memory error in the parser. It is not a substitute for an audit by a security firm. These defects were confirmed and fixed:

| Priority | Defect | Now | Checked by |
| --- | --- | --- | --- |
| 1. Containment | Canceling the task that called `run` crashed a host with safety checks. Without them the kill used an undefined process number. | The host kills and reaps the process even when canceled. | Canceled runs |
| 1. Containment | Native code could ask for the processors of any process, which tells whether that process exists. | The call accepts only the process itself. | A direct attack |
| 2. Availability | With workers granted, native code could start threads without end. | A thread limit applies if the process has its own user namespace. | A direct attack |
| 2. Availability | An endless stream of empty output never reached the output limit, and a message sent one byte at a time cost the host a full copy for each byte. | Empty output is a broken message. The host copies only after it consumed a message. | A direct attack |
| 3. Reliability | The request to go first when memory runs out came after the process gave up the right to make it. | The order is reversed. | Reading only |
| 3. Reliability | A host that keeps SIGPIPE blocked was left with a pending signal. | The host discards it, unless one was already pending. | Reading only |

A failed start of the runner leaves two descriptors and a zombie behind, because of an error path in Zig's standard library. A script cannot cause it.

## Next

1. **An audit by people** who specialize in sandboxes.
2. **Longer coverage-guided runs.** `zig build fuzz-coverage` guides scripts and messages by the code they reach. The first 216,000 scripts and 225,000 message streams found nothing. The scripts reached 8% of the instrumented points in the engine, so there is much left to explore: Wasm, modules and most built-ins.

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
