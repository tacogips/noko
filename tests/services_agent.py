"""The offline agent of the services gates, and the end of its processes.

A harness never signals a PID it read from a ledger: the PID may belong to
another process by then. Each fixture watches the files of its own record folder
(owned.FIXTURE_PRELUDE). tests/verdicts_test.py is the control.
"""
import shlex
import sys
from pathlib import Path

import owned

# Test data. No product default and no real model has this name.
MODEL = "fixture-model"
BODY = Path(__file__).with_name("services_claude.py")


def settings(model=MODEL):
    """models.conf of a box."""
    return f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={model}\n"


def install(folder, record):
    """Writes the fake agent of one box into folder and returns its path."""
    script = folder / "fake_claude.py"
    script.write_text(owned.FIXTURE_PRELUDE + BODY.read_text())
    script.chmod(0o600)
    claude = folder / "claude"
    command = [sys.executable, "-IB", str(script), str(record)]
    claude.write_text("#!/bin/sh\nHOME=" + shlex.quote(str(record)) + " exec " + shlex.join(command) + ' "$@"\n')
    claude.chmod(0o700)
    return claude


def wake(record, pid):
    """Lets one held fixture reply."""
    (record / f"wake-{pid}").touch()


def _finish(failure, action):
    """Runs a cleanup. Behind a failure it is noted, so the failure is kept."""
    try:
        action()
    except (OSError, owned.RaceFailed) as error:
        if failure is None:
            raise
        failure.add_note(f"fixture cleanup: {error!r}")


def end(record, failure=None):
    """Ends the fixtures that run now. Later ones of this box run again."""
    _finish(failure, lambda: owned.end_fixtures(record))


def close(record, failure=None):
    """Ends the fixtures for good, also one that only starts later."""
    def stop():
        (record / "closed").touch()
        owned.wait_unlocked(record)

    _finish(failure, stop)


def close_below(scratch, failure=None):
    """close() for every box below the scratch folder of one case."""
    for record in sorted(scratch.glob("box.*/record")):
        close(record, failure)
