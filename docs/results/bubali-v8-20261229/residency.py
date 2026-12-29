#!/usr/bin/env python3
"""Sample Linux RSS components in separate runs of the fixed application batch."""
import argparse
import csv
import json
from pathlib import Path
import re
import subprocess
from time import monotonic, sleep

from compare import COPIES, PROCESS_ENV, ROUNDS, check_copies, copy_name, digest, warm_file

ROLES = {"zig": "current", "zig-previous": "stock", "v8": "d8"}
FIELDS = ("RssAnon", "RssFile", "RssShmem")
COUNTERS = re.compile(rb"^(RssAnon|RssFile|RssShmem):\s*(\d+)\s+kB", re.M)


def inputs(data, suite, name):
    if suite == "octane":
        return [data / "base.js", data / (name + ".js")]
    if suite != "libraries":
        raise ValueError(suite)
    files = {"acorn": ("acorn", "acorn-source"), "react": ("react", "render"),
             "prettier": ("prettier2", "parser-babel")}.get(name, (name,))
    return ["benchmarks/host.js", *(data / (f + ".js") for f in files),
            "benchmarks/libraries.js"]


def check_result(result, row):
    reference = row["measurement"]
    if (row["failure"] or result["signature"] != reference["signature"] or result["warmCalls"] != reference["warmCalls"]
            or [x["calls"] for x in result["times"]] != [x["calls"] for x in reference["times"]]):
        raise ValueError(f"Output mismatch for {row['name']}")


def validate_replay(folder, data, phase):
    env = json.loads((folder / "environment.json").read_text())
    if env["process_environment"] != PROCESS_ENV:
        raise ValueError("Environment differs from the timed run")
    for name, expected in env["sha256"].items():
        if name.startswith("data/") and digest(data / Path(name).name) != expected:
            raise ValueError(f"Different fixture from timed run: {name}")
    files = json.loads((folder / "binaries.json").read_text())
    if (digest(folder / "binaries.json") != env["sha256"]["binaries.json"]
            or digest(folder / (phase + ".jsonl")) != env["raw_sha256"][phase]
            or digest(folder / phase / "benchmarks/measure.js") != env["sha256"][phase + "-measure.js"]):
        raise ValueError(f"The measured {phase} batch or its manifest changed")

    check_copies(env, files)
    for key, expected_hash in files.items():
        if warm_file(folder / "bin" / key) != expected_hash:
            raise ValueError(f"Staged file changed since timing runs: {key}")
    for script in ("host.js", "libraries.js"):
        if digest(folder / phase / "benchmarks" / script) != env["sha256"]["benchmarks/" + script]:
            raise ValueError(f"Replay source changed for {script}")
    return env


def staged_binary(folder, env, row):
    index = (row["trial"] - 1) % COPIES + 1
    if row["executable_copy"] != index:
        raise ValueError(f"Incorrect executable copy in {row}")
    role = ROLES[row["engine"]]
    return folder / "bin" / role / copy_name(env["executables"][role], index)


def observe(work, binary, data, cpus, row):
    suite, name = row["suite"], row["name"]
    args = ["taskset", "-c", cpus, binary, *inputs(data, suite, name),
            "benchmarks/measure.js", "--", suite, name, "250", "100", "1"]
    observations = 0
    peak = (0, 0, 0)
    stop = monotonic() + 60
    with subprocess.Popen(args, cwd=work / "fixed", stdout=subprocess.PIPE,
                          env=PROCESS_ENV) as process:
        folder = Path("/proc") / str(process.pid)
        while process.poll() is None:
            if monotonic() > stop:
                process.kill()
                raise TimeoutError(name)
            # Exclude the taskset launcher and the exit-time teardown.
            try:
                if (folder / "exe").readlink() == binary:
                    counts = dict(COUNTERS.findall((folder / "status").read_bytes()))
                    if len(counts) == len(FIELDS):
                        sample = tuple(int(counts[f.encode()]) for f in FIELDS)
                        observations += 1
                        if sum(sample) > sum(peak):
                            peak = sample
            except (FileNotFoundError, ProcessLookupError):
                break
            sleep(0.001)
        out, _ = process.communicate(timeout=10)
        if process.returncode != 0 or not observations:
            raise RuntimeError((args, process.returncode, observations))
    check_result(json.loads(out), row)
    return observations, peak


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path, help="Output directory containing fixed.jsonl and bin/")
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--cpus", help="Defaults to the CPU list used for the fixed trials")
    args = parser.parse_args()
    folder = args.work.resolve()
    env = validate_replay(folder, args.data, "fixed")
    cpus = args.cpus or env["cpus"]
    # Preserve the measured run order. Never use the sampled runs for timings.
    seen = set()
    with (folder / "residency.csv").open("x", newline="") as out:
        writer = csv.writer(out, lineterminator="\n")
        writer.writerow(["case", "trial", "engine", "observations", *FIELDS])
        for line in (folder / "fixed.jsonl").read_text().splitlines():
            row = json.loads(line)
            trial, engine = row["trial"], row["engine"]
            if trial > 3:
                continue
            case = row["suite"] + "/" + row["name"]
            if (case, trial, engine) in seen:
                raise ValueError(f"Duplicate measurement for {case} {trial} {engine}")
            binary = staged_binary(folder, env, row)
            count, peak = observe(folder, binary, args.data.resolve(), cpus, row)
            writer.writerow([case, trial, engine, count, *peak])
            seen.add((case, trial, engine))
    expected = {(name, trial, engine) for name in ROUNDS if name.startswith(("octane/", "libraries/"))
                for trial in (1, 2, 3) for engine in ROLES}
    if seen != expected:
        raise ValueError(seen ^ expected)
    env["residency"] = {"cpus": cpus, "sha256": digest(folder / "residency.csv")}
    (folder / "environment.json").write_text(json.dumps(env, indent=2) + "\n")
    print(len(seen), "runs matched the fixed signatures and call counts")


if __name__ == "__main__":
    main()
