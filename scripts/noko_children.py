"""Ownership of the processes a test harness starts, and the time they share.

Every real child gets its whole allowance: it is started only when that much of
the budget, and a margin to stop, drain and reap it, is still left. A parent
gate owns the process group of the harness it runs, so a timeout leaves neither
the harness nor its children behind, and the log says how the run ended.
A request to end is only recorded while children are owned, and acted on where
no child can be lost by it.

A child started in its own session is out of reach of whoever stops its parent's
group. So only a gate, which nothing supervises, may start one: the controls of
`supervise` run in the gates, and every child of a harness stays in its group.
"""
import ast
from concurrent.futures import FIRST_EXCEPTION, ThreadPoolExecutor, wait
import contextlib
import io
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

CHILD_LIMIT = 1800
REAP_LIMIT = 30
# Room to stop, drain, reap and log after the last child's allowance.
CLEANUP_MARGIN = 4 * REAP_LIMIT
# How long a request to end may wait before it is seen.
POLL = 1
# What one harness run may spend on all of its children together.
CLI_BUDGET = 4 * CHILD_LIMIT
# A parent waits a margin longer, so the harness reports its own exhaustion.
CLI_PARENT_LIMIT = CLI_BUDGET + CLEANUP_MARGIN
BUDGET_VARIABLE = "NOKO_GC_CLI_BUDGET"
ROOT = Path(__file__).resolve().parents[1]
GATES = ("odin/gcsweep/check.py", "odin/gcsweep/remove/check.py")
HARNESS = "tests/gcsweep/check.py"


class OutOfBudget(AssertionError):
    pass


class Budget:
    """A deadline on the monotonic clock."""

    def __init__(self, seconds, clock=time.monotonic):
        self.clock = clock
        self.deadline = clock() + seconds

    def require(self, allowance):
        left = self.deadline - self.clock()
        if left < allowance + CLEANUP_MARGIN:
            raise OutOfBudget(f"{left:.0f} s left cannot give a child {allowance} s and clean up after it")


class Interrupts:
    """Records SIGTERM and SIGINT instead of raising wherever the main thread
    happens to be: inside a spawn, between a reap and its bookkeeping, or in
    cleanup. Handlers never signal and nothing is blocked, so no child inherits
    a mask. The request is raised by require_none, or on leaving. Main thread
    only."""

    def __enter__(self):
        self.pending, self.previous = [], {}
        for signum in (signal.SIGTERM, signal.SIGINT):
            self.previous[signum] = signal.signal(signum, self._record)
        return self

    def _record(self, signum, frame):
        self.pending.append(signum)

    def require_none(self):
        if self.pending:
            if self.pending[0] == signal.SIGINT:
                raise KeyboardInterrupt
            raise SystemExit(128 + self.pending[0])

    def __exit__(self, kind, value, traceback):
        for signum, handler in self.previous.items():
            signal.signal(signum, signal.SIG_DFL if handler is None else handler)
        if kind is None:
            self.require_none()
        return False


class Group:
    """The process group of one child that was started as its own session. It
    may be signalled only while its leader is known to be unreaped, and once.
    No one else reaps the child."""

    def __init__(self, child, stop):
        self.child, self.stop = child, stop
        self.certain, self.stopped = True, False

    def collect(self, call, timeout):
        """communicate or wait. Anything but a timeout may have left a reap
        without its bookkeeping, so the group number is no longer ours."""
        try:
            return call(timeout=timeout)
        except subprocess.TimeoutExpired:
            raise
        except BaseException:
            self.certain = False
            raise

    def owned(self):
        return self.certain and self.child.returncode is None

    def end(self):
        """Stops the group if that is still safe. Returns what failed."""
        if self.stopped or not self.owned():
            return ""
        self.stopped = True
        try:
            self.stop(self.child)
        except Exception as error:
            return f"stop: {type(error).__name__}: {error}"
        return ""


def _evidence(index, child, out, err, complete):
    status = child.returncode
    mark = "" if complete and status is not None else " [incomplete]"
    print(f"child {index}: status {'unknown' if status is None else status}{mark}", file=sys.stderr)
    for name, data in (("stdout", out), ("stderr", err)):
        print(f"child {index} {name}:\n{(data or b'').decode('utf-8', 'replace')}", file=sys.stderr, flush=True)


