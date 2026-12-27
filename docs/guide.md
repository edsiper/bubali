# User guide

This guide takes you from an empty directory to running scripts, including scripts you do not trust.

**Which command?** Use `bubali` for scripts you trust. They run with your rights and can read your files. Use [`bubali-sandbox`](#run-untrusted-scripts) for every other script.

## Install

Bubali runs on Linux, on x86-64 and ARM64. There are no packages or binary releases yet, so you build it from source. The build needs no other libraries.

1. Get Zig 0.17.1. Use the [official download](https://ziglang.org/download/#release-0.17.1), or let the script in this repository fetch it and check its hash.

   ```sh
   git clone https://github.com/edsiper/bubali.git
   cd bubali
   tools/install_zig.sh "$HOME/zig-0.17.1"
   export PATH="$HOME/zig-0.17.1:$PATH"
   ```

2. Build Bubali and the sandbox.

   ```sh
   zig build -Doptimize=fast
   zig build sandbox
   ```

3. Copy the programs to a directory on your `PATH`.

   ```sh
   mkdir -p "$HOME/.local/bin"
   install zig-out/bin/bubali zig-out/bin/bubali-sandbox "$HOME/.local/bin/"
   bubali -p '"It works"'
   ```

The last command prints `It works`. If the shell cannot find `bubali`, add `$HOME/.local/bin` to your `PATH`.

To update, run `git pull` and repeat steps 2 and 3. To uninstall, delete the two programs.

### Which build to choose

`-Doptimize=fast` is the fastest and leaves out safety checks. `-Doptimize=safe` keeps them: in our short programs it took about 13% longer. A detected mistake then stops the program instead of corrupting its memory. Neither build isolates a script. The sandbox always uses `safe`.

## Run a script

Save this as `hello.js`:

```js
const name = arguments[0] ?? "world";
print(`Hello, ${name}!`);
```

```sh
bubali hello.js
bubali hello.js -- Ana
```

The second command prints `Hello, Ana!`. Everything after `--` goes to the script.

| To do this | Use |
| --- | --- |
| Run a line of code | `bubali -e 'print(6 * 7)'` |
| Print the value of an expression | `bubali -p '6 * 7'` |
| Read a script from a pipe | `echo 'print(1)' \| bubali` |
| Run a module | `bubali main.mjs` |
| Check the syntax without running | `bubali --check hello.js` |
| Open an interactive session | `bubali`, then `.help` or `.exit` |

`bubali` exits with 0 on success, 1 if the script fails and 2 if an option is wrong.

Scripts have standard JavaScript plus `print`, `console`, timers and workers. There is no `require`, `process`, `fetch` or DOM, so most packages written for Node.js or browsers do not run. The [command reference](shell.md) lists what is available.

### Catch a script that runs away

By default a script can run forever and use all your memory. These options stop honest mistakes:

```sh
bubali --max-heap-bytes=268435456 script.js
timeout 10 bubali script.js
bubali --fuel=50000000 script.js
```

They limit memory to 256 MiB, time to 10 seconds, and the amount of work. `--fuel` also disables most of the JIT, so prefer `timeout` for heavy calculations. None of them makes an untrusted script safe.

## Run untrusted scripts

Never use `bubali` for these. `bubali-sandbox` starts a separate process for each script. Before the process receives the script, the Linux kernel takes away its access to files, the network and other programs. If a required protection is missing, the script does not run.

```sh
bubali-sandbox script.js
```

The script can print and calculate. Everything else is off until you allow it. It must be a single script, not a module, and it has no `arguments`.

| Limit | Default | Option |
| --- | --- | --- |
| Total time | 5 seconds | `--timeout-ms=N` |
| Processor time | 5 seconds | `--cpu-seconds=N` |
| JavaScript memory | 64 MiB | `--heap-mb=N` |
| Address space beyond the program | 256 MiB | `--memory-mb=N` |
| Output | 1 MiB | `--max-output=N` |
| Workers | None | `--workers=N` |

| Allow | Option |
| --- | --- |
| `eval` and `Function` | `--allow=eval` |
| Timers and the system clock | `--allow=clock` |
| `Math.random` | `--allow=random` |
| WebAssembly | `--allow=wasm` |
| The text of one file | `--provide=data=input.txt`, read by the script with `host.call("data")` |

Combine permissions with commas, as in `--allow=eval,clock`. Grant only what the script needs.

```sh
bubali-sandbox --timeout-ms=1000 --heap-mb=32 --provide=data=input.txt script.js
bubali-sandbox --level=strict script.js
bubali-sandbox --report script.js
```

`--level=strict` turns the JIT off and limits the amount of work. The process can then never create executable memory. It is slower, and long calculations may need a larger `--fuel=N`. `--report` shows the result and which protections applied.

| Exit status | Meaning |
| --- | --- |
| 0 | The script finished |
| 1 | The script failed with an exception |
| 2 | Wrong option, or a file that could not be read |
| 3 | A required protection is missing, so nothing ran |
| 124 | Out of time |
| 125 | Out of memory, work, output or host calls |
| 126 | The process crashed or tried something forbidden |

### What it protects, and what it does not

Tests on Linux x86-64 check that a script, or an attacker who takes over its process, cannot open files, use the network, start or signal other programs, or outlast its limits. Some things remain your part:

- **Keep Linux updated.** The kernel enforces the isolation. If your users are hostile to each other, run the sandbox in a virtual machine.
- **Keep secrets out.** Do not pass a script anything it must not learn. Hardware side channels such as Spectre are not fully closed.
- **Check the results.** Output comes from the script, so treat it as input from a stranger. `bubali-sandbox` escapes control codes in error output, and in normal output on a terminal. Normal output to a file or pipe has the exact bytes.
- **Limit how many run at once.** The limits are per script. From Zig, `bubali.sandbox.Pool` does this for you. Each script gets a new process, so never combine two people's scripts in one.
- **Check your container.** The sandbox needs Landlock and seccomp, which most current distributions enable. Without them it exits with status 3 and runs nothing.
- **On ARM64**, the sandbox builds, and its isolation tests have not run on an ARM64 kernel yet.

[Security](../SECURITY.md) has the full list of guarantees and boundaries, and shows how to call the sandbox from Zig with your own host functions.

## Embed the engine

Add Bubali to a Zig project as a dependency and import its `bubali` module. [examples/embed.zig](../examples/embed.zig) is a small complete program, and [Inside Bubali](engine.md#embedding) covers ownership and lifetimes.

An embedded engine lives in your process. `Options.untrusted` denies permissions and sets finite limits, which stops loops and excessive memory use. It does not isolate a script from your process. Embed the engine for scripts you trust, and call `bubali.sandbox.run` for the rest.

## Common errors

| Message | What to do |
| --- | --- |
| `ExecutionLimit` | The script used all its fuel. Raise `--fuel` if the work is legitimate. |
| `MemoryLimit` | The script reached the heap limit. Raise `--max-heap-bytes`, or `--heap-mb` in the sandbox. |
| `ReferenceError: require is not defined` | The script expects Node.js. Bubali does not provide its library. |
| `EvalError` or "denied by the host" in the sandbox | The script needs a permission. See the table above. |
| `bubali-sandbox: setup: landlock` | The kernel or container lacks Landlock. Check `/sys/kernel/security/lsm`. |
| `bubali-sandbox: setup: stack size` | The hard stack limit is under 8 MiB. Raise it, for example in the service or container settings. `ulimit -Hs` shows it. |
| `bubali-sandbox: timeout` | The script did not finish in time. Raise `--timeout-ms` and `--cpu-seconds` if that is expected. |

Report ordinary bugs with the script, the command and the version from `git rev-parse HEAD`. For a security problem, follow the [private reporting steps](../SECURITY.md#reporting-a-vulnerability).
