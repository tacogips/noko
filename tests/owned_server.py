"""The one owner of a server child in the loopback harnesses (workflow editor and
workflow drafts). Importing this module starts nothing.

`release` ends the child and its pipes whatever fails on the way: it kills a
child that still runs, drains it, waits until a wait delivers the terminal
status, closes each of its pipes on its own and records the status once. A primary error stays the
error that propagates.
"""
from pathlib import Path
import subprocess
import sys

sys.path.append(str(Path(__file__).resolve().parent))
from workflow_process import PROCESS_LIMIT, reap  # noqa: E402


class Owned:
    def __init__(self, process, label):
        self.process, self.label = process, label
        self.records = []

    def release(self, primary=None):
        """Idempotent. A cleanup error is raised only when `primary` is None."""
        if self.records:
            return
        process, failure = self.process, None
        try:
            if process.poll() is None:
                process.kill()
        except BaseException as error:
            failure = error
        try:
            process.communicate(timeout=PROCESS_LIMIT)
        except BaseException as error:
            failure = failure or error
        # Draining may have failed, so the wait is its own step and ends only
        # with a terminal status.
        code, _, interrupt = reap(self.label, process, self.label, PROCESS_LIMIT)
        failure = failure or interrupt
        # A writer or server started without a pipe for its input has no stdin.
        for stream in (getattr(process, "stdin", None), process.stdout, process.stderr):
            try:
                if stream is not None:
                    stream.close()
            except BaseException as error:
                failure = failure or error
        self.records.append(code)
        if failure is not None:
            if primary is None:
                raise failure
            print(f"cleanup of {self.label} also failed: {type(failure).__name__}: {failure}", flush=True)


# -- the judgments of release, on a scripted child ------------------------------

class _Stream:
    def __init__(self):
        self.closed = False

    def close(self):
        self.closed = True


class _Child:
    """Each of `waits` answers one wait: None times out, an exception is raised,
    a number is the terminal status, which later calls repeat."""

    def __init__(self, waits, drain=None, code=None):
        self.waits, self.drain, self.code = list(waits), drain, code
        self.signals = 0
        self.stdin, self.stdout, self.stderr = _Stream(), _Stream(), _Stream()

    def poll(self):
        return self.code

    def kill(self):
        self.signals += 1

    def communicate(self, timeout):
        if self.drain is not None:
            raise self.drain
        return b"", b""

    def wait(self, timeout):
        if self.code is not None:
            return self.code
        status = self.waits.pop(0)
        if status is None:
            raise subprocess.TimeoutExpired("scripted", timeout)
        if isinstance(status, BaseException):
            raise status
        self.code = status
        return status


def check_release(check):
    """`check(condition, what)` is the harness's own judgment."""
    def run(child, primary=None):
        owned, raised = Owned(child, "control"), None
        try:
            owned.release(primary)
        except BaseException as error:
            raised = error
        owned.release(primary)
        check(all(s.closed for s in (child.stdin, child.stdout, child.stderr) if s is not None),
              "control: a pipe stayed open")
        check(owned.records == [child.code] and child.code is not None, f"control: records {owned.records}")
        return raised

    silent = _Child([], code=0)
    silent.stdin = None
    check(run(silent) is None, "control: a child without stdin")
    stopped = _Child([], code=0)
    check(run(stopped) is None and stopped.signals == 0, "control: a stopped child was signalled")
    drain = OSError("drain")
    failed = _Child([None, KeyboardInterrupt(), -9], drain=drain)
    check(run(failed) is drain and failed.waits == [], "control: a failed drain lost the child")
    partial = _Child([KeyboardInterrupt(), -9])
    check(isinstance(run(partial), KeyboardInterrupt) and partial.waits == [], "control: an interrupted wait")
    kept = _Child([-9], drain=drain)
    check(run(kept, primary=ValueError("startup")) is None, "control: cleanup replaced the primary error")
