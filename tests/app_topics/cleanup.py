"""The end of a check that holds an offline agent of tests/delegate_agents.

The agent runs in a process group of its own, which its record names. Nothing
here signals that group or any recorded number: after the agent has ended the
number may belong to someone else. The fixture lock also witnesses admitted
agents that have yet to log. The private closed marker fences later starts.
"""
from pathlib import Path
import subprocess
import sys
import time

tests = Path(__file__).resolve().parents[1]
sys.path.append(str(tests))
sys.path.append(str(tests / "app_shell"))
from held import alive, ending, gone_within, strict_object  # noqa: E402
from owned import RaceFailed, wait_unlocked  # noqa: E402

# The longest wait for the held noko once nothing holds its agent.
REAP_LIMIT = 60
# Past the 40 seconds after which the fixture ends itself.
GONE_LIMIT = 60
# For a process that has ended and is not yet collected.
GRACE = 5


def process_number(value):
    """bool is an int to Python and no process number."""
    return type(value) is int and 0 < value <= 0x7fffffff


def recorded(exe):
    """(the process numbers of the complete launch records, the other numbers of
    processes the record names, what is wrong with the record). A launch has a
    process number and its arguments, a list of texts. A cut, unreadable or
    malformed line is a fault, since a process may be missing from the answer,
    and so is a child, which the held scenario does not start. The valid
    launches are still returned, and of a faulty line its valid numbers, to be
    observed. No value that is no positive process number is ever returned."""
    pids, others, faults = [], [], []
    try:
        data = Path(f"{exe}.obs").read_bytes()
    except FileNotFoundError:
        return pids, others, faults
    except OSError as error:
        return pids, others, [f"the fixture record cannot be read: {error}"]
    for line in data.splitlines(keepends=True):
        try:
            if not line.endswith(b"\n"):
                raise ValueError("a cut record")
            row = strict_object(line)
            if "child" in row:
                faults.append(f"the fixture record names an unexpected child: {line!r}")
                if process_number(row["child"]):
                    others.append(row["child"])
            if "argv" not in row and "pid" not in row:
                continue
            pid, argv = row.get("pid"), row.get("argv")
            if not process_number(pid):
                raise ValueError("a launch without a process number")
            if type(argv) is not list or any(type(argument) is not str for argument in argv):
                others.append(pid)
                raise ValueError("a launch without its argument list")
        except ValueError as error:
            faults.append(f"the fixture record cannot be read: {error}: {line!r}")
        else:
            pids.append(pid)
    return pids, others, faults


def settle(exe, held, passed, probe=alive, clock=time.monotonic, sleep=time.sleep, ready=False):
    """Ends one held run and returns what could not be shown to have ended. held
    is the noko this process started. passed: the screen cancelled the agent and
    nothing failed, so no release is needed and none may be needed. ready: the
    agent was seen running, so its launch must be on record. No failure of one
    step keeps the later steps from running."""
    release = Path(f"{exe}.release")
    closed = exe.parent / "closed"
    problems = []
    release_attempted = False

    def let_go():
        nonlocal release_attempted
        release_attempted = True
        try:
            release.touch(mode=0o600)
        except OSError as error:
            problems.append(f"the fixture cannot be released: {error}")

    def fence():
        try:
            closed.touch(mode=0o600)
        except OSError as error:
            problems.append(f"the fixture directory cannot be closed: {error}")

    def stop():
        let_go()
        fence()

    def drain(limit, problem):
        try:
            wait_unlocked(exe.parent, limit)
        except (OSError, RaceFailed) as error:
            problems.append(f"{problem}: {error}")
            return False
        return True

    if not passed:
        stop()
    forced = False
    try:
        if held.poll() is None:
            try:
                held.wait(REAP_LIMIT)
            except subprocess.TimeoutExpired:
                forced = True
                if passed:
                    stop()
                refused = None
                # Our own child, not yet collected, so the number is still its own.
                try:
                    held.kill()
                except OSError as error:
                    refused = error
                if refused is None:
                    problems.append("the held noko did not end and was killed")
                else:
                    problems += ["the held noko did not end", f"the held noko could not be killed: {refused}"]
                    # A release retry can still let the sender exit by itself.
                    let_go()
                held.wait(REAP_LIMIT)
    except (OSError, subprocess.TimeoutExpired) as error:
        if passed and not forced:
            stop()
        forced = True
        problems.append(f"the held noko was not reaped: {error}")

    def read_launches():
        pids, others, faults = recorded(exe)
        if (passed or ready or forced) and not pids:
            faults.append("no complete launch record of the fixture")
        return pids + others, faults

    left, first_faults, gone = [], [], set()
    if passed and not forced:
        if drain(GRACE, "the cancel did not drain the fixture lock"):
            pids, first_faults = read_launches()
            problems.extend(first_faults)
            left = gone_within(GRACE, pids, probe, clock, sleep)
            gone = set(pids).difference(left)
            if left:
                problems.append(f"the cancel left the fixture running: {left}")
        fence()
        if problems:
            let_go()

    drain(GONE_LIMIT, "fixture lock drain failed")
    pids, faults = read_launches()
    new_faults = [fault for fault in faults if fault not in first_faults]
    problems.extend(new_faults)
    if problems and not release_attempted:
        let_go()
    left = list(dict.fromkeys(pid for pid in left + pids if pid not in gone))
    left = gone_within(GONE_LIMIT, left, probe, clock, sleep)
    if left:
        problems.append(f"fixture exit not observed: {left}")
    return problems


def held_agent(exe, held, **hooks):
    """Around the use of one held run (held.ending)."""
    return ending(lambda passed, ready: settle(exe, held, passed, ready=ready, **hooks))
