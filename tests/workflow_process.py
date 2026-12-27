"""Foreground child processes of the workflow gates and their evidence.

Importing this module runs nothing and touches no file. Every command streams
into its own private log, is reaped before the log is finished and ends it with
one terminal status. The scripted children at the end let a gate prove its own
judgments before anything is compiled.
"""
import itertools
import os
from pathlib import Path
import re
import subprocess
import sys
import threading
import time

# The bound on one command of a gate, and on reaping it after a kill.
PROCESS_LIMIT = 1800
# A refusal is a positive exit status. A signal is not one.
NONZERO = range(1, 256)
# For a caller that judges the exit status itself. A timeout still never passes.
ANY = range(-255, 256)

ANSI = re.compile(r"\x1b\[[0-9;]*m")


def judge(code, expect, timeout, timed_out, interrupt):
    """(passed, status) of one command. No terminal status, a timeout or an interrupted
    wait never passes."""
    status = "incomplete: no terminal status" if code is None else f"exit {code}"
    if timed_out:
        status += f", timeout after {timeout} s"
    if interrupt is not None:
        status += f", interrupted by {type(interrupt).__name__}"
    ok = code is not None and not timed_out and interrupt is None and code in expect
    return ok, status


def reap(label, child, log, timeout):
    """The one owner of `child`. Returns only after a wait delivered its terminal status,
    so the caller cannot touch the shared log or start a command while the child runs.
    A wait that times out or raises kills the child once, then waits on in bounded
    steps. Gives (status, timed out, first exception a wait or the cleanup raised)."""
    code, timed_out, interrupt, killed, first = None, False, None, False, True
    while code is None:
        expired = False
        try:
            code = child.wait(timeout=timeout if first else PROCESS_LIMIT)
        except subprocess.TimeoutExpired:
            expired = True
        except BaseException as error:
            interrupt = interrupt or error
        try:
            if expired and first:
                timed_out = True
            elif expired:
                status = judge(None, (), timeout, timed_out, interrupt)[1]
                print(f"INCOMPLETE {label}: {status}; still waiting after the kill, log: {log}", flush=True)
            if code is None and not killed:
                child.kill()
                killed = True
        except BaseException as error:
            interrupt = interrupt or error
        first = False
    return code, timed_out, interrupt


class Done:
    """One reaped command. `stderr` is empty when both streams share the log."""

    def __init__(self, ok, status, returncode, timed_out, interrupt, stdout, stderr, log):
        self.ok, self.status, self.returncode = ok, status, returncode
        self.timed_out, self.interrupt = timed_out, interrupt
        self.stdout, self.stderr, self.log = stdout, stderr, log

    @property
    def text(self):
        return self.stdout.decode("utf-8", "replace")

    def __repr__(self):
        return (f"Done({self.status}, stdout={self.stdout[:600]!r}, stderr={self.stderr[:600]!r}, "
                f"log={self.log})")


def run_logged(label, cmd, log, expect=(0,), timeout=PROCESS_LIMIT, popen=subprocess.Popen, split=False,
               quiet=False, **options):
    """Runs one command in the foreground and records its actual terminal status.

    `log` must not exist. With `split` the two byte streams go to the `.out` and
    `.err` files beside the log and stay apart. An exception from a wait is kept
    in the result, after the child is reaped and the evidence is written; the
    caller raises it again. `quiet` prints only a failed command."""
    cmd = [os.fsdecode(part) if isinstance(part, bytes) else str(part) for part in cmd]
    options.setdefault("stdin", subprocess.DEVNULL)
    started = time.monotonic()
    with log.open("x+b") as output:
        output.write(os.fsencode("$ " + " ".join(cmd) + "\n"))
        output.flush()
        begin = output.tell()
        sinks = []
        try:
            if split:
                sinks.append(log.with_suffix(".out").open("x+b"))
                sinks.append(log.with_suffix(".err").open("x+b"))
            try:
                child = popen(cmd, stdout=sinks[0] if split else output,
                              stderr=sinks[1] if split else subprocess.STDOUT, **options)
            except BaseException as error:
                output.write(f"\n[incomplete: not started, {type(error).__name__}]\n".encode())
                raise
            code, timed_out, interrupt = reap(label, child, log, timeout)
            if split:
                for sink in sinks:
                    sink.seek(0)
                out, err = sinks[0].read(), sinks[1].read()
            else:
                output.seek(begin)
                out, err = output.read(), b""
        finally:
            for sink in sinks:
                sink.close()
        ok, status = judge(code, expect, timeout, timed_out, interrupt)
        output.seek(0, os.SEEK_END)
        output.write(f"\n[{status}]\n".encode())
    if not ok or not quiet:
        print(f"{'ok  ' if ok else 'FAIL'} {label}: {status} in {time.monotonic() - started:.1f}s log: {log}",
              flush=True)
    return Done(ok, status, code, timed_out, interrupt, out, err, log)


