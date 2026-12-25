"""Controls of what the five app suites accept as evidence, and of how they end a
held run. Nothing here compiles, starts an Odin program or runs Quint: every
process is a fake and every output is written by hand.

usage: checks_test.py
"""
import importlib.util
import json
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest

ROOT = Path(__file__).resolve().parents[2]
for folder in ("tests/app_shell", "tests/app_topics"):
    sys.path.append(str(ROOT / folder))

import harness  # noqa: E402
import held  # noqa: E402


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


shell = load("control_shell_check", "tests/app_shell/check.py")
runs = load("control_runs_check", "tests/app_runs/check.py")
gate = load("control_instances_gate", "tests/app_instances/gate.py")
workflows = load("control_workflows_check", "tests/app_workflows/check.py")
topics = load("control_topics_check", "tests/app_topics/check.py")


def done(code, out=b"", err=b""):
    return SimpleNamespace(returncode=code, stdout=out, stderr=err)


def big(value):
    return {"#bigint": str(value)}


VIOLATION = b"[violation] Found an issue (12ms at 830 traces/second).\n  x safe\n"
INVARIANT = b"error: Invariant violated\n"

# predicate -> (a final state that shows the seeded defect, states that do not)
DEFECTS = {
    "confirm": (
        shell.sent_before_display,
        {"bad": True, "sent": True, "ev": {"kind": "confirm"}, "shown": big(0), "c": {"run": big(1)}},
        [{"bad": False}, {"sent": False}, {"ev": {"kind": "arm"}}, {"shown": big(1)}]),
    "ask": (
        gate.reposts_answered_key,
        {"post": True, "ev": {"kind": "need", "key": big(11)}, "a": {"asked": big(11)}},
        [{"post": False}, {"ev": {"kind": "outcome", "key": big(11)}}, {"a": {"asked": big(0)}}]),
    "second request": (
        runs.second_request,
        {"queue": [{}], "answers": [{}]},
        [{"answers": []}, {"queue": []}, {"queue": [{}, {}]}]),
    "post before open": (
        runs.posted_before_open,
        {"lastAction": "post", "opened": False},
        [{"opened": True}, {"lastAction": "want"}]),
}


class Verdict(unittest.TestCase):
    def setUp(self):
        self.base = Path(tempfile.mkdtemp()).resolve()
        self.number = 0

    def model(self):
        self.number += 1
        folder = self.base / str(self.number)
        folder.mkdir()
        model = folder / "seeded.qnt"
        model.write_text("")
        return model

    def trace(self, model, state, status="violation", source=None):
        path = model.parent / "seeded-violation.itf.json"
        path.write_text(json.dumps({"#meta": {"status": status, "source": str(source or model)},
                                    "states": [{}, state]}))
        return path

    def test_each_seeded_defect(self):
        for name, (shows, good, others) in DEFECTS.items():
            model = self.model()
            shell.violated(done(1, VIOLATION, INVARIANT), self.trace(model, good), model, shows)
            for change in others:
                model = self.model()
                with self.subTest(name, change=change), self.assertRaises(AssertionError):
                    shell.violated(done(1, VIOLATION, INVARIANT), self.trace(model, {**good, **change}), model, shows)

    def test_every_other_end_is_refused(self):
        shows, good, _ = DEFECTS["post before open"]
        ok = b"[ok] No violation found (12ms at 830 traces/second).\n"
        for what, result in (
                ("a signal", done(-9, VIOLATION, INVARIANT)),
                ("no violation", done(0, ok)),
                ("a tool error", done(1, b"", b"error: Name 'isDue' not found\n")),
                ("contradictory verdicts", done(1, VIOLATION + ok, INVARIANT)),
                ("two violations", done(1, VIOLATION + VIOLATION, INVARIANT)),
                ("another error beside it", done(1, VIOLATION, INVARIANT + b"error: other\n")),
                ("a runtime error on stderr", done(1, VIOLATION, INVARIANT + b"[error] Runtime error (12ms).\n")),
                ("a second violation on stderr", done(1, VIOLATION, INVARIANT + VIOLATION)),
                ("another error on stdout", done(1, VIOLATION + b"error: other\n", INVARIANT)),
                ("switched streams", done(1, INVARIANT, VIOLATION)),
                ("a verdict without the error", done(1, VIOLATION))):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                shell.violated(result, self.trace(model, good), model, shows)

    def test_wrong_or_missing_traces(self):
        shows, good, _ = DEFECTS["post before open"]
        model = self.model()
        with self.assertRaises(AssertionError):
            shell.violated(done(1, VIOLATION, INVARIANT), model.parent / "none.itf.json", model, shows)
        for what, extra in (("a clean trace", {"status": "ok"}), ("another model", {"source": self.base / "a.qnt"})):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                shell.violated(done(1, VIOLATION, INVARIANT), self.trace(model, good, **extra), model, shows)

    def test_the_run_and_a_stale_trace(self):
        shows, good, _ = DEFECTS["post before open"]
        seen = []

        def run(directory, *args, check=True):
            seen.append(args)
            self.trace(model, good)
            return done(1, VIOLATION, INVARIANT)

        model = self.model()
        shell.seeded(model.parent, model, shows, run)
        [args] = seen
        for option in ("--invariant=safe", "--max-samples=20000", "--max-steps=30", "--seed=12345"):
            self.assertIn(option, args)
        # The trace of that run is there now: nothing is run over it.
        with self.assertRaisesRegex(AssertionError, "earlier run"):
            shell.seeded(model.parent, model, shows, run)
        self.assertEqual(len(seen), 1)


