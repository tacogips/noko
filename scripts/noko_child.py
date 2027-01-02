"""Owned child processes under the one acquisition deadline of noko_artifact.py."""

import contextlib
import contextvars
import errno
import os
import signal
import subprocess
import time
from pathlib import Path

# One deadline covers a whole acquisition: the lock wait, every probe and the compiler.
ACQUIRE_SECONDS = 3600
DEADLINE = contextvars.ContextVar("noko_artifact_deadline", default=None)


class Rejected(Exception):
    """A session or its inputs cannot be trusted. Nothing is delivered."""


def time_left():
    """Seconds left for the running acquisition. An expired one is refused, never retried."""
    deadline = DEADLINE.get()
    if deadline is None:
        return ACQUIRE_SECONDS
    clock, end = deadline
    left = end - clock()
    if left <= 0:
        raise Rejected("the acquisition deadline expired")
    return left


def stand_down(watchdog, writer, reaped):
    """Stand the watchdog down, reap it and return why it failed, or None."""
    failure = None
    if reaped:
        # The child is reaped, so the watchdog must not signal its identity.
        try:
            if os.write(writer, b".") != 1:
                failure = OSError(errno.EIO, "the compiler watchdog was not stood down")
        except OSError as error:
            failure = OSError(error.errno, "the compiler watchdog was not stood down")
        if failure:
            # Still unreaped, so this identity is ours. It must be gone before
            # the pipe closes, or end of file would make it signal the child.
            with contextlib.suppress(OSError):
                os.kill(watchdog, signal.SIGKILL)
    with contextlib.suppress(OSError):
        os.close(writer)
    try:
        status = os.waitpid(watchdog, 0)[1]
    except OSError as error:
        return failure or OSError(error.errno, "the compiler watchdog was not reaped")
    if status and not failure:
        failure = OSError(errno.ECHILD, "the compiler watchdog failed")
    return failure


def supervise(argv, cwd=None, env=None, capture=False):
    """Run a compiler child that cannot outlive this process, even after SIGKILL.

    Inside an acquisition the wait ends at its deadline. Signals are forwarded.
    """
    status, output, _ = run_owned(
        argv, cwd=cwd, env=env, stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.STDOUT if capture else None,
    )
    return status, output


def run_owned(argv, cwd=None, env=None, stdin=None, stdout=None, stderr=None, probing=False):
    """Own one child group and its parent-death watchdog. Returns (status, stdout, stderr).

    Every acquisition is covered: whatever fails, the pipes are closed, the child
    group and the watchdog are reaped, the handlers are restored and the first
    failure is the one raised. A watchdog that failed to set up, left early or
    could not be stood down fails the run, whatever the child returned.

    A probe keeps the caller's own signal handling: a signal ends this process as
    before, and the cleanup below or the watchdog ends the group.
    """
    reader = writer = child = watchdog = failure = None
    output = errors = None
    previous = {}

    def forward(number, _frame):
        # A reaped identity may already name another process group.
        if child.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(child.pid, number)

    try:
        reader, writer = os.pipe()
        # Refuses an expired acquisition before anything is launched.
        time_left()
        child = subprocess.Popen(
            argv, cwd=cwd, env=env, process_group=0, stdin=stdin, stdout=stdout, stderr=stderr
        )
        watchdog = os.fork()
        if watchdog == 0:
            status = 1
            try:
                os.close(writer)
                os.setpgid(0, 0)
                null = os.open(os.devnull, os.O_RDWR)
                for descriptor in (0, 1, 2):
                    os.dup2(null, descriptor)
                for stream in (child.stdout, child.stderr):
                    if stream:
                        stream.close()
                if not os.read(reader, 1):
                    os.killpg(child.pid, signal.SIGKILL)
                status = 0
            finally:
                os._exit(status)
        os.close(reader)
        reader = None
        if not probing:
            for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                previous[number] = signal.signal(number, forward)
        try:
            # Taken after the spawn, so the launch is not waited for twice.
            limit = time_left() if probing or DEADLINE.get() is not None else None
            output, errors = child.communicate(timeout=limit)
        except subprocess.TimeoutExpired as error:
            what = f"a probe ({Path(argv[0]).name})" if probing else "the compiler"
            raise Rejected(f"{what} passed the acquisition deadline") from error
    finally:
        if child is not None:
            if child.returncode is None:
                with contextlib.suppress(OSError):
                    os.killpg(child.pid, signal.SIGKILL)
                with contextlib.suppress(OSError):
                    child.wait()
            for stream in (child.stdout, child.stderr):
                if stream:
                    with contextlib.suppress(OSError):
                        stream.close()
        if reader is not None:
            with contextlib.suppress(OSError):
                os.close(reader)
        if watchdog:
            failure = stand_down(watchdog, writer, child.returncode is not None)
        elif writer is not None:
            with contextlib.suppress(OSError):
                os.close(writer)
        for number, handler in previous.items():
            signal.signal(number, handler)
    # Reached only without an earlier failure, which keeps its precedence.
    if failure:
        raise failure
    return child.returncode, output or b"", errors or b""
