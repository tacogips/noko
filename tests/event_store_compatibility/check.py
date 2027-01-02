#!/usr/bin/env python3
"""Compatibility gate for one private event ledger shared by four admission paths.

Contract: docs/migration/noko-event-ledger-guard.md. Ordinary receive,
occurrence admission, signed hook intake and the bound format with
reconciliation run against the real `noko` command in debug and speed builds.
Every store alternates between the two builds, so each close is followed by a
reopen with the other one, in both directions. Expected frames, HTTP statuses,
JSON outcomes and SQLite rows are authored here.

A third build with fault points is used only to reach uncertain states. The
shipped builds never read a fault control.

All fixtures are synthetic. Network use is one literal loopback exchange per
intake process. Takes no arguments. Stores live in a private per run directory
that is removed at exit. Binaries and build logs go to the Raven run directory
when RAVEN_RUN_DIR is set.
"""
import atexit
import base64
import hashlib
import hmac
import itertools
import json
import os
import re
import select
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import traceback
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HOST = "127.0.0.1"
INSTANCE = "local"
ATTR = "-custom-attribute:raven_checked,raven_wrap"
FAULT_EXIT = 86
SINK1, SINK2 = "local-sink-1", "local-sink-2"
SINK_DIRS = {SINK1: "sink-1", SINK2: "sink-2"}
# Fixed observations. Nothing in this file passes a clock reading to occurrence.
T0 = "2024-02-29T12:00:01Z"   # selects 12:00:00
T1 = "2024-02-29T12:05:01Z"   # selects 12:05:00
OLD = "2024-02-29T11:55:01Z"  # selects 11:55:00
K0 = "at.20240229T120000Z"
K1 = "at.20240229T120500Z"
HOOK_TIME = 1700000000
OCCURRENCE_DDL = ("CREATE TABLE source_bindings (source TEXT PRIMARY KEY CHECK(length(source) BETWEEN 1 AND 64), "
                  "routine TEXT NOT NULL UNIQUE CHECK(length(routine) BETWEEN 1 AND 56), "
                  "FOREIGN KEY(source) REFERENCES sources(source)) STRICT")
HOOK_TABLES = ("hook_dead", "hook_intake", "hook_keys", "hook_sources", "hook_state")

failures = []
checked = [0]
counter = [0]
LIVE = []
BIN = {}
WORK = None
BASE_ENV = {}


def check(cond, what):
    checked[0] += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)
    return bool(cond)


# ---------------------------------------------------------------- run directories and builds

def private_run_dir():
    """Private 0700 run directory under the AGENTS build path."""
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


def build(out_dir):
    if shutil.which("odin") is None:
        sys.exit("odin is not on PATH; run through mise")
    env = dict(os.environ, **{k: BASE_ENV[k] for k in ("HOME", "TMPDIR", "TMP", "TEMP")})
    for name, flags in check_modes.select((("debug", ["-o:none"]), ("speed", ["-o:speed"]),
                        ("fault", ["-o:none", "-define:EVENTSTORE_FAULTS=true"]))):
        target = out_dir / f"noko-compat-{name}"
        cmd = ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,operator,eventstore", *flags, ATTR,
               f"-out:{target}"]
        log = out_dir / f"compat-build-{name}.log"
        p = subprocess.run(cmd, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=3600)
        log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + p.stdout + f"\n[exit {p.returncode}]\n".encode())
        print(f"{'ok  ' if p.returncode == 0 else 'FAIL'} build-{name}: exit {p.returncode} log: {log}", flush=True)
        if p.returncode != 0:
            sys.exit(f"build of the {name} executable failed, see {log}")
        BIN[name] = str(target)


# ---------------------------------------------------------------- independent expectations

def key_of(source):
    return hashlib.sha256(f"noko-compat-test-key/{source}".encode()).digest()


def envelope(source, event, pos, payload):
    body = payload.encode()
    return (f"noko-event 1\ninstance {INSTANCE}\nsource {source}\nevent {event}\ncursor {pos}\n"
            f"length {len(body)}\n").encode() + body


def frame_v1(token, source, event, pos, payload):
    return (f"noko-delivery 1\ntoken {token}\ninstance {INSTANCE}\nsource {source}\nevent {event}\n"
            f"cursor {pos}\nlength {len(payload)}\n").encode() + payload


def frame_v2(store_id, token, source, event, pos, sink, generation, payload):
    return (f"noko-delivery 2\nstore {store_id}\ntoken {token}\ninstance {INSTANCE}\nsource {source}\n"
            f"event {event}\ncursor {pos}\nsink {sink}\ngeneration {generation}\n"
            f"length {len(payload)}\n").encode() + payload


def hook_event_id(t, payload):
    """The payloads used here are compact one member objects, already canonical."""
    return hashlib.sha256(f"{t}.{payload}".encode()).hexdigest()


class Res:
    def __init__(self, code, out, err):
        self.code, self.out, self.err = code, out, err
        try:
            self.j = json.loads(out) if out else {}
        except ValueError:
            self.j = {}

    def __repr__(self):
        return f"exit {self.code} out {self.out!r} err {self.err!r}"


def ok(res, what, **want):
    check(res.code == 0 and res.j.get("ok") is True, f"{what}: {res!r}")
    for key, value in want.items():
        check(res.j.get(key) == value, f"{what}: {key} is {res.j.get(key)!r}, want {value!r}")
    return res.j


def refused(res, what, slug, **want):
    check(res.code == 1 and res.j.get("ok") is False and res.j.get("error") == slug
          and res.err == f"noko: error: {slug}\n", f"{what}: want {slug}, saw {res!r}")
    for key, value in want.items():
        check(res.j.get(key) == value, f"{what}: {key} is {res.j.get(key)!r}, want {value!r}")
    return res.j


