#!/usr/bin/env python3
"""Real CLI fixtures for `noko events occurrence`.

Usage: check.py DEBUG_NOKO SPEED_NOKO FAULT_NOKO (absolute paths).

FAULT_NOKO is built with -define:EVENTSTORE_FAULTS=true. The other two never
read the environment. Every run uses a private store below a fresh private
run directory with synthetic routines and the fixed observations below. No
clock is read, nothing is scheduled and nothing touches a user folder or the
network. Checks cover discovery and help, usage and exit codes, preview that
leaves every file untouched, accept, exact retry after a lost reply, changed
payload, occupied position, a later tick while pending, ack then rollback to
an unseen older tick, exact retry after ack, ordinary source collisions in both
orders, a second routine, the wrong instance, a second instance with the same
identifiers, two racing owners, crashes after the binding write, before the
commit and after the commit with real journal recovery, cancellation, a full
disk, a broken output pipe, distinct payload markers and tokens, and the fact
that occurrence never publishes.
"""
import atexit
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if len(sys.argv) != 4 or not all(os.path.isabs(a) for a in sys.argv[1:] if a) or not (sys.argv[1] and sys.argv[3]):
    sys.exit("usage: check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO ABS_FAULT_NOKO")
DEBUG, SPEED, FAULT = sys.argv[1:]
ROOT = Path(__file__).resolve().parents[2]


def private_run_dir():
    """Create a private 0700 run directory under the AGENTS build path."""
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


PRIVATE = private_run_dir()
WORK = PRIVATE / "event-occurrence"
WORK.mkdir(mode=0o700)
os.environ.update(TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
BASE_ENV = {"PATH": "/usr/bin:/bin"}
failures = []
checked = 0
counter = [0]

# Fixed observations. Nothing in this file reads a clock.
T0 = "2024-02-29T12:00:01Z"   # selects 12:00:00
T1 = "2024-02-29T12:05:01Z"   # selects 12:05:00
OLD = "2024-02-29T11:55:01Z"  # selects 11:55:00
K0 = "at.20240229T120000Z"
K1 = "at.20240229T120500Z"
KOLD = "at.20240229T115500Z"


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)
    return bool(cond)


def fresh(name):
    counter[0] += 1
    d = WORK / f"{counter[0]:03d}-{name}"
    d.mkdir(mode=0o700)
    os.chmod(d, 0o700)
    return d


def envelope(source, event, pos, payload, instance="local"):
    body = payload.encode()
    return (f"noko-event 1\ninstance {instance}\nsource {source}\nevent {event}\ncursor {pos}\n"
            f"length {len(body)}\n").encode() + body


def js(text):
    try:
        return json.loads(text)
    except ValueError:
        return {}


