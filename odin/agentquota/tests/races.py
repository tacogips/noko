"""Bounded real-child probes for supersession, cancellation and admission."""
import errno
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time

CASES = ("switch", "late-failure", "same", "aba", "cancel", "expiry", "timeout", "stream",
         "pre-expiry", "pre-timeout", "pre-cancel", "final-expiry", "final-timeout",
         "oversize", "exact", "fragment", "pipe", "early-eof")

# The child cannot wait forever, even if the test binary aborts or times out.
CHILD = r'''
import os, signal, sys, time
from pathlib import Path
def record_term(signum, frame):
    Path("term").touch()
signal.signal(signal.SIGTERM, record_term)
mode = Path("mode").read_text()
assert sys.argv[1:] == ["quota-read", "claude", "oauth"]
assert Path.cwd() == Path(os.environ["HOME"]).resolve()
assert os.environ["PATH"] == "/usr/bin:/bin" and "PROBE_SECRET" not in os.environ
assert os.read(0, 1) == b""
os.write(2, b"stderr-canary")
body = b'{"five_hour":{"utilization":100}}'
if mode == "stream":
    os.write(1, b" ")
if mode == "early-eof":
    os.close(1)
if mode == "pipe":
    if os.fork():
        os._exit(0)
    Path("descendant").write_text(str(os.getpid()))
Path("started").touch()
until = time.monotonic() + 12
if mode in ("oversize", "exact"):
    payload = body.ljust(65537 if mode == "oversize" else 65536)
    while payload:
        payload = payload[os.write(1, payload):]
elif mode == "fragment":
    for part in [body[:5], body[5:17], body[17:]]:
        os.write(1, part)
        time.sleep(.005)
else:
    while not Path("release").exists() and time.monotonic() < until:
        if mode == "stream":
            os.write(1, b" ")
        time.sleep(.002)
    if not Path("release").exists():
        sys.exit(15)
    os.write(1, body)
    Path("delivered").touch()
    if mode == "late-failure":
        sys.exit(10)
'''


def require_teardown(mode, launch, pre_launch, *, kill=os.kill, killpg=os.killpg,
                     monotonic_ns=time.monotonic_ns, sleep=time.sleep):
    if not launch.isascii() or not launch.isdecimal():
        raise ValueError(f"{mode}: invalid launch PID {launch!r}")
    pid = int(launch)
    if not 1 < pid <= 2**31 - 1:
        raise ValueError(f"{mode}: invalid launch PID {launch!r}")

    pipe = mode == "pipe"
    group = f"{mode}: PGID {pid}"
    if pipe:
        start = monotonic_ns()
        # Miko's group observation budget, capped before the fixture's 12 s watchdog.
        deadline = min(start + 2_000_000_000, pre_launch + 12_000_000_000)
        if start >= deadline:
            raise TimeoutError(f"{group}: teardown deadline expired (no group probe)")

    probe = kill if pipe else killpg
    target = f"{mode}: leader PID {pid}" if pipe else group
    try:
        probe(pid, 0)
    except OSError as error:
        if error.errno != errno.ESRCH:
            raise
    else:
        raise ValueError(f"{target} still present")
    if not pipe:
        return

    last = "no group probe"
    while monotonic_ns() < deadline:
        try:
            killpg(pid, 0)
        except OSError as error:
            if error.errno == errno.ESRCH:
                last = "ESRCH"
            elif error.errno == errno.EPERM:
                last = "EPERM"
            else:
                raise
        else:
            last = "present"

        remaining = deadline - monotonic_ns()
        if remaining <= 0:
            break
        if last == "ESRCH":
            return
        sleep(min(2_000_000, remaining) / 1_000_000_000)

    raise TimeoutError(f"{group}: teardown deadline expired ({last})")


def check(binary, parent):
    for mode in CASES:
        with tempfile.TemporaryDirectory(dir=parent) as work:
            folder = Path(work)
            exe = folder / "fixture"
            # Record the launch before running any assertion. Shell quoting
            # also handles an interpreter installed on a volume with spaces.
            (folder / "child.py").write_text(CHILD)
            exe.write_text('#!/bin/sh\necho "$$" >> launched\nexec ' +
                           shlex.quote(sys.executable) + ' -I child.py "$@"\n')
            exe.chmod(0o700)
            (folder / "mode").write_text(mode)
            marker = folder / "started"
            pre_launch = time.monotonic_ns()
            result = subprocess.run([binary, mode, exe, folder, marker, folder / "release"],
                                    capture_output=True, text=True, timeout=18,
                                    env=dict(os.environ, PROBE_SECRET="forbidden"))
            if result.returncode or result.stdout.strip() != mode + " ok" or result.stderr:
                raise ValueError(f"{mode}: consumer failed ({result.returncode}, "
                                 f"{result.stderr.strip() if result.stderr.startswith(mode + ' ') else 'diagnostic'})")
            record = folder / "launched"
            launched = record.read_text().splitlines() if record.exists() else []
            if len(launched) != int(not mode.startswith(("pre-", "final-"))):
                raise ValueError(f"{mode}: wrong launch count")
            # Once the leader has exited, Miko kills residual members
            # directly while its PID is pinned. TERM is for live leaders.
            if mode == "pipe" and not (folder / "descendant").exists():
                raise ValueError("pipe: descendant was not created")
            if mode in ("cancel", "expiry", "timeout", "stream", "early-eof"):
                if not (folder / "term").exists():
                    raise ValueError(f"{mode}: child did not observe TERM")
            if mode in ("switch", "same", "aba", "late-failure") and not (folder / "delivered").exists():
                raise ValueError(f"{mode}: late response not sent")
            for pid in launched:
                require_teardown(mode, pid, pre_launch)
            print(mode, "ok", flush=True)


if __name__ == "__main__":
    check(Path(sys.argv[1]), Path(sys.argv[2]))
