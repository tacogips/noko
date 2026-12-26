"""Controls of cleanup.py with fake processes and a fake clock. Nothing is
started and nothing is signalled.

usage: cleanup_test.py
"""
import errno
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

import cleanup

# A number that some record holds and that is no process of this check.
PID = 4_000_000


class Held:
    """The noko this check started. stuck: it ends only when killed."""

    def __init__(self, ended=False, stuck=False):
        self.ended, self.stuck, self.killed, self.reaped = ended, stuck, 0, ended

    def poll(self):
        return 0 if self.ended else None

    def wait(self, timeout):
        if self.stuck and not self.killed:
            raise subprocess.TimeoutExpired("noko", timeout)
        self.ended = self.reaped = True
        return 0

    def kill(self):
        self.killed += 1


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class Cleanup(unittest.TestCase):
    def setUp(self):
        self.exe = Path(tempfile.mkdtemp()) / "claude"
        self.release = Path(f"{self.exe}.release")
        self.clock = Clock()
        # Every signal that would be sent, to any process or group.
        self.sent = []

        def kill(pid, signal):
            self.sent.append((pid, signal))
            raise ProcessLookupError

        def killpg(group, signal):
            self.sent.append((group, signal))

        for name, fake in (("kill", kill), ("killpg", killpg)):
            patch = mock.patch.object(os, name, fake)
            patch.start()
            self.addCleanup(patch.stop)

    def record(self, *lines):
        Path(f"{self.exe}.obs").write_text("".join(lines))

    def ready(self):
        self.record(f'{{"argv": [], "pid": {PID}, "pgid": {PID}}}\n', '{"stdin": "x"}\n')

    def settle(self, held, passed, probe):
        return cleanup.settle(self.exe, held, passed, probe, self.clock, self.clock.sleep)

    def test_success_releases_nothing(self):
        self.ready()
        held = Held(ended=True)
        self.assertEqual(self.settle(held, True, lambda pid: False), [])
        self.assertFalse(self.release.exists())
        self.assertEqual(held.killed, 0)

    def test_a_cancel_that_leaves_the_fixture_is_told(self):
        self.ready()
        [problem] = self.settle(Held(ended=True), True, lambda pid: not self.release.exists())
        self.assertIn("left the fixture running", problem)
        self.assertTrue(self.release.exists())

    def test_failure_before_readiness(self):
        held = Held()
        self.assertEqual(self.settle(held, False, lambda pid: self.fail("nothing was recorded")), [])
        self.assertTrue(self.release.exists())
        self.assertTrue(held.reaped)
        self.assertEqual(held.killed, 0)

    def test_failure_after_readiness(self):
        self.ready()
        held, running = Held(), [PID]

        def probe(pid):
            # The fixture ends once its release file is there.
            if self.release.exists():
                running.clear()
            return pid in running

        self.assertEqual(self.settle(held, False, probe), [])
        self.assertEqual(running, [])
        self.assertTrue(held.reaped)

    def test_stale_records_are_never_signalled(self):
        self.ready()
        self.assertEqual(self.settle(Held(ended=True), False, cleanup.alive), [])
        self.assertEqual(self.sent, [(PID, 0)])

    def test_a_held_noko_that_does_not_end(self):
        self.ready()
        held = Held(stuck=True)
        [problem] = self.settle(held, False, lambda pid: False)
        self.assertIn("did not end", problem)
        self.assertEqual(held.killed, 1)
        self.assertTrue(held.reaped)
        self.assertEqual(self.sent, [])

    def test_unverifiable_exit(self):
        self.ready()
        [problem] = self.settle(Held(), False, lambda pid: True)
        self.assertIn(str(PID), problem)
        self.assertGreaterEqual(self.clock.now, cleanup.GONE_LIMIT)
        self.assertEqual(self.sent, [])

    def test_a_cut_record_is_unverifiable(self):
        self.record('{"argv": [], "pid"')
        [problem] = self.settle(Held(ended=True), False, lambda pid: False)
        self.assertIn("cannot be read", problem)

    def held(self, held, error=None, ready=True, probe=lambda pid: False):
        """One use of held_agent; returns what it raised."""
        try:
            with cleanup.held_agent(self.exe, held, probe=probe, clock=self.clock,
                                    sleep=self.clock.sleep) as run:
                run.ready = ready
                if error is not None:
                    raise error
        except BaseException as raised:
            return raised
        return None

    def test_a_release_that_fails_still_reaps_and_observes(self):
        for stays in (False, True):
            with self.subTest(stays=stays):
                self.ready()
                held, probed, seeded = Held(), [], ValueError("seeded")

                def probe(pid):
                    probed.append(pid)
                    return stays

                full = OSError(errno.ENOSPC, "No space left on device")
                with mock.patch.object(Path, "touch", side_effect=full):
                    raised = self.held(held, seeded, probe=probe)
                self.assertIsInstance(raised, AssertionError)
                self.assertIs(raised.__cause__, seeded)
                self.assertIn("seeded", str(raised))
                self.assertIn("No space left on device", str(raised))
                self.assertEqual("not observed" in str(raised), stays)
                self.assertTrue(held.reaped)
                self.assertEqual(held.killed, 0)
                self.assertEqual(set(probed), {PID})
                self.assertEqual(self.sent, [])

    def test_a_child_that_cannot_be_reaped_is_told(self):
        class Unreapable(Held):
            def wait(self, timeout):
                raise subprocess.TimeoutExpired("noko", timeout)

        self.ready()
        held, probed = Unreapable(), []
        problems = self.settle(held, False, lambda pid: probed.append(pid) or False)
        self.assertEqual(len(problems), 2)
        self.assertIn("was killed", problems[0])
        self.assertIn("not reaped", problems[1])
        self.assertEqual(held.killed, 1)
        self.assertEqual(probed, [PID])

    def test_a_refused_kill_is_still_collected(self):
        class Refused(Held):
            """Its kill is refused. ends: it ends by itself at the second wait."""

            def __init__(self, ends):
                super().__init__()
                self.ends, self.waits = ends, 0

            def wait(self, timeout):
                self.waits += 1
                if self.ends and self.waits == 2:
                    self.ended = self.reaped = True
                    return 0
                raise subprocess.TimeoutExpired("noko", timeout)

            def kill(self):
                self.killed += 1
                raise PermissionError("kill refused")

        for ends, seeded in ((True, ValueError("seeded")), (False, ValueError("seeded")), (True, None)):
            with self.subTest(ends=ends, seeded=seeded):
                self.ready()
                self.release.unlink(missing_ok=True)
                held, probed = Refused(ends), []
                raised = self.held(held, seeded, probe=lambda pid: probed.append(pid) or False)
                self.assertIsInstance(raised, AssertionError)
                self.assertIs(raised.__cause__, seeded)
                told = str(raised)
                self.assertIn("seeded" if seeded else "cleanup", told)
                self.assertIn("did not end", told)
                self.assertIn("could not be killed: kill refused", told)
                self.assertNotIn("was killed", told)
                self.assertEqual("not reaped" in told, not ends)
                self.assertEqual((held.waits, held.killed), (2, 1))
                self.assertEqual(probed, [PID])
                self.assertTrue(self.release.exists())
                self.assertEqual(self.sent, [])

    def test_readiness_needs_a_launch_record(self):
        def never(pid):
            self.fail(f"probed {pid!r}")

        records = [("missing", None), ("empty", ""), ("stdin only", '{"stdin": "x"}\n')]
        for pid in ("true", "0", "-5", '"7"', "7.0", "null", str(2**40)):
            records.append((f"pid {pid}", f'{{"argv": [], "pid": {pid}}}\n'))
        records.append(("no pid", '{"argv": []}\n'))
        for what, text in records:
            for error in (None, ValueError("seeded")):
                with self.subTest(what, error=error):
                    Path(f"{self.exe}.obs").unlink(missing_ok=True)
                    if text is not None:
                        self.record(text)
                    held = Held(ended=True)
                    raised = self.held(held, error, probe=never)
                    self.assertIsInstance(raised, AssertionError)
                    self.assertIn("no complete launch record", str(raised))
                    self.assertIs(raised.__cause__, error)
                    if error is not None:
                        self.assertIn("seeded", str(raised))

    def test_success_needs_a_record_even_without_readiness(self):
        self.assertIn("no complete launch record", str(self.held(Held(ended=True), ready=False)))

    def test_a_valid_launch_before_a_fault_is_still_observed(self):
        self.record(f'{{"argv": [], "pid": {PID}}}\n', '{"argv": [], "pid": true}\n', '{"std')
        probed = []
        problems = self.settle(Held(ended=True), False, lambda pid: probed.append(pid) or False)
        self.assertEqual(len(problems), 2)
        self.assertTrue(all("cannot be read" in p for p in problems))
        self.assertEqual(probed, [PID])

    def test_a_launch_needs_its_argument_list(self):
        for argv in (None, '"x"', "[1]", '["a", null]', "{}", "null"):
            field = "" if argv is None else f'"argv": {argv}, '
            for stays in (False, True):
                with self.subTest(argv=argv, stays=stays):
                    self.record(f'{{{field}"pid": {PID}}}\n', '{"stdin": "x"}\n')
                    probed = []
                    raised = self.held(Held(ended=True), probe=lambda pid: probed.append(pid) or stays)
                    told = str(raised)
                    self.assertIsInstance(raised, AssertionError)
                    self.assertIn("without its argument list", told)
                    self.assertIn("no complete launch record", told)
                    # The number is a valid one, so its end is still observed.
                    self.assertEqual(set(probed), {PID})
                    self.assertEqual("not observed" in told, stays)
                    self.assertEqual(self.sent, [])

    def test_a_child_is_unexpected(self):
        self.record(f'{{"argv": ["-p"], "pid": {PID}}}\n', '{"stdin": "x"}\n', f'{{"child": {PID + 1}}}\n')
        probed = []
        [problem] = self.settle(Held(ended=True), False, lambda pid: probed.append(pid) or False)
        self.assertIn("unexpected child", problem)
        self.assertEqual(probed, [PID, PID + 1])
        self.assertTrue(self.release.exists())
        self.assertEqual(self.sent, [])
        # Also of a run that passed until then.
        self.release.unlink()
        [problem] = self.settle(Held(ended=True), True, lambda pid: False)
        self.assertIn("unexpected child", problem)
        self.assertTrue(self.release.exists())

    def test_a_child_is_no_launch(self):
        for child, observed in ((str(PID), [PID]), ("true", []), ("0", []), ('"7"', [])):
            with self.subTest(child=child):
                self.record(f'{{"child": {child}}}\n')
                probed = []
                # A passed run, which must have a launch on record.
                problems = self.settle(Held(ended=True), True, lambda pid: probed.append(pid) or False)
                self.assertEqual(len(problems), 2)
                self.assertIn("unexpected child", problems[0])
                self.assertIn("no complete launch record", problems[1])
                self.assertEqual(probed, observed)
                self.assertEqual(self.sent, [])

    def test_two_process_numbers_are_no_launch(self):
        self.record(f'{{"argv": [], "pid": {PID + 1}, "pid": {PID + 2}}}\n', f'{{"argv": [], "pid": {PID}}}\n')
        probed = []

        def probe(pid):
            probed.append(pid)
            return pid == PID + 1

        [problem] = self.settle(Held(ended=True), False, probe)
        self.assertIn("a key twice", problem)
        self.assertEqual(probed, [PID])
        self.assertEqual(self.sent, [])

    def test_the_first_failure_stays(self):
        self.ready()
        with self.assertRaisesRegex(AssertionError, "seeded.*not observed"):
            with cleanup.held_agent(self.exe, Held(), probe=lambda pid: True, clock=self.clock,
                                    sleep=self.clock.sleep):
                raise ValueError("seeded")
        with self.assertRaisesRegex(ValueError, "seeded"):
            with cleanup.held_agent(self.exe, Held(), probe=lambda pid: False):
                raise ValueError("seeded")


if __name__ == "__main__":
    unittest.main()
