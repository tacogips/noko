"""The end of a check that holds an offline agent behind a noko it started.

The agent runs in a process group of its own. Nothing here signals that group or
any recorded process number: after the agent has ended the number may belong to
someone else. Only the noko this process started is signalled, and the exit of a
recorded agent is only observed.

`ending` is the shape every such check shares; `held_run` is the one for the
agent of tests/direct_run/fake_claude.py, which appends each launch to a private
ledger and ends itself after 30 seconds.
"""
from contextlib import contextmanager
import json
import math
import os
from pathlib import Path
import signal
import subprocess
import time

# The longest wait for the noko this process started.
REAP_LIMIT = 60
# Past the 30 seconds after which the fixture ends itself.
GONE_LIMIT = 60


def alive(pid):
    """Whether some process has this number. Signal 0 delivers nothing."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def gone_within(limit, pids, probe=alive, clock=time.monotonic, sleep=time.sleep):
    """The numbers still in use after at most limit seconds."""
    deadline = clock() + limit
    while True:
        pids = [pid for pid in pids if probe(pid)]
        if not pids or clock() >= deadline:
            return pids
        sleep(0.02)


class Run:
    """What the body of one held run has seen. ready: the agent showed running."""
    ready = False


@contextmanager
def ending(settle):
    """Around the use of one held run. settle(passed, ready) ends it and returns
    what could not be shown to have ended. Such a failure is never dropped, and
    keeps the failure that led to it."""
    run = Run()
    try:
        yield run
    except BaseException as error:
        problems = settle(False, run.ready)
        if problems:
            raise AssertionError(f"{type(error).__name__}: {error}; cleanup: {problems}") from error
        raise
    problems = settle(True, run.ready)
    if problems:
        raise AssertionError(f"cleanup: {problems}")


def _one_of_each(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            # Not the key: it may be the value that must not be shown.
            raise ValueError("a key twice")
        out[key] = value
    return out


def _no_constant(name):
    raise ValueError(f"not JSON: {name}")


def _finite(text):
    value = float(text)
    # 1e400 is a number of JSON that no float holds. Its text is not shown.
    if not math.isfinite(value):
        raise ValueError("a number beyond the floats")
    return value


def strict_value(data, root):
    """data (bytes) as one JSON value of the type `root`, dict or list, in UTF-8
    with no key twice at any depth and no NaN or infinity, else ValueError. Of
    two fields of one name neither is taken. No message holds a value of data."""
    value = json.loads(data.decode("utf-8"), object_pairs_hook=_one_of_each, parse_constant=_no_constant,
                       parse_float=_finite)
    if type(value) is not root:
        raise ValueError("no object" if root is dict else "no array")
    return value


def strict_object(data):
    """strict_value with an object: the suites read every ledger, driver record
    and reply with it or with strict_value."""
    return strict_value(data, dict)


def launches(ledger):
    """The launch lines of a ledger, each with its LF; an absent ledger has none."""
    try:
        return Path(ledger).read_bytes().splitlines(keepends=True)
    except FileNotFoundError:
        return []


def new_launches(ledger, before):
    """(the process numbers named after the first `before` lines, how many of
    those lines are complete launch records, what is wrong with the record).

    A complete record is what tests/direct_run/fake_claude.py writes: a text
    `prompt`, a list of texts `argv` and a process number `pid`. A number read
    without doubt is returned even when another field is wrong, so that its exit
    is still observed. No message holds a line: it has the prompt."""
    try:
        lines = launches(ledger)
    except OSError as error:
        return [], 0, [f"the ledger cannot be read: {error}"]
    pids, complete, faults = [], 0, []
    if len(lines) < before:
        faults.append(f"the ledger lost lines: {len(lines)} of {before}")
    for number, line in enumerate(lines[before:], before + 1):
        try:
            if not line.endswith(b"\n"):
                raise ValueError("a cut record")
            record = strict_object(line)
            pid = record.get("pid")
            # bool is an int to Python and no process number.
            if type(pid) is not int or not 0 < pid <= 0x7fffffff:
                raise ValueError("a launch without a process number")
            pids.append(pid)
            argv = record.get("argv")
            if type(record.get("prompt")) is not str or type(argv) is not list or any(type(a) is not str for a in argv):
                raise ValueError("a launch without its prompt and arguments")
        except UnicodeDecodeError:
            # Its text holds bytes of the line.
            faults.append(f"the ledger cannot be read: line {number} is not UTF-8")
        except ValueError as error:
            faults.append(f"the ledger cannot be read: line {number}: {error}")
        else:
            complete += 1
    return pids, complete, faults


def finished_launch(ledger):
    """1, the ledger lines of a finished run of one agent step: exactly one
    complete record and nothing beside it. A second launch, a fault or no record
    fails. Nothing is probed or signalled: the run has ended and its numbers may
    belong to others."""
    _, complete, faults = new_launches(ledger, 0)
    if faults or complete != 1:
        raise AssertionError(f"the finished run has {complete} complete launch records, want 1: {faults}")
    return 1


def reap(held, passed, limit=REAP_LIMIT):
    """Ends the noko this process started. A passed body has asked it to end, so
    it is only waited for; after a failure it is interrupted first, which also
    ends its agent. Killing it is the last resort, for this child only. A signal
    that cannot be sent is a problem of its own and never skips a wait."""
    problems = []

    def interrupt():
        try:
            held.send_signal(signal.SIGINT)
        except OSError as error:
            problems.append(f"the held noko was not interrupted: {error}")

    def collected():
        try:
            held.wait(limit)
        except (OSError, subprocess.TimeoutExpired) as error:
            return error
        return None

    try:
        if held.poll() is not None:
            return problems
    except OSError as error:
        problems.append(f"the held noko cannot be asked for: {error}")
    if not passed:
        interrupt()
    if collected() is None:
        return problems
    problems.append("the held noko did not end")
    if passed:
        interrupt()
        if collected() is None:
            return problems
    # Our own child, not yet collected, so the number is still its own.
    killed = True
    try:
        held.kill()
    except OSError as error:
        killed = False
        problems.append(f"the held noko could not be killed: {error}")
    error = collected()
    if error is not None:
        problems.append(f"the held noko was not reaped: {error}")
    elif killed:
        problems.append("the held noko was killed")
    return problems


def settle_launch(ledger, held, before, passed, ready, probe=alive, clock=time.monotonic, sleep=time.sleep):
    """Ends one held run and returns what could not be shown to have ended.
    before: the ledger lines of earlier, finished launches, which are left
    alone. The held run has one agent: after readiness or a passed body exactly
    one new record, and never more than one. Every new number is observed."""
    problems = reap(held, passed)
    pids, complete, faults = new_launches(ledger, before)
    problems += faults
    if complete > 1:
        problems.append(f"{complete} complete launch records for one held agent")
    elif (passed or ready) and not complete:
        problems.append("no complete launch record of the held agent")
    left = gone_within(GONE_LIMIT, pids, probe, clock, sleep)
    if left:
        problems.append(f"agent exit not observed: {left}")
    return problems


def held_run(ledger, held, before, **hooks):
    """held: the Popen of the noko whose run launches one more agent after the
    `before` lines that the ledger already has."""
    return ending(lambda passed, ready: settle_launch(ledger, held, before, passed, ready, **hooks))
