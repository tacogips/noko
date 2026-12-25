"""Offline acceptance driver of the Darwin trust launch.

Design: docs/migration/noko-transport-launch.md. Run with no arguments from the
checkout or a Raven build cwd, through the pinned toolchain:

    mise exec -- nice -n 14 python -B tests/provider_transport/launch/check.py

It builds the native fixture host (tests/provider_transport/launch/host), which
links the production entry and launcher unchanged, in checked (-o:none) and
speed modes, and runs every scenario as a real process. Everything private
lives in one fresh directory under .raven. Every child process of a run is
accounted for: a run that leaves a process behind fails. Nothing here resolves
a name, connects, calls a provider, reads user configuration or touches the
system trust store.
"""

import os
import pathlib
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[3]
HOST = ROOT / "tests" / "provider_transport" / "launch" / "host"
MODES = check_modes.select(("none", "speed"))

CLEANUP_NS = 100_000_000  # kill to reap budget
POLL_NS = 20_000_000  # one wait slice
SLACK_NS = 5_000_000  # measurement slack of one 1 ms poll plus scheduling
RUN_TIMEOUT = 60
STARTUP_TRIES = 8  # a helper that was ready before the stall took hold
BUILD_TIMEOUT = 600

OPEN_EVIDENCE = (
    "real helper stalled between its reply and its exit (needs a helper branch; covered only by the simulated Exit_Stall package test)",
    "native changed-image and bad-identity helpers (a modified signed binary does not execute; covered by injected package tests only)",
    "native malformed startup, stale frame and extra reply from the real helper (covered by scripted package children)",
    "kernel blocked spawn (only a controlled barrier is exercised)",
    "root-owned installation tree, Hardened Runtime and library validation, shipping signing identity (shipping package review)",
    "abrupt host loss and orphan prevention beyond channel EOF",
)

failures = []
log_lines = []


def log(msg):
    print(msg, flush=True)
    log_lines.append(msg)


def fail(msg):
    failures.append(msg)
    log("FAIL " + msg)


def expect(ok, msg):
    if not ok:
        fail(msg)
    return ok


def children_of(pid):
    out = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True, timeout=10).stdout
    result = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1] == str(pid):
            result.append(int(parts[0]))
    return result


def group_members(pgid):
    r = subprocess.run(["pgrep", "-g", str(pgid)], capture_output=True, text=True, timeout=10)
    return [int(x) for x in r.stdout.split()] if r.returncode == 0 else []


class Run:
    def __init__(self, cmd, env, timeout, watch=None):
        self.lines = []
        self.stamps = []
        self.seen_children = []
        self.leftover = []
        self.timed_out = False
        p = subprocess.Popen(
            cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            env=env, start_new_session=True, text=True,
        )

        def reader():
            for line in p.stdout:
                self.lines.append(line.rstrip("\n"))
                self.stamps.append(time.monotonic())

        t = threading.Thread(target=reader, daemon=True)
        t.start()
        deadline = time.monotonic() + timeout
        while p.poll() is None:
            if watch:
                self.seen_children.append((time.monotonic(), tuple(children_of(p.pid))))
            if time.monotonic() > deadline:
                self.timed_out = True
                break
            time.sleep(0.02)
        if self.timed_out:
            self.kill_group(p)
        p.wait()
        t.join(10)
        self.code = p.returncode
        # Account for every descendant: anything still in the group is a leak.
        self.leftover = group_members(p.pid)
        if self.leftover:
            self.kill_group(p)

    @staticmethod
    def kill_group(p):
        try:
            os.killpg(p.pid, 9)
        except ProcessLookupError:
            pass

    def facts(self):
        d = {}
        for line in self.lines:
            if "=" in line and not line.startswith(("FAIL", "RESULT")):
                k, _, v = line.partition("=")
                d[k.strip()] = v.strip()
        return d

    def result(self):
        return next((l.split()[1] for l in reversed(self.lines) if l.startswith("RESULT ")), None)

    def fails(self):
        return [l for l in self.lines if l.startswith("FAIL")]


def build(mode, scratch, env):
    out = scratch / f"host-{mode}"
    odin = shutil.which("odin")
    if not odin:
        fail("odin is not on PATH, run through mise exec")
        return None
    cmd = [odin, "build", str(HOST), f"-out:{out}", "-thread-count:1",
           "-define:NOKO_LAUNCH_ACCEPTANCE=true", f"-o:{mode}"]
    r = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=BUILD_TIMEOUT, cwd=ROOT)
    (scratch / f"build-{mode}.log").write_text(r.stdout + r.stderr)
    if r.returncode != 0:
        fail(f"{mode}: build failed, see {scratch}/build-{mode}.log\n{r.stdout}{r.stderr}")
        return None
    log(f"built {out} ({mode})")
    return out


