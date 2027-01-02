"""Ownership of the processes and threads a harness starts.

Each child and thread is registered as soon as it exists, every wait has a
deadline, and every exit path reaps what was started. The cleanup of one child
never depends on the cleanup of another, and it raises nothing: what went wrong
is returned, so that the primary failure is kept. No PID that was read from a
file is signalled. tests/verdicts_test.py is its own control.
"""
import atexit
import collections
import contextlib
import fcntl
import os
import re
import select
import selectors
import signal
import subprocess
import threading
import time

LIMIT = 60.0
# The longest line a child announces itself with, its LF included.
LINE_LIMIT = 4096
# How long a command that cannot be released has to end after SIGTERM.
END_GRACE = 10.0
# One read of a growing log.
READ_BYTES = 4096
# Concurrent one-shot diagnostics allow a full 1 MiB per pipe per child.
CONCURRENT_PIPE_LIMIT = 1 << 20
URL_LINE = re.compile(rb"http://127\.0\.0\.1:([1-9][0-9]{0,4})/graphql\n")

# code is None only if the child could not be reaped.
Ended = collections.namedtuple("Ended", "out err code timed_out errors")


class RaceFailed(Exception):
    """A racing writer or a launched fixture did not start, finish or return."""


class NotReady(RaceFailed):
    """A child did not announce itself with one complete line in time. read is
    what was taken from its pipe or log, so that no output is lost. ended means
    that the output ended."""

    def __init__(self, why, read=b"", ended=False):
        super().__init__(f"{why}, read {read[:200]!r}")
        self.read = read
        self.ended = ended


def read_line(stream, seconds=20.0, limit=LINE_LIMIT):
    """One line of a child's pipe, LF included, under one deadline. It reads a
    byte at a time, so what follows the line stays in the pipe. The stream must
    not have been read through its own buffer before."""
    descriptor = stream.fileno()
    deadline = time.monotonic() + seconds
    line = bytearray()
    while len(line) < limit:
        left = deadline - time.monotonic()
        if left <= 0 or not select.select([descriptor], [], [], left)[0]:
            raise NotReady(f"no line in {seconds} seconds", bytes(line))
        byte = os.read(descriptor, 1)
        if not byte:
            raise NotReady("end of output before a line", bytes(line), ended=True)
        line += byte
        if byte == b"\n":
            return bytes(line)
    raise NotReady(f"a line longer than {limit} bytes", bytes(line))


def wait_line(path, process, prefix=None, seconds=60.0, limit=LINE_LIMIT, live=False):
    """The first complete line of the growing log of a running process, or with
    prefix the first one that starts with it, without its LF. Each byte is read
    once, and nothing behind the selected line is judged. The log stays as it is.
    With live the process must still run when the line is selected: an exit, also
    with status zero, is a failure however complete the line is."""
    deadline = time.monotonic() + seconds
    line = bytearray()
    with path.open("rb", buffering=0) as log:
        while True:
            # Before the read, so that what was written before the exit is seen.
            ended = process.poll() is not None
            chunk = log.read(READ_BYTES)
            start = 0
            while start < len(chunk):
                end = chunk.find(b"\n", start)
                stop = len(chunk) if end < 0 else end + 1
                line += chunk[start:stop]
                start = stop
                # Without its LF a line of limit bytes cannot fit any more.
                if len(line) > limit or (end < 0 and len(line) == limit):
                    raise NotReady(f"a line longer than {limit} bytes", bytes(line[:limit]))
                if end < 0:
                    break
                if prefix is None or line.startswith(prefix):
                    # Asked now, so that an exit during a read is seen too.
                    if live and process.poll() is not None:
                        raise NotReady(f"process exited {process.returncode} before it was ready", bytes(line))
                    return bytes(line[:-1])
                line.clear()
            if time.monotonic() >= deadline:
                raise NotReady(f"no ready line in {seconds} seconds", bytes(line))
            if not chunk:
                if ended:
                    raise NotReady(f"process exited {process.returncode} before it was ready", bytes(line))
                time.sleep(0.02)


def started(process, prepare):
    """Returns prepare(process), which feeds a new child and judges what it
    announces. A child whose start fails is ended, reaped and its pipes closed
    before the failure goes on; the failure carries what it left as left."""
    try:
        return prepare(process)
    except BaseException as error:
        [left] = reap([process], grace=0.0)
        error.add_note(evidence("start", left))
        error.left = left
        raise