class Hook:
    """Outcome of one intake process: HTTP status (None without a reply), report and exit."""

    def __init__(self, status, report, code, out, err):
        self.status, self.report, self.code, self.out, self.err = status, report, code, out, err

    def __repr__(self):
        return f"status {self.status} exit {self.code} out {self.out!r} err {self.err!r}"


# ---------------------------------------------------------------- one store

class Store:
    """One private store. Each command uses the build the previous one did not."""

    def __init__(self, name, first, binds=()):
        counter[0] += 1
        self.dir = WORK / f"{counter[0]:03d}-{name}"
        self.dir.mkdir(mode=0o700)
        self.root = self.dir / "store"
        self.root.mkdir(mode=0o700)
        os.chmod(self.root, 0o700)
        self.name = name
        self.order = check_modes.select(["debug", "speed"]) if first == "debug" else check_modes.select(["speed", "debug"])
        self.turn = 0
        self.n = 0
        self.bound = bool(binds)
        extra = []
        for b in binds:
            extra += ["--bind", b]
        ok(self.cmd("init", *extra), f"{name}: init")

    def binary(self):
        chosen = BIN[self.order[self.turn % len(self.order)]]
        self.turn += 1
        return chosen

    def cmd(self, leaf, *args, fault=None):
        env = dict(BASE_ENV)
        binary = self.binary()
        if fault is not None:
            env["NOKO_EVENTS_FAULT"] = fault
            binary = BIN["fault"]
        p = subprocess.run([binary, "events", leaf, "--store", str(self.root), "--instance", INSTANCE, *args], env=env,
                           cwd=self.dir, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=120)
        return Res(p.returncode, p.stdout.decode(), p.stderr.decode())

    # ordinary path
    def put(self, source, event, pos, payload="hello"):
        self.n += 1
        leaf = f"in{self.n}.env"
        path = self.root / "inbox" / leaf
        path.write_bytes(envelope(source, event, pos, payload))
        os.chmod(path, 0o600)
        return leaf

    def receive(self, source, event, pos, payload="hello", leaf=None):
        leaf = leaf or self.put(source, event, pos, payload)
        return self.cmd("receive", "--source", source, "--event", event, "--cursor", str(pos), "--file", leaf)

    def replay(self, source, event):
        return self.cmd("replay", "--source", source, "--event", event)

    def settle(self, leaf, source, event, pos, token, sink=None, revision=None, fault=None):
        args = ["--source", source, "--event", event, "--cursor", str(pos), "--token", token]
        if sink is not None:
            args += ["--sink", sink, "--revision", str(revision)]
        return self.cmd(leaf, *args, fault=fault)

    def reconcile(self, source, event, pos, token, sink, revision, action):
        return self.cmd("reconcile", "--source", source, "--event", event, "--cursor", str(pos), "--token", token,
                        "--sink", sink, "--revision", str(revision), "--action", action)

    # occurrence path
    def occurrence(self, routine, at, cursor, accept=True):
        args = ["--routine", routine, "--cursor", str(cursor), "--at", at, "--zone", "UTC", "--every", "5m",
                "--active", "0", "--queued", "0"]
        return self.cmd("occurrence", *args, *(["--accept"] if accept else []))

    # hook path
    def hook(self, source, payload, *, t=HOOK_TIME, kind="push", rid=None, ws="", key_quota=64, outcome_quota=64,
             fault=None):
        """One whole intake exchange with a fresh process and the svix-v1 profile."""
        key = key_of(source)
        scope = f"s-{source}"
        binary = self.binary()
        env = dict(BASE_ENV)
        if fault is not None:
            env["NOKO_EVENTS_FAULT"] = fault
            binary = BIN["fault"]
        argv = [binary, "hook", "intake", "--once", "--store", str(self.root), "--instance", INSTANCE, "--source",
                source, "--scope", scope, "--address", HOST, "--port", "0", "--body-limit", "4096", "--skew", "300",
                "--deadline-ms", "8000", "--key-quota", str(key_quota), "--outcome-quota", str(outcome_quota)]
        registration = json.dumps({"instance": INSTANCE, "source": source, "scope": scope, "kind": "push",
                                   "profile": "svix-v1", "key": base64.b64encode(key).decode()}).encode()
        body = (f'{{"instance":"{INSTANCE}","source":"{source}","scope":"{scope}","kind":"{kind}",{ws}"t":{t},'
                f'"fetched":false,"payload":{payload}}}').encode()
        p = subprocess.Popen(argv, env=env, cwd=self.dir, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE)
        LIVE.append(p)
        try:
            p.stdin.write(registration)
            p.stdin.close()
        except OSError:
            pass
        p.stdin = None
        first = b""
        end = time.monotonic() + 20
        while b"\n" not in first and time.monotonic() < end:
            if select.select([p.stdout.fileno()], [], [], 0.2)[0]:
                data = os.read(p.stdout.fileno(), 4096)
                if not data:
                    break
                first += data
        status = None
        listening = re.match(rb'\{"ok":true,"op":"intake","listening":"127\.0\.0\.1:([0-9]+)"\}\n', first)
        if listening:
            counter[0] += 1
            rid = rid or f"msg_{counter[0]}"
            ts = str(int(time.time()))
            tag = hmac.new(key, f"{rid}.{ts}.".encode() + body, hashlib.sha256).digest()
            port = int(listening.group(1))
            head = (f"POST /hooks/v1 HTTP/1.1\r\nHost: {HOST}:{port}\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(body)}\r\nHook-Timestamp: {ts}\r\nHook-Id: {rid}\r\n"
                    f"Hook-Signature: v1,{base64.b64encode(tag).decode()}\r\n\r\n").encode()
            reply = b""
            with socket.create_connection((HOST, port), timeout=12) as s:
                try:
                    s.sendall(head + body)
                    while True:
                        data = s.recv(4096)
                        if not data:
                            break
                        reply += data
                except OSError:
                    pass
            if reply.startswith(b"HTTP/1.1 "):
                status = int(reply.split()[1])
        try:
            out, err = p.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            p.kill()
            out, err = p.communicate()
            check(False, f"{self.name}: an intake process did not exit")
        out = first + out
        lines = out.split(b"\n")
        report = {}
        if listening and len(lines) > 1 and lines[1]:
            try:
                report = json.loads(lines[1])
            except ValueError:
                pass
        return Hook(status, report, p.returncode, out, err)

    # independent inspection
    def rows(self, sql, *args):
        con = sqlite3.connect(f"file:{self.root / 'events.db'}?mode=ro", uri=True, timeout=5)
        try:
            return con.execute(sql, args).fetchall()
        finally:
            con.close()

    def tables(self):
        return {r[0] for r in self.rows("SELECT name FROM sqlite_master WHERE type='table'")}

    def damage(self, statements):
        con = sqlite3.connect(str(self.root / "events.db"), timeout=5)
        try:
            con.execute("PRAGMA ignore_check_constraints=1")
            for s in statements:
                con.execute(s)
            con.commit()
        finally:
            con.close()

    def tree(self):
        """Every name, file bytes, mode and inode under the store."""
        out = {}
        for p in sorted(self.root.rglob("*")):
            st = p.lstat()
            data = p.read_bytes() if p.is_file() and not p.is_symlink() else None
            out[str(p.relative_to(self.root))] = (st.st_ino, st.st_mode, data)
        return out

    def sink_names(self, sink=None):
        d = self.root / "sink" / SINK_DIRS[sink] if sink else self.root / "sink"
        return sorted(p.name for p in d.iterdir()) if d.is_dir() else []


