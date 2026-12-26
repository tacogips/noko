"""Runs the lane warning test of the command's test binary, one process per mode.

usage: note.py TEST_BINARY DIRECTORY

The clean run and the closed-reader run must each pass as one complete test.
The unprotected control makes the same closed-reader write without the
protection and must be ended by SIGPIPE: only that shows that the write reaches
a pipe without a reader and that the protection is what keeps the process alive.
"""

import os
import signal
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import test_completion  # noqa: E402

TEST = "main.a_lane_note_never_waits_for_its_reader"
MODE = "NOKO_TEST_MATRIX_NOTE"
# Seconds: the machine can be heavily loaded.
LIMIT = 1800
ARMED = "matrix-note: unprotected write armed"
CLOSED = "matrix-note: closed reader refused"


def run(binary, directory, mode):
    """(exit status, output) of one process, with its own log and temporary directory."""
    name = mode or "clean"
    fixture = directory / name
    fixture.mkdir(mode=0o700)
    log = directory / f"{name}.log"
    with log.open("wb") as sink:
        # At the limit subprocess.run kills the child, reaps it and raises.
        done = subprocess.run(
            [str(binary), f"-tests:{TEST}"],
            cwd=fixture,
            env={**os.environ, "TMPDIR": str(fixture), MODE: mode},
            stdin=subprocess.DEVNULL,
            stdout=sink,
            stderr=subprocess.STDOUT,
            timeout=LIMIT,
        )
    output = log.read_bytes().decode("utf-8", "replace")
    print(f"matrix-note: {name}: exit status {done.returncode}, log {log}", flush=True)
    return done.returncode, output


def passed(status, output):
    """Why a run that must pass does not count, or None."""
    return test_completion.problem(output, 1, status)


def main(argv):
    if len(argv) != 2:
        print("usage: note.py TEST_BINARY DIRECTORY", file=sys.stderr)
        return 2
    binary = Path(argv[0]).resolve(strict=True)
    directory = Path(argv[1]).resolve()
    directory.mkdir(mode=0o700)
    failures = []

    status, output = run(binary, directory, "")
    found = passed(status, output)
    if found or ARMED in output:
        failures.append(("clean", found or "the control ran in it", output))

    status, output = run(binary, directory, "closed")
    found = passed(status, output)
    if found or CLOSED not in output:
        failures.append(("closed", found or "the closed reader was not reached", output))

    status, output = run(binary, directory, "unprotected")
    if status != -signal.SIGPIPE or ARMED not in output or test_completion.MENTION.search(output):
        failures.append(("unprotected", f"wanted death by SIGPIPE after the setup, exit status {status}", output))

    for name, why, output in failures:
        print(f"matrix-note: {name}: {why}\n{output}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
