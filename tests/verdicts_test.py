"""Controls of tests/verdicts.py, tests/owned.py and the harness selectors.

usage: verdicts_test.py

Every child is a private synthetic Python process. No noko binary, network or
user data is used.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.append(str(HERE.parent / "scripts"))
sys.path.append(str(HERE / "graphql_work_control"))
sys.path.append(str(HERE / "specialist_serve"))
import owned  # noqa: E402
import race_verdict  # noqa: E402
import seam_guard  # noqa: E402
import verdicts  # noqa: E402
from verdicts import Rejected  # noqa: E402

TRACE = "/scratch/traces/skip_run.itf.json"
MISMATCH = (TRACE + " step 3 action pass kind STATE_MISMATCH\n  detail: state differs\n"
            "  field skipped: expected 1 actual 0\n")
# Exits 0 only if both controls are refused. Its verdicts are not asserts.
CONTROL = """
import sys, tempfile
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import verdicts
path = Path(tempfile.mkdtemp()) / "source"
path.write_text("a b")
refused = 0
for act in (lambda: verdicts.replace_once(path, "missing", "x", "M"),
            lambda: verdicts.killed("M no-op", 0, "Finished 1 test"),
            ):
    try:
        act()
    except verdicts.Rejected:
        refused += 1
sys.exit(0 if refused == 2 else 9)
"""


def reply(body, status=b"200 OK", length=None):
    body = body if isinstance(body, bytes) else body.encode()
    return (b"HTTP/1.1 " + status + b"\r\nContent-Type: application/json\r\nContent-Length: "
            + str(len(body) if length is None else length).encode() + b"\r\nConnection: close\r\n\r\n" + body)


def confirmed(**changes):
    """The body of a confirmation; changes replaces or adds string fields."""
    fields = {"storeVersion": "6", "revision": "4", "generation": "1", "attempt": "1", "phase": "active",
              "entry": "aa", **changes}
    return json.dumps({"data": {"workHandover": fields}}, separators=(",", ":"))


WANTS = [race_verdict.expected(6, 4, 1, 1, "active", entry) for entry in ("aa", "bb")]
FIRST, SECOND = reply(confirmed()), reply(confirmed(entry="bb"))
STALE_BODY = ('{"data":null,"errors":[{"message":"Resolver failed",'
              '"path":["workHandover"],"extensions":{"code":"RESOLVER"}}]}')
STALE = reply(STALE_BODY)


def python(*args, optimize=False, **kwargs):
    env = dict(os.environ)
    env.pop("PYTHONOPTIMIZE", None)
    if optimize:
        env["PYTHONOPTIMIZE"] = "1"
    return subprocess.run([sys.executable, "-B", *map(str, args)], env=env, capture_output=True, timeout=120,
                          stdin=subprocess.DEVNULL, **kwargs)


class Verdicts(unittest.TestCase):
    def test_controls_fail_with_and_without_optimization(self):
        for optimize in (False, True):
            done = python("-c", CONTROL, HERE, optimize=optimize)
            self.assertEqual(done.returncode, 0, (optimize, done.stderr))

    def test_harnesses_refuse_optimized_startup_before_side_effects(self):
        scripts = ("instance_agents/mutations.py", "research_mesh/mutations.py", "specialist_serve/mutations.py",
                   "specialist_lifecycle/check.py", "specialist_serve/check.py")
        with tempfile.TemporaryDirectory() as scratch:
            for script in scripts:
                done = python(HERE / script, Path(scratch) / "a", Path(scratch) / "b", optimize=True,
                              cwd=scratch)
                self.assertEqual(done.returncode, 1, (script, done.stderr))
                self.assertIn(b"assertions are required", done.stderr, script)
                self.assertEqual(os.listdir(scratch), [], script)

    def test_killed(self):
        verdicts.killed("m", 1, "FAIL A3", "FAIL A3")
        for code, output in ((0, "FAIL A3"), (-11, "FAIL A3"), (1, "compile error")):
            with self.assertRaises(Rejected):
                verdicts.killed("m", code, output, "FAIL A3")

    def test_replay_verdict(self):
        verdicts.replay_rejected(1, MISMATCH, TRACE, "skipped")
        wrong = (
            (-11, MISMATCH, TRACE, "skipped"),
            (3, MISMATCH, TRACE, "skipped"),
            (1, TRACE + " step 0 action - kind DECODE\n  detail: bad\n", TRACE, "skipped"),
            (1, MISMATCH, "/scratch/traces/queue_run.itf.json", "skipped"),
            (1, MISMATCH, TRACE, "queued"),
        )
        for code, output, trace, field in wrong:
            with self.assertRaises(Rejected):
                verdicts.replay_rejected(code, output, trace, field)

    def test_selection(self):
        known = ["A1", "A2"]
        self.assertEqual(verdicts.selection("", known, "x"), known)
        self.assertEqual(verdicts.selection("A2", known, "x"), ["A2"])
        for names in ("A9", "A1,A9", ","):
            with self.assertRaises(Rejected):
                verdicts.selection(names, known, "x")
        cases = [("crash-a", "bin"), ("fault-injection", "fault")]
        self.assertEqual(verdicts.substring_selection(["crash"], cases, "--only"), [("crash-a", "bin")])
        for filters in (["nothing"], ["crash", "nothing"]):
            with self.assertRaises(Rejected):
                verdicts.substring_selection(filters, cases, "--only")

    def test_selectors_stop_the_harnesses_before_setup(self):
        with tempfile.TemporaryDirectory() as scratch:
            run = Path(scratch) / "run"
            cases = (
                ("instance_agents/check.py", "NOKO_INSTANCE_CASES", [run, "/usr/bin/true"], ("Z9", "A1,Z9")),
                ("research_mesh/check.py", "NOKO_RESEARCH_MESH_CASES", [run, run, "/usr/bin/true"],
                 ("Z9", "R1,Z9")),
            )
            for script, variable, args, values in cases:
                for value in values:
                    env = dict(os.environ, **{variable: value})
                    done = subprocess.run([sys.executable, "-B", str(HERE / script), *map(str, args)], env=env,
                                          capture_output=True, timeout=120, stdin=subprocess.DEVNULL)
                    self.assertEqual(done.returncode, 1, (script, value, done.stderr))
                    self.assertIn(b"selects no known case", done.stderr)
                    self.assertFalse(run.exists(), script)
            process = HERE / "hook_intake/process/check.py"
            for only in (["--only", "no-such-case"], ["--only", "fault-injection"]):
                done = python(process, "--debug", "/usr/bin/true", *only, cwd=scratch)
                self.assertEqual(done.returncode, 2, (only, done.stdout, done.stderr))


class Race(unittest.TestCase):
    def test_one_success_and_one_documented_refusal(self):
        self.assertEqual(race_verdict.judge([FIRST, STALE], WANTS), (0, None))
        self.assertEqual(race_verdict.judge([STALE, SECOND], WANTS), (1, None))

    def refused(self, loser):
        winner, why = race_verdict.judge([FIRST, loser], WANTS)
        self.assertIsNone(winner, loser)
        self.assertIsNotNone(why, loser)

    def test_the_refusal_without_a_path_is_the_losing_write(self):
        # The shape that the command itself writes.
        bare = reply(STALE_BODY.replace('"path":["workHandover"],', ""))
        self.assertEqual(race_verdict.judge([FIRST, bare], WANTS), (0, None))
        self.assertEqual(race_verdict.judge([bare, SECOND], WANTS), (1, None))

    def test_only_a_200_resolver_refusal_loses(self):
        forbidden = STALE_BODY.replace('"path":["workHandover"],', "").replace("RESOLVER", "FORBIDDEN")
        losers = [reply(STALE_BODY, status=status)
                  for status in (b"000 Bad", b"100 Continue", b"600 Odd", b"500 Internal Server Error")]
        losers.append(reply(forbidden.replace("Resolver failed", "Forbidden")))
        losers.append(reply(STALE_BODY.replace('"data":null,', "")))
        for loser in losers:
            for replies in ([FIRST, loser], [loser, SECOND]):
                winner, why = race_verdict.judge(replies, WANTS)
                self.assertIsNone(winner, replies)
                self.assertIn("nor a refusal", why, replies)

    def test_a_missing_or_unreadable_reply_is_not_the_losing_write(self):
        for loser in (None, b"", b"not http", reply("<garbage>"), STALE[:-1], reply(b"\xff"),
                      reply(confirmed(), length=1), STALE.replace(b"Content-Length", b"X-Length")):
            self.refused(loser)

    def test_two_wins_or_two_refusals_are_not_a_race(self):
        self.assertIsNone(race_verdict.judge([STALE, STALE], WANTS)[0])
        self.assertIsNone(race_verdict.judge([FIRST, SECOND], WANTS)[0])
        self.assertIsNone(race_verdict.judge([FIRST], WANTS)[0])

    def test_a_partial_confirmation_is_no_confirmation(self):
        # The reply that the old verdict accepted, here completely framed.
        numeric = reply('{"data":{"workHandover":{"storeVersion":6}}}')
        swapped = json.loads(confirmed())["data"]["workHandover"]
        swapped = {name: swapped[name] for name in ("revision", "storeVersion", "generation", "attempt", "phase",
                                                    "entry")}
        short = json.loads(confirmed())["data"]["workHandover"]
        del short["entry"]
        wrong = [numeric, reply(json.dumps({"data": {"workHandover": swapped}})),
                 reply(json.dumps({"data": {"workHandover": short}})),
                 reply(confirmed(storeVersion="7")), reply(confirmed(phase="pending")),
                 reply(confirmed(extra="x")), reply(confirmed(entry="bb")),
                 reply(confirmed().replace('"storeVersion":"6"', '"storeVersion":6')),
                 reply(confirmed().replace('"entry":"aa"', '"entry":"aa","entry":"aa"')),
                 reply(confirmed(), status=b"500 Internal Server Error")]
        for response in wrong:
            self.assertIsNotNone(race_verdict.confirmation(response, WANTS[0]), response)
            self.assertIsNone(race_verdict.judge([response, STALE], WANTS)[0], response)
        self.assertIsNone(race_verdict.confirmation(FIRST, WANTS[0]))


class Fallback:
    """Emergency cleanup of the synthetic children of one setup. It shares no code
    with the owners under test, so that a broken owner stays visible: the tests
    assert exits and closed pipes before this runs. A child is registered as soon
    as it exists."""

    def __init__(self):
        self.children, self.streams, self.homes = [], [], []

    def register(self, process):
        self.children.append(process)
        # The real streams, also if a test puts a substitute in their place.
        self.streams.append([s for s in (process.stdin, process.stdout, process.stderr) if s is not None])
        return process

    def __enter__(self):
        return self

    def __exit__(self, _kind, failure, _trace):
        errors = []

        def attempt(action):
            try:
                action()
            except Exception as error:
                errors.append(f"fallback cleanup: {error!r}")

        # Scripted fixtures, which are no children of this process, end on this.
        for home in self.homes:
            attempt((home / "closed").touch)
        for process, streams in zip(self.children, self.streams):
            if process.returncode is None:
                attempt(process.kill)
                attempt(lambda: process.wait(timeout=60))
                for stream in streams:
                    # The child is gone, so reading what it left does not block.
                    if not stream.closed and stream.readable():
                        attempt(stream.read)
            for stream in streams:
                attempt(stream.close)
        if failure is not None:
            for error in errors:
                failure.add_note(error)
        elif errors:
            raise owned.RaceFailed("; ".join(errors))


def child(keep, code, *args, **kwargs):
    return keep.register(subprocess.Popen([sys.executable, "-B", "-c", code, *map(str, args)],
                                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, **kwargs))


SLEEP = "import time; time.sleep(300)"


# Says its name on stderr, then writes the marker that the test waits for.
SPEAK = ("import pathlib, sys, time; sys.stderr.write(sys.argv[1]); sys.stderr.flush(); "
         "pathlib.Path(sys.argv[2]).write_text('1'); time.sleep(300)")


def speaking(keep, scratch, name, code=SPEAK, limit=60.0, **kwargs):
    marker = Path(scratch) / name
    process = child(keep, code, name + "-diagnostic", marker, **kwargs)
    owned.wait_marker(marker, process, limit=limit)
    return process


class Host:
    def __init__(self, process, fails):
        self.proc, self.fails = process, fails

    def finish(self):
        if self.fails:
            raise OSError("synthetic finish failure")
        return owned.settle(self.proc, 1.0)


class Unclosable:
    closed = False

    def close(self):
        raise OSError("synthetic close failure")


class Ownership(unittest.TestCase):
    def assert_gone(self, process):
        self.assertIsNotNone(process.returncode)
        for stream in (process.stdout, process.stderr):
            self.assertTrue(stream is None or stream.closed)

    def test_a_setup_that_fails_leaves_no_child(self):
        with tempfile.TemporaryDirectory() as scratch:
            # The second launch fails; the first child is already owned.
            with self.assertRaises(FileNotFoundError):
                with Fallback() as keep:
                    speaking(keep, scratch, "first")
                    speaking(keep, scratch, "second", executable=str(Path(scratch) / "absent"))
            self.assertEqual(len(keep.children), 1)
            self.assert_gone(keep.children[0])
            # The marker never appears, so speaking does not return the child.
            with self.assertRaisesRegex(owned.RaceFailed, "no marker"):
                with Fallback() as keep:
                    speaking(keep, scratch, "third")
                    speaking(keep, scratch, "mute", code=SLEEP, limit=0.2)
            self.assertEqual(len(keep.children), 2)
            for process in keep.children:
                self.assert_gone(process)

    def test_a_failing_finish_does_not_skip_the_sibling(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            first, second = speaking(keep, scratch, "first"), speaking(keep, scratch, "second")
            outcomes = owned.finish_hosts([Host(first, True), Host(second, False)])
            (value, error, left), (sibling, none, nothing) = outcomes
            self.assertIsNone(value)
            self.assertIn("synthetic finish failure", error)
            self.assertIn(b"first-diagnostic", left.err)
            self.assertEqual((none, nothing), (None, None))
            self.assertIn(b"second-diagnostic", sibling.err)
            self.assertTrue(sibling.timed_out)
            self.assert_gone(first)
            self.assert_gone(second)

    def test_a_failing_cleanup_step_is_reported_and_the_child_is_reaped(self):
        with Fallback() as keep:
            process = child(keep, SLEEP, stdin=subprocess.PIPE)
            real = process.stdin
            process.stdin = Unclosable()
            try:
                [left] = owned.reap([process], grace=1.0)
            finally:
                real.close()
            self.assertTrue(any("synthetic close failure" in error for error in left.errors), left.errors)
            self.assert_gone(process)

    def test_second_spawn_failure_reaps_the_first(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            started = []

            def first():
                started.append(speaking(keep, scratch, "first"))
                return started[0]

            def second():
                raise OSError("synthetic spawn failure")

            with self.assertRaisesRegex(OSError, "synthetic spawn failure") as caught:
                owned.race_processes([first, second])
            self.assert_gone(started[0])
            notes = " ".join(caught.exception.__notes__)
            self.assertIn("first-diagnostic", notes)
            self.assertIn(f"exit {started[0].returncode}", notes)

    def test_a_writer_timeout_reaps_both(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            started = []

            def stuck():
                started.append(speaking(keep, scratch, "stuck"))
                return started[-1]

            def done():
                started.append(child(keep, "print('done-output')"))
                started[-1].wait(timeout=60)
                return started[-1]

            with self.assertRaisesRegex(owned.RaceFailed, "writer 0 timed out") as caught:
                owned.race_processes([stuck, done], limit=2.0)
            for process in started:
                self.assert_gone(process)
            notes = " ".join(caught.exception.__notes__)
            self.assertIn("stuck-diagnostic", notes)
            self.assertIn("done-output", notes)

    def test_second_thread_start_failure_releases_the_first(self):
        made = []

        class Refusing(threading.Thread):
            def start(self):
                if made:
                    raise RuntimeError("synthetic start failure")
                made.append(self)
                super().start()

        ran = []
        with self.assertRaisesRegex(RuntimeError, "synthetic start failure"):
            owned.race_threads([lambda: ran.append(0), lambda: ran.append(1)], thread_factory=Refusing)
        self.assertFalse(made[0].is_alive())
        self.assertEqual(ran, [])

    def test_a_raising_call_fails_the_race(self):
        def broken():
            raise ConnectionError("synthetic post failure")

        with self.assertRaisesRegex(owned.RaceFailed, "synthetic post failure"):
            owned.race_threads([lambda: b"ok", broken])
        self.assertEqual(owned.race_threads([lambda: 1, lambda: 2]), [1, 2])

    def test_a_stuck_call_is_unblocked_although_one_unblock_fails(self):
        release = threading.Event()
        alive = []

        def stuck():
            alive.append(threading.current_thread())
            release.wait(300)

        def bad():
            raise OSError("synthetic unblock failure")

        with self.assertRaisesRegex(owned.RaceFailed, "did not finish.*0 still run.*synthetic unblock failure"):
            owned.race_threads([stuck, lambda: 1], limit=1.0, unblock=[bad, release.set])
        self.assertFalse(alive[0].is_alive())

    def test_fixtures_end_and_markers_are_bounded(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            home = Path(scratch)
            marker = home / "launch-k"
            code = owned.FIXTURE_PRELUDE + "open(os.path.join(_home, 'launch-k'), 'w').write('1')\ntime.sleep(300)\n"
            process = child(keep, code, env=dict(os.environ, HOME=scratch))
            self.assertEqual(owned.wait_marker(marker, process, limit=60.0), "1")
            with self.assertRaisesRegex(owned.RaceFailed, "no marker"):
                owned.wait_marker(home / "launch-withheld", process, limit=0.2)
            owned.end_fixtures(home)
            self.assertEqual(process.wait(timeout=60), 143)
            self.assertFalse((home / "shutdown").exists())
            self.assertFalse((home / "closed").exists())


# A launched command in the place of noko: it starts one scripted fixture, the
# text of argv[1], and waits for it.
COMMAND = """
import subprocess, sys
subprocess.run([sys.executable, "-B", "-c", sys.argv[1]], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
               stderr=subprocess.DEVNULL)