def accepted(res, what, status=202, outcome="accepted"):
    check(res.status == status and res.code == 0 and res.report.get("outcome") == outcome,
          f"{what}: want {status} {outcome}, saw {res!r}")


def hook_refused(res, what, status):
    check(res.status == status and res.code == 1, f"{what}: want {status}, saw {res!r}")


def unchanged(store, what, action):
    """Runs a refused action and requires identical bytes, names, modes and inodes."""
    before = store.tree()
    action()
    check(store.tree() == before, f"{what}: the refusal changed the store")


def pending_token(store, source, event, payload, pos, what):
    j = ok(store.replay(source, event), f"{what}: replay", phase="pending", cursor=pos,
           payload_hex=payload.encode().hex())
    return j.get("token", "")


def settle_v1(store, source, event, pos, payload, what):
    token = pending_token(store, source, event, payload, pos, what)
    ok(store.settle("deliver", source, event, pos, token), f"{what}: deliver", phase="issued", published=True)
    leaf = store.root / "sink" / token
    check(leaf.is_file() and leaf.read_bytes() == frame_v1(token, source, event, pos, payload.encode()),
          f"{what}: frame bytes")
    ok(store.settle("ack", source, event, pos, token), f"{what}: ack", phase="confirmed", committed=pos)
    return token


# ---------------------------------------------------------------- version 1 matrix rows

def v1_legacy(first):
    s = Store(f"v1-legacy-{first}", first)
    ok(s.receive("feed", "e1", 1), "legacy receive", phase="pending")
    token = pending_token(s, "feed", "e1", "hello", 1, "legacy")
    unchanged(s, "legacy reconcile", lambda: refused(
        s.reconcile("feed", "e1", 1, token, SINK1, 1, "retry"), "version 1 refuses reconcile", "unsupported"))
    unchanged(s, "legacy bound deliver", lambda: refused(
        s.settle("deliver", "feed", "e1", 1, token, SINK1, 1), "version 1 refuses bound deliver", "unsupported"))
    settle_v1(s, "feed", "e1", 1, "hello", "legacy")
    check(s.tables() == {"meta", "sources", "events", "receipts"}, f"legacy tables {s.tables()}")


