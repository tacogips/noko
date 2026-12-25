"""Ownership of the processes and threads a harness starts.

Each child and thread is registered as soon as it exists, every wait has a
deadline, and every exit path reaps what was started. The cleanup of one child
never depends on the cleanup of another, and it raises nothing: what went wrong
is returned, so that the primary failure is kept. No PID that was read from a
file is signalled. tests/verdicts_test.py is its own control.
"""
import collections
import fcntl
import subprocess
import threading
import time

LIMIT = 60.0

# code is None only if the child could not be reaped.
Ended = collections.namedtuple("Ended", "out err code timed_out errors")


class RaceFailed(Exception):
    """A racing writer or a launched fixture did not start, finish or return."""


def guarded(errors, what, action):
    """Runs one cleanup step. Its failure is recorded and returns None."""
    try:
        return action()
    except Exception as error:
        errors.append(f"{what}: {error!r}")
        return None


def settle(process, limit=LIMIT):
    """Drains, reaps and closes one child. Both pipes are read while it is
    awaited, and it is killed when limit seconds pass."""
    errors = []
    timed_out = False
    if process.stdin is not None:
        guarded(errors, "close stdin", process.stdin.close)
        process.stdin = None
    for name in ("stdout", "stderr"):
        stream = getattr(process, name)
        if stream is not None and stream.closed:
            setattr(process, name, None)
    streams = [stream for stream in (process.stdout, process.stderr) if stream is not None]
    got = None
    try:
        got = process.communicate(timeout=limit)
    except subprocess.TimeoutExpired:
        timed_out = True
        guarded(errors, "kill", process.kill)
        got = guarded(errors, "drain", lambda: process.communicate(timeout=LIMIT))
    except Exception as error:
        errors.append(f"drain: {error!r}")
    if process.poll() is None:
        guarded(errors, "kill", process.kill)
        guarded(errors, "wait", lambda: process.wait(timeout=LIMIT))
    for stream in streams:
        guarded(errors, "close", stream.close)
    out, err = got or (None, None)
    return Ended(out or b"", err or b"", process.returncode, timed_out, errors)


def reap(processes, grace=10.0):
    """Ends and reaps every child: SIGTERM, then SIGKILL after grace seconds.
    Returns what each one left."""
    ignored = []
    for process in processes:
        if process.poll() is None:
            guarded(ignored, "terminate", process.terminate)
    deadline = time.monotonic() + grace
    ended = [settle(process, max(0.0, deadline - time.monotonic())) for process in processes]
    if ignored:
        ended[0].errors.extend(ignored)
    return ended


def evidence(label, ended):
    return (f"{label}: exit {ended.code} stdout {ended.out!r} stderr {ended.err!r}"
            + (f" cleanup {ended.errors}" if ended.errors else ""))


def race_processes(spawns, limit=LIMIT):
    """Starts each child, then collects (stdout, stderr, returncode) of each.
    A failed start or a timeout ends and reaps every child already started. The
    failure carries the exit and output of all of them as notes."""
    processes = []
    results = []
    failure = None
    try:
        for spawn in spawns:
            processes.append(spawn())
        deadline = time.monotonic() + limit
        for index, process in enumerate(processes):
            try:
                out, err = process.communicate(timeout=max(0.0, deadline - time.monotonic()))
            except subprocess.TimeoutExpired:
                raise RaceFailed(f"writer {index} timed out") from None
            results.append((out, err, process.returncode))
    except BaseException as error:
        failure = error
        raise
    finally:
        ended = reap(processes, grace=0.0)
        if failure is not None:
            for index, left in enumerate(ended):
                if index < len(results):
                    out, err, code = results[index]
                    left = left._replace(out=out, err=err, code=code)
                failure.add_note(evidence(f"writer {index}", left))
    broken = [evidence(f"writer {index}", left) for index, left in enumerate(ended) if left.errors]
    if broken:
        raise RaceFailed("cleanup failed: " + "; ".join(broken))
    return results