class Refusals(unittest.TestCase):
    def test_the_unsynced_package(self):
        hint = b"package: package store not synced to database; run 'noko package sync'\n"
        workflows.require_unsynced(done(1, b"", hint))
        for what, result in (
                ("a signal", done(-11, b"", hint)),
                ("a usage error", done(2, b"", b"usage: noko package run NAME\n")),
                ("a missing dependency", done(1, b"", b"package: missing dependency: lib\n")),
                ("extra stdout", done(1, b"{}\n", hint)),
                ("a cut hint", done(1, b"", hint[:-1])),
                ("a success", done(0, b"", hint))):
            with self.subTest(what), self.assertRaises(AssertionError):
                workflows.require_unsynced(result)

    def test_the_removed_instance(self):
        line = b"noko: instance: NotFound revision=2\n"
        gate.require_removed(done(1, b"", line), 2)
        for what, result in (
                ("a key never made", done(1, b"", b"noko: instance: NotFound\n")),
                ("another revision", done(1, b"", b"noko: instance: NotFound revision=3\n")),
                ("the wrong stream", done(1, line, b"")),
                ("a crash with the text", done(-6, b"", line))):
            with self.subTest(what), self.assertRaises(AssertionError):
                gate.require_removed(result, 2)


def status(drone, state, code=0):
    return done(code, json.dumps({"record": {"id": drone, "state": state}}).encode())


class Drones(unittest.TestCase):
    def test_the_running_row(self):
        listed = "d0 Completed topic:side\nd9 Running topic:other\nd1 Running topic:side\n"
        self.assertEqual(topics.running_row(listed), "d1")
        self.assertIsNone(topics.running_row("d0 Completed topic:side\nd9 Running topic:other\n"))
        self.assertIsNone(topics.running_row(""))
        with self.assertRaises(AssertionError):
            topics.running_row("d1 Running topic:side\nd2 Running topic:side\n")

    def test_one_id_in_all_three(self):
        log = b"Drone: d1\nProgress: Running\ndrone d1 ended: Cancelled\n"
        topics.require_cancelled("d1", 1, log, status("d1", "Cancelled"))
        topics.require_cancelled("d1", 1, b"drone d1 ended: Cancelled: asked\n", status("d1", "Cancelled"))
        for what, code, said, answer in (
                ("a wrong id in the line", 1, log.replace(b"drone d1 ended", b"drone d2 ended"), None),
                ("a second line", 1, log + b"drone d2 ended: Cancelled\n", None),
                ("no cancellation line", 1, b"Drone: d1\n", None),
                ("another end", 1, b"drone d1 ended: Failed_Error\n", None),
                ("a sender that succeeded", 0, log, None),
                ("a sender that was signalled", -2, log, None),
                ("a failed status with valid JSON", 1, log, status("d1", "Cancelled", code=1)),
                ("a wrong id in the record", 1, log, status("d2", "Cancelled")),
                ("another state", 1, log, status("d1", "Completed"))):
            with self.subTest(what), self.assertRaises(AssertionError):
                topics.require_cancelled("d1", code, said, answer or status("d1", "Cancelled"))


class Asked(unittest.TestCase):
    def lines(self):
        return [{"run": 1}, {"run": 1, "attempt": 1}, {"run": 2}, {"run": 2, "attempt": 1},
                {"run": 2, "attempt": 2}, {"run": 3}, {"run": 3, "attempt": 2}]

    def test_every_id_counts(self):
        runs.require_asked(self.lines())
        for index, line in enumerate(self.lines()):
            for key in line:
                for what, value in (("changed", line[key] + 4), ("omitted", None)):
                    lines = self.lines()
                    if value is None:
                        del lines[index][key]
                    else:
                        lines[index][key] = value
                    with self.subTest(what, line=index, key=key), self.assertRaises(AssertionError):
                        runs.require_asked(lines)