def v1_both_orders(first, order):
    what = f"v1 {order} {first}"
    s = Store(f"v1-{order}-{first}", first)
    ok(s.receive("feed", "e1", 1), f"{what}: ordinary")
    pa = '{"a":1}'
    ea = hook_event_id(HOOK_TIME, pa)

    def add_occurrence():
        ok(s.occurrence("report", T0, 1), f"{what}: occurrence", verdict="new", accepted=True)

    def add_hook():
        accepted(s.hook("hooks", pa, rid="msg_first"), f"{what}: hook")

    if order == "occurrence-first":
        add_occurrence()
        check("source_bindings" in s.tables() and not set(HOOK_TABLES) & s.tables(), f"{what}: O alone {s.tables()}")
        add_hook()
    else:
        add_hook()
        check(set(HOOK_TABLES) <= s.tables() and "source_bindings" not in s.tables(), f"{what}: H alone {s.tables()}")
        add_occurrence()
    check({"source_bindings", *HOOK_TABLES} <= s.tables(), f"{what}: both extensions {s.tables()}")
    check(s.rows("SELECT source, routine FROM source_bindings") == [("routine.report", "report")], f"{what}: binding row")
    check(s.rows("SELECT source FROM hook_sources") == [("hooks",)], f"{what}: hook owner row")

    # A routine name prefix alone reserves nothing.
    ok(s.receive("routine.fresh", "e1", 1), f"{what}: ordinary routine.fresh")

    # Duplicates before settlement.
    accepted(s.hook("hooks", pa, rid="msg_first"), f"{what}: hook repeat", 200, "duplicate")
    accepted(s.hook("hooks", pa, ws=" "), f"{what}: hook alias", 200, "alias")
    pending_o = ok(s.occurrence("report", T0, 1), f"{what}: occurrence repeat", verdict="duplicate")
    unchanged(s, f"{what}: hook pressure", lambda: hook_refused(
        s.hook("hooks", '{"a":2}'), f"{what}: one unsettled hook row", 429))

    # Ownership collisions, each paired with the working owner above.
    for source, event in (("routine.report", K0), ("hooks", ea)):
        leaf = s.put(source, event, 1)
        unchanged(s, f"{what}: ordinary on {source}", lambda: refused(
            s.receive(source, event, 1, leaf=leaf), f"{what}: ordinary receive on {source}", "conflict"))
    unchanged(s, f"{what}: hook on ordinary", lambda: hook_refused(
        s.hook("feed", pa), f"{what}: hook on an ordinary source", 409))
    unchanged(s, f"{what}: hook on routine", lambda: hook_refused(
        s.hook("routine.report", pa), f"{what}: hook on a routine source", 409))

    settle_v1(s, "feed", "e1", 1, "hello", f"{what}: ordinary")
    settle_v1(s, "routine.fresh", "e1", 1, "hello", f"{what}: routine.fresh")
    token = settle_v1(s, "hooks", ea, 1, pa, f"{what}: hook")
    accepted(s.hook("hooks", pa, rid="msg_first"), f"{what}: hook repeat after ack", 200, "duplicate")
    check(s.replay("hooks", ea).j.get("token") == token, f"{what}: the hook token survives repeats")

    j = ok(s.replay("routine.report", K0), f"{what}: occurrence replay", phase="pending")
    occ = j.get("token", "")
    check(occ == pending_o.get("token"), f"{what}: occurrence token is stable")
    ok(s.settle("deliver", "routine.report", K0, 1, occ), f"{what}: occurrence deliver", phase="issued")
    ok(s.settle("ack", "routine.report", K0, 1, occ), f"{what}: occurrence ack", phase="confirmed", committed=1)
    ok(s.occurrence("report", T0, 1), f"{what}: occurrence repeat after ack", verdict="duplicate", token=occ)
    ok(s.occurrence("report", T1, 2), f"{what}: next occurrence", accepted=True, event=K1)
    k1 = s.replay("routine.report", K1).j.get("token", "")
    ok(s.settle("deliver", "routine.report", K1, 2, k1), f"{what}: second deliver")
    ok(s.settle("ack", "routine.report", K1, 2, k1), f"{what}: second ack", committed=2)
    unchanged(s, f"{what}: rollback", lambda: refused(
        s.occurrence("report", OLD, 3), f"{what}: an older second", "clock_rollback"))


def first_collisions(first):
    """A refused first use of an extension creates no table."""
    s = Store(f"collide-plain-{first}", first)
    ok(s.receive("routine.report", "e1", 1), "plain owner first")
    unchanged(s, "occurrence adopts", lambda: refused(
        s.occurrence("report", T0, 2), "occurrence on a pending ordinary source", "conflict"))
    unchanged(s, "hook adopts", lambda: hook_refused(
        s.hook("routine.report", '{"a":1}'), "hook on a pending ordinary source", 409))
    settle_v1(s, "routine.report", "e1", 1, "hello", "plain owner")
    unchanged(s, "occurrence adopts after ack", lambda: refused(
        s.occurrence("report", T0, 2), "occurrence on a confirmed ordinary source", "conflict"))
    unchanged(s, "hook adopts after ack", lambda: hook_refused(
        s.hook("routine.report", '{"a":1}'), "hook on a confirmed ordinary source", 409))
    check(s.tables() == {"meta", "sources", "events", "receipts"}, f"no migration on collision {s.tables()}")
    accepted(s.hook("free", '{"a":1}'), "a free source still takes a hook")

    s = Store(f"collide-routine-{first}", first)
    ok(s.occurrence("report", T0, 1), "routine owner first", accepted=True)
    unchanged(s, "hook on routine first", lambda: hook_refused(
        s.hook("routine.report", '{"a":1}'), "first hook on a routine source", 409))
    check(not set(HOOK_TABLES) & s.tables(), f"no hook migration on collision {s.tables()}")


def hook_owned_collisions(first, dead):
    """A hook reservation, also one that only holds a dead letter, blocks the others."""
    what = f"{'dead only' if dead else 'live'} hook owner {first}"
    s = Store(f"collide-hook-{'dead' if dead else 'live'}-{first}", first)
    res = s.hook("routine.report", '{"a":1}', kind="pull" if dead else "push")
    if dead:
        accepted(res, what, 422, "dead_letter")
        check(s.rows("SELECT count(*) FROM sources") == [(0,)], f"{what}: no sources row")
    else:
        accepted(res, what)
    for accept in (True, False):
        unchanged(s, f"{what}: occurrence accept={accept}", lambda: refused(
            s.occurrence("report", T0, 1, accept=accept), f"{what}: occurrence accept={accept}", "conflict"))
    leaf = s.put("routine.report", "e1", 1)
    unchanged(s, f"{what}: ordinary", lambda: refused(
        s.receive("routine.report", "e1", 1, leaf=leaf), f"{what}: ordinary receive", "conflict"))
    check("source_bindings" not in s.tables(), f"{what}: no occurrence migration")
    ok(s.occurrence("other", T0, 1), f"{what}: a free routine still works", accepted=True)