# failure is None for a usable host and for an allowed refusal; left is the
# Ended of a host that was already reaped.
Announced = collections.namedtuple("Announced", "line port failure left")


def announce(process, secret, refusable=False, seconds=20.0):
    """Feeds a new one-shot host its secret and reads the loopback URL that it
    announces. A host that stalls, ends inside the line, writes too much or
    names no usable URL is ended, reaped and closed before this returns. With
    refusable, an end of output without a byte is no failure: the port is None
    and the caller judges the exit and both streams, even if the child closed
    stdin before taking the secret."""
    def read(child):
        secret_sent = False
        try:
            with child.stdin:
                child.stdin.write(secret)
            secret_sent = True
        except BrokenPipeError:
            if not refusable:
                raise
        try:
            line = read_line(child.stdout, seconds)
        except NotReady as error:
            if refusable and error.ended and not error.read:
                return "", None
            raise
        found = URL_LINE.fullmatch(line)
        if found is None or int(found.group(1)) > 65535:
            raise NotReady("not a loopback URL", line)
        if not secret_sent:
            raise NotReady("stdin closed before the secret was sent", line)
        return line.decode(), int(found.group(1))

    try:
        line, port = started(process, read)
    except NotReady as error:
        return Announced(error.read.decode("utf-8", "replace"), None, str(error), error.left)
    return Announced(line, port, None, None)


@contextlib.contextmanager
def exchanging(process):
    """Ends, reaps and closes the child if what is done with it raises. The
    failure goes on and carries what the child left."""
    try:
        yield
    except BaseException as error:
        [left] = reap([process], grace=0.0)
        error.add_note(evidence("exchange", left))
        error.left = left
        raise


def crash(process, limit=LIMIT):
    """Ends a running child as a crash does: SIGKILL with nothing before it,
    then drain, reap and close. Raises if it had ended before, did not die of
    that signal or could not be cleaned up."""
    if process.poll() is not None:
        [left] = reap([process], grace=0.0)
        raise RaceFailed("ended before the crash: " + evidence("child", left))
    process.kill()
    ended = settle(process, limit)
    if ended.timed_out or ended.errors or ended.code != -signal.SIGKILL:
        raise RaceFailed("not a clean crash: " + evidence("child", ended))
    return ended


def drained(process, talk, limit=LIMIT):
    """Runs talk() with a live child while both of its pipes are read, so that a
    talking child never waits for a reader, then collects it. Returns (what talk
    returned, Ended). A talk that raises ends the child at once; the failure is
    raised after it was collected. talk must not raise SystemExit."""
    def go():
        try:
            return talk()
        except BaseException:
            process.kill()
            raise

    try:
        result, ended = race_threads([go, lambda: settle(process, limit)], limit=limit + LIMIT,
                                     unblock=[process.kill])
    except BaseException:
        reap([process], grace=0.0)
        raise
    return result, ended


def reap_at_exit(process):
    """Owns a child until the harness ends, however it ends. A child that was
    already collected is left alone."""
    atexit.register(reap, [process], 0.0)


def guarded(errors, what, action):
    """Runs one cleanup step. Its failure is recorded and returns None."""
    try:
        return action()
    except Exception as error:
        errors.append(f"{what}: {error!r}")
        return None


def collected(process):
    """What settle() took from this child, or None if it has not collected it.
    A child that was only polled may still hold unread output, so it does not
    count."""
    return getattr(process, "collected_as", None)


def withhold(process):
    """Drops both streams from what a later settle or reap of a collected child
    returns. Exit status, timeout and cleanup errors stay."""
    first = collected(process)
    if first is not None:
        process.collected_as = first._replace(out=b"", err=b"")


def settle(process, limit=LIMIT):
    """Drains, reaps and closes one child. Both pipes are read while it is
    awaited, and it is killed when limit seconds pass. A child is collected
    once: a later call returns the first result."""
    first = collected(process)
    if first is not None:
        return first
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
    ended = Ended(out or b"", err or b"", process.returncode, timed_out, errors)
    # A child that could not be reaped is tried again by the next caller.
    if process.returncode is not None:
        process.collected_as = ended
    return ended


