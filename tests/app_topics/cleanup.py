"""The end of a check that holds an offline agent of tests/delegate_agents.

The agent runs in a process group of its own, which its record names. Nothing
here signals that group or any recorded number: after the agent has ended the
number may belong to someone else. On failure the agent's private release file
ends it, and its exit is only observed.
"""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess
import time

# The longest wait for the held noko once nothing holds its agent.
REAP_LIMIT = 60
# Past the 40 seconds after which the fixture ends itself.
GONE_LIMIT = 60
# For a process that has ended and is not yet collected.
GRACE = 5


def alive(pid):
    """Whether some process has this number. Signal 0 delivers nothing."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def recorded(exe):
    """(the process numbers of the complete launch records, what is wrong with
    the record). A cut, unreadable or malformed line is a fault, since a process
    may be missing from the answer; the valid launches are still returned. No
    number that is no positive process number is ever returned."""
    pids, faults = [], []
    try:
        data = Path(f"{exe}.obs").read_bytes()
    except FileNotFoundError:
        return pids, faults
    except OSError as error:
        return pids, [f"the fixture record cannot be read: {error}"]
    for line in data.splitlines(keepends=True):
        try:
            if not line.endswith(b"\n"):
                raise ValueError("a cut record")
            row = json.loads(line)
            if not isinstance(row, dict):
                raise ValueError("not an object")
            if "argv" not in row and "pid" not in row:
                continue
            pid = row.get("pid")
            # bool is an int to Python and no process number.
            if type(pid) is not int or not 0 < pid <= 0x7fffffff:
                raise ValueError("a launch without a process number")
        except ValueError as error:
            faults.append(f"the fixture record cannot be read: {error}: {line!r}")
        else:
            pids.append(pid)
    return pids, faults


def settle(exe, held, passed, probe=alive, clock=time.monotonic, sleep=time.sleep, ready=False):
    """Ends one held run and returns what could not be shown to have ended. held
    is the noko this process started. passed: the screen cancelled the agent and
    nothing failed, so no release is needed and none may be needed. ready: the
    agent was seen running, so its launch must be on record. No failure of one
    step keeps the later steps from running."""
    release = Path(f"{exe}.release")
    problems = []

    def let_go():
        try:
            release.touch(mode=0o600)
        except OSError as error:
            problems.append(f"the fixture cannot be released: {error}")

    if not passed:
        let_go()
    forced = False
    try:
        if held.poll() is None:
            try:
                held.wait(REAP_LIMIT)
            except subprocess.TimeoutExpired:
                forced = True
                problems.append("the held noko did not end and was killed")
                # Our own child, not yet collected, so the number is still its own.
                held.kill()
                held.wait(REAP_LIMIT)
    except (OSError, subprocess.TimeoutExpired) as error:
        forced = True
        problems.append(f"the held noko was not reaped: {error}")
    left, faults = recorded(exe)
    if faults:
        problems += faults
        let_go()
    if (passed or ready or forced) and not left:
        problems.append("no complete launch record of the fixture")
        let_go()

    def gone_within(limit, pids):
        deadline = clock() + limit
        while True:
            pids = [pid for pid in pids if probe(pid)]
            if not pids or clock() >= deadline:
                return pids
            sleep(0.02)

    if passed and left:
        left = gone_within(GRACE, left)
        if left:
            problems.append(f"the cancel left the fixture running: {left}")
            let_go()
    left = gone_within(GONE_LIMIT, left)
    if left:
        problems.append(f"fixture exit not observed: {left}")
    return problems


class Run:
    """What the body of one held run has seen. ready: the agent showed running."""
    ready = False


@contextmanager
def held_agent(exe, held, **hooks):
    """Around the use of one held run. A failure to end it is never dropped, and
    keeps the failure that led to it."""
    run = Run()
    try:
        yield run
    except BaseException as error:
        problems = settle(exe, held, False, ready=run.ready, **hooks)
        if problems:
            raise AssertionError(f"{type(error).__name__}: {error}; cleanup: {problems}") from error
        raise
    problems = settle(exe, held, True, ready=run.ready, **hooks)
    if problems:
        raise AssertionError(f"cleanup: {problems}")