def quota_and_checkpoint(first):
    s = Store(f"quota-{first}", first)
    pa, pb = '{"o":1}', '{"o":2}'
    ea, eb = hook_event_id(HOOK_TIME, pa), hook_event_id(HOOK_TIME, pb)
    accepted(s.hook("hooks", pa, key_quota=8, outcome_quota=1), "first outcome")
    settle_v1(s, "hooks", ea, 1, pa, "quota")
    unchanged(s, "outcome quota", lambda: hook_refused(
        s.hook("hooks", pb, key_quota=8, outcome_quota=1), "full outcome quota", 429))

    # A stale checkpoint stays stale on reads and is repaired by an authorized writer.
    s.damage(["UPDATE hook_state SET checkpoint=0"])
    before = s.tree()
    ok(s.replay("hooks", ea), "replay with a stale checkpoint", phase="confirmed")
    check(s.tree() == before, "a read never repairs the checkpoint")
    accepted(s.hook("hooks", pb, key_quota=8, outcome_quota=2), "raised quota and checkpoint repair")
    check(s.rows("SELECT checkpoint, key_quota, outcome_quota FROM hook_state") == [(2, 8, 2)], "repaired state row")
    pending_token(s, "hooks", eb, pb, 2, "quota second")


# ---------------------------------------------------------------- bound format

BOUND = ("h1=local-sink-1,skip", "h2=local-sink-1,queue", "h3=local-sink-2,skip", "h4=local-sink-2,queue",
         "plain=local-sink-1,skip", "queue=local-sink-2,queue", "routine.report=local-sink-1,skip")
HOOK_BOUND = (("h1", SINK1), ("h2", SINK1), ("h3", SINK2), ("h4", SINK2))


def bound_hooks(first):
    what = f"bound {first}"
    s = Store(f"bound-{first}", first, BOUND)
    ok(s.receive("plain", "e1", 1), f"{what}: ordinary", phase="pending", revision=1)
    unchanged(s, f"{what}: unbound hook", lambda: hook_refused(
        s.hook("stranger", '{"a":1}'), f"{what}: hook on an unbound source", 503))
    unchanged(s, f"{what}: used hook", lambda: hook_refused(
        s.hook("plain", '{"a":1}'), f"{what}: hook on a used source", 409))
    leaf = s.put("stranger", "e1", 1)
    unchanged(s, f"{what}: unbound receive", lambda: refused(
        s.receive("stranger", "e1", 1, leaf=leaf), f"{what}: unbound receive", "unbound_source"))
    check(not set(HOOK_TABLES) & s.tables(), f"{what}: refusals create no hook table")
    for accept in (True, False):
        unchanged(s, f"{what}: occurrence accept={accept}", lambda: refused(
            s.occurrence("report", T0, 1, accept=accept), f"{what}: occurrence on version 2", "unsupported"))

    links = {SINK1: set(), SINK2: set()}
    for source, sink in HOOK_BOUND:
        label = f"{what} {source}"
        pa, pb = '{"e":1}', '{"e":2}'
        ea, eb = hook_event_id(HOOK_TIME, pa), hook_event_id(HOOK_TIME, pb)
        accepted(s.hook(source, pa, rid=f"msg_{source}"), f"{label}: accept")
        j = ok(s.replay(source, ea), f"{label}: pending", phase="pending", revision=1, sink=sink, generation=0)
        token = j.get("token", "")
        unchanged(s, f"{label}: pressure", lambda: hook_refused(s.hook(source, pb), f"{label}: second event", 429))

        # Refused fresh authority, each paired with the accepted form below.
        other = SINK2 if sink == SINK1 else SINK1
        unchanged(s, f"{label}: plain deliver", lambda: refused(
            s.settle("deliver", source, ea, 1, token), f"{label}: deliver without sink", "unsupported"))
        unchanged(s, f"{label}: wrong sink", lambda: refused(
            s.settle("deliver", source, ea, 1, token, other, 1), f"{label}: wrong sink", "wrong_sink"))
        unchanged(s, f"{label}: stale", lambda: refused(
            s.settle("deliver", source, ea, 1, token, sink, 9), f"{label}: stale revision", "stale_revision"))

        # Safe retry: the abandoned issue is provably unarmed.
        res = s.settle("deliver", source, ea, 1, token, sink, 1, fault="crash@issue-committed")
        check(res.code == FAULT_EXIT and res.out == "", f"{label}: setup crash {res!r}")
        refused(s.settle("deliver", source, ea, 1, token, sink, 2), f"{label}: classification", "uncertain", revision=3)
        ok(s.reconcile(source, ea, 1, token, sink, 3, "retry"), f"{label}: retry", phase="pending", result_revision=4)
        check(token not in s.sink_names(sink), f"{label}: the decision sends nothing")
        d = ok(s.settle("deliver", source, ea, 1, token, sink, 4), f"{label}: deliver", phase="issued", generation=2)
        frame = s.root / "sink" / SINK_DIRS[sink] / token
        lines = frame.read_bytes().split(b"\n") if frame.is_file() else []
        store_id = lines[1][len(b"store "):].decode() if len(lines) > 1 else ""
        check(frame.is_file() and frame.read_bytes() == frame_v2(store_id, token, source, ea, 1, sink, 2, pa.encode()),
              f"{label}: frame bytes")
        links[sink].add(token)
        ok(s.settle("ack", source, ea, 1, token, sink, d.get("revision", 0)), f"{label}: ack", phase="confirmed",
           committed=1)
        ok(s.reconcile(source, ea, 1, token, sink, 3, "retry"), f"{label}: historical decision", duplicate=True,
           result_revision=4)
        accepted(s.hook(source, pa, rid=f"msg_{source}"), f"{label}: repeat after ack", 200, "duplicate")

        # Armed loss is never retried and only quarantine seals it.
        accepted(s.hook(source, pb, rid=f"msg_{source}_2"), f"{label}: next head")
        token2 = s.replay(source, eb).j.get("token", "")
        refused(s.settle("deliver", source, eb, 2, token2, sink, 1, fault="cancel@link-before"),
                f"{label}: cancel after arm", "uncertain", armed=True, revision=4)
        unchanged(s, f"{label}: armed retry", lambda: refused(
            s.reconcile(source, eb, 2, token2, sink, 4, "retry"), f"{label}: armed retry", "uncertain"))
        ok(s.reconcile(source, eb, 2, token2, sink, 4, "quarantine"), f"{label}: quarantine", quarantined=True,
           result_revision=5)
        ok(s.reconcile(source, eb, 2, token2, sink, 4, "quarantine"), f"{label}: quarantine repeat", duplicate=True)
        unchanged(s, f"{label}: sealed deliver", lambda: refused(
            s.settle("deliver", source, eb, 2, token2, sink, 5), f"{label}: sealed deliver", "quarantined"))
        accepted(s.hook(source, pb, rid=f"msg_{source}_2"), f"{label}: intake outcome kept", 200, "duplicate")
        unchanged(s, f"{label}: behind quarantine", lambda: hook_refused(
            s.hook(source, '{"e":3}'), f"{label}: no new work behind quarantine", 429))
    for sink in (SINK1, SINK2):
        check(s.sink_names(sink) == sorted(links[sink]), f"{what}: exactly one link per delivered event on {sink}")

    # A dead letter needs the mapping too. A hook owner does not change the occurrence refusal.
    unchanged(s, f"{what}: unbound dead letter", lambda: hook_refused(
        s.hook("stranger", '{"a":1}', kind="pull"), f"{what}: dead letter on an unbound source", 503))
    accepted(s.hook("routine.report", '{"a":1}', kind="pull"), f"{what}: bound dead letter", 422, "dead_letter")
    for accept in (True, False):
        unchanged(s, f"{what}: occurrence on a hook owner accept={accept}", lambda: refused(
            s.occurrence("report", T0, 1, accept=accept), f"{what}: occurrence on a version 2 hook owner",
            "unsupported"))

    # Ordinary sources keep their own rules beside the hook owners.
    token = s.replay("plain", "e1").j.get("token", "")
    leaf = s.put("plain", "e2", 2)
    unchanged(s, f"{what}: overlap", lambda: refused(
        s.receive("plain", "e2", 2, leaf=leaf), f"{what}: skip policy blocks", "overlap"))
    ok(s.receive("queue", "e1", 1), f"{what}: queue head", waiting=False)
    ok(s.receive("queue", "e2", 2), f"{what}: queue waiter", waiting=True)
    head = s.replay("queue", "e1").j.get("token", "")
    d = ok(s.settle("deliver", "queue", "e1", 1, head, SINK2, 1), f"{what}: queue deliver")
    ok(s.settle("ack", "queue", "e1", 1, head, SINK2, d.get("revision", 0)), f"{what}: queue ack", committed=1)
    ok(s.replay("queue", "e2"), f"{what}: waiter promoted", waiting=False, revision=2, phase="pending")
    d = ok(s.settle("deliver", "plain", "e1", 1, token, SINK1, 1), f"{what}: ordinary deliver", phase="issued")
    ok(s.settle("ack", "plain", "e1", 1, token, SINK1, d.get("revision", 0)), f"{what}: ordinary ack", committed=1)

    # A substituted sink directory refuses intake. Restoring the pinned one works again.
    sink_dir = s.root / "sink" / "sink-1"
    held = s.dir / "held-sink"
    sink_dir.rename(held)
    sink_dir.mkdir(mode=0o700)
    os.chmod(sink_dir, 0o700)
    db = (s.root / "events.db").read_bytes()
    res = s.hook("h1", '{"e":1}', rid="msg_h1")
    check(res.code == 1 and res.status != 200, f"{what}: substituted sink {res!r}")
    check((s.root / "events.db").read_bytes() == db, f"{what}: substituted sink wrote nothing")
    sink_dir.rmdir()
    held.rename(sink_dir)
    accepted(s.hook("h1", '{"e":1}', rid="msg_h1"), f"{what}: pinned sink restored", 200, "duplicate")