class Store:
    def __init__(self, binary, name, instance="local"):
        self.binary = binary
        self.instance = instance
        self.dir = fresh(name)
        self.root = self.dir / "store"
        self.barrier = self.dir / "barrier"
        self.barrier.mkdir(mode=0o700)
        self.n = 0
        self.root.mkdir(mode=0o700)
        os.chmod(self.root, 0o700)
        c, out, err = self.cmd("events", "init", "--store", str(self.root), "--instance", instance)
        check(c == 0, f"init {name}: {out!r} {err!r}")

    def cmd(self, *args, env=None, binary=None):
        e = dict(BASE_ENV)
        e.update(env or {})
        p = subprocess.run([binary or self.binary, *args], env=e, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
        return p.returncode, p.stdout.decode(), p.stderr.decode()

    def popen(self, *args, env=None):
        e = dict(BASE_ENV)
        e.update(env or {})
        return subprocess.Popen([self.binary, *args], env=e, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def occ_args(self, at, cursor, routine="report", accept=False, every="5m", zone="UTC", active=0, queued=0, extra=()):
        a = ["events", "occurrence", "--store", str(self.root), "--instance", self.instance, "--routine", routine,
             "--cursor", str(cursor), "--at", at, "--zone", zone, "--every", every, "--active", str(active),
             "--queued", str(queued), *extra]
        if accept:
            a.append("--accept")
        return a

    def occ(self, at, cursor, env=None, **kw):
        return self.cmd(*self.occ_args(at, cursor, **kw), env=env)

    def ev(self, leaf, source, event, pos=None, token=None):
        a = ["events", leaf, "--store", str(self.root), "--instance", self.instance, "--source", source, "--event", event]
        if pos is not None:
            a += ["--cursor", str(pos)]
        if token is not None:
            a += ["--token", token]
        return self.cmd(*a)

    def put(self, source, event, pos, payload):
        self.n += 1
        leaf = f"in{self.n}.env"
        path = self.root / "inbox" / leaf
        path.write_bytes(envelope(source, event, pos, payload, self.instance))
        os.chmod(path, 0o600)
        return leaf

    def receive(self, source, event, pos, payload):
        leaf = self.put(source, event, pos, payload)
        return self.cmd("events", "receive", "--store", str(self.root), "--instance", self.instance, "--source", source,
                        "--event", event, "--cursor", str(pos), "--file", leaf)

    def sink(self):
        d = self.root / "sink"
        return sorted(p.name for p in d.iterdir()) if d.is_dir() else []

    def tree(self):
        out = {}
        for p in sorted(self.root.rglob("*")):
            if p.is_file():
                out[str(p.relative_to(self.root))] = (p.read_bytes(), p.stat().st_mtime_ns)
        return out


def ok_json(res, what, **want):
    code, out, err = res
    j = js(out)
    check(code == 0 and j.get("ok") is True, f"{what}: exit {code} out {out!r} err {err!r}")
    for k, v in want.items():
        check(j.get(k) == v, f"{what}: {k} is {j.get(k)!r}, want {v!r}")
    return j


def refused(res, what, slug, code=1):
    c, out, err = res
    j = js(out)
    check(c == code and j.get("ok") is False and j.get("error") == slug and err == f"noko: error: {slug}\n",
          f"{what}: exit {c} out {out!r} err {err!r}, want {slug}")
    return j


def discovery_and_usage(binary, label):
    s = Store(binary, f"usage-{label}")
    c, out, err = s.cmd("--help")
    check(c == 0 and out.count("noko.events.occurrence  ") == 1, f"{label}: root discovery lists the occurrence entry once")
    check("noko events occurrence --store ROOT" in out and "--accept" in out, f"{label}: root discovery shows the syntax")
    c, out, err = s.cmd("events", "--help")
    check(c == 0 and "noko.events.occurrence" in out and err == "", f"{label}: events help lists occurrence")
    for args in (["events", "occurrence", "--help"], ["events", "occurrence", "-h"]):
        before = s.tree()
        c, out, err = s.cmd(*args)
        check(c == 0 and "noko events occurrence" in out and err == "", f"{label}: help {args}")
        check(s.tree() == before, f"{label}: help touches no store file")
    base = s.occ_args(T0, 1)
    usage_cases = [
        ["events", "occurrence"],
        s.occ_args(T0, 1, accept=True) + ["--accept"],          # repeated --accept
        base + ["--cron", "* * * * * *"],                       # both schedule forms
        [a for a in base if a not in ("--every", "5m")],        # neither schedule form
        base + ["--extra", "x"],
        base + ["--store", str(s.root)],                        # repeated flag
        base[:-1],                                              # value missing
        s.occ_args(T0, 0),
        s.occ_args(T0, "01"),
        s.occ_args(T0, "9223372036854775808"),
        s.occ_args(T0, 1, active=-1),
        s.occ_args(T0, 1, extra=["--binding-max-queued", "01"]),
        s.occ_args(T0, 1, extra=["--workflow-max-concurrent", "4294967296"]),
        s.occ_args(T0, 1, extra=["--binding-policy", "--accept"]),
        s.occ_args(T0, 1, every="7m"),
        s.occ_args("2024-02-30T12:00:01Z", 1),
        s.occ_args("2024-02-29T12:00:01+00:00", 1),
        s.occ_args("2024-06-30T23:59:60Z", 1),                  # no leap seconds
        s.occ_args("2024-02-29t12:00:01Z", 1),
        s.occ_args("1969-12-31T23:59:59Z", 1),
        s.occ_args("2024-02-29T12:00:01.1234567890Z", 1),
        s.occ_args(T0, 1, extra=["--binding-policy", "nope"]),
        s.occ_args(T0, 1, extra=["--workflow-max-queued", "0"]),
        s.occ_args(T0, 1, zone="Mars/Base"),
        s.occ_args(T0, 1, zone="../etc/passwd"),
        s.occ_args(T0, 1, zone="/etc/localtime"),
        s.occ_args(T0, 1, zone="utc"),
        s.occ_args(T0, 1, zone="Z" * 256),
        s.occ_args(T0, 1, every="1" * 1025),
    ]
    for args in usage_cases:
        before = s.tree()
        c, out, err = s.cmd(*args)
        check(c == 2 and err.startswith("noko: error:") and len(err) < 8192, f"{label}: usage {args[2:4]}: exit {c} err {err[:60]!r}")
        check(s.tree() == before, f"{label}: an invalid request leaves the store alone")
    # The oversized expression was refused before the store is even named.
    c, out, err = s.cmd("events", "occurrence", "--store", str(s.dir / "missing"), "--instance", "local", "--routine", "r",
                        "--cursor", "1", "--at", T0, "--zone", "UTC", "--every", "7m", "--active", "0", "--queued", "0")
    check(c == 2, f"{label}: values are checked before the store is opened")
    args = s.occ_args(T0, 1)
    refused(s.cmd(*(args[:3] + [str(s.dir / "missing")] + args[4:])), f"{label}: missing store", "missing_store")


def preview_and_accept(binary, label):
    s = Store(binary, f"cycle-{label}")
    before = s.tree()
    j = ok_json(s.occ(T0, 1), "preview", mode="preview", verdict="new", accepted=False, outcome="eligible", source="routine.report",
                event=K0, selected="2024-02-29T12:00:00Z", decision="start", policy="skip", origin="default", cursor=1,
                active=1, queued=0, zone="UTC")
    check("token" not in j, "a preview reserves no token")
    check(s.tree() == before, f"{label}: preview changes no file or mtime")
    a = ok_json(s.occ(T0, 1, accept=True), "accept", mode="accept", verdict="new", accepted=True, duplicate=False, phase="pending",
                committed=0, published=False)
    token = a.get("token", "")
    check(re.fullmatch(r"[0-9a-f]{32}", token) is not None, "token is 32 lowercase hex")
    check(s.sink() == [], "occurrence publishes nothing")
    # Lost reply: the same call again returns the same token and delivers nothing.
    b = ok_json(s.occ("2024-02-29T12:00:40Z", 1, accept=True), "repeat after a lost reply", verdict="duplicate", accepted=False, duplicate=True, token=token)
    check(b.get("event") == K0, "the retry keeps the key of the selected second")
    ok_json(s.occ(T0, 1), "preview of a stored occurrence", verdict="duplicate", token=token)
    r = ok_json(s.ev("replay", "routine.report", K0), "replay with the returned identity", phase="pending", token=token)
    payload = bytes.fromhex(r.get("payload_hex", ""))
    check(payload.startswith(b"noko-occurrence-1\n") and b"report" in payload and b"UTC" in payload, "stored payload carries the versioned marker")
    check(b"2024-02-29T12:00:01" not in payload and b"2024-02-29T12:00:40" not in payload, "the observation is not stored")
    # Changed requests conflict, even when the new decision would skip.
    refused(s.occ(T0, 1, accept=True, active=1), "changed counts", "conflict")
    refused(s.occ(T0, 1, accept=True, every="1m"), "changed schedule", "conflict")
    refused(s.occ(T0, 2, accept=True), "moved position", "conflict")
    refused(s.occ(T1, 1, accept=True), "occupied position", "conflict")
    refused(s.occ(T1, 2, accept=True), "later tick while pending", "overlap")
    refused(s.occ(T1, 3, accept=True), "later tick, wrong cursor, while pending", "overlap")
    # Deliver and ack from the existing commands, then the next tick.
    ok_json(s.ev("deliver", "routine.report", K0, 1, token), "deliver", phase="issued", published=True)
    check(s.sink() == [token], "only the existing deliver command published")
    refused(s.occ(T1, 2, accept=True), "overlap until the ack", "overlap")
    ok_json(s.ev("ack", "routine.report", K0, 1, token), "ack", phase="confirmed", committed=1)
    refused(s.occ(T1, 3, accept=True), "gap after the ack", "gap")
    refused(s.occ(OLD, 2, accept=True), "clock rollback to an unseen older tick", "clock_rollback")
    ok_json(s.occ(T0, 1, accept=True), "exact retry after ack", verdict="duplicate", phase="confirmed", committed=1, token=token)
    refused(s.occ(OLD, 1, accept=True), "older tick at a settled position", "conflict")
    n = ok_json(s.occ(T1, 2, accept=True), "next tick", accepted=True, phase="pending", event=K1, committed=1)
    check(n.get("token") != token, "each second has its own token")
    check(s.sink() == [token], "the second tick is not published either")
    # No match, stale and skip write nothing.
    before = s.tree()
    ok_json(s.occ(T0, 1, every="24h", routine="daily", accept=True), "an every 24h rule twelve hours after midnight is stale", verdict="stale")
    ok_json(s.cmd("events", "occurrence", "--store", str(s.root), "--instance", "local", "--routine", "nomatch", "--cursor", "1",
                  "--at", "2024-02-29T12:00:01Z", "--zone", "UTC", "--cron", "0 0 0 31 2 *", "--active", "0", "--queued", "0", "--accept"),
            "no match", verdict="no_match", outcome="no_match")
    ok_json(s.cmd("events", "occurrence", "--store", str(s.root), "--instance", "local", "--routine", "stale", "--cursor", "1",
                  "--at", "2024-02-29T13:00:00.000000001Z", "--zone", "UTC", "--cron", "0 0 12 * * *", "--active", "0", "--queued", "0", "--accept"),
            "stale", verdict="stale", outcome="stale", age=3600)
    ok_json(s.cmd("events", "occurrence", "--store", str(s.root), "--instance", "local", "--routine", "edge", "--cursor", "1",
                  "--at", "2024-02-29T13:00:00Z", "--zone", "UTC", "--cron", "0 0 12 * * *", "--active", "0", "--queued", "0"),
            "age 3600 is still due", verdict="new", outcome="eligible", age=3600)
    ok_json(s.occ(T0, 1, routine="busy", active=1, accept=True), "skip under the default policy", verdict="skipped", decision="skip", accepted=False)
    refused(s.occ(T0, 1, routine="busy", active=1, queued=1, accept=True, extra=["--binding-policy", "queue"]), "full queue", "full")
    check(s.tree() == before, f"{label}: no match, stale, skip and full write no file")
    r = s.ev("replay", "routine.busy", K0)
    check(js(r[1]).get("error") == "unknown_event", "skip and full stored nothing")
    return s


def policy_layers(binary, label):
    s = Store(binary, f"policy-{label}")
    j = ok_json(s.occ(T0, 1, active=1, queued=0, extra=["--workflow-policy", "queue", "--workflow-max-queued", "2"]), "workflow queue",
                decision="enqueue", origin="workflow", policy="queue", max_queued=2, active=1, queued=1)
    j = ok_json(s.occ(T0, 1, active=1, queued=0, extra=["--workflow-policy", "queue", "--workflow-max-queued", "2", "--binding-max-queued", "5"]),
                "binding limit overrides", decision="enqueue", origin="workflow", max_queued=5)
    j = ok_json(s.occ(T0, 1, active=3, extra=["--workflow-policy", "queue", "--binding-policy", "cancelRunning"]), "binding policy replaces the workflow layer",
                decision="cancel_and_start", origin="binding", policy="cancelRunning", active=1)
    j = ok_json(s.occ(T0, 1, active=2, extra=["--binding-policy", "concurrent", "--binding-max-concurrent", "2"]), "concurrent cap", decision="skip", policy="concurrent", max_concurrent=2)
    j = ok_json(s.occ(T0, 1, active=4294967295, extra=["--binding-policy", "concurrent"]), "uncapped concurrent saturates", decision="start", active=4294967295)


def collisions_and_scopes(binary, label):
    s = Store(binary, f"scope-{label}")
    a = ok_json(s.occ(T0, 1, accept=True), "first routine", accepted=True)
    b = ok_json(s.occ(T0, 1, routine="second", accept=True), "second routine", accepted=True, source="routine.second")
    check(a.get("token") != b.get("token"), "routines have distinct tokens")
    refused(s.receive("routine.report", "plain", 2, "x"), "ordinary receive into a bound source", "conflict")
    refused(s.receive("routine.second", "plain", 1, "x"), "ordinary receive into a second bound source", "conflict")
    ok_json(s.receive("routine.fresh", "plain", 1, "ordinary rows"), "ordinary source with a similar name")
    refused(s.occ(T0, 1, routine="fresh", accept=True), "occurrence into an ordinary source", "conflict")
    ok_json(s.receive("feed", "e1", 1, "x"), "unrelated ordinary source still receives")
    args = s.occ_args(T0, 1, accept=True)
    refused(s.cmd(*(args[:5] + ["wrong"] + args[6:])), "wrong instance", "wrong_instance")
    # A separate instance with identical identifiers is a separate store.
    t = Store(binary, f"scope2-{label}", instance="other")
    c2 = ok_json(t.occ(T0, 1, accept=True), "second instance", accepted=True, event=K0)
    check(c2.get("token") != a.get("token"), "a second instance has its own token")
    # Distinct payload markers: the stored bytes differ between routines.
    pa = bytes.fromhex(js(s.ev("replay", "routine.report", K0)[1]).get("payload_hex", ""))
    pb = bytes.fromhex(js(s.ev("replay", "routine.second", K0)[1]).get("payload_hex", ""))
    check(pa != pb and b"report" in pa and b"second" in pb, "payload markers are distinct")
    # An old ledger without the binding table keeps working for ordinary events.
    o = Store(binary, f"old-{label}")
    ok_json(o.receive("feed", "e1", 1, "x"), "old ledger receive")
    check(not any(b"source_bindings" in v[0] for v in o.tree().values()), "a ledger without occurrences has no binding table")


def zones(binary, label):
    s = Store(binary, f"zones-{label}")
    base = ["events", "occurrence", "--store", str(s.root), "--instance", "local", "--routine", "tz", "--cursor", "1", "--zone"]
    tail = ["--active", "0", "--queued", "0"]
    env = {"TZ": "Asia/Tokyo"}
    r = s.cmd(*base, "America/New_York", "--at", "2024-11-03T07:00:00Z", "--cron", "0 30 1 3 11 *", *tail, env=env)
    ok_json(r, "fold, later instant", selected="2024-11-03T06:30:00Z")
    r = s.cmd(*base, "America/New_York", "--at", "2024-11-03T06:30:00Z", "--cron", "0 30 1 3 11 *", *tail, env=env)
    ok_json(r, "fold, earlier instant", selected="2024-11-03T05:30:00Z", age=3600)
    r = s.cmd(*base, "America/New_York", "--at", "2024-03-10T12:00:00Z", "--cron", "0 30 2 10 3 *", *tail, env=env)
    ok_json(r, "gap has no 02:30", selected="2023-03-10T07:30:00Z", outcome="stale")
    r = s.cmd(*base, "Asia/Kolkata", "--at", "2024-01-01T10:00:00Z", "--cron", "0 45 * * * *", *tail, env={"TZ": "America/Los_Angeles"})
    ok_json(r, "non hour offset", selected="2024-01-01T09:15:00Z")
    r2 = s.cmd(*base, "Asia/Kolkata", "--at", "2024-01-01T10:00:00Z", "--cron", "0 45 * * * *", *tail)
    check(r[1] == r2[1], "ambient TZ does not change the result")
    r = s.cmd(*base, "UTC", "--at", "2100-03-01T00:00:00Z", "--cron", "0 0 0 29 2 *", *tail)
    ok_json(r, "leap day in 2096", selected="2096-02-29T00:00:00Z", outcome="stale")
    r = s.cmd(*base, "UTC", "--at", "2024-06-01T00:00:00Z", "--cron", "0 0 0 31 2 *", *tail)
    ok_json(r, "February 31 never matches", outcome="no_match")


def wait_for(path, p):
    for _ in range(500):
        if path.exists() or p.poll() is not None:
            return path.exists()
        time.sleep(0.02)
    return path.exists()


def faults():
    # A crash at each point never leaves a partial binding. A retry recovers through the real journal.
    for point, bound_after in (("occurrence-write", False), ("occurrence-binding", False), ("occurrence-commit", False), ("occurrence-committed", True)):
        s = Store(FAULT, f"crash-{point}")
        c, out, err = s.occ(T0, 1, accept=True, env={"NOKO_EVENTS_FAULT": f"crash@{point}"})
        check(c == 86, f"{point}: crash exit {c}")
        r = js(s.ev("replay", "routine.report", K0)[1])
        if bound_after:
            check(r.get("phase") == "pending", f"{point}: committed row survives: {r}")
        else:
            check(r.get("error") in ("unknown_event", "unsafe_store"), f"{point}: no row before the commit: {r}")
        j = ok_json(s.occ(T0, 1, accept=True), f"{point}: retry", duplicate=bound_after)
        check(s.sink() == [], f"{point}: occurrence never publishes")
        again = ok_json(s.occ(T0, 1, accept=True), f"{point}: second retry", verdict="duplicate", token=j.get("token"))
        # The row, source and binding appear together or not at all.
        c2, out2, _ = s.cmd("events", "replay", "--store", str(s.root), "--instance", "local", "--source", "routine.report", "--event", K0)
        check(c2 == 0 and js(out2).get("phase") == "pending", f"{point}: reopened row")
        refused(s.receive("routine.report", "plain", 2, "x"), f"{point}: the source stays bound", "conflict")
    # Injected failures refuse and write nothing.
    for point in ("occurrence-write", "occurrence-commit"):
        s = Store(FAULT, f"fail-{point}")
        c, out, err = s.occ(T0, 1, accept=True, env={"NOKO_EVENTS_FAULT": f"fail@{point}"})
        check(c == 1 and js(out).get("error") in ("full", "storage_failure"), f"{point}: full disk {c} {out!r}")
        check(js(s.ev("replay", "routine.report", K0)[1]).get("error") == "unknown_event", f"{point}: nothing stored")
        ok_json(s.occ(T0, 1, accept=True), f"{point}: retry after the failure", accepted=True)
        refused(s.receive("routine.report", "plain", 2, "x"), f"{point}: bound after the retry", "conflict")
    # Cancellation before the commit.
    s = Store(FAULT, "cancel")
    c, out, err = s.occ(T0, 1, accept=True, env={"NOKO_EVENTS_FAULT": "cancel@occurrence-write"})
    check(c == 1 and js(out).get("error") == "cancelled", f"cancel: {c} {out!r}")
    check(js(s.ev("replay", "routine.report", K0)[1]).get("error") == "unknown_event", "cancel: nothing stored")
    # A real signal while held before the commit.
    t = Store(FAULT, "signal")
    p = t.popen(*t.occ_args(T0, 1, accept=True), env={"NOKO_EVENTS_FAULT": "hold@occurrence-binding", "NOKO_EVENTS_BARRIER": str(t.barrier)})
    reached = t.barrier / "reached-occurrence-binding"
    if check(wait_for(reached, p), "the held process reached the barrier"):
        p.send_signal(signal.SIGTERM)
        (t.barrier / "release-occurrence-binding").write_bytes(b"")
    try:
        p.communicate(timeout=60)
    except subprocess.TimeoutExpired:
        p.kill()
        p.communicate()
        check(False, "the signalled process did not exit")
    check(p.returncode in (0, 1), f"signalled accept exit {p.returncode}")
    state = js(t.ev("replay", "routine.report", K0)[1])
    check(state.get("error") == "unknown_event" or state.get("phase") == "pending", f"signal: all or nothing {state}")
    ok_json(t.occ(T0, 1, accept=True), "signal: retry")
    # Two owners race for the same tick. Exactly one inserts and the other sees it.
    r = Store(FAULT, "race")
    p1 = r.popen(*r.occ_args(T0, 1, accept=True), env={"NOKO_EVENTS_FAULT": "hold@occurrence-binding", "NOKO_EVENTS_BARRIER": str(r.barrier)})
    reached = r.barrier / "reached-occurrence-binding"
    if check(wait_for(reached, p1), "the first owner reached the barrier"):
        c2, out2, err2 = r.occ(T0, 1, accept=True)
        check(c2 == 1 and js(out2).get("error") == "busy", f"the second owner is refused while the first holds the lock: {c2} {out2!r}")
        (r.barrier / "release-occurrence-binding").write_bytes(b"")
    out1, err1 = p1.communicate(timeout=60)
    check(p1.returncode == 0 and js(out1.decode()).get("accepted") is True, f"the first owner committed: {out1!r}")
    j = ok_json(r.occ(T0, 1, accept=True), "the loser retries", verdict="duplicate", token=js(out1.decode()).get("token"))
    check(r.sink() == [], "the race published nothing")
    # A broken output pipe cannot undo a commit.
    b = Store(FAULT, "pipe")
    pr, pw = os.pipe()
    os.close(pr)
    e = dict(BASE_ENV)
    proc = subprocess.run([FAULT, *b.occ_args(T0, 1, accept=True)], env=e, stdin=subprocess.DEVNULL, stdout=pw, stderr=subprocess.PIPE, timeout=60)
    os.close(pw)
    check(proc.returncode in (0, 1), f"broken stdout exit {proc.returncode}")
    ok_json(b.occ(T0, 1, accept=True), "output failure cannot undo the commit", verdict="duplicate")
    # Interrupted delivery: ack and occurrence retry across restarts.
    d = Store(FAULT, "deliver")
    tok = ok_json(d.occ(T0, 1, accept=True), "accept before delivery").get("token")
    c, out, err = d.cmd("events", "deliver", "--store", str(d.root), "--instance", "local", "--source", "routine.report", "--event", K0,
                        "--cursor", "1", "--token", tok, env={"NOKO_EVENTS_FAULT": "crash@publish-synced"})
    check(c == 86, f"delivery crashed after publication: {c}")
    ok_json(d.occ(T0, 1, accept=True), "occurrence retry after an interrupted delivery", verdict="duplicate", token=tok)
    refused(d.occ(T1, 2, accept=True), "blocked while unsettled", "overlap")
    ok_json(d.ev("ack", "routine.report", K0, 1, tok), "ack with matching evidence", phase="confirmed")
    check(d.sink() == [tok], "one frame in the sink")
    ok_json(d.occ(T1, 2, accept=True), "next tick after the ack", accepted=True)
    check(d.sink() == [tok], "occurrence still published nothing")


def inert_fault_variable():
    s = Store(DEBUG, "inert")
    c, out, err = s.occ(T0, 1, accept=True, env={"NOKO_EVENTS_FAULT": "crash@occurrence-write"})
    check(c == 0, "the shipped binary ignores NOKO_EVENTS_FAULT")


def main():
    for label, binary in check_modes.given((("debug", DEBUG), ("speed", SPEED))):
        discovery_and_usage(binary, label)
        preview_and_accept(binary, label)
        policy_layers(binary, label)
        collisions_and_scopes(binary, label)
        zones(binary, label)
    inert_fault_variable()
    faults()
    if failures:
        print(f"\n{len(failures)} of {checked} checks failed", flush=True)
        sys.exit(1)
    print(f"event occurrence CLI checks ok ({checked} checks)")


main()