def timing(d):
    return {k: int(d.get(k, "0")) for k in (
        "end_ns", "admit_ns", "detect_ns", "invalidate_ns", "spawn_return_ns",
        "kill_ns", "reap_ns", "worker_done_ns", "return_ns")}


def show(mode, name, d):
    t = timing(d)
    base = t["detect_ns"]
    rel = {k: ((v - base) / 1e6 if v and base else None) for k, v in t.items()}
    log(f"  {mode}/{name} ms from detection: " + " ".join(
        f"{k[:-3]}={'-' if v is None else format(v, '.2f')}" for k, v in rel.items() if k != "end"))
    if t["end_ns"] and base:
        log(f"  {mode}/{name} detection after end: {(base - t['end_ns']) / 1e6:.2f} ms")


def bound_problems(d, deadline_stop, missed_worker):
    """What one sample misses of the end, polling and 100 ms limits."""
    t = timing(d)
    if t["detect_ns"] <= 0:
        return ["no detection recorded"]
    bad = []
    if deadline_stop:
        late = t["detect_ns"] - t["end_ns"]
        if late > POLL_NS + SLACK_NS:
            bad.append(f"detected {late / 1e6:.2f} ms after the end")
        if late < -SLACK_NS:
            bad.append("detected before the end")
    if t["reap_ns"]:
        if t["kill_ns"] < t["detect_ns"]:
            bad.append("kill before detection")
        if t["reap_ns"] - t["detect_ns"] > CLEANUP_NS:
            bad.append(f"reap took {(t['reap_ns'] - t['detect_ns']) / 1e6:.2f} ms")
    span = t["return_ns"] - t["detect_ns"]
    if span > CLEANUP_NS + SLACK_NS:
        bad.append(f"owner returned after {span / 1e6:.2f} ms")
    if missed_worker and span < CLEANUP_NS:
        bad.append(f"a blocked worker must be reported as a missed bound, owner returned after {span / 1e6:.2f} ms")
    return bad


def bounds(mode, name, d, deadline_stop, missed_worker):
    """Asserts every sample against the end, polling and 100 ms limits."""
    if timing(d)["detect_ns"] > 0:
        show(mode, name, d)
    for problem in bound_problems(d, deadline_stop, missed_worker):
        fail(f"{mode}/{name}: {problem}")


def startup_problems(d):
    """A startup stall sample: a timeout with a confirmed stall, the child reaped in order."""
    if d.get("status") != "Timeout":
        return [f"status {d.get('status')}"]
    if d.get("stalled") != "true":
        return ["timed out without a confirmed stall"]
    t = timing(d)
    bad = bound_problems(d, True, False)
    order = ("admit_ns", "detect_ns", "kill_ns", "reap_ns")
    if not all(0 < t[a] <= t[b] for a, b in zip(order, order[1:])):
        bad.append("admission, detection, kill and reap are out of order or missing")
    if t["invalidate_ns"] < t["detect_ns"] or t["return_ns"] < t["detect_ns"]:
        bad.append("invalidation or return before detection")
    return bad


def startup_stall(sample):
    """Takes samples until one stalled the startup. Returns (that sample, problems).
    Only an Ok status is a scheduling miss; anything else ends the case."""
    for _ in range(STARTUP_TRIES):
        d = sample()
        if d.get("status") != "Ok":
            return d, startup_problems(d)
    return None, [f"no startup stall sample in {STARTUP_TRIES} attempts"]


def startup_controls():
    """The judge of the startup stall against records that prove nothing."""
    ms = 1_000_000
    good = {"status": "Timeout", "stalled": "true", "admit_ns": 1 * ms, "end_ns": 600 * ms, "detect_ns": 601 * ms,
            "invalidate_ns": 601 * ms, "kill_ns": 602 * ms, "reap_ns": 603 * ms, "return_ns": 604 * ms}
    good = {k: str(v) for k, v in good.items()}
    refused = {
        "missing status": {k: v for k, v in good.items() if k != "status"},
        "allocation": dict(good, status="Allocation"),
        "launch failed": dict(good, status="Launch_Failed"),
        "unstalled timeout": dict(good, stalled="false"),
        "unreaped child": dict(good, reap_ns="0"),
        "repeated early success": dict(good, status="Ok"),
    }
    for name, record in refused.items():
        _, problems = startup_stall(lambda: record)
        expect(bool(problems), f"startup stall control: {name} was accepted")
    records = iter([dict(good, status="Ok"), good])
    found, problems = startup_stall(lambda: next(records))
    expect(found == good and not problems, f"startup stall control: a measured sample was refused {problems}")