def deletion_after_link(first):
    """A linked frame that disappears is never published again."""
    what = f"deletion after link {first}"
    s = Store(f"deleted-{first}", first, ("hooks=local-sink-1,skip",))
    pa = '{"a":1}'
    ea = hook_event_id(HOOK_TIME, pa)
    accepted(s.hook("hooks", pa), f"{what}: accept")
    token = s.replay("hooks", ea).j.get("token", "")
    res = s.settle("deliver", "hooks", ea, 1, token, SINK1, 1, fault="crash@publish-synced")
    check(res.code == FAULT_EXIT and s.sink_names(SINK1) == [token], f"{what}: setup crash after the link {res!r}")
    refused(s.settle("deliver", "hooks", ea, 1, token, SINK1, 3), f"{what}: classification", "uncertain", revision=4)
    (s.root / "sink" / SINK_DIRS[SINK1] / token).unlink(missing_ok=True)
    unchanged(s, f"{what}: retry", lambda: refused(
        s.reconcile("hooks", ea, 1, token, SINK1, 4, "retry"), f"{what}: retry after deletion", "uncertain"))
    unchanged(s, f"{what}: deliver", lambda: refused(
        s.settle("deliver", "hooks", ea, 1, token, SINK1, 4), f"{what}: deliver after deletion", "uncertain"))
    unchanged(s, f"{what}: ack", lambda: refused(
        s.settle("ack", "hooks", ea, 1, token, SINK1, 4), f"{what}: ack after deletion", "evidence_missing"))
    ok(s.reconcile("hooks", ea, 1, token, SINK1, 4, "quarantine"), f"{what}: quarantine", quarantined=True,
       result_revision=5)
    check(s.sink_names(SINK1) == [], f"{what}: nothing was linked again")


