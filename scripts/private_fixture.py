#!/usr/bin/env python3
"""Runs one native test command with a private fixture directory.

usage: private_fixture.py --log FILE --tests N [--chdir] [--timeout S] [--root DIR] -- COMMAND...

The fixture is a new run directory below the build root of this checkout
(scripts/odin_paths.py). The root is taken below the per-user temporary
directory, because a store refuses a path below a directory that others can
write, and every ancestor is checked. TMPDIR, TMP and TEMP name the fixture,
and --chdir also makes it the working directory. The complete output goes to
FILE. Its first line names the fixture. Its last line records what happened:

    private_fixture: child=STATUS timeout=true|false exit=EXIT reason=TEXT

child is the reaped status of the command as subprocess reports it (negative for
a signal), or none when it did not start or was not reaped. Nothing is removed.

Exit: 0 the command passed and reported N tests; the exit of a failing command;
124 it ran longer than S seconds; 125 it could not be ended and reaped; 127 it
did not start; 3 the test count differs; 2 refused, or the log is incomplete.
"""
import argparse
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import tempfile

import odin_paths

ROOT = Path(__file__).resolve().parents[1]
# For the exit of a command whose group was killed.
REAP_SECONDS = 60.0


class Refused(Exception):
    pass


def check_ancestors(path):
    """No other user may write path or a directory above it."""
    for folder in (path, *path.parents):
        mode = os.stat(folder).st_mode
        if mode & (stat.S_IWGRP | stat.S_IWOTH):
            raise Refused(f"others can write {folder}")


def fixture(root):
    """A new private run directory below root."""
    if root is None:
        user = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, capture_output=True,
                              timeout=30).stdout.decode().strip()
        root = os.path.join(os.path.realpath(user), "odin")
    os.environ["ODIN_BUILD_ROOT"] = str(root)
    path = Path(tempfile.mkdtemp(prefix="run.", dir=odin_paths.build_dir(ROOT)))
    check_ancestors(path)
    return path


def spawn(command, path, log, chdir):
    env = dict(os.environ, TMPDIR=str(path), TMP=str(path), TEMP=str(path))
    # Its own group, so that what the command started ends with it.
    return subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, env=env,
                            cwd=path if chdir else None, start_new_session=True)


def collect(process, limit):
    """(status, timed out, cleanup failure). The group is killed when the command
    runs longer than limit; status is None if it could not be reaped."""
    timed_out = False
    failure = None
    try:
        try:
            process.wait(timeout=limit)
        except subprocess.TimeoutExpired:
            timed_out = True
    finally:
        if process.returncode is None:
            try:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=REAP_SECONDS)
            except (OSError, subprocess.TimeoutExpired) as error:
                failure = f"the command was not reaped: {error}"
    return process.returncode, timed_out, failure


def judge(status, timed_out, failure, log_text, args):
    """(wrapper exit, reason) of a command that started."""
    if failure or status is None:
        return 125, failure or "the command was not reaped"
    if timed_out:
        return 124, f"ran longer than {args.timeout:g} seconds"
    if status != 0:
        # A signal is reported as the shell does.
        return status if status > 0 else 128 - status, f"command exit {status}"
    if not re.search(rf"\bFinished {args.tests} tests?\b", log_text):
        return 3, f"the output does not report {args.tests} finished tests"
    return 0, f"command exit 0, {args.tests} tests"


def main(argv):
    parser = argparse.ArgumentParser(description="private native test fixture")
    parser.add_argument("--log", required=True, type=Path)
    parser.add_argument("--tests", required=True, type=int)
    parser.add_argument("--chdir", action="store_true")
    parser.add_argument("--timeout", type=float, default=1800.0)
    parser.add_argument("--root", type=Path)
    parser.add_argument("command", nargs="+")
    args = parser.parse_args(argv)
    log_path = args.log.resolve()
    try:
        path = fixture(args.root)
        status, timed_out, failure, not_started = None, False, None, None
        with log_path.open("x") as log:
            print(f"fixture {path}", file=log, flush=True)
            try:
                process = spawn(args.command, path, log, args.chdir)
            except OSError as error:
                not_started = error
            else:
                status, timed_out, failure = collect(process, args.timeout)
        if not_started is not None:
            result, reason = 127, f"command not started: {not_started}"
        else:
            result, reason = judge(status, timed_out, failure, log_path.read_text(errors="replace"), args)
        # On a line of its own, whatever the command wrote last.
        with log_path.open("a") as log:
            print(f"\nprivate_fixture: child={'none' if status is None else status} "
                  f"timeout={'true' if timed_out else 'false'} exit={result} reason={reason}", file=log)
    except (OSError, Refused, subprocess.SubprocessError) as error:
        print(f"private_fixture: refused: {error}", file=sys.stderr)
        return 2
    print(log_path.read_text(errors="replace"), end="")
    print(f"private_fixture: log {log_path}")
    return result


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