class Checkout:
    """The numbered logs of one gate run. Safe to call from worker threads."""

    def __init__(self, logs, cwd, popen=subprocess.Popen):
        self.logs, self.cwd, self.popen = Path(logs), cwd, popen
        self.counter = itertools.count(1)

    def __call__(self, label, cmd, expect=(0,), timeout=PROCESS_LIMIT, popen=None, **options):
        name = re.sub(r"[^A-Za-z0-9_.-]", "-", label)
        log = self.logs / f"{next(self.counter):02d}-{name}.log"
        options.setdefault("cwd", self.cwd)
        done = run_logged(label, cmd, log, expect, timeout, popen or self.popen, **options)
        if not done.ok:
            print((done.stdout + done.stderr)[-8000:].decode("utf-8", "replace"), flush=True)
        if done.interrupt is not None:
            raise done.interrupt
        return done


# -- test binaries ----------------------------------------------------------

def test_build(run, label, source, binary, mode_flags):
    """Compiles one test binary. No test name is given here; test_run selects them,
    so one build serves every selection of its source, mode and flags."""
    run(label, ["odin", "build", source, "-build-mode:test", *mode_flags, f"-out:{binary}"])


def test_run(run, label, binary, names, count, expect=(0,)):
    """Runs a built test binary and selects `names` at run time; none selects all.
    Returns text only when it supports the expected verdict. The command log
    retains the original line endings."""
    from transcripts import FAILURE_LINE, MEMORY, MENTION, NEGATIVE, POSITIVE
    from web_editor.judgments import failed_row, one_summary

    def refused(reason):
        return f"{label!r}: invalid test evidence ({reason})", False

    if expect not in ((0,), (1,)):
        return refused("unsupported exit expectation")
    failed = expect == (1,)
    names = tuple(names or ())
    if count <= 0 or (names and (len(names) != count or len(set(names)) != count)):
        return refused("wrong selection size")
    if failed and (count != 1 or not names or "." not in names[0]):
        return refused("expected one qualified failure selection")
    command = [binary]
    if names:
        command.append("-tests:" + ",".join(names))
    text = run(label, command, expect=expect)
    # The callers use one_summary and failed_row again on the returned text.
    text = text.replace("\r\n", "\n")
    plain = ANSI.sub("", text)
    if len(MENTION.findall(plain)) != 1 or not one_summary(plain, count, failed):
        return refused("expected one complete runner report")
    surrounding = "\n".join(line for line in plain.split("\n") if not MENTION.search(line))
    if MEMORY.search(plain) or memory_fault(plain):
        return refused("memory fault")
    if NEGATIVE.search(surrounding) or (failed and POSITIVE.search(surrounding)):
        return refused("contradictory verdict")
    if failed:
        if not failed_row(plain, names[0]):
            return refused("wrong failed test row")
    elif FAILURE_LINE.search(surrounding):
        return refused("failed test row on success")
    return text, True


class ScriptedTests:
    """A `run(label, command, expect)` that compiles and runs nothing. It keeps
    each command and answers as correct builds and test binaries would. `counts`
    gives the tests of a binary that is run without a selection, `failing` the
    diagnostics of a test binary that must fail and `says` the output of another
    program. `fault` is "selection", for a selection that matches nothing, or the
    label of a build that fails."""

    def __init__(self, require, counts, failing=None, fault=None, says=None):
        self.require, self.counts, self.failing, self.fault = require, counts, failing or {}, fault
        self.says, self.commands = says or {}, []

    def __call__(self, label, command, expect=(0,)):
        command = [str(part) for part in command]
        self.commands.append(command)
        code, text = 0, ""
        if command[0] == "odin":
            code = 1 if label == self.fault else 0
        else:
            name = Path(command[0]).name
            selected = [p.removeprefix("-tests:").split(",") for p in command[1:] if p.startswith("-tests:")]
            count = len(selected[0]) if selected else self.counts.get(name, 0)
            if self.fault == "selection" and selected:
                count = 0
            text = self.says.get(name, "") + f"Finished {count} test{'' if count == 1 else 's'} in 1ms."
            if name in self.failing:
                summary = "".join(f" - {test}\n" for test in (selected[0] if selected else []))
                code, text = 1, f"{self.failing[name]}{text} The test failed.\n{summary}"
        self.require(code in expect, label)
        return text

    def test_commands(self):
        """The commands without the builds that are not test builds."""
        return [c for c in self.commands if c[:2] != ["odin", "build"] or "-build-mode:test" in c]