def bound_occurrence_table(first):
    """Version 2 rejects the occurrence table also when no hook table exists."""
    s = Store(f"v2-empty-o-{first}", first, ("feed=local-sink-1,skip", "other=local-sink-1,skip"))
    ok(s.receive("feed", "e1", 1), "empty occurrence table setup")
    leaf = s.put("other", "e1", 1)
    tamper(s, f"v2 empty occurrence table without hooks {first}", [OCCURRENCE_DDL], "corrupt", "feed", "e1", [
        ("receive", lambda w: refused(s.receive("other", "e1", 1, leaf=leaf), w, "corrupt")),
        ("hook", lambda w: hook_refused(s.hook("other", '{"a":1}'), w, 503)),
    ])
    check(not set(HOOK_TABLES) & s.tables(), f"no hook migration on a rejected store {s.tables()}")


# ---------------------------------------------------------------- tampering

def tamper(store, what, statements, slug, source, event, writers):
    """One changed fact. Reads and valid writers refuse without a byte change; the
    restored database is the positive control."""
    db = store.root / "events.db"
    original = db.read_bytes()
    store.damage(statements)
    before = store.tree()
    refused(store.replay(source, event), f"{what}: replay", slug)
    for label, writer in writers:
        writer(f"{what}: {label}")
    check(store.tree() == before, f"{what}: a refusal changed the store")
    db.write_bytes(original)
    ok(store.replay(source, event), f"{what}: restored control")


def tamper_v1(first):
    s = Store(f"tamper-v1-{first}", first)
    pa = '{"a":1}'
    ea = hook_event_id(HOOK_TIME, pa)
    ok(s.receive("feed", "e1", 1), "tamper setup ordinary")
    settle_v1(s, "feed", "e1", 1, "hello", "tamper setup")
    ok(s.occurrence("report", T0, 1), "tamper setup occurrence", accepted=True)
    accepted(s.hook("hooks", pa, rid="msg_tamper"), "tamper setup hook")
    leaf = s.put("fresh", "e1", 1)

    def writers(slug):
        return [
            ("receive", lambda w: refused(s.receive("fresh", "e1", 1, leaf=leaf), w, slug)),
            ("occurrence", lambda w: refused(s.occurrence("unrelated", T0, 1), w, slug)),
            ("hook", lambda w: check((lambda r: r.code == 1 and r.status not in (200, 202))(
                s.hook("unrelated-hook", pa)), w)),
        ]

    cases = [(f"partial hook tables without {t}", [f"DROP TABLE {t}"], "corrupt") for t in HOOK_TABLES]
    cases += [
        ("wrong hook DDL", ["DROP TABLE hook_dead",
                            "CREATE TABLE hook_dead (seq INTEGER PRIMARY KEY, reason TEXT, relay_id TEXT) STRICT"], "corrupt"),
        ("extra table", ["CREATE TABLE extra(x)"], "corrupt"),
        ("view", ["CREATE VIEW stray AS SELECT 1"], "corrupt"),
        ("index", ["CREATE INDEX stray ON events(position)"], "corrupt"),
        ("trigger", ["CREATE TRIGGER stray AFTER INSERT ON sources BEGIN SELECT 1; END"], "corrupt"),
        ("overlapping owners", ["INSERT INTO hook_sources(source,scope,profile,fingerprint) "
                                "VALUES('routine.report','x',1,zeroblob(32))"], "corrupt"),
        ("dangling occurrence owner", ["INSERT INTO source_bindings(source,routine) VALUES('routine.ghost','ghost')"],
         "corrupt"),
        ("checkpoint ahead", ["UPDATE hook_state SET checkpoint=99"], "corrupt"),
        ("state row lost", ["DELETE FROM hook_state"], "corrupt"),
        ("keys lost", ["DELETE FROM hook_keys"], "corrupt"),
        ("receipt lost", ["DELETE FROM receipts"], "corrupt"),
        ("mixed version", ["UPDATE meta SET version=2"], "corrupt"),
        ("unknown version", ["UPDATE meta SET version=3"], "unsupported"),
    ]
    cases.append(("intake sequence hole", ["UPDATE hook_intake SET seq=2", "UPDATE hook_keys SET seq=2"], "corrupt"))
    for name, statements, slug in cases:
        tamper(s, f"v1 {name} {first}", statements, slug, "hooks", ea, writers(slug))
    # Every other partial subset of the hook tables. Single drops ran above.
    for size in range(2, len(HOOK_TABLES)):
        for dropped in itertools.combinations(HOOK_TABLES, size):
            tamper(s, f"v1 without {' '.join(dropped)} {first}", [f"DROP TABLE {t}" for t in dropped], "corrupt",
                   "hooks", ea, writers("corrupt")[:1])
    accepted(s.hook("hooks", pa, rid="msg_tamper"), "tamper control hook", 200, "duplicate")
    ok(s.receive("fresh", "e1", 1, leaf=leaf), "tamper control receive")
    ok(s.occurrence("unrelated", T0, 1), "tamper control occurrence", accepted=True)


