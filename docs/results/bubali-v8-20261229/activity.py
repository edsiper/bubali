"""Check for competing CPU activity and repeat only whole paired groups."""
from hashlib import sha256
import os
from pathlib import Path
import shutil
import subprocess
from time import monotonic, sleep

# A busy sibling can hurt one measured thread even when the rest of
# the machine is idle. Count siblings separately from the aggregate.
LIMIT = 0.25


def cpu_list(text):
    cpus = set()
    for part in text.strip().split(","):
        lo, _, hi = part.partition("-")
        cpus.update(range(int(lo), int(hi or lo) + 1))
    return cpus


def counters():
    # Linux includes guest time in user and nice. Exclude the two guest
    # fields from total, idle and iowait from busy.
    rows = {}
    for line in Path("/proc/stat").read_text().splitlines():
        label, *fields = line.split()
        if label.startswith("cpu") and label[3:].isdigit():
            values = list(map(int, fields[:8]))
            total = sum(values)
            rows[int(label[3:])] = (total - values[3] - values[4], total)
    return rows


def child_time_us():
    # The driver runs synchronously. Its resource usage includes each
    # engine process that it waited for, including all of V8's threads.
    import resource
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return round((usage.ru_utime + usage.ru_stime) * 1_000_000)


def assigned_load(cpus, assigned):
    # /proc/stat reports quantized times. Leave two ticks per CPU for
    # rounding at the start and end. Report busy time in units of one CPU.
    ticks = max(0, assigned["busy_ticks"] - 2 * len(cpu_list(cpus)))
    excess = ticks * 1_000_000 / assigned["hz"] - assigned["child_us"]
    return max(0.0, excess / assigned["elapsed_us"])


class Observer:
    def __init__(self, affinity):
        self.affinity = affinity
        self.cpus = cpu_list(affinity)
        self.siblings = set()
        for n in self.cpus:
            path = Path(f"/sys/devices/system/cpu/cpu{n}/topology/thread_siblings_list")
            if path.exists():
                self.siblings.update(cpu_list(path.read_text()) - self.cpus)
        self.child_start = child_time_us()
        self.initial = self.previous = counters()
        self.start = self.last = monotonic()
        self.busy = self.sibling = 0.0
        self.samples = 0

    def sample(self):
        now = monotonic()
        # Short final intervals have too few scheduler ticks for a
        # meaningful percentage. Only record windows of at least 250 ms.
        if now - self.last < 0.25:
            return
        self.samples += 1
        current = counters()
        activity = {}
        for n, (busy, ticks) in current.items():
            if n in self.cpus or n not in self.previous:
                continue
            earlier, first = self.previous[n]
            if ticks > first:
                activity[n] = min(1.0, max(0.0, (busy - earlier) / (ticks - first)))
        mean = sum(activity.values()) / max(1, len(activity))
        sibling = max((activity.get(n, 0.0) for n in self.siblings), default=0.0)
        self.busy = max(self.busy, mean)
        self.sibling = max(self.sibling, sibling)
        self.previous, self.last = current, now

    def finish(self):
        self.sample()
        current = counters()
        ticks = sum(current[n][0] - self.initial[n][0] for n in self.cpus)
        assigned = dict(hz=os.sysconf("SC_CLK_TCK"), busy_ticks=max(0, ticks),
                        elapsed_us=max(1, round((monotonic() - self.start) * 1_000_000)),
                        child_us=max(0, child_time_us() - self.child_start))
        accepted = max(self.busy, self.sibling, assigned_load(self.affinity, assigned)) <= LIMIT
        return dict(cpus=self.affinity, outside=self.busy, sibling=self.sibling,
                    assigned=assigned, samples=self.samples, accepted=accepted)


def measure(args, phase, suite, affinity, cmd, folder, env, output, attempts):
    """Keep the first whole invocation that meets the external load bound."""
    if not args.quiet_host:
        subprocess.run(cmd, cwd=folder, stdout=output, env=env, check=True)
        return
    if not attempts:
        wait_for_idle(affinity)
    while True:
        path = args.out / f"attempt-{len(attempts) + 1}.jsonl"
        with path.open("xb") as raw:
            observer = Observer(affinity)
            with subprocess.Popen(cmd, cwd=folder, stdout=raw, env=env) as proc:
                while True:
                    try:
                        status = proc.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        observer.sample()
                        continue
                    if status:
                        raise subprocess.CalledProcessError(status, cmd)
                    break
        attempts.append(dict(phase=phase, suite=suite, **observer.finish()))
        if attempts[-1]["accepted"]:
            with path.open("rb") as raw:
                shutil.copyfileobj(raw, output)
            path.unlink()
            return
        attempts[-1]["sha256"] = sha256(path.read_bytes()).hexdigest()
        print(f"External load during {phase} {suite}. Retained {path.name}. "
              "Repeating the full group after a quiet interval.", flush=True)
        wait_for_idle(affinity)


def wait_for_idle(affinity):
    while True:
        before = Observer(affinity)
        sleep(1)
        if before.finish()["accepted"]:
            return