class Homes(unittest.TestCase):
    def check(self, accepted=()):
        """require_contained against a driver that refuses every HOME but the
        private child and those named in accepted."""
        base = Path(tempfile.mkdtemp()).resolve()
        homes = []

        def run(command, env=None, **_):
            mode, scratch, home = command[1], command[2], env["HOME"]
            homes.append((mode, home))
            if home == f"{scratch}/home" or home.removeprefix(scratch) in accepted:
                return done(0, b'{"ran":true}\n')
            return done(1, b"", b"driver: HOME refused: Not_Child\n")

        return harness.require_contained("driver", "runs", base, run), homes

    def test_every_case_then_the_private_child(self):
        lines, homes = self.check()
        self.assertEqual(lines, [{"ran": True}])
        self.assertEqual([mode for mode, _ in homes], ["runs"] * 11 + ["session"])
        self.assertEqual(len({home for _, home in homes[:11]}), 11)

    def test_one_accepted_case_fails(self):
        for suffix in ("/link", "/open", "/home/deeper", "/none"):
            with self.subTest(suffix), self.assertRaises(AssertionError):
                self.check(accepted=(suffix,))

    def test_the_link_leaves_the_scratch_folder(self):
        _, scratch, outside = harness.home_cases(Path(tempfile.mkdtemp()).resolve() / "cases")
        self.assertEqual((scratch / "link").resolve(), outside)
        self.assertNotIn(scratch, outside.parents)

    def test_a_wrong_grace_is_refused(self):
        lines = harness.session_lines([(10_000, True)])
        harness.require_sessions(lines, [(10_000, True)])
        for configs in ([(3000, True)], [(10_000, False)]):
            with self.subTest(configs), self.assertRaises(AssertionError):
                harness.require_sessions(lines, configs)


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += max(seconds, 1.0)


class Child:
    """A started noko. ends: by itself, at the second wait, on SIGINT, on kill or
    never. refuses: the signals that cannot be sent ("SIGINT", "kill")."""

    def __init__(self, ends="itself", refuses=()):
        self.ends, self.refuses, self.over, self.sent, self.waits = ends, refuses, False, [], []

    def poll(self):
        return 0 if self.over else None

    def wait(self, timeout):
        if self.ends == "itself" or (self.ends == "at the second wait" and self.waits):
            self.over = True
        self.waits.append((timeout, self.over))
        if not self.over:
            raise subprocess.TimeoutExpired("noko", timeout)

    def send_signal(self, number):
        self.sent.append(number)
        if "SIGINT" in self.refuses:
            raise PermissionError("SIGINT refused")
        if self.ends == "on SIGINT":
            self.over = True

    def kill(self):
        self.sent.append("kill")
        if "kill" in self.refuses:
            raise PermissionError("kill refused")
        if self.ends != "never":
            self.over = True


def launch(pid):
    return json.dumps({"prompt": "q", "argv": [], "pid": pid}).encode() + b"\n"