def tamper_bound(first):
    s = Store(f"tamper-v2-{first}", first, ("feed=local-sink-1,skip", "hooks=local-sink-2,queue", "other=local-sink-1,skip"))
    pa = '{"a":1}'
    ea = hook_event_id(HOOK_TIME, pa)
    accepted(s.hook("hooks", pa, rid="msg_tamper"), "bound tamper setup hook")
    ok(s.receive("feed", "e1", 1), "bound tamper setup ordinary")
    token = s.replay("feed", "e1").j.get("token", "")
    ok(s.settle("deliver", "feed", "e1", 1, token, SINK1, 1), "bound tamper setup deliver")
    leaf = s.put("other", "e1", 1)

    def writers(slug):
        return [
            ("receive", lambda w: refused(s.receive("other", "e1", 1, leaf=leaf), w, slug)),
            ("deliver", lambda w: refused(s.settle("deliver", "feed", "e1", 1, token, SINK1, 4), w, slug)),
            ("reconcile", lambda w: refused(s.reconcile("feed", "e1", 1, token, SINK1, 4, "retry"), w, slug)),
            ("hook", lambda w: check((lambda r: r.code == 1 and r.status not in (200, 202))(
                s.hook("hooks", pa, rid="msg_tamper")), w)),
        ]

    cases = [
        ("empty occurrence table", [OCCURRENCE_DDL], "corrupt"),
        ("partial hook tables", ["DROP TABLE hook_dead"], "corrupt"),
        ("extra table", ["CREATE TABLE extra(x)"], "corrupt"),
        ("lost mapping", ["DELETE FROM bindings WHERE source='hooks'"], "corrupt"),
        ("lost pin", ["DELETE FROM sinks WHERE sink='local-sink-2'"], "corrupt"),
        ("lost attempt history", ["DELETE FROM attempts"], "corrupt"),
        ("broken decision chain", [
            "INSERT INTO reconciliations(row_id,input_revision,action,sink,token,position,evidence,result_revision) "
            "SELECT row_id,900,0,sink,'00000000000000000000000000000000',position,0,901 FROM events WHERE source='feed'"],
         "corrupt"),
        ("mixed version", ["UPDATE meta SET version=1"], "corrupt"),
        ("unknown version", ["UPDATE meta SET version=3"], "unsupported"),
    ]
    for name, statements, slug in cases:
        tamper(s, f"v2 {name} {first}", statements, slug, "hooks", ea, writers(slug))
    accepted(s.hook("hooks", pa, rid="msg_tamper"), "bound tamper control hook", 200, "duplicate")
    ok(s.receive("other", "e1", 1, leaf=leaf), "bound tamper control receive")


# ---------------------------------------------------------------- journal recovery and inert controls

def journal_recovery(first):
    s = Store(f"journal-{first}", first)
    ok(s.receive("feed", "e1", 1), "journal setup")
    pa = '{"a":1}'
    ea = hook_event_id(HOOK_TIME, pa)
    res = s.hook("hooks", pa, fault="crash@hook-write")
    check(res.code == FAULT_EXIT, f"crash inside the intake transaction {res!r}")
    check((s.root / "events.db-journal").exists(), "a hot journal remains")
    unchanged(s, "read with a hot journal", lambda: refused(
        s.replay("feed", "e1"), "a reader never recovers", "unsafe_store"))
    unchanged(s, "preview with a hot journal", lambda: refused(
        s.occurrence("report", T0, 1, accept=False), "a preview never recovers", "unsafe_store"))
    accepted(s.hook("hooks", pa), "an authorized writer recovers and admits")
    pending_token(s, "hooks", ea, pa, 1, "journal recovery")
    check(s.rows("SELECT count(*) FROM hook_intake") == [(1,)], "the crashed admission left no row")


def inert_controls():
    for mode in check_modes.select(("debug", "speed")):
        s = Store(f"inert-{mode}", mode)
        env = dict(BASE_ENV, NOKO_EVENTS_FAULT="crash@receive-write")
        leaf = s.put("feed", "e1", 1)
        p = subprocess.run([BIN[mode], "events", "receive", "--store", str(s.root), "--instance", INSTANCE, "--source",
                            "feed", "--event", "e1", "--cursor", "1", "--file", leaf], env=env, cwd=s.dir,
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
        check(p.returncode == 0, f"the {mode} build ignores fault controls: exit {p.returncode} {p.stderr!r}")


def main():
    global WORK
    if len(sys.argv) != 1:
        sys.exit("usage: check.py (no arguments)")
    private = private_run_dir()
    WORK = private / "event-store-compatibility"
    WORK.mkdir(mode=0o700)
    home = private / "home"
    home.mkdir(mode=0o700)
    BASE_ENV.update({"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(private), "TMP": str(private),
                     "TEMP": str(private)})
    out_dir = private
    if os.environ.get("RAVEN_RUN_DIR"):
        sys.path.insert(0, str(ROOT / "scripts"))
        from noko_simulation import run_dir
        out_dir = run_dir(ROOT) / "event-store-compatibility"
        out_dir.mkdir()
    build(out_dir)

    cases = []
    for first in check_modes.select(("debug", "speed")):
        cases += [
            (v1_legacy, (first,)),
            (v1_both_orders, (first, "occurrence-first")),
            (v1_both_orders, (first, "hook-first")),
            (first_collisions, (first,)),
            (hook_owned_collisions, (first, False)),
            (hook_owned_collisions, (first, True)),
            (quota_and_checkpoint, (first,)),
            (bound_hooks, (first,)),
            (deletion_after_link, (first,)),
            (bound_occurrence_table, (first,)),
            (tamper_v1, (first,)),
            (tamper_bound, (first,)),
            (journal_recovery, (first,)),
        ]
    cases.append((inert_controls, ()))
    try:
        for fn, args in cases:
            before = len(failures)
            try:
                fn(*args)
            except Exception:
                check(False, f"{fn.__name__}{args} raised:\n{traceback.format_exc()}")
            print(f"{'ok  ' if len(failures) == before else 'FAIL'} {fn.__name__}{args}", flush=True)
    finally:
        for p in LIVE:
            if p.poll() is None:
                p.kill()
                p.wait()
    print(f"event store compatibility: {checked[0]} checks, {len(failures)} failed")
    if failures:
        print(f"first failure: {failures[0]}")
        sys.exit(1)


if __name__ == "__main__":
    main()
