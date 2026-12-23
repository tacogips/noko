#!/usr/bin/env python3
"""Real subprocess cases for the RC4 claim store.

usage: process.py CLIENT FAULT_CLIENT NOKO

Two client processes share one private database. Fault builds stop at pipe
barriers before the lock, inside the transaction before commit and after commit
before the reply. No case sleeps to order events. Every identity and time is
synthetic. Fixtures live below TMPDIR and are removed at exit.
"""
import hashlib
import os
from pathlib import Path
import select
import shutil
import sqlite3
import subprocess
import sys
import tempfile

CLIENT, FAULT_CLIENT, NOKO = (str(Path(p).resolve()) for p in sys.argv[1:4])
BASE = Path(tempfile.mkdtemp(prefix="claim.", dir=os.environ["TMPDIR"])).resolve()
WAIT = 30
ENV = {k: v for k, v in os.environ.items() if k not in ("NOKO_CLAIM_FAULT", "NOKO_EVENTS_FAULT")}

# owner, execution, revision, generation, deadline, route
A = ("a", "exec-a", "r1", "1", "100", "local")
B = ("b", "exec-b", "r2", "2", "200", "local")


def check(cond, what):
    if not cond:
        raise AssertionError(what)


def private_dir(name):
    path = BASE / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def call(cmd):
    p = subprocess.run(cmd, env=ENV, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=WAIT)
    return p.returncode, p.stdout.strip(), p.stderr.strip()