def scenario(mode, host, scratch, env, name, timeout=RUN_TIMEOUT, watch=False):
    r = Run([str(host), name, str(scratch)], env, timeout, watch=watch)
    d = r.facts()
    expect(not r.timed_out, f"{mode}/{name}: timed out")
    expect(not r.leftover, f"{mode}/{name}: left processes behind {r.leftover}")
    for f in r.fails():
        fail(f"{mode}/{name}: {f}")
    expect(r.result() == "ok" and r.code == 0, f"{mode}/{name}: result {r.result()} exit {r.code}\n" + "\n".join(r.lines))
    return r, d


def native_scenarios(mode, host, scratch, env):
    for name in ("ready", "sentinels", "exclusion"):
        r, d = scenario(mode, host, scratch, env, name)
        if name != "exclusion":
            expect(d.get("verdict") == "Denied" and d.get("status") == "Ok", f"{mode}/{name}: {d}")
        log(f"{mode}/{name}: ok" if r.result() == "ok" else f"{mode}/{name}: not ok")

    r, d = scenario(mode, host, scratch, env, "blocked_before_pid")
    expect(d.get("status") == "Timeout", f"{mode}/blocked_before_pid: status {d.get('status')}")
    expect(int(d.get("spawn_return_ns", "0")) == 0, f"{mode}/blocked_before_pid: a spawn happened before the barrier ended")
    bounds(mode, "blocked_before_pid", d, True, True)

    r, d = scenario(mode, host, scratch, env, "blocked_after_pid")
    expect(d.get("status") == "Timeout", f"{mode}/blocked_after_pid: status {d.get('status')}")
    expect(int(d.get("reap_ns", "0")) > 0, f"{mode}/blocked_after_pid: the suspended child was not reaped")
    bounds(mode, "blocked_after_pid", d, True, True)

    r, d = scenario(mode, host, scratch, env, "cancel")
    expect(d.get("status") == "Cancelled", f"{mode}/cancel: status {d.get('status')}")
    bounds(mode, "cancel", d, False, True)

    for name in ("stall_reply", "stall_request"):
        r, d = scenario(mode, host, scratch, env, name)
        expect(d.get("status") == "Timeout", f"{mode}/{name}: status {d.get('status')}")
        expect(int(d.get("reap_ns", "0")) > 0, f"{mode}/{name}: the stalled helper was not reaped")
        bounds(mode, name, d, True, False)

    d, problems = startup_stall(lambda: scenario(mode, host, scratch, env, "stall_startup")[1])
    if d is not None and timing(d)["detect_ns"] > 0:
        show(mode, "stall_startup", d)
    for problem in problems:
        fail(f"{mode}/stall_startup: {problem}")

    expiry(mode, host, scratch, env)


def expiry(mode, host, scratch, env):
    r = Run([str(host), "expiry", str(scratch)], env, RUN_TIMEOUT, watch=True)
    expect(not r.timed_out and not r.leftover, f"{mode}/expiry: timed out or leaked {r.leftover}")
    expect(r.result() == "ok" and r.code == 0, f"{mode}/expiry: result {r.result()}\n" + "\n".join(r.lines))
    reserved = next((s for l, s in zip(r.lines, r.stamps) if l.startswith("RESERVED")), None)
    if not expect(reserved is not None, f"{mode}/expiry: never reserved"):
        return
    appeared = [t for t, kids in r.seen_children if kids]
    gone = [t for t, kids in r.seen_children if not kids and appeared and t > appeared[0]]
    if expect(bool(appeared) and bool(gone), f"{mode}/expiry: the unused helper was not seen to appear and disappear"):
        life = gone[0] - reserved
        log(f"  {mode}/expiry: unused helper expired {life:.2f} s after reservation")
        expect(4.5 <= life <= 5.6, f"{mode}/expiry: expired after {life:.2f} s, want 5 s")


def challenge(pid, gen=1):
    return struct.pack(">IBBIQ16s", 0x4E544C31, 1, 1, pid, gen, bytes(16))


