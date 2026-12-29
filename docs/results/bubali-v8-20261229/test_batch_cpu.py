"""Regression tests for the diagnostic replay and its offline verifier."""
import json
from pathlib import Path
import sys
import unittest

from batch_cpu import instrument, measure
from verify import read_batch


class BatchCpuTest(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "requires Linux CPU clocks")
    def test_worker_clock(self):
        # The main thread waits throughout. Reading its thread clock would
        # miss the cost of the background worker.
        program = """
import threading, time
def worker():
    start = time.thread_time_ns()
    while time.thread_time_ns() - start < 12_000_000:
        pass
print("ready", flush=True)
assert input() == "run"
t = threading.Thread(target=worker)
t.start()
t.join()
print("done", flush=True)
assert input() == "finish"
print("{}")
"""
        point = measure([sys.executable, "-c", program], Path.cwd())
        self.assertGreaterEqual(point["cpu_ns"], 11_000_000)
        self.assertGreaterEqual(point["elapsed_ns"], 11_000_000)

    def test_early_exit(self):
        for script in ("pass", 'print("ready", flush=True); input()'):
            with self.assertRaises(ValueError):
                measure([sys.executable, "-c", script], Path.cwd())

    def test_harness(self):
        start, end = "    const times = [];", "    const signature = finish ?"
        source = "warm\n" + start + "\nrun()\n" + end
        gated = instrument(source)
        self.assertLess(gated.index('"ready"'), gated.index(start))
        self.assertLess(gated.index("run()"), gated.index('"done"'))
        self.assertLess(gated.index('"done"'), gated.index(end))
        for malformed in [start, end, source + source]:
            with self.assertRaises(ValueError):
                instrument(malformed)

    def test_paired_values(self):
        data = dict(signature="same", warmCalls=3, warmed=2.25, times=[dict(calls=3, ms=1.5)] * 3)
        row = dict(suite="libraries", name="react", trial=1, planned=1, position=1,
                   engine="zig", executable_copy=1, measurement=data)
        reference = [json.dumps(dict(row, failure=None))]
        current = dict(row, cpu_ns=8_000_000, elapsed_ns=5_000_000)
        self.assertEqual(read_batch([json.dumps(current)], reference),
                         {("libraries/react", "zig"): [(8, 5)]})
        for change in [dict(trial=2), dict(engine="v8"), dict(executable_copy=2), dict(cpu_ns=0),
                       dict(elapsed_ns=500), dict(measurement=dict(data, signature="changed")),
                       dict(measurement=dict(data, warmCalls=4)), dict(measurement=dict(data, times=[]))]:
            with self.assertRaises((AssertionError, ValueError)):
                read_batch([json.dumps({**current, **change})], reference)
        with self.assertRaises(ValueError):
            read_batch([], reference)


if __name__ == "__main__":
    unittest.main()