class Held:
    """A fault client stopped at one barrier."""

    def __init__(self, cmd, point):
        env = dict(ENV, NOKO_CLAIM_FAULT=f"hold@{point}")
        self.p = subprocess.Popen(cmd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
        ready, _, _ = select.select([self.p.stdout], [], [], WAIT)
        line = self.p.stdout.readline() if ready else b""
        if line != f"reached {point}\n".encode():
            self.p.kill()
            out, err = self.p.communicate(timeout=WAIT)
            raise AssertionError(f"barrier {point} not reached: {line!r} {out!r} {err!r}")

    def release(self):
        try:
            out, err = self.p.communicate(b"x", timeout=WAIT)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.communicate(timeout=WAIT)
            raise
        check(not err, f"client stderr {err!r}")
        return self.p.returncode, out.decode().strip()


class Store:
    def __init__(self, name, init=True):
        self.root = private_dir(name)
        code, out, err = call([CLIENT, str(self.root), "local", "-", "store-init"])
        check(code == 0 and out.startswith("authority "), f"store-init {code} {out} {err}")
        self.authority = out.split()[1]
        if init:
            self.ok("init", "init", "routine", "a", "exec-a", "r1", "100", "local", "1")

    def cmd(self, op, *args, binary=CLIENT):
        return [binary, str(self.root), "local", self.authority, op, *args]

    def run(self, op, *args):
        code, out, err = call(self.cmd(op, *args))
        check(not err, f"{op} stderr {err}")
        return code, out

    def ok(self, op, *args, **expect):
        code, out = self.run(op, *args)
        check(code == 0, f"{op} {args}: {out}")
        return fields(out, expect, op)

    def refused(self, slug, op, *args):
        before = self.rows()
        code, out = self.run(op, *args)
        check(code == 1 and out == f"error {slug}", f"{op} {args}: wanted {slug}, got {code} {out}")
        check(self.rows() == before, f"{slug} mutated the store")

    def hold(self, point, op, *args):
        return Held(self.cmd(op, *args, binary=FAULT_CLIENT), point)

    def fault(self, action, op, *args):
        env = dict(ENV, NOKO_CLAIM_FAULT=action)
        p = subprocess.run(self.cmd(op, *args, binary=FAULT_CLIENT), env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=WAIT)
        return p.returncode, p.stdout.strip()

    # Independent reads of the persisted rows.
    def query(self, sql):
        db = sqlite3.connect(f"file:{self.root / 'claim.db'}?mode=ro", uri=True, timeout=5)
        try:
            return db.execute(sql).fetchall()
        finally:
            db.close()

    def rows(self):
        return [self.query(f"SELECT * FROM {t} ORDER BY 1, 2") for t in ("meta", "bindings", "candidates", "effects", "receipts")]

    def effects(self):
        return self.query("SELECT occurrence, owner, execution, revision, generation FROM effects ORDER BY occurrence")


def fields(line, expect, what):
    words = line.split()
    check(words and words[0] == "ok", f"{what}: {line}")
    got = dict(w.split("=", 1) for w in words[1:])
    for key, value in expect.items():
        check(got.get(key) == str(value), f"{what}: {key}={got.get(key)} wanted {value}: {line}")
    return got


def enqueue(req, binding=A, now="2", occ="occ-1"):
    return ("enqueue", req, "routine", occ, *binding, now)


def claim(req, candidate, binding=A, now="3", occ="occ-1", grant="1"):
    return ("claim", req, "routine", occ, str(candidate), *binding, grant, now)


def transfer(req, expected=A, successor=B, now="4", auth="1"):
    owner, execution, revision, _, deadline, route = successor
    return ("transfer", req, "routine", *expected, owner, execution, revision, deadline, route, auth, now)


def files(root):
    return {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(root.iterdir()) if p.is_file()}


def paused_claim_loses_to_successor():
    s = Store("superseded")
    q = s.ok(*enqueue("qa"), outcome="Queued")
    held = s.hold("before-lock", *claim("ca", q["candidate"]))
    s.ok(*transfer("t1"), outcome="Transferred")
    qb = s.ok(*enqueue("qb", B, "5"), outcome="Queued")
    s.ok(*claim("cb", qb["candidate"], B, "5"), outcome="Claimed")
    code, out = held.release()
    check(code == 0, out)
    fields(out, {"outcome": "Superseded", "reason": "Displaced", "winner": "b/exec-b/r2/2"}, "delayed A")
    check(s.effects() == [("occ-1", "b", "exec-b", "r2", 2)], s.effects())


def claim_commits_before_transfer():
    s = Store("reverse")
    q = s.ok(*enqueue("qa"))
    holder = s.hold("before-commit", *claim("ca", q["candidate"]))
    waiter = s.hold("before-lock", *transfer("t1"))
    # Observed contention while the claim transaction is open.
    code, out = waiter.release()
    check(code == 1 and out == "error busy", out)
    code, out = holder.release()
    check(code == 0, out)
    fields(out, {"outcome": "Claimed"}, "A claim")
    # The parent saw no active work. Only the exact predecessor transfers.
    s.ok(*transfer("t1"), outcome="Transferred")
    s.ok(*enqueue("qb", B, "5"), outcome="Skipped", reason="Already_Won", winner="a/exec-a/r1/1")
    s.ok(*claim("again", q["candidate"]), outcome="Superseded")
    check(s.effects() == [("occ-1", "a", "exec-a", "r1", 1)], s.effects())


def enqueue_races_transfer():
    first = Store("enqueue-first")
    held = first.hold("before-commit", *enqueue("qa"))
    code, out = first.run(*transfer("t1"))
    check(code == 1 and out == "error busy", out)
    code, out = held.release()
    check(code == 0, out)
    first.ok(*transfer("t1"), outcome="Transferred")
    check(first.query("SELECT state, closed_by, generation FROM candidates") == [(2, "t1", 1)], "candidate not retained as superseded")

    second = Store("transfer-first")
    late = second.hold("before-lock", *enqueue("qa"))
    mover = second.hold("after-commit", *transfer("t1"))
    code, out = mover.release()
    check(code == 0, out)
    code, out = late.release()
    check(code == 0, out)
    fields(out, {"outcome": "Superseded", "candidate": "0"}, "stale enqueue")
    check(second.query("SELECT count(*) FROM candidates") == [(0,)], "stale enqueue inserted a candidate")


def two_transfers_and_delayed_generation():
    s = Store("transfers")
    c = ("c", "exec-c", "r3", "2", "200", "local")
    s.ok(*transfer("t1"), outcome="Transferred")
    s.ok(*transfer("t2", A, c), outcome="Superseded")
    again = ("a", "exec-a2", "r1", "3", "300", "local")
    s.ok(*transfer("t3", B, again), outcome="Transferred")
    s.ok(*enqueue("old", A), outcome="Superseded")
    q = s.ok(*enqueue("new", again, occ="occ-2"), outcome="Queued")
    s.ok(*claim("new-claim", q["candidate"], again, occ="occ-2"), outcome="Claimed")
    check(s.query("SELECT count(*) FROM bindings") == [(3,)], "exactly two transfers advanced")
    check(s.effects() == [("occ-2", "a", "exec-a2", "r1", 3)], s.effects())


def crash_cuts_and_replay():
    for point, expected in (("before-commit", 0), ("after-commit", 1)):
        s = Store(f"crash-{point}")
        q = s.ok(*enqueue("qa"))
        op = claim("ca", q["candidate"])
        code, out = s.fault(f"crash@{point}", *op)
        check(code == 86 and out == "", f"crash {code} {out}")
        # Inspect by exact identity before any explicit next action.
        view = s.ok("inspect", "routine", "occ-1", "ca")
        check((view["record"] != "-") == bool(expected), view)
        check(len(s.effects()) == expected, s.effects())
        s.ok(*op, outcome="Claimed", replay=expected)
        s.ok(*op, outcome="Claimed", replay=1)
        check(len(s.effects()) == 1, "a second effect appeared")
        s.refused("request_conflict", *claim("ca", q["candidate"], now="4"))

    s = Store("lost-replies")
    q = s.ok(*enqueue("qa"))
    for op, outcome in ((transfer("t1"), "Transferred"), (claim("loser", q["candidate"]), "Superseded")):
        code, out = s.fault("crash@after-commit", *op)
        check(code == 86 and out == "", f"crash {code} {out}")
        before = s.rows()
        s.ok(*op, outcome=outcome, replay=1)
        check(s.rows() == before, "replay wrote")


def expiry_boundaries():
    for now, outcome, count in (("99", "Claimed", 1), ("100", "Skipped", 0), ("101", "Skipped", 0)):
        s = Store(f"expiry-{now}")
        q = s.ok(*enqueue("qa"))
        s.ok(*claim("ca", q["candidate"], now=now), outcome=outcome)
        s.ok(*claim("cb", q["candidate"], now="500"), outcome="Skipped", reason="Already_Won" if count else "Expired")
        check(len(s.effects()) == count, s.effects())


def refusals():
    s = Store("refusals")
    q = s.ok(*enqueue("qa"))
    forged = ("x", "exec-x", "rx", "2", "101", "remote")
    for i, value in enumerate(forged):
        binding = A[:i] + (value,) + A[i + 1:]
        s.refused("unknown_binding", *claim(f"f{i}", q["candidate"], binding))
    s.refused("unknown_candidate", *claim("f", 99))
    s.refused("unknown_candidate", *claim("f", q["candidate"], occ="occ-2"))
    s.refused("unknown_routine", "enqueue", "f", "other", "occ-1", *A, "2")
    s.refused("not_authorized", *claim("f", q["candidate"], grant="0"))
    s.refused("not_authorized", *transfer("f", auth="0"))
    s.refused("reused_identity", *transfer("f", successor=("b", "exec-a", "r2", "2", "200", "local")))
    s.refused("invalid_input", *transfer("f", now="200"))
    s.refused("invalid_input", *enqueue("f", now="-1"))
    s.refused("invalid_input", *enqueue("bad id"))
    s.refused("invalid_input", *enqueue("f", occ="o" * 65))
    s.refused("routine_exists", "init", "f", "routine", "z", "exec-z", "r1", "100", "local", "1")
    wrong = s.authority
    s.authority = ("0" if wrong[0] != "0" else "1") + wrong[1:]
    code, out = s.run(*enqueue("f"))
    check(code == 1 and out == "error wrong_authority", out)
    s.authority = wrong
    before = s.rows()
    code, out, _ = call([CLIENT, str(s.root), "other", s.authority, *enqueue("f")])
    check(code == 1 and out == "error wrong_instance", out)
    check(s.rows() == before, "a wrong instance mutated the store")

    remote = ("b", "exec-b", "r2", "2", "200", "remote")
    s.ok(*transfer("t1", successor=remote), outcome="Transferred")
    rq = s.ok(*enqueue("qr", remote, "5"), outcome="Queued")
    s.refused("remote_only", *claim("f", rq["candidate"], remote, "5"))
    s.refused("privilege_expansion", *transfer("f", remote, ("c", "exec-c", "r2", "3", "300", "local"), "5"))
    check(s.effects() == [], s.effects())


def injected_failures():
    s = Store("failures")
    q = s.ok(*enqueue("qa"))
    op = claim("ca", q["candidate"])
    for action, slug in (("fail@before-lock", "full"), ("fail@before-commit", "full"), ("cancel@before-commit", "cancelled")):
        before = s.rows()
        code, out = s.fault(action, *op)
        check(code == 1 and out == f"error {slug}", f"{action}: {code} {out}")
        check(s.rows() == before, f"{action} left partial state")
    code, out = s.fault("fail@after-commit", *op)
    check(code == 1 and out == "error uncertain", out)
    check(len(s.effects()) == 1, "the uncertain commit is durable")
    s.ok(*op, outcome="Claimed", replay=1)


def concurrent_transfers_advance_once():
    s = Store("transfer-race")
    c = ("c", "exec-c", "r3", "2", "200", "local")
    holder = s.hold("before-commit", *transfer("t1"))
    waiter = s.hold("before-lock", *transfer("t2", A, c))
    code, out = waiter.release()
    check(code == 1 and out == "error busy", out)
    code, out = holder.release()
    check(code == 0, out)
    fields(out, {"outcome": "Transferred"}, "winning transfer")
    s.ok(*transfer("t2", A, c), outcome="Superseded", reason="Displaced")
    check(s.query("SELECT generation, owner FROM bindings ORDER BY generation") == [(1, "a"), (2, "b")], "one transfer advances")


def hot_journal():
    # A journal that was synced before its writer died. A fixture connection
    # spills an open transaction and both files are copied while it is open.
    s = Store("hot")
    s.ok(*enqueue("qa"))
    before = s.rows()
    db, journal = s.root / "claim.db", s.root / "claim.db-journal"
    clean_db = db.read_bytes()
    conn = sqlite3.connect(db, isolation_level=None)
    try:
        conn.execute("PRAGMA cache_size=1")
        conn.execute("BEGIN IMMEDIATE")
        for i in range(200):
            conn.execute("INSERT INTO receipts VALUES(?, zeroblob(900), 2, 0, 'routine', 1, 0, 0)", (f"torn{i}",))
        torn_db, torn_journal = db.read_bytes(), journal.read_bytes()
        conn.execute("ROLLBACK")
    finally:
        conn.close()
    check(torn_db != clean_db, "the fixture transaction did not spill")
    db.write_bytes(torn_db)
    journal.write_bytes(torn_journal)
    os.chmod(journal, 0o600)

    # Inspection refuses and repairs nothing.
    torn = files(s.root)
    code, out = s.run("inspect", "routine", "occ-1")
    check(code == 1 and out.startswith("error "), f"inspection served a hot journal: {out}")
    check(files(s.root) == torn, "inspection changed a hot journal store")

    # An explicit writer rolls back the torn rows before it decides.
    s.ok(*enqueue("qa"), outcome="Queued", replay=1)
    check(s.rows() == before, "torn rows survived recovery")


def replaced_root():
    s = Store("replaced")
    q = s.ok(*enqueue("qa"))
    held = s.hold("before-commit", *claim("ca", q["candidate"]))
    moved = BASE / "replaced-moved"
    os.rename(s.root, moved)
    private_dir("replaced")
    code, out = held.release()
    check(code == 1 and out == "error unsafe_store", out)
    check(list(s.root.iterdir()) == [], "something was created in the replacement")
    os.rmdir(s.root)
    os.rename(moved, s.root)
    s.ok("inspect", "routine", "occ-1", winner="-", record="-")


def unsafe_startup():
    s = Store("unsafe")

    def probe(*slugs):
        listing = sorted(p.name for p in s.root.iterdir())
        code, out = s.run(*enqueue("qa"))
        check(code == 1 and out in [f"error {x}" for x in slugs], f"{slugs}: {out}")
        check(sorted(p.name for p in s.root.iterdir()) == listing, "startup created or removed files")

    db = s.root / "claim.db"
    good = db.read_bytes()
    extra = s.root / "extra"
    extra.write_bytes(b"x")
    probe("unsafe_store")
    extra.unlink()
    os.chmod(s.root, 0o755)
    probe("unsafe_store")
    os.chmod(s.root, 0o700)
    os.chmod(db, 0o000)
    probe("unsafe_store")
    os.chmod(db, 0o600)
    check(db.read_bytes() == good, "an unreadable database was rewritten")
    (s.root / "lock").rename(BASE / "lock-aside")
    probe("missing_store")
    (BASE / "lock-aside").rename(s.root / "lock")
    db.write_bytes(b"not a database" * 400)
    probe("corrupt", "storage_failure")
    check(db.read_bytes() == b"not a database" * 400, "unreadable data was rewritten")
    db.unlink()
    probe("missing_store")
    target = BASE / "linked.db"
    target.write_bytes(good)
    os.chmod(target, 0o600)
    db.symlink_to(target)
    probe("unsafe_store")
    db.unlink()
    db.write_bytes(good)
    os.chmod(db, 0o600)
    link = BASE / "root-link"
    link.symlink_to(s.root)
    code, out, _ = call([CLIENT, str(link), "local", s.authority, *enqueue("qa")])
    check(code == 1 and out == "error unsafe_store", out)

    # A lost effect row leaves a won candidate. The store refuses to serve it.
    broken = Store("inconsistent")
    q = broken.ok(*enqueue("qa"))
    broken.ok(*claim("ca", q["candidate"]))
    conn = sqlite3.connect(broken.root / "claim.db")
    with conn:
        conn.execute("DELETE FROM effects")
    conn.close()
    before = files(broken.root)
    code, out = broken.run(*claim("cb", q["candidate"]))
    check(code == 1 and out == "error corrupt", out)
    check(files(broken.root) == before, "a corrupt store was repaired")


def neighbours_stay_unchanged():
    events = private_dir("events")
    code, out, err = call([NOKO, "events", "init", "--store", str(events), "--instance", "local"])
    check(code == 0, f"events init {code} {out} {err}")
    before = files(events)
    code, out, _ = call([CLIENT, str(events), "local", "0" * 32, "inspect", "routine", "occ-1"])
    check(code == 1 and out == "error unsafe_store", out)
    code, out, _ = call([CLIENT, str(events), "local", "-", "store-init"])
    check(code == 1 and out == "error unsafe_store", out)
    check(files(events) == before, "the event ledger changed")

    s = Store("cross")
    before = files(s.root)
    code, out, _ = call([NOKO, "events", "replay", "--store", str(s.root), "--instance", "local", "--source", "s", "--event", "e"])
    check(code != 0, f"events opened a claim store: {out}")
    check(files(s.root) == before, "the claim store changed")

    # The CLI keeps its events help and gains no claim route.
    code, out, err = call([NOKO, "events", "--help"])
    check(code == 0, f"events help {code} {err}")
    code, out, err = call([NOKO, "claim"])
    check(code != 0, f"noko claim unexpectedly succeeded: {out}")


CASES = [
    paused_claim_loses_to_successor, claim_commits_before_transfer, enqueue_races_transfer,
    two_transfers_and_delayed_generation, concurrent_transfers_advance_once,
    crash_cuts_and_replay, hot_journal, expiry_boundaries, refusals,
    injected_failures, replaced_root, unsafe_startup, neighbours_stay_unchanged,
]

try:
    for case in CASES:
        case()
        print(f"ok   {case.__name__}", flush=True)
finally:
    shutil.rmtree(BASE, True)
print(f"claim process cases ok: {len(CASES)}")