class Held(unittest.TestCase):
    def setUp(self):
        self.ledger = Path(tempfile.mkdtemp()) / "ledger"
        self.clock = Clock()
        self.probed = []

    def settle(self, child, passed, ready=False, records=launch(100) + launch(200), before=1, alive=0):
        """alive: how many probes of the new launch still find it."""
        if records is not None:
            self.ledger.write_bytes(records)

        def probe(pid):
            self.probed.append(pid)
            return len(self.probed) <= alive

        return held.settle_launch(self.ledger, child, before, passed, ready, probe, self.clock, self.clock.sleep)

    def test_a_passed_run_signals_nothing(self):
        child = Child()
        self.assertEqual(self.settle(child, True, ready=True), [])
        self.assertEqual(child.sent, [])
        # The finished launch before this one is never looked at.
        self.assertEqual(self.probed, [200])

    def test_a_failure_before_readiness_interrupts_first(self):
        child = Child("on SIGINT")
        self.assertEqual(self.settle(child, False, records=launch(100)), [])
        self.assertEqual(child.sent, [signal.SIGINT])

    def test_a_failure_after_readiness_needs_a_new_record(self):
        for what, records in (("only the earlier launch", launch(100)), ("no ledger", None)):
            with self.subTest(what):
                self.ledger = Path(tempfile.mkdtemp()) / "ledger"
                problems = self.settle(Child("on SIGINT"), False, ready=True, records=records)
                self.assertTrue(any("no complete launch record" in p for p in problems), problems)
        self.assertEqual(self.probed, [])

    def test_the_child_is_killed_only_after_the_interrupt(self):
        child = Child("on kill")
        self.assertEqual(self.settle(child, False, ready=True),
                         ["the held noko did not end", "the held noko was killed"])
        self.assertEqual(child.sent, [signal.SIGINT, "kill"])
        child = Child("on SIGINT")
        self.assertEqual(self.settle(child, True, ready=True), ["the held noko did not end"])
        self.assertEqual(child.sent, [signal.SIGINT])

    def test_a_child_that_cannot_be_reaped_is_told(self):
        [first, second] = self.settle(Child("never"), False, ready=True)
        self.assertEqual(first, "the held noko did not end")
        self.assertIn("not reaped", second)
        self.assertEqual(self.probed, [200])

    def failed_body(self, child):
        """The driver fails in a held run after one earlier launch; the problem
        told, and its cause."""
        self.probed = []
        self.ledger.write_bytes(launch(100) + launch(200))

        def probe(pid):
            self.probed.append(pid)
            return False

        with self.assertRaises(AssertionError) as caught:
            with held.held_run(self.ledger, child, 1, probe=probe, clock=self.clock, sleep=self.clock.sleep):
                raise KeyError("the driver failed")
        self.assertIsInstance(caught.exception.__cause__, KeyError)
        self.assertEqual(self.probed, [200])
        return str(caught.exception)

    def test_a_refused_interrupt_is_still_waited_for(self):
        limit = held.REAP_LIMIT
        child = Child("itself", refuses=("SIGINT",))
        told = self.failed_body(child)
        self.assertIn("not interrupted: SIGINT refused", told)
        self.assertNotIn("not reaped", told)
        self.assertEqual((child.sent, child.waits), ([signal.SIGINT], [(limit, True)]))

        child = Child("on kill", refuses=("SIGINT",))
        told = self.failed_body(child)
        self.assertIn("not interrupted", told)
        self.assertIn("was killed", told)
        self.assertEqual((child.sent, child.waits), ([signal.SIGINT, "kill"], [(limit, False), (limit, True)]))

    def test_a_refused_interrupt_after_a_passed_body(self):
        limit = held.REAP_LIMIT
        child = Child("at the second wait", refuses=("SIGINT",))
        problems = self.settle(child, True, ready=True)
        self.assertEqual(problems, ["the held noko did not end",
                                    "the held noko was not interrupted: SIGINT refused"])
        self.assertEqual((child.sent, child.waits), ([signal.SIGINT], [(limit, False), (limit, True)]))

        child = Child("on kill", refuses=("SIGINT",))
        problems = self.settle(child, True, ready=True)
        self.assertEqual(problems[-1], "the held noko was killed")
        self.assertEqual(child.sent, [signal.SIGINT, "kill"])
        self.assertEqual(child.waits, [(limit, False), (limit, False), (limit, True)])

    def test_a_refused_kill_is_still_waited_for(self):
        limit = held.REAP_LIMIT
        child = Child("at the second wait", refuses=("kill",))
        told = self.failed_body(child)
        self.assertIn("could not be killed: kill refused", told)
        self.assertNotIn("not reaped", told)
        self.assertNotIn("was killed", told)
        self.assertEqual(child.waits, [(limit, False), (limit, True)])

        child = Child("never", refuses=("kill",))
        told = self.failed_body(child)
        self.assertIn("could not be killed", told)
        self.assertIn("not reaped", told)
        self.assertEqual(child.waits, [(limit, False), (limit, False)])

    def test_cut_and_malformed_records(self):
        [problem] = self.settle(Child(), True, records=launch(100) + launch(200) + launch(300)[:-1])
        self.assertIn("a cut record", problem)
        self.assertEqual(self.probed, [200])
        for pid in (True, 0, -1, 1 << 31, "7", None):
            with self.subTest(pid=pid):
                self.probed = []
                problems = self.settle(Child(), True, records=launch(100) + launch(pid))
                self.assertEqual(len(problems), 2, problems)
                self.assertEqual(self.probed, [])

    def test_a_delayed_exit_is_waited_for(self):
        self.assertEqual(self.settle(Child(), True, alive=3), [])
        self.assertEqual(self.probed, [200] * 4)
        self.probed = []
        [problem] = self.settle(Child(), True, alive=10 ** 6)
        self.assertIn("exit not observed: [200]", problem)
        self.assertGreaterEqual(self.clock.now, held.GONE_LIMIT)

    def test_the_driver_error_is_kept(self):
        def run(child, records):
            self.ledger.write_bytes(records)
            with held.held_run(self.ledger, child, 0, probe=lambda pid: False, clock=self.clock,
                               sleep=self.clock.sleep):
                raise KeyError("the driver failed")

        with self.assertRaises(KeyError):
            run(Child("on SIGINT"), launch(7))
        with self.assertRaisesRegex(AssertionError, "the driver failed.*killed") as caught:
            run(Child("on kill"), launch(7))
        self.assertIsInstance(caught.exception.__cause__, KeyError)


if __name__ == "__main__":
    unittest.main()