def race_threads(calls, limit=LIMIT, unblock=(), thread_factory=threading.Thread):
    """Runs the calls behind one barrier and returns their results. An error of
    a call, a failed thread start and a call that does not return within limit
    fail the race. Every one of unblock is called for a stuck race, whether or
    not another fails; together they must make each call return."""
    gate = threading.Barrier(len(calls), timeout=limit)
    results = [None] * len(calls)
    errors = [None] * len(calls)

    def go(index):
        try:
            gate.wait()
            results[index] = calls[index]()
        except Exception as error:
            errors[index] = error

    threads = []
    stuck = []
    cleanup = []
    failure = None
    try:
        for index in range(len(calls)):
            thread = thread_factory(target=go, args=(index,), daemon=True)
            thread.start()
            threads.append(thread)
    except BaseException as error:
        failure = error
        gate.abort()
        raise
    finally:
        deadline = time.monotonic() + limit
        for thread in threads:
            thread.join(max(0.0, deadline - time.monotonic()))
        stuck = [thread for thread in threads if thread.is_alive()]
        if stuck:
            gate.abort()
            for release in unblock:
                guarded(cleanup, "unblock", release)
            deadline = time.monotonic() + limit
            for thread in stuck:
                thread.join(max(0.0, deadline - time.monotonic()))
        if failure is not None:
            for note in cleanup:
                failure.add_note(note)
    failed = [repr(error) for error in errors if error is not None]
    if stuck:
        alive = sum(thread.is_alive() for thread in stuck)
        raise RaceFailed(f"{len(stuck)} writers did not finish in {limit} seconds, {alive} still run, "
                         f"errors {failed}, cleanup {cleanup}")
    if failed:
        raise RaceFailed("writer failed: " + "; ".join(failed))
    return results


def finish_hosts(hosts):
    """Calls finish() of every host, whatever the others do. A host whose finish
    raised is reaped here. Returns one (value, error, drained) for each, where
    drained is the Ended of that fallback or None."""
    outcomes = []
    for index, host in enumerate(hosts):
        try:
            outcomes.append((host.finish(), None, None))
        except Exception as error:
            [left] = reap([host.proc], grace=0.0)
            why = f"host {index}: {error!r}, exit {left.code}"
            if left.errors:
                why += f", cleanup {left.errors}"
            outcomes.append((None, why, left))
    return outcomes


# Prepended to a scripted agent fixture. Every live fixture holds a shared lock
# on $HOME/fixture.lock and ends when $HOME/shutdown or $HOME/closed appears.
# shutdown is removed again; closed stays, for a fixture that starts too late.
FIXTURE_PRELUDE = '''import fcntl, os, threading, time
_home = os.environ.get("HOME", "/")
_closed = os.path.join(_home, "closed")
_alive = open(os.path.join(_home, "fixture.lock"), "a")
fcntl.flock(_alive, fcntl.LOCK_SH)
# The lock comes first: an end that did not wait for this one wrote closed before.
if os.path.exists(_closed):
    os._exit(143)


def _watch():
    stop = os.path.join(_home, "shutdown")
    while not (os.path.exists(stop) or os.path.exists(_closed)):
        time.sleep(0.02)
    os._exit(143)


threading.Thread(target=_watch, daemon=True).start()
'''


def wait_unlocked(home, limit=LIMIT):
    """Waits until no fixture of this HOME holds its lock."""
    with open(home / "fixture.lock", "a") as lock:
        deadline = time.monotonic() + limit
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise RaceFailed(f"a fixture below {home} did not end") from None
                time.sleep(0.02)


def end_fixtures(home, limit=LIMIT):
    """Ends the fixtures that run now with this HOME and waits for their exit.
    Later ones run again."""
    stop = home / "shutdown"
    stop.touch()
    try:
        wait_unlocked(home, limit)
    finally:
        stop.unlink(missing_ok=True)


class Launches:
    """The commands started with one fixture HOME, and its fixtures. Leaving the
    context ends and reaps all of them."""

    def __init__(self, home, grace=10.0, limit=LIMIT):
        self.home, self.grace, self.limit = home, grace, limit
        self.processes = []

    def start(self, argv, **popen):
        process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, **popen)
        self.processes.append(process)
        return process

    def launched(self, key, process, limit=30.0):
        return wait_marker(self.home / f"launch-{key}", process, limit)

    def close(self):
        """Publishes the stop, reaps the commands, then waits for the fixtures.
        Returns (what each command left, what went wrong)."""
        errors = []
        guarded(errors, "publish stop", (self.home / "closed").touch)
        ended = reap(self.processes, self.grace)
        errors.extend(error for left in ended for error in left.errors)
        guarded(errors, "fixtures", lambda: wait_unlocked(self.home, self.limit))
        return ended, errors

    def __enter__(self):
        return self

    def __exit__(self, _kind, failure, _trace):
        ended, errors = self.close()
        if failure is not None:
            for index, left in enumerate(ended):
                failure.add_note(evidence(f"command {index}", left))
            for error in errors:
                failure.add_note(error)
        elif errors:
            raise RaceFailed("cleanup failed: " + "; ".join(errors))


def wait_marker(path, process, limit=30.0):
    """The text of a marker file that the fixture of a running process writes."""
    deadline = time.monotonic() + limit
    while time.monotonic() < deadline:
        if path.exists() and path.read_text():
            return path.read_text()
        if process.poll() is not None:
            raise RaceFailed(f"process exited {process.returncode} before {path.name}")
        time.sleep(0.02)
    raise RaceFailed(f"no marker {path.name} in {limit} seconds")