def _captured(child, future, running):
    """What one child wrote, as (stdout, stderr, complete), after it was
    stopped. A worker that still reads is never joined by a second reader."""
    out, err = b"", b""
    if future is not None:
        if future in running:
            return out, err, False
        failure = future.exception()
        if failure is None:
            return (*future.result(), True)
        if isinstance(failure, subprocess.TimeoutExpired):
            out, err = failure.output or b"", failure.stderr or b""
    try:
        # Returns everything read so far and the rest.
        return (*child.communicate(timeout=REAP_LIMIT), True)
    except subprocess.TimeoutExpired as again:
        out = max(out, again.output or b"", key=len)
        err = max(err, again.stderr or b"", key=len)
    except Exception as error:
        print(f"capture: {type(error).__name__}: {error}", file=sys.stderr, flush=True)
    return out, err, False


def run_together(spawns, budget, limit=CHILD_LIMIT, children=None):
    """Starts every child, drains all of them at once and returns their
    (status, stdout, stderr). Whatever fails, each child that was started is
    stopped, reaped and closed on its own before this returns or raises, and
    what each wrote goes to the error stream. A cleanup error fails a run that
    had no other failure."""
    budget.require(limit)
    children = [] if children is None else children
    futures, problems = [], []
    pool = ThreadPoolExecutor(len(spawns))

    def attempt(label, action):
        try:
            action()
        except Exception as error:
            problems.append(f"{label}: {type(error).__name__}: {error}")

    failed = True
    with Interrupts() as requests:
        try:
            for spawn in spawns:
                requests.require_none()
                children.append(spawn())
            for child in children:
                futures.append(pool.submit(child.communicate, timeout=limit))
            deadline = time.monotonic() + limit + REAP_LIMIT
            pending = set(futures)
            while pending:
                requests.require_none()
                left = deadline - time.monotonic()
                if left <= 0:
                    raise AssertionError("a child was not drained in time")
                done, pending = wait(pending, timeout=min(POLL, left), return_when=FIRST_EXCEPTION)
                for future in futures:
                    if future in done:
                        future.result()
            outputs = [future.result() for future in futures]
            failed = False
        finally:
            for index, child in enumerate(children):
                attempt(f"stopping child {index}", lambda: child.kill() if child.poll() is None else None)
            _, running = wait(futures, timeout=REAP_LIMIT)
            if running:
                problems.append(f"{len(running)} workers still drain")
            pool.shutdown(wait=False)
            captures = []
            if failed:
                for index, child in enumerate(children):
                    future = futures[index] if index < len(futures) else None
                    captures.append(_captured(child, future, running))
            for index, child in enumerate(children):
                attempt(f"reaping child {index}", lambda: child.wait(timeout=REAP_LIMIT))
                # A stream a worker still reads is not closed under it.
                if index >= len(futures) or futures[index] not in running:
                    for stream in (child.stdout, child.stderr):
                        attempt(f"closing child {index}", stream.close)
            if problems and not failed:
                # A run that did not fail has every output.
                captures = [(out, err, True) for out, err in outputs]
            for index, (child, capture) in enumerate(zip(children, captures)):
                _evidence(index, child, *capture)
            if problems:
                print("cleanup: " + "; ".join(problems), file=sys.stderr, flush=True)
    if problems and not failed:
        raise AssertionError("cleanup failed: " + "; ".join(problems))
    return [(child.returncode, out, err) for child, (out, err) in zip(children, outputs)]