def test_launches(commands):
    """What a list of launched argument vectors built and ran:
    {(source, mode flag): sorted selections}, one selection per run of the binary.
    The mode flag is "" for a build that names none. Raises ValueError for a name
    given to the compiler, the same build twice, a build without -build-mode:test,
    two modes on one build or a binary never run."""
    builds, seen, runs = {}, set(), {}
    for command in commands:
        command = [str(part) for part in command]
        if command[:2] == ["odin", "build"]:
            if any("ODIN_TEST_NAMES" in part for part in command):
                raise ValueError(f"a test name was given to the compiler: {command}")
            if "-build-mode:test" not in command:
                raise ValueError(f"not a test build: {command}")
            outs = [part.removeprefix("-out:") for part in command if part.startswith("-out:")]
            modes = [part for part in command if part.startswith("-o:") or part == "-debug"]
            identity = tuple(part for part in command if not part.startswith("-out:"))
            if len(outs) != 1 or len(modes) > 1:
                raise ValueError(f"a test build needs one output and at most one mode: {command}")
            if identity in seen:
                raise ValueError(f"the same build twice: {command}")
            seen.add(identity)
            builds[outs[0]] = (command[2], modes[0] if modes else "")
        elif command[0] in builds:
            names = [part.removeprefix("-tests:") for part in command[1:] if part.startswith("-tests:")]
            runs.setdefault(command[0], []).append(tuple(names[0].split(",")) if names else ())
    found = {}
    for binary, key in builds.items():
        if binary not in runs:
            raise ValueError(f"built and never run: {key}")
        found.setdefault(key, []).extend(sorted(runs[binary]))
    return found


# -- diagnostics of the Odin test runner -------------------------------------

RECORD = re.compile(r"(?m)^(?=\[(?:DEBUG|INFO |WARN |ERROR|FATAL)\] --- |Finished \d+ tests? in )")
FAILED = re.compile(r"\[(?:ERROR|FATAL)\] --- ")
LOCATED = re.compile(r"\[(?:ERROR|FATAL)\] --- [^\n]*?\[([A-Za-z0-9_]+\.odin):(\d+)(?::[^\]\n]*)?\] ")


def failures_of(text):
    """(file, line, message) of every error record. A record without a source
    location is (None, None, record)."""
    found = []
    for chunk in RECORD.split(ANSI.sub("", text)):
        if not FAILED.match(chunk):
            continue
        at = LOCATED.match(chunk)
        if at is None:
            found.append((None, None, chunk.rstrip("\n")))
        else:
            found.append((at[1], int(at[2]), chunk[at.end():].rstrip()))
    return found


def memory_fault(text):
    return "Memory failure" in text or "bad free" in text.lower()


def source_line(path, test, statement):
    """The line number of `statement`, which must occur once in the body of `test`."""
    text = Path(path).read_text()
    start = text.find(f"\n{test} :: proc")
    if start < 0:
        raise ValueError(f"{path} has no test {test}")
    end = text.find("\n@(test)", start)
    body = text[start:end if end >= 0 else len(text)]
    if body.count(statement) != 1:
        raise ValueError(f"{test} does not hold exactly one {statement!r}")
    return text.count("\n", 0, start + body.index(statement)) + 1


# -- scripted children ---------------------------------------------------------

class ScriptedChild:
    """A `popen` that runs nothing. It writes `said`, then answers each wait with
    the next of `waits`: None times out and an exception is raised. Before its
    terminal status it looks at the log with `inspect` and notes what the gate has
    printed, then writes `late`. The status is kept before any of that, so a later
    wait returns it again even when the inspection raised."""

    def __init__(self, said, waits, late, inspect=None):
        self.said, self.waits, self.late = said, list(waits), late
        self.kills, self.limits, self.inspections = 0, [], 0
        self.log_before, self.printed_before = None, ""
        self.code = None
        self.inspect = inspect or (lambda output: Path(output.name).read_bytes())

    def __call__(self, cmd, stdout, **options):
        self.output = stdout
        stdout.write(self.said)
        stdout.flush()
        return self

    def wait(self, timeout):
        self.limits.append(timeout)
        if self.code is not None:
            return self.code
        status = self.waits.pop(0)
        if status is None:
            raise subprocess.TimeoutExpired("scripted", timeout)
        if isinstance(status, BaseException):
            raise status
        self.code = status
        self.inspections += 1
        self.log_before = self.inspect(self.output)
        self.printed_before = getattr(sys.stdout, "getvalue", str)()
        self.output.write(self.late)
        self.output.flush()
        return status

    def kill(self):
        self.kills += 1


class Recorder:
    """A `popen` that runs nothing. `answer(cmd)` gives (status, output). It keeps
    every command and the most children that were open at one time; each wait
    takes `delay` seconds so that overlapping workers are seen."""

    def __init__(self, answer, delay=0.0):
        self.answer, self.delay = answer, delay
        self.commands, self.active, self.peak, self.joined = [], 0, 0, 0
        self.lock = threading.Lock()

    def __call__(self, cmd, stdout, **options):
        status, out = self.answer(cmd)
        with self.lock:
            self.commands.append(list(cmd))
            self.active += 1
            self.peak = max(self.peak, self.active)
        stdout.write(out)
        stdout.flush()
        return _Recorded(self, status)


class _Recorded:
    def __init__(self, recorder, status):
        self.recorder, self.status, self.open = recorder, status, True

    def wait(self, timeout):
        time.sleep(self.recorder.delay)
        if self.open:
            self.open = False
            with self.recorder.lock:
                self.recorder.active -= 1
                self.recorder.joined += 1
        return self.status

    def kill(self):
        pass
