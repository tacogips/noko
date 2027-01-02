"""Acceptance checks of the bounded parallel runner. No compiler, offline.

usage: python -B tests/parallel/check.py [--against DIR TEST...]

See docs/migration/noko-parallel-checks.md, section 10. --against puts DIR first
on the import path and runs the named tests against the modules found there.
Expected values are written here or computed from event files, never read from
the pool. Synthetic scripts and builds establish control behavior only. The
real gates are evidence only when they run.
"""

import collections
import contextlib
import copy
import importlib.util
import io
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
AGAINST = None
if "--against" in sys.argv:
    at = sys.argv.index("--against")
    AGAINST = sys.argv[at + 1]
    del sys.argv[at : at + 2]
MODULE_PATH = ([AGAINST] if AGAINST else []) + [
    str(HERE),
    str(ROOT / "tests/cli_verification"),
    str(ROOT / "tests/window_verification"),
    str(ROOT / "scripts"),
    str(ROOT / "tests"),
]
sys.path[:0] = MODULE_PATH

import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import matrix  # noqa: E402
import plan as planner  # noqa: E402
import pool  # noqa: E402
import run as window  # noqa: E402
import native_tests  # noqa: E402
import runhost_native  # noqa: E402
import runhost_select  # noqa: E402

PYTHON = sys.executable
RAVEN = ROOT / ".raven/raven"
NAMES = [name for name, _, _ in matrix.TASKS]
OUTCOMES = ("passed", "failed", "stopped", "not run")

# Runs matrix.execute in its own process, with synthetic builds.
RUNNER = r"""
import json, os, sys
from pathlib import Path
spec = json.loads(sys.argv[1])
sys.path[:0] = spec["path"]
import matrix, pool
pool.Control.__init__.__defaults__ = (spec["grace"],)

def builder(argv, cwd, env):
    if spec.get("build_script"):
        status = pool.call(spec["build_argv"], cwd=cwd, env=env)
        if status:
            return status
    product = Path(argv[-1].removeprefix("-out:"))
    product.write_text("synthetic")
    product.chmod(0o755)
    return 0

def journal(line):
    print("journal: " + line, flush=True)
    if spec.get("damage_after") and line.startswith(spec["damage_after"] + " passed"):
        for masters in Path(spec["run_dir"]).glob("cm.*/m"):
            masters.chmod(0o700)
            masters.chmod(0o500)

tasks = tuple((name, script, (("none", "production", "a"),)) for name, script in spec["tasks"])
sys.exit(matrix.execute(tasks, spec["root"], spec["run_dir"], builder=builder,
                        report=lambda line: print(line, flush=True),
                        workers=spec["workers"], journal=journal))
"""

# The process tree that a stop must reach: a child in its own session, a child
# that ignores SIGINT and an orphan whose environment holds only HOME in the run
# directory. Pid files live outside every private directory.
TREE = r"""
import os, signal, subprocess, sys, time
from pathlib import Path
pids = Path(sys.argv[1])
sleep = "import time; time.sleep(120)"
deaf = "import signal, time; signal.signal(signal.SIGINT, signal.SIG_IGN); print('deaf', flush=True); time.sleep(120)"
own = subprocess.Popen([sys.executable, "-c", sleep], start_new_session=True)
ignoring = subprocess.Popen([sys.executable, "-c", deaf], stdout=subprocess.PIPE)
ignoring.stdout.readline()
middle = os.fork()
if middle == 0:
    os.setsid()
    if os.fork() == 0:
        os.execve(sys.executable, [sys.executable, "-c",
            "import os, sys, time; open(sys.argv[1], 'w').write(str(os.getpid())); time.sleep(120)",
            str(pids / "orphan")], {"HOME": os.environ["RAVEN_RUN_DIR"]})
    os._exit(0)
os.waitpid(middle, 0)
(pids / "own").write_text(str(own.pid))
(pids / "deaf").write_text(str(ignoring.pid))
(pids / "tree").write_text(str(os.getpid()))
while not (pids / "orphan").is_file() or not (pids / "orphan").read_text():
    time.sleep(0.05)
(pids / "run").write_text(os.environ["RAVEN_RUN_DIR"])
(pids / "ready").write_text("")
time.sleep(120)
"""
TREE_PIDS = ("own", "deaf", "orphan", "tree")

LEAVE = r"""
import os, sys, time
from pathlib import Path
target = Path(sys.argv[1])
middle = os.fork()
if middle == 0:
    os.setsid()
    if os.fork() == 0:
        os.execv(sys.executable, [sys.executable, "-c",
            "import os, sys, time; open(sys.argv[1], 'w').write(str(os.getpid())); time.sleep(120)",
            str(target)])
    os._exit(0)
os.waitpid(middle, 0)
while not target.is_file() or not target.read_text():
    time.sleep(0.05)
"""


