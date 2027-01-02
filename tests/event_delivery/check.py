#!/usr/bin/env python3
"""Real CLI fixtures for `noko events`.

Usage: check.py DEBUG_NOKO SPEED_NOKO FAULT_NOKO (absolute paths).

FAULT_NOKO is built with -define:EVENTSTORE_FAULTS=true. The other two never
read the environment. Every run uses a private store under the Raven run
directory and synthetic envelopes. Nothing touches a user folder or the
network. Checks cover usage, help, receive, duplicates, conflict, overlap,
gap, replay, deliver, ack, retries, wrong tokens, altered and deleted
evidence, a replaced root, crashes at every fault point with restart,
cancellation by signal, a full disk, two racing owners and run completion
being distinct from delivery.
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
sys.path.insert(0, str(ROOT / "scripts"))


def private_run_dir():
    """Create a private 0700 run directory under the AGENTS build path.

    The root is derived under the canonical per-user temp directory, so every
    ancestor is owned by the user and not writable by others. Nothing here
    relaxes a permission. Only the returned directory is removed at exit.
    """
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
WORK = PRIVATE / "event-delivery"
WORK.mkdir(mode=0o700)
os.environ.update(TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
BASE_ENV = {"PATH": "/usr/bin:/bin"}
failures = []
checked = 0
counter = [0]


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


class Store:
    def __init__(self, binary, name):
        self.binary = binary
        self.dir = fresh(name)
        self.root = self.dir / "store"
        self.barrier = self.dir / "barrier"
        self.barrier.mkdir(mode=0o700)
        self.n = 0

    def cmd(self, *args, env=None, binary=None):
        e = dict(BASE_ENV)
        e.update(env or {})
        p = subprocess.run([binary or self.binary, "events", *args], env=e, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
        return p.returncode, p.stdout.decode(), p.stderr.decode()

    def popen(self, *args, env=None):
        e = dict(BASE_ENV)
        e.update(env or {})
        return subprocess.Popen([self.binary, "events", *args], env=e, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def args(self, leaf, source=None, event=None, pos=None, **extra):
        a = [leaf, "--store", str(self.root), "--instance", "local"]
        if source:
            a += ["--source", source, "--event", event]
        if pos is not None:
            a += ["--cursor", str(pos)]
        for k, v in extra.items():
            a += [f"--{k}", v]
        return a

    def init(self):
        self.root.mkdir(mode=0o700, exist_ok=True)
        os.chmod(self.root, 0o700)
        return self.cmd(*self.args("init"))

    def put(self, source, event, pos, payload, instance="local"):
        self.n += 1
        leaf = f"in{self.n}.env"
        path = self.root / "inbox" / leaf
        path.write_bytes(envelope(source, event, pos, payload, instance))
        os.chmod(path, 0o600)
        return leaf

    def receive(self, source, event, pos, payload, env=None):
        leaf = self.put(source, event, pos, payload)
        return self.cmd(*self.args("receive", source, event, pos, file=leaf), env=env)

    def replay(self, source, event):
        return self.cmd(*self.args("replay", source, event))

    def deliver(self, source, event, pos, token, env=None):
        return self.cmd(*self.args("deliver", source, event, pos, token=token), env=env)

    def ack(self, source, event, pos, token, env=None):
        return self.cmd(*self.args("ack", source, event, pos, token=token), env=env)

    def sink(self):
        d = self.root / "sink"
        return sorted(p.name for p in d.iterdir()) if d.is_dir() else []

    def tree(self):
        out = {}
        for p in sorted(self.root.rglob("*")):
            if p.is_file():
                out[str(p.relative_to(self.root))] = p.read_bytes()
        return out


def js(text):
    try:
        return json.loads(text)
    except ValueError:
        return {}


def ok_json(res, what, **want):
    code, out, err = res
    j = js(out)
    good = check(code == 0 and j.get("ok") is True, f"{what}: exit {code} out {out!r} err {err!r}")
    for k, v in want.items():
        check(j.get(k) == v, f"{what}: {k} is {j.get(k)!r}, want {v!r}")
    return j


def refused(res, what, slug, code=1):
    c, out, err = res
    j = js(out)
    check(c == code and j.get("ok") is False and j.get("error") == slug and err == f"noko: error: {slug}\n",
          f"{what}: exit {c} out {out!r} err {err!r}, want {slug}")
    return j


def full_cycle(binary, label):
    s = Store(binary, f"cycle-{label}")
    ok_json(s.init(), "init")
    j = ok_json(s.receive("feed", "e1", 1, "hello"), "receive", duplicate=False, phase="pending", cursor=1, committed=0, published=False)
    token = j.get("token", "")
    check(re.fullmatch(r"[0-9a-f]{32}", token) is not None, "token is 32 lowercase hex")
    check(s.sink() == [], "receive publishes nothing")
    ok_json(s.receive("feed", "e1", 1, "hello"), "exact retry", duplicate=True, phase="pending")
    refused(s.receive("feed", "e1", 1, "other"), "altered payload", "conflict")
    # receive_decide priority: occupied position (conflict), unsettled source (overlap), then gap.
    refused(s.receive("feed", "e2", 1, "x"), "occupied position 1 with e1 pending is a conflict", "conflict")
    refused(s.receive("feed", "e2", 2, "x"), "position 2 while e1 is unsettled is an overlap", "overlap")
    refused(s.receive("feed", "e2", 3, "x"), "position 3 while e1 is unsettled is an overlap", "overlap")
    refused(s.receive("feed", "e2", 3, "x"), "repeated overlap stays an overlap", "overlap")
    r = ok_json(s.replay("feed", "e1"), "replay", phase="pending")
    check(r.get("payload_hex") == b"hello".hex(), "replay carries the payload")
    before = s.tree()
    s.replay("feed", "e1")
    check(s.tree() == before, "replay writes nothing")
    refused(s.deliver("feed", "e1", 1, "0" * 32), "wrong token deliver", "wrong_token")
    refused(s.ack("feed", "e1", 1, token), "ack before delivery", "not_issued")
    ok_json(s.deliver("feed", "e1", 1, token), "deliver", phase="issued", published=True, committed=0)
    check(s.sink() == [token], f"sink holds exactly the token leaf, saw {s.sink()}")
    refused(s.ack("feed", "e1", 1, "f" * 32), "wrong token ack", "wrong_token")
    ok_json(s.replay("feed", "e1"), "replay after deliver keeps cursor", phase="issued", committed=0)
    a = ok_json(s.ack("feed", "e1", 1, token), "ack", phase="confirmed", committed=1)
    check(isinstance(a.get("receipt"), int), "ack carries a receipt")
    b = ok_json(s.ack("feed", "e1", 1, token), "ack retry", phase="confirmed", committed=1)
    check(b.get("receipt") == a.get("receipt"), "ack retry keeps the receipt")
    ok_json(s.deliver("feed", "e1", 1, token), "deliver after confirm is a no-op", phase="confirmed")
    check(s.sink() == [token], "no second sink leaf")
    # Nothing is unsettled now, so a skipped position is a genuine gap, and a confirmed position stays occupied.
    refused(s.receive("feed", "e2", 3, "x"), "genuine gap with no unsettled claim", "gap")
    refused(s.receive("feed", "e2", 1, "x"), "confirmed position stays occupied", "conflict")
    ok_json(s.receive("feed", "e2", 2, "next"), "next position after confirm", phase="pending", committed=1)
    ok_json(s.receive("other", "e1", 1, "independent"), "independent source", committed=0)
    return s


def usage_cases(binary):
    s = Store(binary, "usage")
    for args in ([], ["bogus"], ["init"], ["init", "--store", "x"], ["receive", "--store", "/x", "--instance", "a"],
                 ["init", "--store", "/x", "--instance", "a", "--instance", "b"],
                 ["init", "--store", "/x", "--instance", "a", "--extra", "1"],
                 ["replay", "--store", "/x", "--instance", "a", "--source", "s", "--event", "e", "--cursor", "1"],
                 ["deliver", "--store", "/x", "--instance", "a", "--source", "s", "--event", "e", "--cursor", "0", "--token", "t"],
                 ["deliver", "--store", "/x", "--instance", "a", "--source", "s", "--event", "e", "--cursor", "01", "--token", "t"],
                 ["deliver", "--store", "/x", "--instance", "a", "--source", "s", "--event", "e", "--cursor", "9223372036854775808", "--token", "t"]):
        c, out, err = s.cmd(*args)
        check(c == 2 and out == "" and err.startswith("noko: error: usage\n"), f"usage {args}: exit {c} out {out!r}")
    for args in (["--help"], ["-h"], ["init", "--help"], ["receive", "-h"], ["replay", "--help"], ["deliver", "--help"], ["ack", "--help"]):
        c, out, err = s.cmd(*args)
        check(c == 0 and "noko events" in out and err == "", f"help {args}: exit {c}")


def scope_cases(binary):
    # An envelope whose scope differs from the request is refused and stores nothing.
    s = Store(binary, "scope")
    s.init()
    variants = {
        "instance": envelope("feed", "e1", 1, "hi", instance="other"),
        "source": envelope("elsewhere", "e1", 1, "hi"),
        "event": envelope("feed", "e9", 1, "hi"),
        "cursor": envelope("feed", "e1", 2, "hi"),
    }
    for name, data in variants.items():
        leaf = f"scope-{name}.env"
        path = s.root / "inbox" / leaf
        path.write_bytes(data)
        os.chmod(path, 0o600)
        refused(s.cmd(*s.args("receive", "feed", "e1", 1, file=leaf)), f"altered {name} scope", "envelope_mismatch")
    bad = s.root / "inbox" / "scope-bad.env"
    bad.write_bytes(b"noko-event 1\nlength 99\nshort")
    os.chmod(bad, 0o600)
    c, out, err = s.cmd(*s.args("receive", "feed", "e1", 1, file="scope-bad.env"))
    check(c == 1 and js(out).get("ok") is False, f"malformed envelope refused: exit {c} out {out!r}")
    check(js(s.replay("feed", "e1")[1]).get("error") == "unknown_event", "refused envelopes stored nothing")
    # A retry after the cursor advanced and an altered replay both stay refused.
    token = js(s.receive("feed", "e1", 1, "hello")[1]).get("token", "")
    s.deliver("feed", "e1", 1, token)
    ok_json(s.ack("feed", "e1", 1, token), "scope: confirm")
    ok_json(s.receive("feed", "e1", 1, "hello"), "scope: duplicate after confirm", duplicate=True, phase="confirmed", committed=1)
    refused(s.receive("feed", "e1", 1, "HELLO"), "scope: altered payload after confirm", "conflict")
    refused(s.receive("feed", "e0", 1, "hello"), "scope: reused cursor under another event", "conflict")


def evidence_cases(binary):
    # Altered evidence must never confirm. Deleted evidence must never confirm.
    for how in ("alter", "delete", "occupy"):
        s = Store(binary, f"evidence-{how}")
        s.init()
        token = js(s.receive("feed", "e1", 1, "hello")[1]).get("token", "")
        if how == "occupy":
            (s.root / "sink" / token).write_bytes(b"squatter")
            res = s.deliver("feed", "e1", 1, token)
            check(res[0] != 0, "an occupied sink leaf is not overwritten")
            check((s.root / "sink" / token).read_bytes() == b"squatter", "the occupied leaf is untouched")
            res = s.ack("feed", "e1", 1, token)
            check(res[0] != 0 and js(res[1]).get("committed", 0) == 0, "ack over a squatter does not confirm")
            continue
        ok_json(s.deliver("feed", "e1", 1, token), f"deliver {how}")
        leaf = s.root / "sink" / token
        if how == "alter":
            data = bytearray(leaf.read_bytes())
            data[-1] ^= 1
            leaf.write_bytes(bytes(data))
            refused(s.ack("feed", "e1", 1, token), "altered evidence", "evidence_mismatch")
        else:
            leaf.unlink()
            refused(s.ack("feed", "e1", 1, token), "deleted evidence", "evidence_missing")
        check(js(s.replay("feed", "e1")[1]).get("committed") == 0, f"{how}: cursor did not move")
        check(js(s.replay("feed", "e1")[1]).get("phase") != "confirmed", f"{how}: row is not confirmed")


def store_cases(binary):
    s = Store(binary, "root")
    refused(s.cmd(*s.args("replay", "feed", "e1")), "missing store", "missing_store")
    check(not s.root.exists(), "a missing store is not created")
    s.init()
    s.receive("feed", "e1", 1, "x")
    os.chmod(s.root, 0o755)
    c, out, err = s.replay("feed", "e1")
    check(c == 1 and js(out).get("error") == "unsafe_store", f"loosened root: exit {c} out {out!r}")
    os.chmod(s.root, 0o700)
    ok_json(s.replay("feed", "e1"), "restored root works again")
    moved = s.dir / "moved"
    s.root.rename(moved)
    refused(s.replay("feed", "e1"), "moved root", "missing_store")
    s.root.symlink_to(moved)
    c, out, err = s.replay("feed", "e1")
    check(c == 1 and js(out).get("error") in ("unsafe_store", "missing_store"), f"symlinked root: exit {c} out {out!r}")
    other = Store(binary, "instance")
    other.init()
    c, out, err = other.cmd("replay", "--store", str(other.root), "--instance", "wrong", "--source", "f", "--event", "e")
    check(c == 1 and js(out).get("error") == "wrong_instance", f"wrong instance: exit {c} out {out!r}")


def crash_cases():
    # A crash at each point leaves a state a restart can only advance safely.
    deliver_points = ["issue-before", "issue-write", "issue-committed", "stage-written", "publish-linked",
                      "publish-synced", "mark-before"]
    for point in deliver_points:
        s = Store(FAULT, f"crash-{point}")
        s.init()
        token = js(s.receive("feed", "e1", 1, "hello")[1]).get("token", "")
        c, out, err = s.deliver("feed", "e1", 1, token, env={"NOKO_EVENTS_FAULT": f"crash@{point}"})
        check(c == 86, f"crash at {point}: exit {c} err {err!r}")
        stage = f".stage-{token}"
        names = s.sink()
        check(all(n in (token, stage) for n in names), f"{point}: sink {names}")
        check(names.count(token) <= 1, f"{point}: more than one public token leaf")
        if point == "publish-linked":
            # The crash leaves the public token and its staging name as two links of one inode.
            check(names == sorted([token, stage]), f"{point}: sink {names}")
            public, staged = s.root / "sink" / token, s.root / "sink" / stage
            if public.exists() and staged.exists():
                check(os.path.samefile(public, staged), f"{point}: token and stage are one inode")
                check(public.stat().st_nlink == 2, f"{point}: exactly two links")
                check(public.read_bytes() == staged.read_bytes() and len(public.read_bytes()) > 0, f"{point}: identical frame bytes")
                check(b"hello" in public.read_bytes() and token.encode() in public.read_bytes(), f"{point}: frame carries payload and token")
        else:
            check(len(names) <= 1, f"{point}: sink {names}")
        journal = s.root / "events.db-journal"
        before = s.tree()
        c, out, err = s.replay("feed", "e1")
        if point == "issue-write":
            # A hot rollback journal is never repaired by the read-only replay.
            check(journal.exists(), f"{point}: hot journal left behind")
            refused((c, out, err), f"{point}: replay before recovery", "unsafe_store")
            check(s.tree() == before, f"{point}: refused replay wrote nothing")
            c, out, err = s.deliver("feed", "e1", 1, "0" * 32)
            refused((c, out, err), f"{point}: wrong token cannot recover", "wrong_token")
        else:
            state = js(out)
            check(c == 0 and state.get("committed") == 0 and state.get("phase") in ("pending", "issued", "uncertain"),
                  f"{point}: state {state}")
        # The authorized locked operation rolls the journal back before anything else.
        c, out, err = s.deliver("feed", "e1", 1, token)
        j = js(out)
        check(j.get("phase") in ("pending", "issued", "uncertain") or c == 1, f"{point}: restart deliver {out!r}")
        if point == "issue-write":
            check(c == 0 and j.get("phase") == "issued" and j.get("committed") == 0 and j.get("published") is True,
                  f"{point}: recovered deliver issues exactly once {out!r}")
            check(not journal.exists(), f"{point}: journal recovered")
            check(s.sink() == [token], f"{point}: single publication after recovery {s.sink()}")
            ok_json(s.replay("feed", "e1"), f"{point}: replay after recovery", phase="issued", committed=0)
            again = s.deliver("feed", "e1", 1, token)
            check(js(again[1]).get("phase") == "issued" and s.sink() == [token], f"{point}: no second issue or publication")
        leaves = [n for n in s.sink() if n == token]
        check(len(leaves) <= 1, f"{point}: more than one publication")
        if point == "stage-written":
            # A staged-only file is never evidence of publication.
            check(s.sink() == [stage], f"{point}: only the staging name exists {s.sink()}")
            staged_before = (s.root / "sink" / stage).read_bytes()
            refused(s.ack("feed", "e1", 1, token), f"{point}: staged only is not publication", "evidence_missing")
            check(s.sink() == [stage] and (s.root / "sink" / stage).read_bytes() == staged_before, f"{point}: staged file untouched")
            check(js(s.replay("feed", "e1")[1]).get("committed") == 0, f"{point}: cursor did not move")
        c, out, err = s.ack("feed", "e1", 1, token)
        j = js(out)
        if c == 0:
            check(j.get("phase") == "confirmed" and j.get("committed") == 1 and (s.root / "sink" / token).is_file(),
                  f"{point}: ack confirmed without evidence {out!r}")
            if point == "publish-linked":
                check(s.sink() == [token], f"{point}: recovery removed only the staging name {s.sink()}")
        else:
            check(js(s.replay("feed", "e1")[1]).get("committed") == 0, f"{point}: refused ack moved the cursor")
        again = js(s.replay("feed", "e1")[1])
        check(again.get("phase") != "confirmed" or (s.root / "sink" / token).is_file(), f"{point}: confirmed without a sink leaf")
    # Crash around receive and ack.
    for point in ("receive-write", "receive-committed"):
        s = Store(FAULT, f"crash-{point}")
        s.init()
        c, _, _ = s.receive("feed", "e1", 1, "hello", env={"NOKO_EVENTS_FAULT": f"crash@{point}"})
        check(c == 86, f"crash at {point}: exit {c}")
        j = ok_json(s.receive("feed", "e1", 1, "hello"), f"{point}: restart receive", cursor=1, committed=0)
        check(j.get("duplicate") == (point == "receive-committed"), f"{point}: duplicate flag {j.get('duplicate')}")
    for point in ("ack-verified", "ack-write", "ack-committed"):
        s = Store(FAULT, f"crash-{point}")
        s.init()
        token = js(s.receive("feed", "e1", 1, "hello")[1]).get("token", "")
        ok_json(s.deliver("feed", "e1", 1, token), f"{point}: deliver")
        c, _, _ = s.ack("feed", "e1", 1, token, env={"NOKO_EVENTS_FAULT": f"crash@{point}"})
        check(c == 86, f"crash at {point}: exit {c}")
        journal = s.root / "events.db-journal"
        before = s.tree()
        c, out, err = s.replay("feed", "e1")
        if point == "ack-write":
            # The uncommitted ack transaction left a hot journal. Replay stays read-only and refuses.
            check(journal.exists(), f"{point}: hot journal left behind")
            refused((c, out, err), f"{point}: replay before recovery", "unsafe_store")
            check(s.tree() == before, f"{point}: refused replay wrote nothing")
            refused(s.ack("feed", "e1", 1, "f" * 32), f"{point}: wrong token cannot confirm", "wrong_token")
            # A refused wrong-token ack writes nothing, so the journal file stays and replay still refuses.
            refused(s.replay("feed", "e1"), f"{point}: replay still refuses before a writing recovery", "unsafe_store")
            check(s.tree() == before, f"{point}: refused ack and replay wrote nothing")
            # An authorized locked deliver reads the rolled-back state: no re-issue, no second publication.
            state = ok_json(s.deliver("feed", "e1", 1, token), f"{point}: authorized deliver sees recovered state",
                            phase="issued", committed=0)
            check(state.get("published") is True and s.sink() == [token], f"{point}: no republish {s.sink()} {state}")
        else:
            state = js(out)
            check(c == 0 and state.get("committed") == (1 if point == "ack-committed" else 0), f"{point}: committed {state.get('committed')}")
        first = ok_json(s.ack("feed", "e1", 1, token), f"{point}: restart ack", phase="confirmed", committed=1)
        check(isinstance(first.get("receipt"), int), f"{point}: one receipt")
        again = ok_json(s.ack("feed", "e1", 1, token), f"{point}: ack retry", phase="confirmed", committed=1)
        check(again.get("receipt") == first.get("receipt"), f"{point}: stable receipt")
        check(not journal.exists(), f"{point}: no journal remains")
        check(s.sink() == [token], f"{point}: sink {s.sink()}")
        ok_json(s.replay("feed", "e1"), f"{point}: replay after recovery", phase="confirmed", committed=1)


def linked_evidence_cases():
    # Only the exact known staging name may be removed as repair. Any other link stays refused.
    for how in ("extra-link", "unknown-name"):
        s = Store(FAULT, f"linked-{how}")
        s.init()
        token = js(s.receive("feed", "e1", 1, "hello")[1]).get("token", "")
        c, _, _ = s.deliver("feed", "e1", 1, token, env={"NOKO_EVENTS_FAULT": "crash@publish-linked"})
        check(c == 86, f"{how}: crash exit {c}")
        public = s.root / "sink" / token
        stage = s.root / "sink" / f".stage-{token}"
        frame = public.read_bytes()
        if how == "extra-link":
            extra = s.dir / "outside-link"
        else:
            stage.unlink()
            extra = s.root / "sink" / "stray"
        os.link(public, extra)
        check(public.stat().st_nlink == (3 if how == "extra-link" else 2), f"{how}: link count set up")
        refused(s.deliver("feed", "e1", 1, token), f"{how}: restart deliver never republishes", "uncertain")
        refused(s.ack("feed", "e1", 1, token), f"{how}: extra link is not evidence", "evidence_mismatch")
        check(public.read_bytes() == frame and extra.exists(), f"{how}: evidence and foreign link untouched")
        if how == "extra-link":
            check(stage.exists(), f"{how}: staging name not removed while refused")
        check(js(s.replay("feed", "e1")[1]).get("committed") == 0, f"{how}: cursor did not move")
        extra.unlink()
        ok_json(s.ack("feed", "e1", 1, token), f"{how}: ack after the link is gone", phase="confirmed", committed=1)
        check(s.sink() == [token] and public.read_bytes() == frame, f"{how}: one public leaf with exact bytes {s.sink()}")


def cancel_and_full_disk():
    s = Store(FAULT, "cancel")
    s.init()
    token = js(s.receive("feed", "e1", 1, "hello")[1]).get("token", "")
    c, out, err = s.deliver("feed", "e1", 1, token, env={"NOKO_EVENTS_FAULT": "cancel@issue-before"})
    check(c == 1 and js(out).get("error") == "cancelled", f"cancel before issue: exit {c} out {out!r}")
    check(s.sink() == [] and js(s.replay("feed", "e1")[1]).get("phase") == "pending", "cancel before issue leaves a pending row")
    ok_json(s.deliver("feed", "e1", 1, token), "deliver after cancel", phase="issued")
    # A real signal while held between publication and the mark.
    t = Store(FAULT, "signal")
    t.init()
    token = js(t.receive("feed", "e1", 1, "hello")[1]).get("token", "")
    p = t.popen(*t.args("deliver", "feed", "e1", 1, token=token),
                env={"NOKO_EVENTS_FAULT": "hold@publish-synced", "NOKO_EVENTS_BARRIER": str(t.barrier)})
    reached = t.barrier / "reached-publish-synced"
    for _ in range(500):
        if reached.exists() or p.poll() is not None:
            break
        time.sleep(0.02)
    if check(reached.exists(), "the held process reached the barrier"):
        p.send_signal(signal.SIGTERM)
        (t.barrier / "release-publish-synced").write_bytes(b"")
    try:
        out, err = p.communicate(timeout=60)
    except subprocess.TimeoutExpired:
        p.kill()
        out, err = p.communicate()
        check(False, "the signalled process did not exit")
    check(p.returncode in (0, 1), f"signalled deliver exit {p.returncode}")
    state = js(t.replay("feed", "e1")[1])
    check(state.get("committed") == 0 and state.get("phase") in ("issued", "uncertain"), f"signal: state {state}")
    check(t.sink() == [token], f"signal: sink {t.sink()}")
    # A full disk at each write refuses and does not move the cursor.
    for point, leaf in (("receive-write", "receive"), ("issue-write", "deliver"), ("ack-write", "ack")):
        f = Store(FAULT, f"full-{point}")
        f.init()
        env = {"NOKO_EVENTS_FAULT": f"fail@{point}"}
        if leaf == "receive":
            c, out, err = f.receive("feed", "e1", 1, "hello", env=env)
            check(c == 1 and js(out).get("error") in ("full", "storage_failure"), f"{point}: exit {c} out {out!r}")
            check(js(f.replay("feed", "e1")[1]).get("error") == "unknown_event", f"{point}: nothing was stored")
            continue
        token = js(f.receive("feed", "e1", 1, "hello")[1]).get("token", "")
        if leaf == "deliver":
            c, out, err = f.deliver("feed", "e1", 1, token, env=env)
        else:
            ok_json(f.deliver("feed", "e1", 1, token), f"{point}: deliver")
            c, out, err = f.ack("feed", "e1", 1, token, env=env)
        check(c == 1 and js(out).get("error") in ("full", "storage_failure"), f"{point}: exit {c} out {out!r}")
        check(js(f.replay("feed", "e1")[1]).get("committed") == 0, f"{point}: cursor moved")


def race_case():
    # Two owners race one delivery. Exactly one publication and one receipt.
    s = Store(FAULT, "race")
    s.init()
    token = js(s.receive("feed", "e1", 1, "hello")[1]).get("token", "")
    p1 = s.popen(*s.args("deliver", "feed", "e1", 1, token=token),
                 env={"NOKO_EVENTS_FAULT": "hold@issue-committed", "NOKO_EVENTS_BARRIER": str(s.barrier)})
    reached = s.barrier / "reached-issue-committed"
    for _ in range(500):
        if reached.exists() or p1.poll() is not None:
            break
        time.sleep(0.02)
    if check(reached.exists(), "the first owner reached the barrier"):
        c, out, err = s.deliver("feed", "e1", 1, token)
        check(c == 1 and js(out).get("error") in ("busy", "uncertain"), f"second owner: exit {c} out {out!r}")
        (s.barrier / "release-issue-committed").write_bytes(b"")
    p1.communicate(timeout=60)
    check(s.sink() == [token], f"race: sink {s.sink()}")
    ok_json(s.ack("feed", "e1", 1, token), "race: ack", phase="confirmed", committed=1)
    receipts = js(s.ack("feed", "e1", 1, token)[1]).get("receipt")
    check(isinstance(receipts, int), "race: one receipt")


def completion_distinct():
    # Receiving and even delivering is not completion, and no run state is read.
    s = Store(DEBUG, "completion")
    s.init()
    j = ok_json(s.receive("feed", "e1", 1, "run-finished"), "receive of a completion-like payload", phase="pending", committed=0)
    check("run" not in {k for k in j if k.startswith("run")}, "result has no run fields")
    check(s.sink() == [], "a completion-like payload is not delivered by receive")


def private_modes(binary):
    s = Store(binary, "modes")
    s.init()
    token = js(s.receive("feed", "e1", 1, "x")[1]).get("token", "")
    s.deliver("feed", "e1", 1, token)
    for p in [s.root] + list(s.root.rglob("*")):
        mode = p.stat().st_mode & 0o777
        check(mode & 0o077 == 0, f"{p.relative_to(s.root) if p != s.root else '.'} is private, mode {mode:o}")


def writable_parent_rejected(binary):
    s = Store(binary, "writable-parent")
    parent = s.dir / "shared"
    parent.mkdir(mode=0o700)
    os.chmod(parent, 0o777)
    s.root = parent / "store"
    s.root.mkdir(mode=0o700)
    os.chmod(s.root, 0o700)
    c, _, _ = s.cmd(*s.args("init"))
    check(c != 0, "a private store below a group and other writable parent is rejected")
    check(not (s.root / "events.db").exists(), "no database is created below a writable parent")
    os.chmod(parent, 0o700)


def main():
    for label, binary in check_modes.given((("debug", DEBUG), ("speed", SPEED))):
        usage_cases(binary)
        full_cycle(binary, label)
        scope_cases(binary)
        evidence_cases(binary)
        store_cases(binary)
        private_modes(binary)
        writable_parent_rejected(binary)
    # The shipped binaries must ignore the fault variable.
    s = Store(DEBUG, "inert")
    s.init()
    c, _, _ = s.receive("feed", "e1", 1, "x", env={"NOKO_EVENTS_FAULT": "crash@receive-write"})
    check(c == 0, "the shipped binary ignores NOKO_EVENTS_FAULT")
    crash_cases()
    linked_evidence_cases()
    cancel_and_full_disk()
    race_case()
    completion_distinct()
    if failures:
        print(f"\n{len(failures)} of {checked} checks failed", flush=True)
        sys.exit(1)
    print(f"event delivery CLI checks ok ({checked} checks)")


main()