def settle_all(processes, limit=LIMIT):
    """settle() of several children at once in the calling thread: one selector
    reads every pipe under one deadline, so that none waits for the reading of
    another. A child that has not closed its pipes and ended by then is killed.
    Returns the Ended of each, in order. A pipe must not have been read through
    its own buffer before, as read_line() does not. An over-limit pipe is still
    drained, but neither pipe of that child is published."""
    errors = [[] for _ in processes]
    late = [False] * len(processes)
    taken = [{"stdout": bytearray(), "stderr": bytearray()} for _ in processes]
    overflow = [set() for _ in processes]
    pending = [index for index, process in enumerate(processes) if collected(process) is None]
    with selectors.DefaultSelector() as ready:
        for index in pending:
            process = processes[index]
            if process.stdin is not None:
                guarded(errors[index], "close stdin", process.stdin.close)
                process.stdin = None
            for name in ("stdout", "stderr"):
                stream = getattr(process, name)
                if stream is not None and not stream.closed:
                    ready.register(stream.fileno(), selectors.EVENT_READ, (index, name))

        def pump(deadline):
            while ready.get_map():
                left = deadline - time.monotonic()
                if left <= 0:
                    return
                for key, _ in ready.select(left):
                    index, name = key.data
                    chunk = guarded(errors[index], "drain", lambda: os.read(key.fd, 65536))
                    if chunk:
                        if name in overflow[index]:
                            continue
                        buffer = taken[index][name]
                        if len(chunk) <= CONCURRENT_PIPE_LIMIT - len(buffer):
                            buffer.extend(chunk)
                        else:
                            errors[index].append(f"{name} exceeded {CONCURRENT_PIPE_LIMIT} bytes")
                            overflow[index].add(name)
                            buffer.clear()
                    else:
                        ready.unregister(key.fd)

        deadline = time.monotonic() + limit
        pump(deadline)
        for index in {key.data[0] for key in ready.get_map().values()}:
            late[index] = True
            guarded(errors[index], "kill", processes[index].kill)
        # What a killed child had written. A pipe that a grandchild holds stays.
        pump(time.monotonic() + END_GRACE)
        for index in {key.data[0] for key in ready.get_map().values()}:
            errors[index].append("drain: a pipe stayed open")
    for index in pending:
        process = processes[index]
        try:
            process.wait(timeout=max(0.0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            late[index] = True
            guarded(errors[index], "kill", process.kill)
            guarded(errors[index], "wait", lambda: process.wait(timeout=LIMIT))
        for stream in (process.stdout, process.stderr):
            if stream is not None:
                guarded(errors[index], "close", stream.close)
    ended = []
    for index, process in enumerate(processes):
        first = collected(process)
        if first is None:
            out = b"" if overflow[index] else bytes(taken[index]["stdout"])
            err = b"" if overflow[index] else bytes(taken[index]["stderr"])
            first = Ended(out, err, process.returncode, late[index], errors[index])
            if process.returncode is not None:
                process.collected_as = first
        ended.append(first)
    return ended


@contextlib.contextmanager
def gated(process, release, home=None, limit=LIMIT):
    """Owns a running command that waits behind a gate. Leaving the context
    opens the gate with release() and collects the command within limit
    seconds, after which it is killed. A gate that could not be opened is not
    waited for: the command is terminated at once. With home, no scripted
    fixture of that HOME (FIXTURE_PRELUDE) survives. A failure of the body is
    kept and carries what went wrong here. Without one, what went wrong raises
    RaceFailed. collected(process) then has what the command left."""
    failure = None
    try:
        yield
    except BaseException as error:
        failure = error
        raise
    finally:
        errors = []
        guarded(errors, "release", release)
        if errors:
            [ended] = reap([process], grace=END_GRACE)
        else:
            ended = settle(process, limit)
            if ended.timed_out:
                errors.append(f"the released command did not end in {limit} seconds")
        errors.extend(ended.errors)
        if home is not None:
            # A fixture whose command was ended for it would wait for its gate.
            if errors or failure is not None:
                guarded(errors, "stop fixtures", (home / "closed").touch)
            guarded(errors, "fixtures", lambda: wait_unlocked(home, limit))
        if errors:
            what = f"gated command: {errors}, " + evidence("command", ended)
            if failure is None:
                raise RaceFailed(what)
            failure.add_note(what)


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
