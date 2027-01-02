"""Exercise contention without starting compilers or occupying real build slots."""
import concurrent.futures
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

import run_checks as checks


class CheckSlots(unittest.TestCase):
    def test_order_cancellation_and_abandoned_ticket(self):
        with tempfile.TemporaryDirectory(dir=checks.ROOT / ".raven") as d, \
                patch.dict(os.environ, NOKO_CHECK_SLOTS=d):
            root = Path(d)
            (root / "waiting-0").touch()
            control = checks.pool.Control()
            held = [checks.take_slot(control) for _ in range(2)]
            self.assertEqual(len({h.name for h in held}), 2)
            with concurrent.futures.ThreadPoolExecutor(3) as pool:
                try:
                    waiting = []
                    for index in range(3):
                        waiting.append(pool.submit(checks.take_slot, control))
                        deadline = time.monotonic() + 5
                        while len(list(root.glob("waiting-*"))) < index + 2:
                            self.assertLess(time.monotonic(), deadline)
                            time.sleep(0.01)
                    self.assertFalse(any(f.done() for f in waiting))
                    held.pop().close()
                    for task in waiting[:2]:
                        with task.result(timeout=5):
                            self.assertFalse(waiting[-1].done())
                            if task is waiting[1]:
                                control.stopping.set()
                    with self.assertRaises(checks.pool.Stopped):
                        waiting[-1].result(timeout=5)
                finally:
                    control.stopping.set()
                    for h in held:
                        h.close()