def direct(mode, host, scratch):
    """Direct invocations of the private mode without the launcher."""
    clean = {}

    def run(args, chan=None, env=clean):
        pre = None
        if chan is not None:
            src = chan.fileno()

            # close_fds runs after preexec_fn and would close descriptor 3, so
            # it is off here and every descriptor above 3 closes on exec instead.
            def pre():
                os.dup2(src, 3)
                os.set_inheritable(3, True)
                for fd in range(4, 256):
                    try:
                        os.set_inheritable(fd, False)
                    except OSError:
                        pass

        return subprocess.Popen([str(host)] + args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, env=env, close_fds=chan is None,
                                preexec_fn=pre, start_new_session=True)

    # Wrong mode and extra arguments never reach ordinary dispatch.
    for args in (["--noko-trust-helper-v1", "extra"], ["--noko-trust-helper-v2"], ["--noko-trust-helper"], ["x", "--noko-trust-helper-v1"]):
        p = run(args)
        code = p.wait(timeout=20)
        expect(code == 2, f"{mode}/direct {args}: exit {code}, want 2")
    # No channel on descriptor 3.
    p = run(["--noko-trust-helper-v1"])
    code = p.wait(timeout=20)
    expect(code == 3, f"{mode}/direct without a channel: exit {code}, want 3")

    # A fabricated channel with a forged parent never gets an acknowledgement.
    cases = {
        "garbage challenge": (b"x" * 34, 4),
        "short challenge": (b"abc", 4),
        "parent that is not this executable": (challenge(os.getpid()), 5),
        "wrong parent pid": (challenge(1), 5),
        "zero generation": (challenge(os.getpid(), 0), 4),
    }
    for name, (data, want) in cases.items():
        mine, theirs = socket.socketpair()
        p = run(["--noko-trust-helper-v1"], chan=theirs)
        theirs.close()
        try:
            mine.sendall(data)
            if name == "short challenge":
                mine.shutdown(socket.SHUT_WR)
        except OSError:
            pass  # an early child exit is judged by its status below
        mine.settimeout(10)
        try:
            reply = mine.recv(64)
        except OSError:
            reply = b""
        code = p.wait(timeout=20)
        mine.close()
        expect(code == want, f"{mode}/direct {name}: exit {code}, want {want}")
        expect(reply == b"", f"{mode}/direct {name}: the helper answered a forged channel")
    # A valid channel with an injected variable is refused before any read.
    mine, theirs = socket.socketpair()
    p = run(["--noko-trust-helper-v1"], chan=theirs, env={"NOKO_SECRET_MARKER": "1"})
    theirs.close()
    mine.settimeout(10)
    try:
        reply = mine.recv(64)
    except OSError:
        reply = b""
    code = p.wait(timeout=20)
    mine.close()
    expect(code == 3, f"{mode}/direct injected environment: exit {code}, want 3")
    expect(reply == b"", f"{mode}/direct injected environment: the helper answered")
    # No challenge at all ends by the helper's own startup bound.
    mine, theirs = socket.socketpair()
    began = time.monotonic()
    p = run(["--noko-trust-helper-v1"], chan=theirs)
    theirs.close()
    code = p.wait(timeout=20)
    waited = time.monotonic() - began
    mine.close()
    expect(code == 4 and 1.5 <= waited <= 4.0, f"{mode}/direct silent channel: exit {code} after {waited:.2f} s")
    log(f"{mode}/direct: negative cases checked")


def main():
    base = pathlib.Path(os.environ.get("RAVEN_RUN_DIR") or (ROOT / ".raven"))
    base.mkdir(parents=True, exist_ok=True)
    scratch = pathlib.Path(tempfile.mkdtemp(prefix="launch.", dir=base))
    env = dict(os.environ)
    for k in ("TMPDIR", "TMP", "TEMP"):
        env[k] = str(scratch)
    for k in list(env):  # no ambient credentials or provider settings reach a run
        if k.endswith(("_API_KEY", "_TOKEN", "_SECRET")):
            del env[k]
    log(f"scratch {scratch}")
    startup_controls()
    if sys.platform != "darwin":
        fail("the Darwin trust launch can only be accepted on Darwin")
    else:
        for mode in MODES:
            host = build(mode, scratch, env)
            if host is None:
                continue
            work = scratch / mode
            work.mkdir()
            native_scenarios(mode, host, work, env)
            direct(mode, host, work)
    (scratch / "check.log").write_text("\n".join(log_lines) + "\n")
    log("open evidence kept for shipping review:")
    for item in OPEN_EVIDENCE:
        log("  OPEN " + item)
    log(f"log {scratch}/check.log")
    if failures:
        log(f"{len(failures)} check(s) failed")
        return 1
    log("launch acceptance checks passed in modes " + ", ".join(MODES))
    return 0


sys.exit(main())
