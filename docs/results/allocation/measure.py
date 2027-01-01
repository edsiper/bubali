#!/usr/bin/env python3
"""Compare Bubali with an earlier build and d8 on 15 applications.

Run from the repository root with no other load on the machine:
  measure.py run OUT --bubali PATH --previous PATH --d8 PATH --data DIR
  measure.py report OUT

Time and peak memory come from separate processes. The peak that Linux reports
for a process (ru_maxrss) comes from approximate counters. It was below a
sample of the same process in most runs, by up to 1.3 MiB. The memory runs
therefore read /proc/PID/status every millisecond and keep the highest sample,
in total and for anonymous memory alone. They record ru_maxrss as well, with
GNU time as a small launcher so that the size of this script does not count.

The harness, batch sizes and inputs are those of bubali-v8-20261229."""
import argparse
from collections import defaultdict
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile
from statistics import median
import time

sys.dont_write_bytecode = True
RESULTS = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(RESULTS / "background-jit"), str(RESULTS / "bubali-v8-20261229")]
from measure import ENV, LIBRARIES, OCTANE, command, measure  # noqa: E402  the background JIT harness

ENGINES = ("previous", "bubali", "d8")
APPS = OCTANE + LIBRARIES
# Set before the first run. Page placement differs between copies of a file.
COPIES, TRIALS, MEMORY_TRIALS, CPUS, WATCHER = 8, 24, 8, {8, 9, 10, 11}, {20}


def watch(cmd, peak):
    os.sched_setaffinity(0, CPUS)
    child = subprocess.Popen(["/usr/bin/time", "-f", "%M", "-o", str(peak), *cmd], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=ENV)
    os.sched_setaffinity(0, WATCHER)
    pid, total, anonymous = None, 0, 0
    while child.poll() is None:
        try:
            if pid is None:
                pid = (Path(f"/proc/{child.pid}/task/{child.pid}/children").read_text().split() or [None])[0]
            else:
                status = dict(x.split(":", 1) for x in Path(f"/proc/{pid}/status").read_text().splitlines())
                if status["Name"].strip() != "time":
                    total = max(total, int(status["VmRSS"].split()[0]))
                    anonymous = max(anonymous, int(status["RssAnon"].split()[0]))
        except (OSError, KeyError):
            pass  # The process has just started or is about to exit.
        time.sleep(0.001)
    if child.returncode:
        raise ValueError(f"{cmd} failed with {child.returncode}")
    return {"rss_kib": total, "anon_kib": anonymous, "maxrss_kib": int(peak.read_text())}, child.stdout.read()


def run(args):
    import compare
    args.out.mkdir(parents=True, exist_ok=True)
    source = {e: getattr(args, e) for e in ENGINES}
    hashes = {k: sha256(p.read_bytes()).hexdigest() for k, p in source.items()}
    with tempfile.TemporaryDirectory(dir=args.scratch) as tmp, (args.out / "samples.jsonl").open("x") as log:
        (args.out / "binaries.json").write_text(json.dumps(hashes, indent=2) + "\n")
        tmp = Path(tmp)
        compare.prepare(tmp)
        harness, peak = tmp / "fixed/benchmarks/measure.js", tmp / "peak"
        for name, path in source.items():
            (tmp / name).mkdir()
            for extra in ("icudtl.dat", "snapshot_blob.bin"):
                if name == "d8" and path.with_name(extra).is_file():
                    shutil.copy(path.with_name(extra), tmp / name)
            for i in range(COPIES):
                shutil.copy(path, tmp / name / f"{path.name}.{i}")
        os.sync()
        rng = random.Random(270105)
        for phase, trials in (("time", TRIALS), ("memory", MEMORY_TRIALS)):
            for trial in range(trials):
                for app in rng.sample(APPS, len(APPS)):
                    expected = None
                    for engine in rng.sample(ENGINES, len(ENGINES)):
                        cmd = [str(tmp / engine / f"{source[engine].name}.{trial % COPIES}"), *command(app, harness, args.data)]
                        row, output = watch(cmd, peak) if phase == "memory" else measure(cmd, CPUS)
                        result = json.loads(output)["signature"]
                        if expected not in (None, result):
                            raise ValueError(f"{app} on {engine} gave {result}, not {expected}")
                        expected = result
                        log.write(json.dumps({"app": app, "trial": trial, "engine": engine, **row, "signature": result}) + "\n")


def report(args):
    data, signatures = defaultdict(list), defaultdict(set)
    for line in (args.out / "samples.jsonl").read_text().splitlines():
        row = json.loads(line)
        signatures[row["app"]].add(row["signature"])
        for field in ("wall_ns", "cpu_us", "rss_kib", "anon_kib", "maxrss_kib"):
            if field in row:
                data[row["app"], row["engine"], field].append(row[field])
    assert all(len(signatures[a]) == 1 for a in APPS)
    fields = (("Elapsed ms", "wall_ns", 1e6, TRIALS), ("CPU ms", "cpu_us", 1e3, TRIALS), ("Peak MiB", "rss_kib", 1024, MEMORY_TRIALS),
              ("Anonymous MiB", "anon_kib", 1024, MEMORY_TRIALS), ("ru_maxrss MiB", "maxrss_kib", 1024, MEMORY_TRIALS))
    assert all(len(data[a, e, f]) == n for a in APPS for e in ENGINES for _, f, _, n in fields)
    rng = random.Random(1)
    print("All signatures agree.\n\n| Ratio | Elapsed | CPU | Peak memory | Anonymous memory | ru_maxrss |\n| --- |" + " ---: |" * 5)
    for top, base in (("bubali", "previous"), ("previous", "d8"), ("bubali", "d8")):
        cells = []
        for _, field, _, _ in fields:
            def mean(pick):
                return math.exp(sum(math.log(median(pick(data[a, top, field])) / median(pick(data[a, base, field]))) for a in APPS) / len(APPS))
            draws = sorted(mean(lambda v: rng.choices(v, k=len(v))) for _ in range(2000))
            cells.append(f"{mean(lambda v: v):.4f} [{draws[50]:.4f}, {draws[1949]:.4f}]")
        print(f"| {top} / {base} | " + " | ".join(cells) + " |")
    print("\n| Program | " + " | ".join(f"{n} | ratio | d8" for n, *_ in fields) + " |\n| --- |" + " ---: |" * 15)
    for app in APPS:
        cells = []
        for _, field, unit, _ in fields:
            old, new, d8 = (median(data[app, e, field]) / unit for e in ENGINES)
            cells.append(f"{old:.1f} → {new:.1f} | {new / old:.3f} | {d8:.1f}")
        print(f"| {app} | " + " | ".join(cells) + " |")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=("run", "report"))
    parser.add_argument("out", type=Path)
    for name in (*ENGINES, "data"):
        parser.add_argument("--" + name, type=lambda x: Path(x).resolve())
    parser.add_argument("--scratch", type=Path)
    args = parser.parse_args()
    {"run": run, "report": report}[args.action](args)
