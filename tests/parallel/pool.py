"""Bounded concurrent jobs for the slow verification gates.

See docs/migration/noko-parallel-checks.md. Standard library only, no effect on
import. A job is a callable that returns an exit status. Processes started with
call() inside a job belong to that job and do not outlive it.
"""

import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

WORKERS_VARIABLE = "NOKO_CHECK_WORKERS"
MAX_WORKERS = 2
GRACE = 40.0  # seconds from SIGINT to SIGKILL
KILL_WAIT = 10.0  # seconds until a survivor is reported
POLL = 0.1
# How often a running call looks for members, so a later stop knows their groups.
TRACK = 1.0
PASSED, FAILED, STOPPED, NOT_RUN = "passed", "failed", "stopped", "not run"
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
# The environment of a system binary is hidden, so the argument vector is searched too.
PS = ("/bin/ps", "-axEww", "-o", "pid=,ppid=,pgid=,stat=,command=")
RAVEN_RUN = re.compile(r"run\.[0-9a-f]{16}")

_local = threading.local()
# Whole lines and whole blocks only: threads never mix their output.
_OUTPUT = threading.RLock()


class Stopped(Exception):
    """Raised by call() in a job that is being stopped."""


class Survivors(Exception):
    """A member outlived SIGKILL."""


def worker_count(env=os.environ, cpus=None):
    value = env.get(WORKERS_VARIABLE, "")
    if not value:
        if cpus is None:
            cpus = os.process_cpu_count() or 1
        return max(1, min(MAX_WORKERS, cpus // 2))
    if value not in {str(number) for number in range(1, MAX_WORKERS + 1)}:
        print(
            f"{WORKERS_VARIABLE} must be 1 to {MAX_WORKERS}, not {value!r}",
            file=sys.stderr,
        )
        raise SystemExit(2)
    return int(value)


def exit_status(code):
    return 128 - code if code < 0 else code


@dataclass(frozen=True)
class Job:
    name: str
    action: Callable[[], int]
    needs: tuple = ()
    first: bool = False  # start before others when workers > 1
    temp: str = ""  # private temporary directory of its processes


class Schedule:
    """Which job may start next. No threads and no clock."""

    def __init__(self, jobs, workers, keep_going=False):
        jobs = tuple(jobs)
        names = [job.name for job in jobs]
        if len(set(names)) != len(names):
            raise ValueError("duplicate job names")
        self._needs = {job.name: tuple(job.needs) for job in jobs}
        for name, needs in self._needs.items():
            unknown = [need for need in needs if need not in self._needs]
            if unknown:
                raise ValueError(f"{name} needs unknown {unknown}")
        self._check_cycles()
        self.workers, self.keep_going = workers, keep_going
        ordered = list(jobs)
        if workers > 1:
            ordered.sort(key=lambda job: not job.first)  # stable
        self._order = [job.name for job in ordered]
        self._plan = names
        self._running = set()
        self._done = {}
        self._halted = False
        self.status = 0

    def _check_cycles(self):
        seen, open_ = set(), set()

        def visit(name):
            if name in seen:
                return
            if name in open_:
                raise ValueError(f"cycle through {name}")
            open_.add(name)
            for need in self._needs[name]:
                visit(need)
            open_.discard(name)
            seen.add(name)

        for name in self._needs:
            visit(name)

    def _ready(self, name):
        if name in self._running or name in self._done:
            return False
        if self.keep_going:
            return all(need in self._done for need in self._needs[name])
        return all(self._done.get(need) == PASSED for need in self._needs[name])

    def next(self):
        """A job that may start now, which this marks as running."""
        if self._halted or len(self._running) >= self.workers:
            return None
        for name in self._order:
            if self._ready(name):
                self._running.add(name)
                return name
        return None

    def finish(self, name, outcome, status=0):
        if name not in self._running:
            raise ValueError(f"{name} is not running")
        if outcome not in (PASSED, FAILED, STOPPED, NOT_RUN):
            raise ValueError(f"unknown outcome {outcome}")
        self._running.discard(name)
        self._done[name] = outcome
        if outcome == FAILED:
            if not self.status:
                self.status = status or 1
            if not self.keep_going:
                self._halted = True
        elif outcome != PASSED and not self.status:
            self.status = status or 1

    def stop(self, status):
        """A signal: nothing starts any more."""
        self._halted = True
        if not self.status:
            self.status = status

    @property
    def outcomes(self):
        return {name: self._done.get(name, NOT_RUN) for name in self._plan}

    @property
    def done(self):
        if self._running:
            return False
        if self._halted:
            return True
        return not any(self._ready(name) for name in self._order)


class Control:
    """Signals of one run. Installs its handlers in the main thread only."""

    def __init__(self, grace=GRACE):
        self.grace = grace
        self.received = []
        self.stopping = threading.Event()
        self._previous = {}

    def _handle(self, number, _frame):
        self.received.append(number)
        self.stopping.set()

    def __enter__(self):
        if threading.current_thread() is threading.main_thread():
            for number in SIGNALS:
                self._previous[number] = signal.signal(number, self._handle)
        return self

    def __exit__(self, *_):
        for number, handler in self._previous.items():
            signal.signal(number, handler)
        self._previous.clear()


@dataclass(frozen=True)
class Result:
    status: int
    outcomes: dict


# ---- processes ----------------------------------------------------------------------------------


def table():
    """(pid, ppid, pgid, state, command and environment) of every process."""
    out = subprocess.run(
        PS, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL,
        env={"PATH": "/usr/bin:/bin"}, check=True, process_group=0,
    ).stdout.decode("utf-8", "replace")
    rows = []
    for line in out.splitlines():
        fields = line.split(None, 4)
        if len(fields) >= 4:
            command = fields[4] if len(fields) == 5 else ""
            rows.append((int(fields[0]), int(fields[1]), int(fields[2]), fields[3], command))
    return rows


def _names(text, path):
    """Whether text names path as a whole path: before "/", a space or the end."""
    start = text.find(path)
    while start >= 0:
        after = text[start + len(path) : start + len(path) + 1]
        if after in ("", "/", " "):
            return True
        start = text.find(path, start + 1)
    return False


def _ancestors(rows):
    parents = {row[0]: row[1] for row in rows}
    found, pid = set(), os.getpid()
    while pid in parents and pid not in found and pid > 1:
        found.add(pid)
        pid = parents[pid]
    found.add(os.getpid())
    return found


def members(rows, leader, groups, tokens, protected=None):
    """Live processes that belong to a task. Adds their process groups to groups.

    A process belongs if it is the leader, its group is one already seen, an
    ancestor belongs, or its command or environment names a private directory.
    """
    if protected is None:
        protected = _ancestors(rows)
    mine = os.getpgrp()
    live = [
        r
        for r in rows
        if not r[3].startswith("Z") and r[0] not in protected and r[0] > 1 and r[2] != mine
    ]
    found = {
        r[0]
        for r in live
        if r[0] == leader or r[2] in groups or any(_names(r[4], token) for token in tokens)
    }
    grew = True
    while grew:
        more = {r[0] for r in live if r[1] in found} - found
        grew = bool(more)
        found |= more
    groups.update(r[2] for r in live if r[0] in found and r[2] > 1)
    return found


def _raven_runs(rows, found, store, tokens, own):
    """Run directories that Raven gave to members. Only used to recognise processes."""
    if not store:
        return
    pattern = re.compile(
        r"(?:^| )RAVEN_RUN_DIR=(" + re.escape(store) + r"/run\.[0-9a-f]{16})(?=$| )"
    )
    for row in rows:
        if row[0] not in found:
            continue
        for match in pattern.finditer(row[4]):
            path = match.group(1)
            if path != own and path not in tokens:
                tokens.append(path)


class _Tree:
    """The processes of one call."""

    def __init__(self, leader, tokens, store):
        self.leader = leader
        self.groups = {leader}
        self.tokens = list(tokens)
        self.store = store
        self.own = os.path.realpath(os.environ["RAVEN_RUN_DIR"]) if os.environ.get("RAVEN_RUN_DIR") else ""

    def look(self):
        rows = table()
        found = members(rows, self.leader, self.groups, self.tokens)
        known = len(self.tokens)
        _raven_runs(rows, found, self.store, self.tokens, self.own)
        if len(self.tokens) != known:
            found = members(rows, self.leader, self.groups, self.tokens)
        return found


def _signal(pid, number):
    try:
        os.kill(pid, number)
    except (ProcessLookupError, PermissionError):
        pass


def _kill_all(find, reap=lambda: None, wait=KILL_WAIT):
    """SIGKILL every member until none is left. Survivors after wait seconds are an error."""
    end = time.monotonic() + wait
    while True:
        reap()
        left = find()
        if not left:
            return
        for pid in left:
            _signal(pid, signal.SIGKILL)
        if time.monotonic() >= end:
            raise Survivors(f"processes outlived SIGKILL: {sorted(left)}")
        time.sleep(POLL)


def _stop(process, tree, control):
    """SIGINT to the task's own group, then SIGKILL to every member after the grace."""
    tree.look()
    try:
        os.killpg(process.pid, signal.SIGINT)
    except (ProcessLookupError, PermissionError):
        pass
    end = time.monotonic() + (control.grace if control else GRACE)
    while True:
        process.poll()
        if not tree.look():
            break
        # A second signal to the runner skips the wait.
        if control and len(control.received) >= 2:
            break
        if time.monotonic() >= end:
            break
        time.sleep(POLL)
    _kill_all(tree.look, process.poll)
    process.wait()


# ---- the job side -------------------------------------------------------------------------------


@dataclass
class _Context:
    control: Control
    log: object  # binary file, or None
    temp: str = ""
    leftover: int = 0


def _context():
    return getattr(_local, "context", None)


def line(text, end="\n"):
    """Write one whole line to standard output."""
    with _OUTPUT:
        sys.stdout.write(text + end)
        sys.stdout.flush()


def discard_output():
    """Point a closed standard output at the null device, so later flushes succeed."""
    try:
        null = os.open(os.devnull, os.O_WRONLY)
        try:
            os.dup2(null, sys.stdout.fileno())
        finally:
            os.close(null)
    except (OSError, ValueError):
        pass


def say(text, end="\n"):
    context = _context()
    if context is not None and context.log is not None:
        context.log.write((text + end).encode("utf-8", "replace"))
        context.log.flush()
    else:
        line(text, end)


def call(argv, *, cwd=None, env=None, stdout=None, stderr=None, timeout=None, tokens=()):
    """Run one command of a job and return its return code."""
    context = _context()
    if context is None:
        return subprocess.run(
            argv, cwd=cwd, env=env, stdout=stdout, stderr=stderr, timeout=timeout
        ).returncode
    control = context.control
    if control.stopping.is_set():
        raise Stopped()
    env = dict(os.environ if env is None else env)
    env[WORKERS_VARIABLE] = "1"
    if context.temp:
        env.update(TMPDIR=context.temp, TMP=context.temp, TEMP=context.temp)
        tokens = (*tokens, context.temp)
    if stdout is None:
        stdout = context.log
        stderr = context.log if stderr is None else stderr
    candidate = os.path.join(cwd or ".", ".raven")
    store = os.path.realpath(candidate) if os.path.isdir(candidate) else ""
    process = subprocess.Popen(
        argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
        process_group=0,
    )
    tree = _Tree(process.pid, [str(token) for token in tokens], store)
    deadline = None if timeout is None else time.monotonic() + timeout
    looked = 0.0
    try:
        while True:
            try:
                process.wait(POLL)
                break
            except subprocess.TimeoutExpired:
                pass
            if control.stopping.is_set():
                _stop(process, tree, control)
                raise Stopped()
            if deadline is not None and time.monotonic() >= deadline:
                _stop(process, tree, control)
                raise subprocess.TimeoutExpired(argv, timeout)
            if time.monotonic() - looked >= TRACK:
                tree.look()
                looked = time.monotonic()
    except BaseException:
        if process.poll() is None:
            _stop(process, tree, control)
        raise
    # It ended by itself, so its status stands. What it left behind is removed.
    left = tree.look()
    context.leftover += len(left)
    if left:
        _kill_all(tree.look)
    return process.returncode


# ---- the runner side ----------------------------------------------------------------------------


@dataclass
class _Done:
    name: str
    outcome: str = FAILED
    status: int = 1
    seconds: float = 0.0
    leftover: int = 0
    log: object = None
    error: BaseException = None


def _perform(job, control, log_path, done):
    """Run one action in this thread and record how it ended."""
    started = time.monotonic()
    log = open(log_path, "ab", buffering=0) if log_path else None
    context = _Context(control, log, job.temp)
    previous = _context()
    _local.context = context
    try:
        try:
            done.status = job.action()
            done.outcome = PASSED if done.status == 0 else FAILED
        except Stopped:
            done.outcome, done.status = STOPPED, 1
        except BaseException as error:
            done.outcome, done.status, done.error = FAILED, 1, error
            if log is not None:
                log.write(traceback.format_exc().encode("utf-8", "replace"))
    finally:
        _local.context = previous
        done.seconds = time.monotonic() - started
        done.leftover = context.leftover
        done.log = log_path
        if log is not None:
            log.close()


class _Writer:
    """Lines and blocks for the caller. A closed output is ignored once stopping."""

    def __init__(self, emit, control):
        self.emit, self.control, self.broken = emit, control, None

    def guard(self, write):
        try:
            with _OUTPUT:
                write()
        except OSError as error:
            if not self.control.stopping.is_set():
                self.broken = error
                self.control.stopping.set()
            discard_output()

    def line(self, text):
        if self.emit:
            self.guard(lambda: self.emit(text))

    def block(self, name, path):
        def write():
            data = path.read_bytes()
            if data and not data.endswith(b"\n"):
                data += b"\n"
            data = f"==== begin {name} ====\n".encode() + data + f"==== end {name} ====\n".encode()
            sys.stdout.flush()
            out = getattr(sys.stdout, "buffer", None)
            if out is None:
                sys.stdout.write(data.decode("utf-8", "replace"))
            else:
                out.write(data)
            sys.stdout.flush()

        self.guard(write)


def _sweep():
    """Kill processes that still name the caller's own Raven run, except its ancestors."""
    own = os.environ.get("RAVEN_RUN_DIR")
    if not own:
        return
    own = os.path.realpath(own)

    def find():
        rows = table()
        protected = _ancestors(rows)
        return {
            r[0]
            for r in rows
            if not r[3].startswith("Z") and r[0] not in protected and r[0] > 1 and _names(r[4], own)
        }

    _kill_all(find)


def run_jobs(jobs, workers, control, logs=None, emit=None, keep_going=False):
    """Run the jobs with at most workers at once. Return the status and every outcome.

    workers is 1 to MAX_WORKERS. Schedule takes any limit; only this starts jobs.
    """
    if workers not in range(1, MAX_WORKERS + 1):
        raise ValueError(f"workers must be 1 to {MAX_WORKERS}, not {workers!r}")
    jobs = tuple(jobs)
    schedule = Schedule(jobs, workers, keep_going)
    by_name = {job.name: job for job in jobs}
    number = {job.name: index for index, job in enumerate(jobs, 1)}
    writer = _Writer(emit, control)
    logs = Path(logs) if logs is not None else None
    threads = []

    def log_path(name):
        if logs is None:
            return None
        path = logs / f"{number[name]}.log"
        with open(path, "xb"):
            pass
        return path

    def settle(done):
        signalled()
        if isinstance(done.error, Survivors):
            survivors.append(done.error)
        schedule.finish(done.name, done.outcome, done.status)
        writer.line(
            f"{done.name} {done.outcome} status={done.status} "
            f"seconds={done.seconds:.1f} leftover={done.leftover}"
        )
        if done.log is not None:
            writer.block(done.name, done.log)

    def signalled():
        if control.received:
            schedule.stop(128 + control.received[0])
        elif writer.broken is not None:
            schedule.stop(1)

    survivors = []
    try:
        if workers == 1:
            while True:
                signalled()
                if control.stopping.is_set():
                    break
                name = schedule.next()
                if name is None:
                    break
                writer.line(f"start {name}")
                done = _Done(name)
                _perform(by_name[name], control, log_path(name), done)
                settle(done)
                if done.error is not None:
                    raise done.error
                if done.outcome == FAILED and not keep_going:
                    control.stopping.set()
        else:
            running = {}
            while True:
                signalled()
                while True:
                    name = schedule.next()
                    if name is None:
                        break
                    writer.line(f"start {name}")
                    done = _Done(name)
                    thread = threading.Thread(
                        target=_perform, args=(by_name[name], control, log_path(name), done)
                    )
                    thread.start()
                    threads.append(thread)
                    running[name] = (thread, done)
                if not running:
                    break
                time.sleep(POLL)
                for name, (thread, done) in list(running.items()):
                    if thread.is_alive():
                        continue
                    thread.join()
                    del running[name]
                    settle(done)
                    if done.outcome == FAILED and not keep_going:
                        control.stopping.set()
    finally:
        # Every thread ends before this returns, also when the runner itself failed.
        if sys.exc_info()[0] is not None:
            control.stopping.set()
        for thread in threads:
            thread.join()
        signalled()
        if control.stopping.is_set():
            try:
                _sweep()
            except Survivors as error:
                survivors.append(error)
    outcomes = schedule.outcomes
    for name, outcome in outcomes.items():
        writer.line(f"result {name} {outcome}")
    status = schedule.status
    if control.received:
        status = status or 128 + control.received[0]
    if survivors:
        writer.line(f"survivors: {survivors[0]}")
        status = status or 1
    if writer.broken is not None:
        status = status or 1
    if not status and any(outcome != PASSED for outcome in outcomes.values()):
        status = 1
    return Result(status, outcomes)