"""


def fixture(marker):
    """A scripted fixture that reports itself and then waits to be ended. The
    file late would show that it outlived that."""
    report = f"open(os.path.join(_home, {marker!r}), 'w').write(str(os.getpid()))\n" if marker else ""
    return owned.FIXTURE_PRELUDE + report + "time.sleep(300)\nopen(os.path.join(_home, 'late'), 'w')\n"


class Injected(Exception):
    pass


class Launched(unittest.TestCase):
    """The ownership that the lifecycle harness's Agent delegates to."""

    def assert_ended(self, home, process):
        self.assertIsNotNone(process.returncode)
        self.assertTrue(process.stdout.closed and process.stderr.closed)
        self.assertTrue((home / "closed").exists())
        self.assertFalse((home / "late").exists())
        owned.wait_unlocked(home, limit=5.0)

    def launch(self, keep, owner, home, marker):
        keep.homes.append(home)
        return keep.register(owner.start([sys.executable, "-B", "-c", COMMAND, fixture(marker)],
                                         env=dict(os.environ, HOME=str(home))))

    def test_a_failure_after_each_marker_ends_command_and_fixture(self):
        for key in "ctoqu":
            with self.subTest(key=key), tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
                home = Path(scratch)
                with self.assertRaises(Injected):
                    with owned.Launches(home, grace=1.0) as owner:
                        process = self.launch(keep, owner, home, f"launch-{key}")
                        owner.launched(key, process, limit=60.0)
                        if key == "o":
                            # The deliberate orphan: the fixture outlives its command.
                            process.kill()
                        raise Injected()
                self.assert_ended(home, process)

    def test_a_withheld_marker_fails_and_cleans_up(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            home = Path(scratch)
            with self.assertRaisesRegex(owned.RaceFailed, "no marker"):
                with owned.Launches(home, grace=1.0) as owner:
                    process = self.launch(keep, owner, home, None)
                    owner.launched("c", process, limit=1.0)
            self.assert_ended(home, process)

    def test_a_fixture_that_registers_after_the_end_does_nothing(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            home = Path(scratch)
            keep.homes.append(home)
            pause = ("import os, time\n"
                     "open(os.path.join(os.environ['HOME'], 'paused'), 'w').write('1')\n"
                     "while not os.path.exists(os.path.join(os.environ['HOME'], 'go')):\n"
                     "    time.sleep(0.02)\n")
            late = child(keep, pause + fixture("launch-late"), env=dict(os.environ, HOME=scratch))
            try:
                owned.wait_marker(home / "paused", late, limit=60.0)
                with owned.Launches(home, grace=1.0):
                    pass
                (home / "go").write_text("")
                self.assertEqual(late.wait(timeout=60), 143)
                self.assertFalse((home / "launch-late").exists())
                self.assertFalse((home / "late").exists())
            finally:
                owned.reap([late], grace=0.0)


DECLARED = "Spec_Context :: struct {\n\tspecialist_test_hooks: ^Spec_Faults, // = nil\n}\n"
READS = ('x :: proc() {\n\tif ctx.specialist_test_hooks != nil && ctx.specialist_test_hooks.plans == p {}\n'
         '\tread = ctx.specialist_test_hooks.cancel_read\n\t// ctx.specialist_test_hooks = &f\n'
         '\t/* a /* nested */ specialist_test_hooks = x */\n\ts := "specialist_test_hooks = x"\n'
         '\tq := Queue{hooks = ctx.specialist_test_hooks, count = 1}\n}\n')


class Seam_Guard(unittest.TestCase):
    """The guard of the seams of the specialist commands."""

    def test_the_command_sources_pass(self):
        # They include the unrelated assignments to the faults of the manager.
        self.assertEqual(seam_guard.writes(HERE.parent / "odin/cmd/noko"), [])

    def test_only_production_writes_are_found(self):
        injected = (
            "\tctx.specialist_test_hooks = &hooks\n",
            "\tserve.ctx.specialist_test_hooks.plans = a\n",
            "\tctx := Spec_Context{command = c, specialist_test_hooks\n\t\t= &hooks}\n",
            "\tctx.specialist_test_hooks^ = {}\n",
            "\tctx.specialist_test_hooks, n = &hooks, 1\n",
            "\tfill(&ctx.specialist_test_hooks)\n",
        )
        with tempfile.TemporaryDirectory() as scratch:
            sources = Path(scratch)
            (sources / "context.odin").write_text(DECLARED + READS)
            (sources / "seam_test.odin").write_text("\tf.ctx.specialist_test_hooks = &f.faults\n")
            self.assertEqual(seam_guard.writes(sources), [])
            for line in injected:
                (sources / "new.odin").write_text(line)
                self.assertEqual(seam_guard.writes(sources), ["new.odin:1"], line)

    def test_a_missing_or_unreadable_input_fails(self):
        with tempfile.TemporaryDirectory() as scratch:
            sources = Path(scratch)
            for directory in (sources, sources / "absent"):
                with self.assertRaises(seam_guard.Unusable):
                    seam_guard.writes(directory)
            (sources / "context.odin").write_text(DECLARED)
            # A directory with the name of a source cannot be read.
            (sources / "broken.odin").mkdir()
            with self.assertRaises(OSError):
                seam_guard.writes(sources)


if __name__ == "__main__":
    unittest.main()
