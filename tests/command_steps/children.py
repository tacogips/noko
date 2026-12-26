"""The children and jobs of the black box checks: bounded cleanup of a child
that a check started, and the job budget of one check."""
import subprocess
from concurrent.futures import ThreadPoolExecutor

# Independent cases of one check that run at once. Checks also run side by side,
# and no case starts a pool of its own.
JOBS = 2


def run_jobs(one, items):
    """Runs one(item) for every item, at most JOBS at once, and returns what
    they returned in item order. Every item runs even when one raises, and then
    the first failure in item order is raised."""
    with ThreadPoolExecutor(JOBS) as pool:
        futures = [pool.submit(one, item) for item in items]
    return [future.result() for future in futures]


# Seconds to read what a killed child left, and then to reap it.
GRACE = 30


def reap(child, grace=GRACE):
    """For a finally clause. A child without a return code is killed, its pipes
    are read for at most `grace` seconds, even when another process still holds
    them open, and it is waited for. A completed child is never signalled. Its
    pipes are closed either way. Never raises for a pipe or a wait, so the
    failure that led here stays the one reported. False when the child could not
    be reaped; the caller then fails its check."""
    if child.returncode is None:
        try:
            if child.poll() is None:
                child.kill()
            child.communicate(timeout=grace)
        except (subprocess.TimeoutExpired, OSError, ValueError):
            pass
    for pipe in (child.stdin, child.stdout, child.stderr):
        if pipe is not None:
            try:
                pipe.close()
            except OSError:
                pass
    if child.returncode is None:
        try:
            child.wait(timeout=grace)
        except (subprocess.TimeoutExpired, OSError):
            print("FAIL child %d was not reaped" % child.pid, flush=True)
    return child.returncode is not None
