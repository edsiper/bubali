"""Exercise the optional Linux load filter without depending on host load."""
import io
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import activity
from verify import check_activity


class ActivityTest(unittest.TestCase):
    def test_cpus(self):
        self.assertEqual(activity.cpu_list("1,4-6,10\n"), {1, 4, 5, 6, 10})
        self.assertEqual(activity.cpu_list("7-7"), {7})

    def test_excess(self):
        counters = dict(elapsed_us=1_000_000, hz=100, child_us=1_200_000, busy_ticks=149)
        self.assertEqual(activity.assigned_load("0-1", counters), 0.25)
        counters["busy_ticks"] += 1
        self.assertGreater(activity.assigned_load("0-1", counters), activity.LIMIT)
        counters["busy_ticks"] = 97
        self.assertEqual(activity.assigned_load("0-1", counters), 0.0)

    def test_windows(self):
        # CPU 2 shares a physical core with CPU 0. CPU 3 is independent.
        readings = [{0: (0, 0), 2: (0, 0), 3: (0, 0)},
                    {0: (90, 100), 2: (30, 100), 3: (10, 100)},
                    {0: (94, 110), 2: (30, 110), 3: (10, 110)}]
        with patch.object(Path, "exists", return_value=True), \
                patch.object(Path, "read_text", return_value="0,2"), \
                patch.object(activity, "counters", side_effect=readings), \
                patch.object(activity, "child_time_us", side_effect=[400, 920400]), \
                patch.object(activity, "monotonic", side_effect=[0, 1, 1.1, 1.1]), \
                patch.object(activity.os, "sysconf", return_value=100):
            observer = activity.Observer("0")
            observer.sample()
            result = observer.finish()
        self.assertEqual(result["samples"], 1)
        self.assertEqual(result["outside"], 0.2)
        self.assertEqual(result["sibling"], 0.3)
        self.assertEqual(result["assigned"], dict(hz=100, busy_ticks=94,
                         child_us=920000, elapsed_us=1_100_000))
        self.assertFalse(result["accepted"])

    @patch.object(activity, "wait_for_idle")
    def test_repeat_entire_group(self, wait):
        def reading(ticks):
            return dict(cpus="0", outside=0.0, sibling=0.25, samples=1,
                        accepted=ticks <= 97, assigned=dict(hz=100, busy_ticks=ticks,
                        elapsed_us=1_000_000, child_us=700_000))

        with TemporaryDirectory() as tmp, patch.object(activity, "Observer") as observer:
            folder = Path(tmp)
            observer.return_value.finish.side_effect = [reading(98), reading(97)]
            attempts = []
            output = io.BytesIO()
            cmd = [sys.executable, "-c", "print('one'); print('two')"]
            args = SimpleNamespace(out=folder, quiet_host=True)
            activity.measure(args, "startup", "startup/", "0", cmd, tmp, None, output, attempts)
            self.assertEqual(wait.call_count, 2)
            self.assertEqual(output.getvalue(), b"one\ntwo\n")
            excluded = folder / "attempt-1.jsonl"
            self.assertEqual(excluded.read_bytes(), output.getvalue())
            self.assertFalse((folder / "attempt-2.jsonl").exists())
            env = dict(cpus="0", phases=["startup"],
                       activity=dict(limit=activity.LIMIT, attempts=attempts))
            check_activity(folder, env)
            attempts[1]["assigned"]["busy_ticks"] = 98
            with self.assertRaises(AssertionError):
                check_activity(folder, env)
            attempts[1]["assigned"]["busy_ticks"] = 97
            excluded.write_bytes(b"tampered")
            with self.assertRaises(AssertionError):
                check_activity(folder, env)


if __name__ == "__main__":
    unittest.main()
