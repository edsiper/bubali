#!/usr/bin/env python3
"""Measure all-thread CPU for the three warmed batches of each steady trial on Linux."""
import argparse
import ctypes
from datetime import datetime, timezone
import json
import os
from pathlib import Path
from select import select
import subprocess
import time

import activity
from compare import PHASES, PROCESS_ENV, digest, suite_filters
from residency import check_result, inputs, staged_binary, validate_replay

ORDER = ("suite", "name", "trial", "planned", "position", "engine", "executable_copy")


def instrument(source):
    for point, mark, command in (("const times = [];", "ready", "run"),
                                 ("const signature = finish ?", "done", "finish")):
        line = "    " + point
        if source.count(line) != 1:
            raise ValueError(f"Cannot locate {point} in steady harness")
        source = source.replace(line, f'    print("{mark}");\n'
                                f'    if (readline() !== "{command}") throw Error("Lost parent");\n' + line)
    return source


def clock_id(pid):
    # clock_getcpuclockid returns an errno directly. The process clock
    # counts every worker even if the main thread sleeps between batches.
    clock = ctypes.c_int()
    err = ctypes.CDLL(None).clock_getcpuclockid(pid, ctypes.byref(clock))
    if err:
        raise OSError(err, os.strerror(err))
    return clock.value


def expect(pipe, marker, timeout=60):
    deadline = time.monotonic() + timeout
    data = b""
    while len(data) < len(marker):
        if not select([pipe], [], [], max(0, deadline - time.monotonic()))[0]:
            raise TimeoutError(marker)
        block = os.read(pipe.fileno(), len(marker) - len(data))
        data += block
        if not block or not marker.startswith(data):
            raise ValueError(f"Expected {marker!r}, got {data!r}")


def measure(command, directory):
    with subprocess.Popen(command, cwd=directory, env=PROCESS_ENV, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, bufsize=0) as process:
        try:
            expect(process.stdout, b"ready\n")
            clock = clock_id(process.pid)
            start = time.monotonic_ns()
            before = time.clock_gettime_ns(clock)
            process.stdin.write(b"run\n")
            expect(process.stdout, b"done\n")
            cpu = time.clock_gettime_ns(clock) - before
            elapsed = time.monotonic_ns() - start
            output, _ = process.communicate(input=b"finish\n", timeout=60)
            if process.returncode:
                raise subprocess.CalledProcessError(process.returncode, command)
            return dict(cpu_ns=cpu, elapsed_ns=elapsed, measurement=json.loads(output))
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


def replay(folder, env, data, script, row):
    suite, name = row["suite"], row["name"]
    cmd = ["taskset", "-c", env["cpus"], staged_binary(folder, env, row),
           *inputs(data, suite, name), script, "--", suite, name, "250", "100", str(PHASES["steady"][1])]
    point = measure(cmd, folder / "steady")
    check_result(point["measurement"], row)
    return {**{key: row[key] for key in ORDER}, **point}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path, help="Output directory containing steady.jsonl and bin/")
    parser.add_argument("--data", type=Path, required=True)
    args = parser.parse_args()
    folder, data = args.work.resolve(), args.data.resolve()
    env = validate_replay(folder, data, "steady")
    source = folder / "steady/benchmarks/measure.js"
    script = folder / "batch-cpu.js"
    script.write_text(instrument(source.read_text()))
    steady = list(map(json.loads, (folder / "steady.jsonl").read_text().splitlines()))
    info = dict(script_sha256=digest(script), start_utc=datetime.now(timezone.utc).isoformat())
    attempts = []
    if "activity" in env:
        info["activity"] = {"limit": activity.LIMIT, "attempts": attempts}
        activity.wait_for_idle(env["cpus"])
    path = folder / "batch-cpu.jsonl"
    with path.open("xb") as out:
        for suite in suite_filters("steady"):
            rows = [r for r in steady if r["suite"] + "/" == suite]
            while True:
                observer = activity.Observer(env["cpus"])
                batch = bytearray()
                for row in rows:
                    point = replay(folder, env, data, script, row)
                    batch.extend((json.dumps(point, separators=(",", ":")) + "\n").encode())
                    observer.sample()
                attempts.append(dict(phase="steady", suite=suite, **observer.finish()))
                if "activity" not in info or attempts[-1]["accepted"]:
                    out.write(batch)
                    break
                rejected = folder / f"batch-attempt-{len(attempts)}.jsonl"
                rejected.write_bytes(batch)
                attempts[-1]["sha256"] = digest(rejected)
                print("Competing load, repeating", suite, flush=True)
                activity.wait_for_idle(env["cpus"])
    info.update(sha256=digest(path), end_utc=datetime.now(timezone.utc).isoformat())
    env["batch_cpu"] = info
    (folder / "environment.json").write_text(json.dumps(env, indent=2) + "\n")
    print(len(steady), "replays matched the steady signatures and call counts")


if __name__ == "__main__":
    main()