def alive(pid):
    done = subprocess.run(["/bin/ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True)
    state = done.stdout.strip()
    return bool(state) and not state.startswith("Z")


def wait_for(what, seconds=90):
    end = time.monotonic() + seconds
    while not what():
        if time.monotonic() > end:
            raise AssertionError("timed out waiting")
        time.sleep(0.05)


def gone(pid, seconds=10):
    end = time.monotonic() + seconds
    while alive(pid):
        if time.monotonic() > end:
            return False
        time.sleep(0.1)
    return True


class Fixture:
    """A private checkout with synthetic scripts and, unless real, a stand-in for Raven."""

    def __init__(self, case, real=False):
        temporary = tempfile.TemporaryDirectory(prefix="pc ")
        case.addCleanup(temporary.cleanup)
        self.case = case
        self.base = Path(temporary.name).resolve()
        self.events = self.base / "events"
        self.events.mkdir()
        self.pids = self.base / "pids"
        self.pids.mkdir()
        self.root = ROOT if real else self.base / "check out"
        self.scripts = self.base / "scripts"
        self.scripts.mkdir()
        self.run_dir = self.base / "outer run"
        self.run_dir.mkdir(mode=0o700)
        if not real:
            (self.root / ".raven").mkdir(parents=True)
            raven = self.root / ".raven/raven"
            raven.write_text('#!/bin/sh\nshift 3\nexec "$@"\n')
            raven.chmod(0o755)
        (self.base / "tree.py").write_text(TREE)
        (self.base / "leave.py").write_text(LEAVE)
        (self.base / "runner.py").write_text(RUNNER)
        self.tasks = []
        case.addCleanup(self.clean)

    def clean(self):
        """Also after a failure or a mutant: nothing of this fixture stays alive."""
        for path in self.pids.iterdir():
            if path.name in TREE_PIDS or path.name.startswith("left"):
                text = path.read_text()
                if text and alive(int(text)):
                    with contextlib.suppress(ProcessLookupError):
                        os.kill(int(text), signal.SIGKILL)
        for path in self.pids.glob("run*"):
            run = Path(path.read_text())
            if re.fullmatch(r"run\.[0-9a-f]{16}", run.name) and run.parent == (ROOT / ".raven").resolve():
                shutil.rmtree(run, ignore_errors=True)
        for masters in self.run_dir.glob("cm.*/m"):
            masters.chmod(0o700)

    def script(self, name, body):
        """The script name is the task name. EVENTS and PIDS are set for the body."""
        path = self.scripts / f"{len(self.tasks)}.sh"
        path.write_text(
            f"set -eu\nEVENTS='{self.events}'\nPIDS='{self.pids}'\nBASE='{self.base}'\n"
            f"PYTHON='{PYTHON}'\n" + body
        )
        # matrix joins the script below the checkout; an absolute path replaces it.
        self.tasks.append((name, str(path)))

    def spec(self, workers=2, grace=1.5, **extra):
        return dict(
            path=MODULE_PATH, root=str(self.root), run_dir=str(self.run_dir), tasks=self.tasks,
            workers=workers, grace=grace, **extra,
        )

    def command(self, spec):
        return [PYTHON, "-B", str(self.base / "runner.py"), json.dumps(spec)]

    def env(self):
        env = dict(os.environ, RAVEN_RUN_DIR=str(self.run_dir))
        env.pop(pool.WORKERS_VARIABLE, None)
        return env

    def run(self, **spec):
        done = subprocess.run(
            self.command(self.spec(**spec)), capture_output=True, env=self.env(), timeout=180
        )
        return done.returncode, done.stdout.decode(), done.stderr.decode()


def results(out):
    """The result lines of the tasks. Those of the builds are left out."""
    found = {}
    for line in out.splitlines():
        if not line.startswith("journal: result ") or line.startswith("journal: result build "):
            continue
        rest = line.removeprefix("journal: result ")
        outcome = next(o for o in sorted(OUTCOMES, key=len, reverse=True) if rest.endswith(" " + o))
        found[rest.removesuffix(" " + outcome)] = outcome
    return found


def block(out, name):
    begin, end = f"==== begin {name} ====\n", f"==== end {name} ====\n"
    assert out.count(begin) == 1 and out.count(end) == 1, name
    return out.partition(begin)[2].partition(end)[0]


def wait_events(count, prefix):
    """Shell text that waits until count event files with the prefix exist."""
    return (
        f'while [ "$(ls "$EVENTS" | grep -c "^{prefix}")" -lt {count} ]; do sleep 0.1; done\n'
    )


# ---- T1: the schedule, over every order of events ------------------------------------------------


class Walk:
    def __init__(self, case, names, needs, workers, keep_going):
        self.case, self.names, self.needs = case, names, needs
        self.workers, self.keep_going = workers, keep_going
        self.states = 0

    def start(self):
        jobs = [pool.Job(n, lambda: 0, needs=self.needs.get(n, ())) for n in self.names]
        schedule = pool.Schedule(jobs, self.workers, self.keep_going)
        self.walk(schedule, frozenset(), {}, [], False, False)

    def walk(self, schedule, running, ended, started, signalled, failed):
        case, where = self.case, (self.names, self.needs, self.workers, self.keep_going, started, ended)
        self.states += 1
        case.assertLessEqual(len(running), self.workers, where)  # I1
        if self.workers == 1:  # I2
            case.assertEqual(started, sorted(started, key=self.names.index), where)
        choices = 0
        probe = copy.deepcopy(schedule)
        name = probe.next()
        ready = [
            n for n in self.names
            if n not in running and n not in ended
            and all((d in ended) if self.keep_going else ended.get(d) == "passed"
                    for d in self.needs.get(n, ()))
        ]
        halted = signalled or (failed and not self.keep_going)
        if name is not None:
            choices += 1
            case.assertIn(name, ready, where)  # I3
            case.assertFalse(halted, where)  # I4
            self.walk(probe, running | {name}, ended, started + [name], signalled, failed)
        elif not halted and len(running) < self.workers:
            case.assertEqual(ready, [], where)
        for job in sorted(running):
            for outcome in ("passed", "failed", "stopped"):
                after = copy.deepcopy(schedule)
                after.finish(job, outcome, 5 if outcome == "failed" else int(outcome == "stopped"))
                choices += 1
                self.walk(after, running - {job}, {**ended, job: outcome}, started, signalled,
                          failed or outcome == "failed")
        if not signalled and choices:
            after = copy.deepcopy(schedule)
            after.stop(130)
            self.walk(after, running, ended, started, True, failed)
        if not running and name is None:
            case.assertTrue(schedule.done, where)
            outcomes = schedule.outcomes
            case.assertEqual(list(outcomes), self.names, where)  # I5
            for job, outcome in outcomes.items():
                case.assertEqual(outcome, ended.get(job, "not run"), where)
                case.assertIn(outcome, OUTCOMES, where)
            everything = all(o == "passed" for o in outcomes.values())
            if everything and not signalled:
                case.assertEqual(schedule.status, 0, where)  # I6
            elif not everything:
                case.assertNotEqual(schedule.status, 0, where)


class Plans(unittest.TestCase):
    def test_t1_schedule_every_interleaving(self):
        for count in (1, 2, 3, 4):
            names = ["a", "b", "c", "d"][:count]
            variants = [{}]
            if count >= 3:
                variants.append({"c": ("a",)})
            if count == 4:
                variants.append({"c": ("a", "b"), "d": ("c",)})
            for needs in variants:
                for workers in (1, 2, 3):
                    for keep_going in (False, True):
                        walk = Walk(self, names, needs, workers, keep_going)
                        walk.start()
                        self.assertGreater(walk.states, count)
        for bad in ([pool.Job("a", int), pool.Job("a", int)], [pool.Job("a", int, needs=("z",))],
                    [pool.Job("a", int, needs=("b",)), pool.Job("b", int, needs=("a",))]):
            with self.assertRaises(ValueError):
                pool.Schedule(bad, 2)
        schedule = pool.Schedule([pool.Job("a", int)], 1)
        schedule.next()
        schedule.finish("a", "passed")
        with self.assertRaises(ValueError):
            schedule.finish("a", "passed")
        # "first" reorders only with more than one worker.
        for workers, wanted in ((1, "a"), (2, "b")):
            jobs = [pool.Job("a", int), pool.Job("b", int, first=True)]
            self.assertEqual(pool.Schedule(jobs, workers).next(), wanted)

    def test_t2_worker_count(self):
        for cpus, wanted in ((1, 1), (2, 1), (3, 1), (6, 2), (8, 2), (10, 2), (64, 2)):
            self.assertEqual(pool.worker_count({}, cpus), wanted, cpus)
            self.assertEqual(pool.worker_count({"NOKO_CHECK_WORKERS": ""}, cpus), wanted, cpus)
        for value in ("1", "2"):
            self.assertEqual(pool.worker_count({"NOKO_CHECK_WORKERS": value}, 64), int(value))
        for value in ("0", "3", "4", "5", "02", "04", "-1", "two", " 2"):
            with contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit) as out:
                pool.worker_count({"NOKO_CHECK_WORKERS": value}, 8)
            self.assertEqual(out.exception.code, 2, value)
            self.assertIn("NOKO_CHECK_WORKERS", err.getvalue())
        # A caller's own number is bounded too, before anything starts.
        for workers in (0, 3, 4):
            started = []
            job = pool.Job("a", lambda: started.append(1) or 0)
            with pool.Control() as control, self.assertRaises(ValueError):
                pool.run_jobs([job], workers, control)
            self.assertEqual(started, [], workers)


class Tasks(unittest.TestCase):
    def test_t3_two_run_together(self):
        """Four queued scripts in pairs: each waits until its partner has started."""
        for workers, wanted in ((2, 0), (1, 4)):
            fixture = Fixture(self)
            for number in range(4):
                partner = f'"$EVENTS/in{number ^ 1}"'
                fixture.script(
                    f"task{number}",
                    f'echo + >> "$BASE/active"\necho "${{NOKO_CHECK_WORKERS-unset}}" >> "$BASE/nested"\n'
                    f'touch "$EVENTS/in{number}"\n'
                    f'for i in $(seq 100); do [ -e {partner} ] && break; sleep 0.1; done\n'
                    f'[ -e {partner} ] || exit 4\nsleep 0.5\necho - >> "$BASE/active"\n',
                )
            status, out, err = fixture.run(workers=workers)
            self.assertEqual(status, wanted, (workers, out, err))
            if status:
                continue
            self.assertEqual(set(results(out).values()), {"passed"})
            now = peak = 0
            for edge in (fixture.base / "active").read_text().split():
                now += 1 if edge == "+" else -1
                peak = max(peak, now)
            self.assertEqual(peak, 2)
            self.assertEqual((fixture.base / "nested").read_text().split(), ["1"] * 4)
            builds = [line for line in out.splitlines() if line.startswith("journal: result build ")]
            self.assertEqual(len(builds), 1, out)
        for workers in (3, 4):
            fixture = Fixture(self)
            fixture.script("never", 'touch "$EVENTS/ran"\n')
            status, out, err = fixture.run(workers=workers)
            self.assertNotEqual(status, 0, (workers, out, err))
            self.assertEqual(list(fixture.events.iterdir()), [], workers)

    def test_t4_one_worker_keeps_the_old_order(self):
        fixture = Fixture(self)
        for name in NAMES:
            fixture.script(
                name,
                f'echo "start {name}" >> "$BASE/order"\nsleep 0.1\necho "end {name}" >> "$BASE/order"\n',
            )
        status, out, err = fixture.run(workers=1)
        self.assertEqual(status, 0, (out, err))
        self.assertEqual(
            (fixture.base / "order").read_text().splitlines(),
            [f"{edge} {name}" for name in NAMES for edge in ("start", "end")],
        )

    def test_t5_first_failure(self):
        fixture = Fixture(self)
        for number, name in enumerate(NAMES, 1):
            body = f'touch "$EVENTS/started{number}"\n'
            if number == 2:
                body += wait_events(2, "started") + "exit 9\n"
            elif number == 1:
                body += "exec sleep 120\n"
            fixture.script(name, body)
        status, out, err = fixture.run(workers=2)
        self.assertEqual(status, 9, (out, err))
        wanted = dict.fromkeys(NAMES, "not run")
        wanted[NAMES[1]] = "failed"
        wanted[NAMES[0]] = "stopped"
        self.assertEqual(results(out), wanted, out)
        self.assertEqual(sorted(p.name for p in fixture.events.iterdir()),
                         ["started1", "started2"])

    def test_t6_finished_tasks_stay_passed(self):
        fixture = Fixture(self)
        fixture.script("early", 'touch "$EVENTS/done"\n')
        fixture.script("late", wait_events(1, "done") + "sleep 3\nexit 6\n")
        status, out, err = fixture.run(workers=2)
        self.assertEqual(status, 6, (out, err))
        self.assertEqual(results(out), {"early": "passed", "late": "failed"})

    def test_t9_output_is_whole(self):
        fixture = Fixture(self)
        lines = 'import sys\nfor i in range(20000): sys.stdout.write(f"{sys.argv[1]} {i}" + ("" if i == 19999 and sys.argv[1] == "open" else "\\n"))\n'
        (fixture.base / "lines.py").write_text(lines)
        for name, tail in (("passes", ""), ("open", ""),
                           ("fails", wait_events(4, "wrote") + "exit 5\n"), ("stops", "exec sleep 120\n")):
            fixture.script(
                name, f'"$PYTHON" "$BASE/lines.py" {name}\ntouch "$EVENTS/wrote-{name}"\n' + tail
            )
        status, out, err = fixture.run(workers=2)
        self.assertEqual(status, 5, err)
        self.assertEqual(results(out), {"passes": "passed", "fails": "failed",
                                        "stops": "stopped", "open": "passed"})
        for name in ("passes", "fails", "stops", "open"):
            self.assertEqual(block(out, name).splitlines(),
                             [f"{name} {i}" for i in range(20000)], name)

    def test_t10_masters(self):
        master = '"$1/production-none"'
        changes = {
            "change": f'chmod u+w {master}\necho x >> {master}\nchmod 0555 {master}\n',
            "add": 'chmod u+w "$1"\ntouch "$1/extra"\nchmod 0500 "$1"\n',
            "relink": f'ln {master} "$BASE/link"\n',
            "chmod": f"chmod 0755 {master}\n",
        }
        for label, change in changes.items():
            for exit_code, wanted in ((0, 1), (9, 9)):
                with self.subTest(label=label, exit=exit_code):
                    fixture = Fixture(self)
                    fixture.script(
                        "damages", wait_events(1, "up") + change + f"exit {exit_code}\n"
                    )
                    for number in range(3):
                        fixture.script(f"other{number}", f'touch "$EVENTS/up{number}"\nexec sleep 120\n')
                    status, out, err = fixture.run(workers=2)
                    self.assertEqual(status, wanted, (out, err))
                    self.assertIn("journal: masters changed\n", out)
                    if exit_code:
                        self.assertIn("masters changed after damages, also running: other0", out)
                    else:
                        self.assertIn("cli-matrix: failure master-changed status=1", out)
        with self.subTest("seen only by the final comparison"):
            fixture = Fixture(self)
            fixture.script("only", "true\n")
            status, out, err = fixture.run(workers=2, damage_after="only")
            self.assertEqual(status, 1, (out, err))
            self.assertIn("journal: masters changed\n", out)
        with self.subTest("unchanged"):
            fixture = Fixture(self)
            fixture.script("only", "true\n")
            status, out, err = fixture.run(workers=2)
            self.assertEqual(status, 0, (out, err))
            self.assertIn("journal: masters unchanged\n", out)

    def test_t11_leftover_is_removed_and_counted(self):
        fixture = Fixture(self)
        fixture.script("leaves", '"$PYTHON" "$BASE/leave.py" "$PIDS/left"\n')
        status, out, err = fixture.run(workers=2)
        self.assertEqual(status, 0, (out, err))
        self.assertEqual(results(out), {"leaves": "passed"})
        self.assertRegex(out, r"journal: leaves passed status=0 seconds=\S+ leftover=1\n")
        self.assertTrue(gone(int((fixture.pids / "left").read_text())))


class Stops(unittest.TestCase):
    TREE_BODY = '"$PYTHON" "$BASE/tree.py" "$PIDS"\n'

    def assert_all_gone(self, fixture):
        for name in TREE_PIDS:
            self.assertTrue(gone(int((fixture.pids / name).read_text())), f"{name} is alive")

    def ready(self, fixture):
        wait_for(lambda: (fixture.pids / "ready").is_file())
        for name in TREE_PIDS:
            self.assertTrue(alive(int((fixture.pids / name).read_text())), name)

    def test_t7_stop_reaches_every_process(self):
        self.assertTrue(RAVEN.is_file(), "run through mise: .raven/raven is missing")
        fixture = Fixture(self, real=True)
        fixture.script("tree", self.TREE_BODY)
        fixture.script("fails", f'while [ ! -e "$PIDS/ready" ]; do sleep 0.1; done\nsleep 1\nexit 7\n')
        status, out, err = fixture.run(workers=2)
        self.assertEqual(status, 7, (out, err))
        self.assertEqual(results(out), {"tree": "stopped", "fails": "failed"})
        self.assert_all_gone(fixture)

    def interrupt(self, number, during, closed=False):
        fixture = Fixture(self, real=True)
        extra = {}
        if during == "builds":
            build = fixture.base / "build.sh"
            build.write_text(
                f"set -eu\nPYTHON='{PYTHON}'\nBASE='{fixture.base}'\nPIDS='{fixture.pids}'\n" + self.TREE_BODY
            )
            extra = {"build_script": True,
                     "build_argv": [str(RAVEN), "builds", "run", "--", "sh", "-e", str(build)]}
            fixture.script("never", "true\n")
        else:
            fixture.script("tree", self.TREE_BODY)
        runner = subprocess.Popen(
            fixture.command(fixture.spec(workers=2, **extra)), env=fixture.env(),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
        )
        self.addCleanup(lambda: runner.poll() is None and runner.kill())
        self.ready(fixture)
        if closed:
            runner.stdout.close()
        runner.send_signal(number)
        if closed:
            err = runner.stderr.read()
            out = b""
            runner.wait(120)
        else:
            out, err = runner.communicate(timeout=120)
        self.assertEqual(runner.returncode, 128 + number, (out, err))
        self.assert_all_gone(fixture)
        masters = list(fixture.run_dir.glob("cm.*/m"))
        self.assertEqual(len(masters), 1)
        self.assertEqual(masters[0].stat().st_mode & 0o777, 0o700)

    def test_t8_interrupt(self):
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            for during in ("builds", "tasks"):
                with self.subTest(signal=number.name, during=during):
                    self.interrupt(number, during)
        with self.subTest("closed output"):
            self.interrupt(signal.SIGINT, "tasks", closed=True)

    def test_t12_foreign_processes_are_untouched(self):
        fixture = Fixture(self)
        mine, other = fixture.base / "t1", fixture.base / "t10"
        sleepers = {}
        for name, temp in (("mine", mine), ("other", other)):
            temp.mkdir()
            sleepers[name] = subprocess.Popen(
                [PYTHON, "-c", "print('up', flush=True); import time; time.sleep(120)"],
                env=dict(os.environ, TMPDIR=str(temp)), stdout=subprocess.PIPE,
                start_new_session=True,
            )
            self.addCleanup(sleepers[name].wait)
            self.addCleanup(sleepers[name].kill)
            sleepers[name].stdout.readline()
            self.addCleanup(sleepers[name].stdout.close)
        rows = pool.table()
        found = pool.members(rows, 0, set(), [str(mine)])
        self.assertIn(sleepers["mine"].pid, found)
        self.assertNotIn(sleepers["other"].pid, found)
        # Even when everything seems to match, never the runner, its group or ancestors.
        parents = {row[0]: row[1] for row in rows}
        ancestors, pid = set(), os.getpid()
        while pid > 1 and pid not in ancestors:
            ancestors.add(pid)
            pid = parents.get(pid, 0)
        found = pool.members(rows, os.getpid(), {os.getpgrp()}, [os.environ["HOME"]])
        self.assertFalse(found & ancestors)
        self.assertFalse(found & {row[0] for row in rows if row[2] == os.getpgrp()})


class Windows(unittest.TestCase):
    AUDIT = "axiom audit ok: x (3 declarations, 2 theorems, only propext/Classical.choice/Quot.sound)\n"

    def execute(self, workers, fail=None, *, first_arrival=None):
        calls, events, lock = [], [], threading.Lock()
        steps = planner.plan("windows")
        priority = [s for s in steps if s.phase in window.FIRST and s.kind != "reuse"]
        self.assertEqual(len(priority), 2)
        ordinary, held = priority
        target = next(s for s in steps if held.output in s.needs and "fault_check.py" in s.phase)
        sentinel = next(s for s in steps if s.kind == "require")
        controlled = first_arrival is not None
        if controlled:
            earlier = [s for s in steps if s.output in target.needs and s not in priority]
            # Earlier-mode producers must already exist before the target can be a candidate.
            steps = earlier + [ordinary, held, target, sentinel]
        entered = threading.Barrier(2, timeout=15)
        arrived, release = threading.Event(), threading.Event()

        def runner(argv, cwd, capture):
            with lock:
                calls.append(tuple(argv))
            builds = argv[:2] == ["odin", "build"]
            if builds and argv[-1] != fail:
                Path(argv[-1].removeprefix("-out:")).write_bytes(b"x")
            for arg in argv:
                if arg.startswith("-define:ODIN_TEST_JSON_REPORT="):
                    package = Path(argv[2]).name
                    names = window.FOCUSED if package == "flowcore" else window.HOST
                    rows = [dict(name=name.split(".")[1], success=True, start_time=1, end_time=2)
                            for name in names]
                    Path(arg.split("=", 1)[1]).write_text(json.dumps(
                        dict(total=len(rows), success=len(rows), packages={package: rows})))
            if argv[1:3] == ["lean", "prove"]:
                out = self.AUDIT
            else:
                out = "Finished 11 tests in 1s. All tests were successful.\n" if capture else ""
            return (1 if builds and argv[-1] == fail else 0), out

        class Recording(window.Executor):
            def step(self, step):
                if workers == 2 and fail is None and step in priority:
                    if controlled and step != first_arrival and not arrived.wait(15):
                        raise window.Failure("priority arrival was never acknowledged")
                with lock:
                    events.append(("start", step))
                try:
                    if workers == 2 and fail is None and step in priority:
                        if step == first_arrival:
                            arrived.set()
                        try:
                            entered.wait()
                        except threading.BrokenBarrierError as error:
                            raise window.Failure("priority build barrier broke") from error
                    if controlled and step == held and not release.wait(15):
                        raise window.Failure("driver release was never acknowledged")
                    if controlled and step == target and not release.is_set():
                        try:
                            super().step(step)
                        except window.Failure as error:
                            if str(error) != f"{held.output} was not built by this run":
                                raise
                            raise window.Failure(
                                f"consumer started before producer ended: {target.phase} before {held.phase}: {error}"
                            ) from error
                        raise window.Failure("consumer bypassed the missing-output guard")
                    super().step(step)
                finally:
                    if controlled and step in (sentinel, target):
                        release.set()
                with lock:
                    events.append(("end", step))

        with tempfile.TemporaryDirectory(dir=os.environ.get("RAVEN_RUN_DIR") or None) as work, \
                contextlib.redirect_stdout(io.StringIO()):
            executor = Recording(ROOT, work, runner, lambda root: "same", workers=workers)
            failure = None
            if fail:
                fail = fail.replace("{work}", work)
            try:
                if controlled:
                    # Preserve real outputs from earlier modes without occupying a priority worker.
                    for step in earlier:
                        executor.step(step)
                    steps = steps[len(earlier):]
                executor.execute(steps)
            except window.Failure as error:
                failure = error
            return steps, [tuple(a.replace(work, "{work}") for a in c) for c in calls], events, failure

    def test_t13_suite_jobs_need_their_producers(self):
        """The jobs themselves, without running one: a timed run can hide a lost edge."""
        steps = planner.plan("windows")
        producers = {s.output: s.phase for s in steps if s.output and s.kind != "reuse"}
        shared = {s.share: s.phase for s in steps if s.share and s.kind != "reuse"}
        expected = {}
        for step in steps:
            wanted = set()
            for needed in step.needs:
                self.assertIn(needed, producers, "a suite needs what nothing builds")
                wanted.add(producers[needed])
            if step.kind == "reuse":
                self.assertIn(step.share, shared, "a reuse has no producer")
                wanted.add(shared[step.share])
            expected[step.phase] = wanted
        # No directory is made: jobs only names one for each job.
        with mock.patch("tempfile.mkdtemp", return_value="unused"):
            jobs = window.Executor(ROOT, "unused").jobs(steps, None, [])
        self.assertEqual([job.name for job in jobs], [step.phase for step in steps])
        self.assertEqual({job.name: set(job.needs) for job in jobs}, expected,
                         "missing suite dependencies")
        outputs = [needed for step in steps for needed in step.needs]
        self.assertTrue([n for n in outputs if not n.startswith("driver-")], "no ordinary suite")
        self.assertTrue([n for n in outputs if n.startswith("driver-")], "no driver suite")
        self.assertTrue([s for s in steps if s.kind == "reuse"], "nothing is reused")

    def test_t13_windows_plan_in_parallel(self):
        priority = [s for s in planner.plan("windows") if s.phase in window.FIRST and s.kind != "reuse"]
        failures = []
        for arrival in priority:
            _, _, events, failure = self.execute(2, first_arrival=arrival)
            if failure is not None:
                failures.append(f"{arrival.phase} entered first: {failure}")
                continue
            starts = [step for edge, step in events if edge == "start" and step in priority]
            self.assertEqual(starts, [arrival, next(step for step in priority if step != arrival)])
            driver_end = next(i for i, (edge, step) in enumerate(events) if edge == "end" and step == priority[1])
            consumer_start = next(i for i, (edge, step) in enumerate(events)
                                  if edge == "start" and priority[1].output in step.needs)
            self.assertLess(driver_end, consumer_start)
        self.assertEqual(failures, [])
        steps, serial, _, failure = self.execute(1)
        self.assertIsNone(failure)
        _, parallel, events, failure = self.execute(2)
        self.assertIsNone(failure)
        self.assertEqual(collections.Counter(parallel), collections.Counter(serial))
        now = peak = 0
        for edge, _ in events:
            now += 1 if edge == "start" else -1
            peak = max(peak, now)
        self.assertEqual(peak, 2)
        where = {(edge, step.phase): at for at, (edge, step) in enumerate(events)}
        producers = {s.output: s for s in steps if s.output and s.kind != "reuse"}
        shared = {s.share: s for s in steps if s.share and s.kind != "reuse"}
        for step in steps:
            for needed in step.needs:
                self.assertLess(where["end", producers[needed].phase], where["start", step.phase])
            if step.kind == "reuse":
                self.assertLess(where["end", shared[step.share].phase], where["start", step.phase])
        _, _, events, failure = self.execute(2, fail="-out:{work}/debug/noko")
        self.assertIsNotNone(failure)
        self.assertIn("compile noko debug", str(failure))
        started = [step for edge, step in events if edge == "start"]
        self.assertFalse([s.phase for s in started if "debug/noko" in s.needs])


def document_check():
    spec = importlib.util.spec_from_file_location("documentcli_check", ROOT / "tests/documentcli/check.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Wiring(unittest.TestCase):
    TASK = (
        "set -eu\n"
        "python -B tests/parallel/check.py\n"
        "python -B tests/cli_verification/check.py\n"
        "python -B tests/window_verification/check.py\n"
        "python -B tests/runhost_visibility.py\n"
    )

    def test_t14_wiring(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        task = tasks["verify:parallel-checks"]
        self.assertEqual(task["run"], self.TASK)
        self.assertEqual(task["depends"], ["noko:raven"])
        self.assertEqual(task["shell"], ".raven/raven builds run -- sh -e -c")
        self.assertEqual(tasks["test"]["depends"].count("verify:parallel-checks"), 1)
        self.assertIn("python -B tests/runhost_native.py", tasks["test:runhost"]["run"].splitlines())
        self.assertNotIn("odin test", tasks["test:runhost"]["run"])
        vet = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,documentcli,connector_catalog"
        source = ROOT / "odin/cmd/noko"
        helper = str(ROOT / "scripts" / ("noko_artifact" + ".py"))

        def plain(*flags):
            return ["odin", "build", source, "-vet", vet, *flags]

        def wrapped(*flags):
            return ["python", "-IB", helper, "build", "--", *plain(*flags)]

        work = Path("/w")
        for controls, release, faults, modes, tool in (
            ("", "", False, ("none",), "-o:none"),
            ("1", "", True, ("none",), "-o:none"),
            ("", "1", True, ("none", "speed"), "-o:speed"),
        ):
            with self.subTest(controls=controls, release=release), mock.patch.dict(
                    os.environ, {"ODIN_CHECK_CONTROLS": controls, "ODIN_CHECK_RELEASE": release}):
                self.assertIs(check_modes.controls(), faults)
                self.assertEqual(tuple(runhost_native.modes()), modes)
                # Only the default run's -o:none build does without the device flush.
                common = ["-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                          "-define:ODIN_TEST_LOG_STATE_CHANGES=true"]
                unoptimized = ["odin", "build", "/c/odin/runhost", "-build-mode:test", "-vet", "-o:none", *common]
                if release:
                    expected = [[*unoptimized, "-out:/w/none"]]
                    expected.append(["odin", "build", "/c/odin/runhost", "-build-mode:test", "-vet", "-o:speed",
                                     *common, "-out:/w/speed"])
                else:
                    expected = [[*unoptimized, "-define:NOKO_TEST_FULL_FLUSH=false", "-out:/w/none"]]
                self.assertEqual(
                    [runhost_native.build("/c/odin/runhost", "/w", mode) for mode in runhost_native.modes()],
                    expected,
                )
                self.assertEqual([runhost_native.run("/w", mode) for mode in runhost_native.modes()],
                                 [[f"/w/{mode}"] for mode in modes])
                builds = [("noko-build-none", wrapped("-o:none", "-debug", "-out:/w/noko-none"))]
                if release:
                    builds.append(("noko-build-speed", wrapped("-o:speed", "-out:/w/noko-speed")))
                if check_modes.controls():
                    builds += [
                        ("noko-build-grant_bypass",
                         plain(tool, "-define:CATALOG_MUTANT=grant_bypass", "-out:/w/noko-grant_bypass")),
                        ("noko-build-failure_exit_zero",
                         plain(tool, "-define:DOCUMENTCLI_MUTANT=failure_exit_zero",
                               "-out:/w/noko-failure_exit_zero")),
                    ]
                self.assertEqual(document_check().noko_builds(work), builds)


SHARED_PATTERNS = (
    r"\.bind\(",
    r"\.listen\(",
    r"gettempdir",
    r"""(?:open|write_text|write_bytes|mkdir|makedirs)\(\s*f?["']/tmp/""",
    r"""["']\.raven["']\)?\s*/\s*["'][\w-]+\.[a-z]+["']""",
)


def test_report(names, states=None, code=0):
    """The output of a run whose tests ended with these states."""
    states = ["Successful"] * len(names) if states is None else states
    lines = [f"Test #{at} {name} changed state to {state}." for at, (name, state) in enumerate(zip(names, states))]
    return "\n".join([*lines, f"Finished {len(names)} tests in 1ms.", ""])


class RunhostTests(unittest.TestCase):
    """The owner of the runhost suite and the selections, with no compiler."""

    SOURCES = sorted((ROOT / "odin/runhost").glob("*.odin"))

    def test_owner_refuses_a_wrong_set_of_names(self):
        names = sorted(runhost_native.expected_names(ROOT / "odin/runhost"))
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(runhost_native.verdict(0, test_report(names), names), 0)
            for label, ran in {"a removed name": names[1:], "a repeated name": [*names, names[0]],
                               "an unknown name": [*names, "runhost.no_such_test"],
                               "a substituted name": [*names[1:], "runhost.no_such_test"]}.items():
                with self.subTest(label):
                    self.assertEqual(runhost_native.verdict(0, test_report(ran), names), 1)
            failed = ["Failed", *["Successful"] * (len(names) - 1)]
            self.assertEqual(runhost_native.verdict(0, test_report(names, failed), names), 1)
            self.assertEqual(runhost_native.verdict(1, test_report(names), names), 1)

    def test_owner_names_are_the_sources_less_the_driver_tests(self):
        every = runhost_native.source_names(self.SOURCES)
        names = runhost_native.expected_names(ROOT / "odin/runhost")
        self.assertEqual(set(every) - names, runhost_native.specialized_names())
        self.assertEqual(len(runhost_native.DRIVER_ONLY), 3)
        self.assertEqual(len(runhost_native.FLOW_ONLY), 1)
        self.assertEqual(len(runhost_native.WATCH_ONLY), 23)
        self.assertEqual(len(runhost_native.specialized_names()), 27)
        for group in ("DRIVER_ONLY", "FLOW_ONLY", "WATCH_ONLY"):
            guarded = getattr(runhost_native, group)
            for gone in guarded:
                with self.subTest(gone):
                    # The ordinary build never runs the omitted specialized test.
                    with mock.patch.object(runhost_native, group, guarded - {gone}):
                        wrong = runhost_native.expected_names(ROOT / "odin/runhost")
                        with contextlib.redirect_stdout(io.StringIO()):
                            self.assertEqual(runhost_native.verdict(0, test_report(sorted(names)), wrong), 1)
        with mock.patch.object(runhost_native, "DRIVER_ONLY", runhost_native.DRIVER_ONLY | {"runhost.gone"}):
            with self.assertRaises(native_tests.Rejected):
                runhost_native.expected_names(ROOT / "odin/runhost")

    def test_source_scan_refuses_what_it_cannot_name(self):
        with tempfile.TemporaryDirectory() as work:
            path = Path(work) / "a_test.odin"
            path.write_text("@(test)\n// why\none :: proc(t: ^testing.T) {}\n\t@(test)\n\ttwo :: proc(t: ^testing.T) {}\n")
            self.assertEqual(runhost_native.source_names([path]), ["runhost.one", "runhost.two"])
            for text in ("@(test)\nx := 1\n", "@(test)\none :: proc() {}\n@(test)\none :: proc() {}\n"):
                path.write_text(text)
                with self.subTest(text), self.assertRaises(native_tests.Rejected):
                    runhost_native.source_names([path])

    def test_selection_refuses_before_a_build(self):
        self.assertEqual(
            {group: len(runhost_select.names_of(files)) for group, files in runhost_select.GROUPS.items()},
            {"launch-profiles": 36, "model-switch": 10, "durable-plan": 25, "durable-routes": 22, "answer-cross": 22},
        )
        for label, files in {"a wrong count": {"model_test": 8}, "a missing file": {"no_such_test": 1}}.items():
            with self.subTest(label), self.assertRaises(native_tests.Rejected):
                runhost_select.names_of(files)
        with mock.patch.object(runhost_select.subprocess, "run") as compiler, \
                contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(runhost_select.main(["no-such-group", "none", "/w/out"]), 2)
            self.assertEqual(runhost_select.main(["model-switch", "size", "/w/out"]), 2)
            with mock.patch.dict(runhost_select.GROUPS, {"model-switch": {"model_test": 8}}), \
                    mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": tempfile.gettempdir()}), \
                    contextlib.chdir(ROOT):
                self.assertEqual(runhost_select.main(["model-switch", "none", "/w/out"]), 1)
            compiler.assert_not_called()

    def test_only_the_owner_turns_the_flush_off(self):
        define = "NOKO_TEST_" + "FULL_FLUSH"
        found = set()
        paths = [ROOT / "mise.toml"]
        for folder in ("odin", "tests", "scripts"):
            paths += [path for path in (ROOT / folder).rglob("*")
                      if path.suffix in (".odin", ".py", ".sh", ".toml") and path.is_file()]
        for path in paths:
            if define in path.read_text(errors="replace"):
                found.add(path.relative_to(ROOT).as_posix())
        self.assertEqual(found, {"tests/runhost_native.py", "tests/parallel/check.py",
                                 "odin/runstore/barrier_darwin.odin", "odin/runhost/fs_darwin.odin"})


def used_files():
    """The seven scripts and the Python files they name, followed through local imports."""
    scripts = [ROOT / "tests/cli_verification" / script for _, script, _ in matrix.TASKS]
    pending = list(scripts)
    for script in scripts:
        pending += [ROOT / name for name in re.findall(r"[\w./-]+\.py\b", script.read_text())
                    if (ROOT / name).is_file()]
    found = set()
    folders = [ROOT / "scripts", ROOT / "odin/runhost", ROOT / "tests", ROOT / "lean-odin"]
    while pending:
        path = pending.pop()
        if path in found:
            continue
        found.add(path)
        if path.suffix != ".py":
            continue
        for name in re.findall(r"^\s*(?:from|import)\s+(\w+)", path.read_text(), re.M):
            for folder in (path.parent, path.parent.parent, *folders):
                if (folder / f"{name}.py").is_file():
                    pending.append(folder / f"{name}.py")
                    break
    return found


def shared_uses(text):
    return [pattern for pattern in SHARED_PATTERNS if re.search(pattern, text)]


class Resources(unittest.TestCase):
    def test_t15_no_shared_resource_appears(self):
        files = used_files()
        self.assertGreater(len([f for f in files if f.suffix == ".py"]), 15)
        found = {str(path.relative_to(ROOT)): shared_uses(path.read_text()) for path in files}
        self.assertEqual({path: hits for path, hits in found.items() if hits}, {})
        for planted in ('s.bind(("", 0))', "s.listen(1)", "tempfile.gettempdir()",
                        'open("/tmp/x", "w")', 'ROOT / ".raven" / "lock.json"'):
            self.assertTrue(shared_uses(planted), planted)


MUTANTS = {
    "M1 worker limit ignored": ("pool.py", [(
        "if self._halted or len(self._running) >= self.workers:", "if self._halted:")],
        "Plans.test_t1_schedule_every_interleaving"),
    "M2 start after a failure": ("pool.py", [(
        "            if not self.keep_going:\n                self._halted = True\n", "")],
        "Tasks.test_t5_first_failure"),
    "M3 only the group is killed": ("pool.py", [(
        "    _kill_all(tree.look, process.poll)\n",
        "    with __import__('contextlib').suppress(OSError):\n"
        "        os.killpg(process.pid, signal.SIGKILL)\n")],
        "Stops.test_t7_stop_reaches_every_process"),
    "M4 private directories ignored": ("pool.py", [(
        "if r[0] == leader or r[2] in groups or any(_names(r[4], token) for token in tokens)",
        "if r[0] == leader or r[2] in groups")],
        "Stops.test_t7_stop_reaches_every_process"),
    "M5 stopped counts as passed": ("pool.py", [(
        "return {name: self._done.get(name, NOT_RUN) for name in self._plan}",
        "return {name: FAILED if self._done.get(name) == FAILED else PASSED for name in self._plan}")],
        "Tasks.test_t5_first_failure"),
    "M6 failed status becomes 0": ("pool.py", [(
        "            if not self.status:\n                self.status = status or 1\n"
        "            if not self.keep_going:",
        "            self.status = 0\n            if not self.keep_going:")],
        "Tasks.test_t5_first_failure"),
    "M7 one log for all": ("pool.py", [
        ('path = logs / f"{number[name]}.log"', 'path = logs / "one.log"'),
        ('with open(path, "xb"):', 'with open(path, "ab"):')],
        "Tasks.test_t9_output_is_whole"),
    "M8 no final comparison": ("matrix.py", [(
        "unchanged = snapshot(masters) == sealed", "unchanged = True")],
        "Tasks.test_t10_masters"),
    "M10 no production cap": ("pool.py", [(
        "if workers not in range(1, MAX_WORKERS + 1):", "if workers < 1:")],
        "Plans.test_t2_worker_count"),
    "M9 suites need nothing, seen in the jobs": ("run.py", [(
        "needs = [producers[needed] for needed in step.needs if needed in producers]",
        "needs = []")],
        "Windows.test_t13_suite_jobs_need_their_producers"),
    "M9 suites need nothing": ("run.py", [(
        "needs = [producers[needed] for needed in step.needs if needed in producers]",
        "needs = []")],
        "Windows.test_t13_windows_plan_in_parallel"),
}


# What the failure of a mutant has to say, beside the name of its test.
REASONS = {
    "M9 suites need nothing, seen in the jobs": "missing suite dependencies",
    "M9 suites need nothing": (
        "consumer started before producer ended: cli process suite tests/durable_window/fault_check.py"
    ),
}


class Mutations(unittest.TestCase):
    SOURCES = {
        "pool.py": HERE / "pool.py",
        "matrix.py": ROOT / "tests/cli_verification/matrix.py",
        "run.py": ROOT / "tests/window_verification/run.py",
    }

    def run_named(self, folder, test):
        done = subprocess.run(
            [PYTHON, "-B", str(HERE / "check.py"), "--against", str(folder), test],
            capture_output=True, text=True, timeout=600,
        )
        return done.returncode, done.stderr

    def test_mutants_are_rejected(self):
        if not fault_controls.wanted("verify:parallel-checks", [
                (f"{label} {n}", str(self.SOURCES[file].relative_to(ROOT)), old)
                for label, (file, edits, _) in MUTANTS.items() for n, (old, _) in enumerate(edits)]):
            return
        for label, (file, edits, test) in MUTANTS.items():
            with self.subTest(label), tempfile.TemporaryDirectory(prefix="pm ") as folder:
                folder = Path(folder)
                for name, source in self.SOURCES.items():
                    shutil.copy(source, folder / name)
                pristine = (folder / file).read_text()
                code, err = self.run_named(folder, test)
                self.assertEqual(code, 0, (label, "pristine", err))
                changed = pristine
                for old, new in edits:
                    self.assertEqual(changed.count(old), 1, (label, old))
                    changed = changed.replace(old, new)
                (folder / file).write_text(changed)
                code, err = self.run_named(folder, test)
                self.assertNotEqual(code, 0, (label, "survived"))
                self.assertIn(test.rpartition(".")[2], err, label)
                self.assertIn(REASONS.get(label, ""), err, label)
                (folder / file).write_text(pristine)
                code, err = self.run_named(folder, test)
                self.assertEqual(code, 0, (label, "restored", err))
                print(f"ok: mutant rejected: {label}", flush=True)


if __name__ == "__main__":
    unittest.main()