def bounded(argv, budget, env=None, cwd=None):
    """One real process with captured streams and its whole allowance."""
    def spawn():
        return subprocess.Popen(argv, env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    status, out, err = run_together([spawn], budget)[0]
    return subprocess.CompletedProcess(argv, status, out, err)


def _stop_group(child):
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def _diagnose(line, stream_name="stderr"):
    """Says one line without raising. The error stream falls back to its file
    descriptor, so a broken sys.stderr does not silence it."""
    try:
        print(line, file=getattr(sys, stream_name), flush=True)
    except Exception:
        with contextlib.suppress(OSError):
            os.write(2, (line + "\n").encode("utf-8", "replace"))


def _write_log(path, text):
    path.write_text(text)


def supervise(argv, log, cwd=None, env=None, limit=CHILD_LIMIT, spawn=subprocess.Popen, stop=_stop_group,
              write=_write_log):
    """Runs one command as the owner of its process group and writes its log,
    also when this raises. Returns (status, output, problem). A run with a
    problem, a timeout or output that could not be collected, never passes,
    whatever its status. A log that could not be written never replaces the
    failure or request that is already leaving; by itself it is raised. Main
    thread only."""
    argv = [str(part) for part in argv]
    out, problems, child, group, collected = b"", [], None, None, False
    log_error = None

    def drain():
        nonlocal out, collected
        try:
            # Returns everything read so far and the rest, once.
            out, _ = group.collect(child.communicate, REAP_LIMIT)
            collected = True
        except subprocess.TimeoutExpired as again:
            out = again.output or out

    # The command has its own group, so a request to end this gate has to pass
    # through here to reach it.
    with Interrupts() as requests:
        try:
            requests.require_none()
            child = spawn(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, start_new_session=True)
            group = Group(child, stop)
            deadline = time.monotonic() + limit
            while not collected:
                requests.require_none()
                left = deadline - time.monotonic()
                try:
                    out, _ = group.collect(child.communicate, max(0, min(POLL, left)))
                    collected = True
                except subprocess.TimeoutExpired as expired:
                    out = expired.output or out
                    if time.monotonic() < deadline:
                        continue
                    problems.append(f"timed out after {limit} s")
                    problems.append(group.end())
                    drain()
                    break
        except BaseException as error:
            problems.append(f"{type(error).__name__}: {error}")
            if group is not None:
                problems.append(group.end())
                if group.owned() and not collected:
                    try:
                        drain()
                    except Exception as late:
                        problems.append(f"drain: {type(late).__name__}: {late}")
            raise
        finally:
            status = None
            if child is None:
                problems.append("not started")
            else:
                if not collected:
                    problems.append("output incomplete")
                try:
                    status = child.wait(timeout=REAP_LIMIT)
                except (OSError, subprocess.TimeoutExpired) as error:
                    problems.append(f"not reaped: {error}")
                try:
                    child.stdout.close()
                except OSError as error:
                    problems.append(f"closing output: {error}")
            if requests.pending:
                problems.append(f"asked to end by signal {requests.pending[0]}")
            text = out.decode("utf-8", "replace")
            problem = "; ".join(filter(None, problems))
            note = f" [{problem}]" if problem else ""
            try:
                write(Path(log), "$ " + " ".join(argv) + "\n" + text + f"\n[exit {status}]{note}\n")
            except Exception as error:
                log_error = error
                _diagnose(f"log [incomplete]: {log}: {type(error).__name__}: {error}; "
                          f"exit {status}{note}")
            else:
                if problem:
                    _diagnose(f"{problem}; log: {log}", "stdout")
    # Reached only when nothing else is leaving: a failure or request from above
    # has already been raised, the latter by leaving Interrupts.
    if log_error is not None:
        raise log_error
    return status, text, problem


class _Faulty:
    """A real child whose wait or first close reports an error after working."""

    class Stream:
        def __init__(self, inner):
            self.inner = inner

        def close(self):
            self.inner.close()
            raise OSError("close refused")

    def __init__(self, inner, fault):
        self.inner, self.fault = inner, fault
        self.stdout = self.Stream(inner.stdout) if fault == "close" else inner.stdout
        self.stderr = inner.stderr

    def communicate(self, timeout=None):
        return self.inner.communicate(timeout=timeout)

    def poll(self):
        return self.inner.poll()

    def kill(self):
        self.inner.kill()

    def wait(self, timeout=None):
        status = self.inner.wait(timeout=timeout)
        if self.fault == "wait":
            raise OSError("wait refused")
        return status

    @property
    def returncode(self):
        return self.inner.returncode


class _Stuck:
    """A child whose output never ends, with no real process behind it."""

    class Stream:
        closed = False

        def close(self):
            self.closed = True

    returncode = None

    def __init__(self):
        self.stdout = self.Stream()

    def communicate(self, timeout=None):
        raise subprocess.TimeoutExpired("stuck", timeout, output=b"partial\n")

    def wait(self, timeout=None):
        return -9


def _calls(tree, name):
    """The calls of noko_children.<name> anywhere in tree."""
    return [node for node in ast.walk(tree)
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == name
            and isinstance(node.func.value, ast.Name) and node.func.value.id == "noko_children"]


def placement_problem(gates, harness):
    """What is wrong with where the sources start the controls, or "". Each
    gate runs them once, as its own statement ahead of the CLI harness; the
    harness runs none and starts no child outside its group."""
    for name, source in gates.items():
        tree = ast.parse(source)
        direct = [node for node in tree.body
                  if isinstance(node, ast.Expr) and node.value in _calls(node, "check")]
        if len(direct) != 1 or len(_calls(tree, "check")) != 1:
            return f"{name}: the controls are not one statement of the gate itself"
        launches = [node.lineno for node in ast.walk(tree)
                    if isinstance(node, ast.Constant) and node.value == HARNESS]
        if not launches or direct[0].lineno >= min(launches):
            return f"{name}: the controls do not run ahead of the harness"
    for node in ast.walk(ast.parse(harness)):
        if isinstance(node, ast.Attribute) and node.attr in ("supervise", "setsid", "setpgrp", "setpgid"):
            return f"{HARNESS}: {node.attr} leaves the group of the harness"
        if isinstance(node, ast.keyword) and node.arg in ("start_new_session", "process_group", "preexec_fn"):
            return f"{HARNESS}: {node.arg} leaves the group of the harness"
    if _calls(ast.parse(harness), "check"):
        return f"{HARNESS}: the controls belong to the gates"
    return ""


def require_gate_controls(root=ROOT):
    """Reads both gates and the harness, so either gate's run refuses a control
    that was moved or left out."""
    problem = placement_problem({name: (root / name).read_text() for name in GATES},
                                (root / HARNESS).read_text())
    assert not problem, problem


def _check_placement():
    launch = 'run("cli", ["tests/gcsweep/check.py"])\n'
    gate = "noko_children.check(RUN)\n" + launch
    harness = "noko_children.run_together([spawn], BUDGET)\n"

    def judged(one, other=gate, cli=harness):
        return placement_problem({"first": one, "second": other}, cli)

    assert judged(gate) == ""
    for bad in (launch, gate + "noko_children.check(RUN)\n", launch + "noko_children.check(RUN)\n",
                "for mode in MODES:\n    noko_children.check(RUN)\n" + launch,
                "def later():\n    noko_children.check(RUN)\n" + launch):
        assert judged(bad).startswith("first:"), bad
        assert judged(gate, bad).startswith("second:"), bad
    for bad in ("noko_children.check(scratch)\n", "noko_children.supervise(argv, log)\n",
                "subprocess.Popen(argv, start_new_session=True)\n", "subprocess.Popen(argv, process_group=0)\n",
                "os.setsid()\n"):
        assert judged(gate, cli=harness + bad).startswith(HARNESS), bad


def check(scratch):
    """Controls of the supervision, with stand-in processes and a scripted clock.
    One of them starts a real child in its own session, so only a gate runs this."""
    assert BUDGET_VARIABLE not in os.environ, "a harness does not run the supervision controls"

    def child(source):
        return lambda: subprocess.Popen([sys.executable, "-I", "-c", source], stdin=subprocess.DEVNULL,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    sleeper = child("import time; time.sleep(600)")
    quick = child("print('done')")

    def fails():
        raise OSError("spawn refused")

    def reaped(children, count):
        assert len(children) == count, children
        for one in children:
            inner = getattr(one, "inner", one)
            assert inner.returncode is not None and inner.stdout.closed and inner.stderr.closed

    def refused(spawns, failure, count, limit=CHILD_LIMIT):
        children = []
        try:
            run_together(spawns, Budget(CLI_BUDGET), limit, children)
        except failure:
            reaped(children, count)
        else:
            raise AssertionError(f"{failure.__name__} was lost")

    refused([sleeper, fails], OSError, 1)
    refused([sleeper, sleeper], subprocess.TimeoutExpired, 2, 0.5)
    # A cleanup error of the first child neither skips the second nor hides the
    # first failure.
    for fault in ("wait", "close"):
        refused([lambda: _Faulty(sleeper(), fault), sleeper], subprocess.TimeoutExpired, 2, 0.5)
        refused([lambda: _Faulty(quick(), fault), quick], AssertionError, 2)

    now = [0.0]
    budget = Budget(CLI_BUDGET, clock=lambda: now[0])
    for elapsed in (0, 601, CLI_BUDGET - CHILD_LIMIT - CLEANUP_MARGIN):
        now[0] = elapsed
        budget.require(CHILD_LIMIT)
    started = []
    now[0] = CLI_BUDGET - CHILD_LIMIT - CLEANUP_MARGIN + 1
    try:
        run_together([lambda: started.append(1)], budget)
    except OutOfBudget:
        assert not started, "a child was started without budget"
    else:
        raise AssertionError("an exhausted budget was accepted")

    # A child of run_together stays in the group of its caller.
    told = bounded([sys.executable, "-I", "-c", "import os; print(os.getpgrp())"], Budget(CLI_BUDGET))
    assert told.returncode == 0 and int(told.stdout) == os.getpgrp(), (told, os.getpgrp())

    scratch = Path(scratch)
    log = scratch / "supervise-timeout.log"
    spawned = []

    def recording(argv, **kwargs):
        one = subprocess.Popen(argv, **kwargs)
        # Its session, and whether it leads a group of its own.
        spawned.append((kwargs.get("start_new_session"), os.getpgid(one.pid) == one.pid))
        return one

    status, out, problem = supervise(
        [sys.executable, "-I", "-c", "import time; print('partial', flush=True); time.sleep(600)"],
        log, limit=10, spawn=recording)
    assert spawned == [(True, True)], spawned
    written = log.read_text()
    assert status not in (0, None) and "timed out" in problem, (status, problem)
    assert out == "partial\n" and written.count("\npartial\n") == 1 and "timed out" in written, written

    log = scratch / "supervise-incomplete.log"
    stuck = _Stuck()
    status, out, problem = supervise(["stuck"], log, limit=1, spawn=lambda *a, **k: stuck, stop=lambda c: None)
    assert "output incomplete" in problem and out == "partial\n" and stuck.stdout.closed, (problem, out)
    assert "output incomplete" in log.read_text()

    log = scratch / "supervise-missing.log"
    try:
        supervise([scratch / "no-such-command"], log)
    except OSError:
        assert "not started" in log.read_text()
    else:
        raise AssertionError("a command that could not start passed")

    class Recorded(_Stuck):
        """Finishes at once and records the limit it was drained with."""

        def __init__(self):
            super().__init__()
            self.stderr, self.limits, self.returncode = self.Stream(), [], 0

        def communicate(self, timeout=None):
            self.limits.append(timeout)
            return b"", b""

        def poll(self):
            return self.returncode

    recorded = Recorded()
    run_together([lambda: recorded], Budget(CLI_BUDGET))
    assert recorded.limits == [CHILD_LIMIT] and CHILD_LIMIT >= 1800, recorded.limits
    assert recorded.stdout.closed and recorded.stderr.closed

    _check_group_identity(scratch)
    _check_lost_log(scratch)
    _check_evidence()
    _check_placement()

    log = scratch / "supervise-ok.log"
    status, out, problem = supervise([sys.executable, "-I", "-c", "print('ok')"], log)
    assert (status, out, problem) == (0, "ok\n", ""), (status, out, problem)
    assert log.read_text().endswith("\n[exit 0]\n")

    log = scratch / "supervise-exact.log"
    supervise(["scripted"], log, spawn=lambda *a, **k: _Scripted(_finishes(b"ok\n"), status=0))
    assert log.read_text() == "$ scripted\nok\n\n[exit 0]\n"


class _Scripted(_Stuck):
    """A child with no process behind it. Each communicate runs the next
    scripted reply."""

    def __init__(self, *replies, status=-9, wait_error=None):
        super().__init__()
        self.stderr = self.Stream()
        self.replies, self.status, self.wait_error = list(replies), status, wait_error
        self.waits = 0

    def communicate(self, timeout=None):
        return self.replies.pop(0)(self)

    def poll(self):
        return self.returncode

    def kill(self):
        pass

    def wait(self, timeout=None):
        self.waits += 1
        if self.wait_error:
            raise self.wait_error
        self.returncode = self.status
        return self.status


def _finishes(out, err=b""):
    def reply(child):
        child.returncode = child.status
        return out, err
    return reply


def _expires(out, err=b""):
    def reply(child):
        raise subprocess.TimeoutExpired("scripted", 0, output=out, stderr=err)
    return reply


def _interrupted(reaped):
    def reply(child):
        if reaped:
            child.returncode = child.status
        raise KeyboardInterrupt
    return reply


def _check_group_identity(scratch):
    """Which supervised groups are signalled, with a recording stop. No signal
    reaches a group."""
    handlers = [signal.getsignal(signum) for signum in (signal.SIGTERM, signal.SIGINT)]

    def supervised(name, child, limit=CHILD_LIMIT, request=None, failure=None, stop_error=None):
        stops, log = [], Path(scratch) / f"supervise-{name}.log"

        def spawn(*args, **kwargs):
            if request is not None:
                # Delivered before the child is registered.
                signal.raise_signal(request)
            return child

        def stop(stopped):
            assert stopped is child and stopped.returncode is None, name
            stops.append(stopped)
            if stop_error:
                raise stop_error

        result, raised = None, None
        try:
            result = supervise(["scripted"], log, limit=limit, spawn=spawn, stop=stop)
        except BaseException as error:
            raised = error
        assert type(raised) is (failure or type(None)), (name, raised)
        assert child.stdout.closed and child.waits == 1, name
        assert [signal.getsignal(signum) for signum in (signal.SIGTERM, signal.SIGINT)] == handlers, name
        return len(stops), result, raised, log.read_text()

    for name, request, failure in (("term", signal.SIGTERM, SystemExit), ("int", signal.SIGINT, KeyboardInterrupt)):
        stops, _, raised, written = supervised(f"request-{name}", _Scripted(_finishes(b"late\n")),
                                               request=request, failure=failure)
        assert stops == 1 and "late\n" in written and "[exit -9]" in written and "asked to end" in written, written
        assert failure is not SystemExit or raised.code == 128 + signal.SIGTERM, raised

    # A request after partial output, seen before the next poll.
    for name, request, failure in (("term", signal.SIGTERM, SystemExit), ("int", signal.SIGINT, KeyboardInterrupt)):
        def asked(child, request=request):
            signal.raise_signal(request)
            raise subprocess.TimeoutExpired("scripted", 0, output=b"partial\n")

        stops, _, raised, written = supervised(f"cancel-{name}", _Scripted(asked, _finishes(b"partial\n")),
                                               failure=failure)
        assert stops == 1 and written.count("partial\n") == 1 and "[exit -9]" in written, (name, written)
        assert f"asked to end by signal {int(request)}" in written, (name, written)
        assert "output incomplete" not in written, (name, written)
        assert failure is not SystemExit or raised.code == 128 + signal.SIGTERM, raised

    # A reap, finished or not, leaves nothing that may be signalled.
    for name, reaped in (("reaped", True), ("bookkeeping", False)):
        stops, _, _, written = supervised(name, _Scripted(_interrupted(reaped)), failure=KeyboardInterrupt)
        assert stops == 0 and "KeyboardInterrupt" in written and "output incomplete" in written, (name, written)

    stops, result, _, written = supervised("expired", _Scripted(_expires(b"partial\n"), _finishes(b"partial\nrest\n")),
                                           limit=0)
    assert stops == 1 and result[1] == "partial\nrest\n" and "timed out" in result[2], (stops, result)
    stops, _, _, written = supervised("second-drain", _Scripted(_expires(b"partial\n"), _interrupted(True)),
                                      limit=0, failure=KeyboardInterrupt)
    assert stops == 1 and "partial\n" in written and "output incomplete" in written, (stops, written)

    stops, result, _, written = supervised(
        "cleanup", _Scripted(_expires(b""), _expires(b"kept\n"), wait_error=OSError("wait refused")),
        limit=0, stop_error=PermissionError("stop refused"))
    assert stops == 1 and result[0] is None and "[exit None]" in written, (stops, result)
    for part in ("timed out", "stop refused", "output incomplete", "not reaped: wait refused"):
        assert part in result[2] and part in written, (part, result[2])

    stops = []

    def refused(*args, **kwargs):
        raise OSError("spawn refused")

    try:
        supervise(["scripted"], Path(scratch) / "supervise-unspawned.log", spawn=refused, stop=stops.append)
    except OSError:
        assert not stops
    else:
        raise AssertionError("a refused spawn passed")


def _check_lost_log(scratch):
    """A log that cannot be written is reported, fails a run that had no other
    failure and replaces neither a failure nor a request."""
    handlers = [signal.getsignal(signum) for signum in (signal.SIGTERM, signal.SIGINT)]
    log = Path(scratch) / "supervise-unwritten.log"

    def lost(spawn):
        offered, stops, report, raised = [], [], io.StringIO(), None

        def refuse(path, text):
            offered.append((path, text))
            raise OSError("log refused")

        try:
            with contextlib.redirect_stderr(report):
                supervise(["scripted"], log, spawn=spawn, stop=stops.append, write=refuse)
        except BaseException as error:
            raised = error
        assert [path for path, _ in offered] == [log], offered
        said = report.getvalue()
        for part in (f"log [incomplete]: {log}: OSError: log refused", "exit "):
            assert part in said, (part, said)
        assert [signal.getsignal(signum) for signum in (signal.SIGTERM, signal.SIGINT)] == handlers
        return raised, len(stops), offered[0][1], said

    def reaped(child):
        assert child.waits == 1 and child.stdout.closed

    child = _Scripted(_finishes(b"ok\n"), status=0)
    raised, stops, _, said = lost(lambda *a, **k: child)
    assert type(raised) is OSError and str(raised) == "log refused" and stops == 0, (raised, stops)
    assert "exit 0" in said, said
    reaped(child)

    original = OSError("spawn refused")

    def fails(*args, **kwargs):
        raise original

    raised, stops, _, said = lost(fails)
    assert raised is original and stops == 0 and "exit None" in said and "not started" in said, (raised, said)

    original = RuntimeError("drain refused")

    def breaks(child):
        raise original

    child = _Scripted(breaks)
    raised, stops, _, said = lost(lambda *a, **k: child)
    assert raised is original and stops == 0 and "drain refused" in said, (raised, stops, said)
    reaped(child)

    # A request that arrives while the output is collected or closed is still
    # pending when the log is written.
    class Asking(_Stuck.Stream):
        def __init__(self, request):
            self.request = request

        def close(self):
            super().close()
            signal.raise_signal(self.request)

    for request, failure in ((signal.SIGTERM, SystemExit), (signal.SIGINT, KeyboardInterrupt)):
        for during in ("collection", "close"):
            def collect(child, request=request, during=during):
                if during == "collection":
                    signal.raise_signal(request)
                return _finishes(b"ok\n")(child)

            child = _Scripted(collect, status=0)
            if during == "close":
                child.stdout = Asking(request)
            raised, stops, offered, _ = lost(lambda *a, **k: child)
            assert type(raised) is failure and stops == 0, (during, raised, stops)
            assert failure is not SystemExit or raised.code == 128 + signal.SIGTERM, raised
            assert f"asked to end by signal {int(request)}" in offered, (during, offered)
            reaped(child)


def _check_evidence():
    """Both children of a failed run leave their output and status, once."""
    for order in (0, 1):
        slow = _Scripted(_expires(b"slow-out", b"slow-err"), _expires(b"slow-out", b"slow-err"))
        peer = _Scripted(_finishes(b"peer-out", b"peer-err"), status=0)
        pair = [slow, peer] if order == 0 else [peer, slow]
        report = io.StringIO()
        try:
            with contextlib.redirect_stderr(report):
                run_together([lambda: pair[0], lambda: pair[1]], Budget(CLI_BUDGET))
        except subprocess.TimeoutExpired as expired:
            assert expired.output == b"slow-out", expired.output
        else:
            raise AssertionError("the timeout was lost")
        text = report.getvalue()
        for payload in ("slow-out", "slow-err", "peer-out", "peer-err"):
            assert text.count(payload) == 1, (order, payload, text)
        assert f"child {order}: status -9 [incomplete]\n" in text, text
        assert f"child {1 - order}: status 0\n" in text, text
        for child in pair:
            assert child.returncode is not None and child.stdout.closed and child.stderr.closed

    # A request during the first spawn: that child is owned and cleaned, and no
    # second one starts.
    child, later = _Scripted(_finishes(b"early")), []

    def asked():
        signal.raise_signal(signal.SIGTERM)
        return child

    try:
        with contextlib.redirect_stderr(io.StringIO()):
            run_together([asked, lambda: later.append(1)], Budget(CLI_BUDGET))
    except SystemExit as request:
        assert request.code == 128 + signal.SIGTERM and not later, (request, later)
    else:
        raise AssertionError("a request to end was lost")
    assert child.waits == 1 and child.stdout.closed and child.stderr.closed
