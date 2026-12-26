"""Real `noko memory` retention child processes against one composed binary.

usage: cli_check.py NOKO HARNESS SCRATCH

NOKO is a debug or -o:speed build. HARNESS is the pause and crash harness built
with -define:MEMORY_FAULTS=true. SCRATCH is an empty private directory. Every
store lives under SCRATCH. No network, no provider and no user data is used.
Python's sqlite3 module and hashlib only inspect or seed files independently of
the product code. Nothing waits on a clock, paused writers hand over by pipe.
"""
import hashlib
import os
from pathlib import Path
import resource
import signal
import sqlite3
import subprocess
import sys
import textwrap
import time

USAGE = b"noko: error: invalid memory arguments, see noko memory --help\n"
NOT_FOUND = b"noko: error: memory key or version not found\n"
CONFLICT = b"noko: error: memory write conflict\n"
INVALID = b"noko: error: memory input or store directory is invalid\n"
BUSY = b"noko: error: memory store is locked\n"
CORRUPT = b"noko: error: memory store data is invalid\n"
STALE = b"noko: error: memory query index is absent or stale, run noko memory rebuild\n"

NOKO = HARNESS = SCRATCH = ENV = None
COUNTER = 0


def check(ok, detail):
    if not ok:
        raise AssertionError(detail)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def store(name):
    path = SCRATCH / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return str(path)


def mem(*args, stdin=b"", timeout=60):
    result = subprocess.run([str(NOKO), "memory", *map(str, args)], input=stdin, capture_output=True,
                            timeout=timeout, env=ENV, cwd=SCRATCH)
    return result.returncode, result.stdout, result.stderr


def ok(args, stdin=b"", want=None):
    code, out, err = mem(*args, stdin=stdin)
    check(code == 0 and err == b"", f"{args} exit {code} stderr {err!r}")
    if want is not None:
        check(out == want, f"{args} wrote {out!r} not {want!r}")
    return out


def fails(args, code, err, stdin=b""):
    got, out, e = mem(*args, stdin=stdin)
    check(got == code and out == b"" and e == err, f"{args} gave {got} {out!r} {e!r}")


def harness(s, point, *args, stdin=b""):
    return subprocess.run([str(HARNESS), s, point, *map(str, args)], input=stdin, capture_output=True,
                          timeout=60, env=ENV, cwd=SCRATCH)


def base(s, scope="a"):
    return ["--store", s, "--scope", scope]


def key_args(s, scope="a", key="k"):
    return [*base(s, scope), "--key", key]


def put(s, verb, expected, delivery, value=b"", scope="a", key="k"):
    ok([verb, *key_args(s, scope, key), "--expected", str(expected), "--delivery", delivery], stdin=value)


def sql(s, query, args=()):
    con = sqlite3.connect(f"file:{s}/memory.sqlite?mode=ro", uri=True)
    try:
        return con.execute(query, args).fetchall()
    finally:
        con.close()


def write_sql(s, *statements):
    con = sqlite3.connect(f"{s}/memory.sqlite", isolation_level=None)
    try:
        for statement in statements:
            con.execute(statement)
    finally:
        con.close()


def disk(s):
    return Path(s, "memory.sqlite").read_bytes(), sorted(os.listdir(s))


# Independent encodings of the seal and the watermark.
def frame(b):
    return len(b).to_bytes(8, "big") + b


def u64(v):
    return v.to_bytes(8, "big")


def seal(scope, ident, members):
    h = hashlib.sha256()
    for part in (frame(b"noko.memory.snapshot.v1"), frame(scope.encode()), frame(ident.encode()), u64(len(members))):
        h.update(part)
    for key, version, live, digest in members:
        for part in (frame(key.encode()), u64(version), u64(1 if live else 0), frame(digest if live else bytes(32))):
            h.update(part)
    return h.hexdigest()


def mark(s):
    h = hashlib.sha256()
    h.update(frame(b"noko.memory.revisions.v1"))
    rows = sql(s, "select scope,key,version,parent,verb,delivery,state,digest from revisions order by scope,key,version")
    for scope, key, version, parent, verb, delivery, state, digest in rows:
        for part in (frame(scope.encode()), frame(key.encode()), u64(version), u64(parent), u64(verb),
                     frame(delivery.encode()), u64(state), frame(digest if digest is not None else bytes(32))):
            h.update(part)
    h.update(u64(len(rows)))
    return h.hexdigest()


def blobs(s):
    return [(bytes(d), n) for d, n in sql(s, "select digest,size from blobs order by digest")]


def plan(s, *extra):
    """Dry run. Returns candidate hex list and the summary fields."""
    out = ok(["gc", "--store", s, "--dry-run", "--limit", "100", *extra])
    lines = out.decode().split("\n")
    check(lines[-1] == "", "summary ends with a line feed")
    *cands, summary = lines[:-1]
    fields = summary.split("\t")
    check(len(fields) == 4, f"summary {summary!r}")
    check(len(fields[3]) == 64 and int(fields[1]) == len(cands), f"summary {summary!r}")
    return cands, fields


def apply(s, token, *extra, limit=100):
    return mem("gc", "--store", s, "--apply", token, "--limit", str(limit), *extra)


def snapshot_flow():
    s = store("snap")
    val = {"k1": b"one", "k2": b"two", "empty": b"", "bin": bytes(range(256))}
    for i, (k, v) in enumerate(val.items()):
        put(s, "put", 0, f"p{i}", v, key=k)
    check(sql(s, "pragma user_version") == [(1,)], "a plain put leaves the v1 store")
    check(not sql(s, "select name from sqlite_master where name='snapshots'"), "v1 has no snapshot table")
    members = lambda d: sorted((k, ver, v is not None, hashlib.sha256(v or b"").digest()) for k, (ver, v) in d.items())
    heads = {k: (1, v) for k, v in val.items()}
    want = f"4\t{seal('a', 's1', members(heads))}\n".encode()
    ok(["snapshot", *base(s), "--id", "s1"], want=want)
    check(sql(s, "pragma user_version") == [(2,)], "the first snapshot installs v2")
    check(sql(s, "select count(*), pinned from snapshots") == [(1, 0)], "one unpinned snapshot")
    ok(["snapshot", *base(s), "--id", "s1"], want=want)
    # Update one key, delete and recreate another, capture again under another ID.
    put(s, "update", 1, "u1", b"uno", key="k1")
    put(s, "delete", 1, "x1", key="k2")
    heads["k1"], heads["k2"] = (2, b"uno"), (2, None)
    ok(["snapshot", *base(s), "--id", "s2"], want=f"4\t{seal('a', 's2', members(heads))}\n".encode())
    put(s, "put", 2, "r1", b"dos", key="k2")
    ok(["get", *key_args(s, "a", "k2")], want=b"dos")
    # Old bytes survive from the first snapshot, the deleted key refuses.
    for k, v in val.items():
        ok(["snapshot-get", *base(s), "--id", "s1", "--key", k], want=v)
    ok(["snapshot-get", *base(s), "--id", "s2", "--key", "k1"], want=b"uno")
    fails(["snapshot-get", *base(s), "--id", "s2", "--key", "k2"], 1, NOT_FOUND)
    fails(["snapshot-get", *base(s), "--id", "s1", "--key", "absent"], 1, NOT_FOUND)
    fails(["snapshot-get", *base(s, "b"), "--id", "s1", "--key", "k1"], 1, NOT_FOUND)
    fails(["snapshot-get", *base(s), "--id", "nope", "--key", "k1"], 1, NOT_FOUND)
    # A changed recapture under a used ID refuses and changes nothing.
    before = disk(s)
    fails(["snapshot", *base(s), "--id", "s1"], 1, CONFLICT)
    check(disk(s) == before, "a refused capture changed the store")
    ok(["snapshot-get", *base(s), "--id", "s1", "--key", "k1"], want=b"one")
    # Pin survives a restart, unpin twice is idempotent, unknown IDs fail.
    ok(["pin", *base(s), "--id", "s1"], want=b"")
    ok(["pin", *base(s), "--id", "s1"], want=b"")
    check(sql(s, "select pinned from snapshots where id='s1'") == [(1,)], "pin is durable")
    ok(["snapshot-get", *base(s), "--id", "s1", "--key", "k1"], want=b"one")
    ok(["unpin", *base(s), "--id", "s1"], want=b"")
    ok(["unpin", *base(s), "--id", "s1"], want=b"")
    check(sql(s, "select pinned from snapshots where id='s1'") == [(0,)], "unpin cleared the flag")
    ok(["snapshot-get", *base(s), "--id", "s1", "--key", "k1"], want=b"one")
    fails(["pin", *base(s), "--id", "nope"], 1, NOT_FOUND)
    fails(["unpin", *base(s, "b"), "--id", "s1"], 1, NOT_FOUND)
    # Old deliveries replay and history and diff still answer.
    ok(["update", *key_args(s, "a", "k1"), "--expected", "1", "--delivery", "u1"], stdin=b"uno",
       want=f"2\t1\tlive\t{sha(b'uno')}\n".encode())
    ok(["history", *key_args(s, "a", "k1")], want=f"2\t1\tlive\t{sha(b'uno')}\n1\t0\tlive\t{sha(b'one')}\n".encode())
    ok(["diff", *key_args(s, "a", "k2"), "--from", "1", "--to", "2"],
       want=f"1\t0\tlive\t{sha(b'two')}\n2\t1\tdeleted\t-\nchanged\n".encode())
    # A corrupt manifest is refused and never replaced.
    write_sql(s, "update snapshots set count=count+1 where id='s2'")
    code, out, err = mem("snapshot-get", *base(s), "--id", "s2", "--key", "k1")
    check(code == 1 and out == b"" and err == CORRUPT, f"corrupt manifest {code} {err!r}")
    check(sql(s, "select count from snapshots where id='s2'") == [(5,)], "the corrupt manifest was replaced")
    # Empty scope capture and the reopened SQL state.
    ok(["snapshot", *base(s, "empty"), "--id", "e"], want=f"0\t{seal('empty', 'e', [])}\n".encode())
    check(sql(s, "select count(*) from snapshot_members") == [(8,)], "the member rows of two real snapshots")


def usage_cases():
    s = store("usage")
    put(s, "put", 0, "d1", b"v")
    before = disk(s)
    bad = [
        ["snapshot", "--store", s, "--scope", "a"], ["snapshot", "--store", s, "--scope", "a", "--id", "x y"],
        ["snapshot", "--store", s, "--scope", "a", "--id", "x", "--id", "y"], ["snapshot", "--store", s, "--scope", "a", "--id", "x", "--key", "k"],
        ["snapshot", "--store", s, "--scope", "a", "--id"], ["pin", "--store", s, "--id", "x"], ["unpin", "--scope", "a", "--id", "x"],
        ["stage", "--store", s, "--scope", "a"], ["release", "--store", s, "--scope", "a", "--id", "x", "extra"],
        ["rebuild"], ["rebuild", "--store", s, "--scope", "a"], ["rebuild", "--store", s, "--limit", "1"],
        ["query", "--store", s, "--scope", "a"], ["query", "--store", s, "--scope", "a", "--limit", "0"],
        ["query", "--store", s, "--scope", "a", "--limit", "101"], ["query", "--store", s, "--limit", "5"],
        ["query", "--store", s, "--scope", "a", "--limit", "5", "--after", "bad key"],
        ["gc", "--store", s, "--limit", "5"], ["gc", "--store", s, "--dry-run"], ["gc", "--store", s, "--dry-run", "--apply", "0" * 64, "--limit", "5"],
        ["gc", "--store", s, "--dry-run", "--dry-run", "--limit", "5"], ["gc", "--store", s, "--apply", "0" * 63, "--limit", "5"],
        ["gc", "--store", s, "--apply", "A" * 64, "--limit", "5"], ["gc", "--store", s, "--dry-run", "--limit", "5", "--after", "zz"],
        ["gc", "--store", s, "--dry-run", "--limit", "5", "--scope", "a"], ["gc", "--store", s, "--dry-run", "--limit", "0"],
        ["snapshot-get", "--store", s, "--scope", "a", "--id", "x"],
    ]
    missing = str(SCRATCH / "never-created")
    for args in bad:
        fails(args, 2, USAGE)
        fails([*args[:1], "--store", missing, *args[3:]] if "--store" in args else args, 2, USAGE)
    check(disk(s) == before and not os.path.exists(missing), "malformed flags touched a store")
    for verb in ("snapshot", "snapshot-get", "pin", "unpin", "stage", "release", "rebuild", "query", "gc"):
        for flag in ("--help", "-h"):
            code, out, err = mem(verb, flag)
            check(code == 0 and err == b"" and out.startswith(b"Usage: noko memory " + verb.encode()), f"{verb} {flag}")
        fails([verb, "--help", "x"], 2, USAGE)
    code, out, err = mem("--help")
    check(code == 0 and b"snapshot-get" in out and b"gc" in out and b"rebuild" in out, "root help lists the new verbs")
    root = subprocess.run([str(NOKO), "--help"], capture_output=True, env=ENV, timeout=30)
    check(root.returncode == 0 and b"noko.memory  " in root.stdout, "root discovery lists memory")
    # Stores that do not exist or are not v2 refuse without creating anything.
    for args in (["snapshot", "--store", missing, "--scope", "a", "--id", "x"], ["query", "--store", missing, "--scope", "a", "--limit", "5"],
                 ["rebuild", "--store", missing], ["gc", "--store", missing, "--dry-run", "--limit", "5"],
                 ["stage", "--store", missing, "--scope", "a", "--id", "x"], ["release", "--store", missing, "--scope", "a", "--id", "x"]):
        fails(args, 1, NOT_FOUND)
    check(not os.path.exists(missing), "a retention verb initialized a store")
    # A v1 store has no retention state. Reads refuse, nothing is installed.
    fails(["query", *base(s), "--limit", "5"], 1, STALE)
    fails(["gc", "--store", s, "--dry-run", "--limit", "5"], 1, NOT_FOUND)
    fails(["pin", *base(s), "--id", "x"], 1, NOT_FOUND)
    fails(["release", *base(s), "--id", "x"], 1, NOT_FOUND)
    check(disk(s) == before and sql(s, "pragma user_version") == [(1,)], "a refused verb changed the v1 store")


def index_cases():
    s = store("index")
    for i, k in enumerate(("k1", "k2", "k3")):
        put(s, "put", 0, f"p{i}", k.encode(), key=k)
    put(s, "put", 0, "pb", b"bee", scope="b", key="k1")
    fails(["query", *base(s), "--limit", "5"], 1, STALE)
    check(sql(s, "pragma user_version") == [(1,)], "a refused query installed v2")
    out = ok(["rebuild", "--store", s])
    check(out.decode() == mark(s) + "\n", "the watermark differs from the independent mark")
    rows = lambda *a: ok(["query", *a]).decode().splitlines()
    page = [f"k{i}\t1\t{sha(f'k{i}'.encode())}" for i in (1, 2, 3)]
    check(rows("--store", s, "--scope", "a", "--limit", "100") == page, "query rows")
    check(rows("--store", s, "--scope", "a", "--limit", "2") == page[:2], "first page")
    check(rows("--store", s, "--scope", "a", "--limit", "2", "--after", "k2") == page[2:], "after page")
    check(rows("--store", s, "--scope", "a", "--limit", "5", "--after", "k3") == [], "empty page")
    check(rows("--store", s, "--scope", "b", "--limit", "5") == [f"k1\t1\t{sha(b'bee')}"], "scope b")
    check(rows("--store", s, "--scope", "c", "--limit", "5") == [], "unknown scope")
    # Reads, replays, refused writes, snapshots and outputs keep the index valid.
    put(s, "put", 0, "p0", b"k1", key="k1")
    fails(["update", *key_args(s), "--expected", "9", "--delivery", "zz"], 1, CONFLICT, stdin=b"x")
    ok(["snapshot", *base(s), "--id", "i"])
    ok(["stage", *base(s), "--id", "o"], stdin=b"out")
    check(len(rows("--store", s, "--scope", "a", "--limit", "5")) == 3, "valid index after non-appends")
    # Every kind of fresh append makes the index stale until an explicit rebuild.
    steps = [
        (lambda: put(s, "update", 1, "m1", b"k1", key="k1")),  # equal bytes
        (lambda: put(s, "update", 1, "m2", b"changed", key="k2")),
        (lambda: put(s, "delete", 1, "m3", key="k3")),
        (lambda: put(s, "put", 2, "m4", b"again", key="k3")),
        (lambda: put(s, "put", 0, "m5", b"new", key="k9")),
    ]
    for step in steps:
        ok(["rebuild", "--store", s])
        check(len(rows("--store", s, "--scope", "a", "--limit", "100")) >= 1, "fresh before the append")
        step()
        fails(["query", *base(s), "--limit", "5"], 1, STALE)
        # The base read ignores the stale index.
        ok(["get", *key_args(s, "a", "k1")])
    ok(["rebuild", "--store", s])
    live = rows("--store", s, "--scope", "a", "--limit", "100")
    check([r.split("\t")[0] for r in live] == ["k1", "k2", "k3", "k9"], f"head projection {live}")
    # Tombstones are not listed.
    put(s, "delete", 1, "m6", key="k9")
    ok(["rebuild", "--store", s])
    check("k9" not in "".join(rows("--store", s, "--scope", "a", "--limit", "100")), "tombstone listed")
    # Damage is refused with byte-identical files and entries, rebuild repairs it.
    other = sql(s, "select hex(digest) from blobs where digest <> (select digest from projection where key='k2') order by digest limit 1")[0][0]
    damage = [
        "update retention set mark=zeroblob(32)", "update retention set count=count+1",
        "delete from projection where key='k2'", "insert into projection(scope,key,version,state,digest) values('a','zz',1,0,NULL)",
        f"update projection set digest=x'{other}' where key='k2'", "update projection set version=version+1 where key='k1'",
        "update retention set valid=0",
    ]
    for statement in damage:
        write_sql(s, statement)
        before = disk(s)
        fails(["query", *base(s), "--limit", "5"], 1, STALE)
        code, out, err = mem("gc", "--store", s, "--dry-run", "--limit", "5")
        check(code == 0 and err == b"", "dry run reads without the index")
        check(disk(s) == before, f"a refused query changed the store after {statement}")
        ok(["rebuild", "--store", s])
        check(len(rows("--store", s, "--scope", "a", "--limit", "100")) == 3, f"rebuild repaired {statement}")
    write_sql(s, "update retention set mark=zeroblob(32)")
    # An unrelated schema change is corrupt and no verb answers.
    write_sql(s, "create table extra(x)")
    fails(["query", *base(s), "--limit", "5"], 1, CORRUPT)
    fails(["rebuild", "--store", s], 1, CORRUPT)
    fails(["gc", "--store", s, "--dry-run", "--limit", "5"], 1, CORRUPT)
    write_sql(s, "drop table extra")
    ok(["rebuild", "--store", s])
    # A stopped rebuild shows only the previous state until a full rebuild commits.
    put(s, "update", 2, "m7", b"stopped", key="k1")
    proc = harness(s, "after_row", "rebuild")
    check(proc.returncode == 77, f"rebuild stopped before commit {proc.returncode}")
    ok(["get", *key_args(s, "a", "k1")], want=b"stopped")
    # Any owned journal left by the crash keeps a read-only query Busy and untouched.
    journal = os.path.join(s, "memory.sqlite-journal")
    check(os.path.exists(journal), "a stopped rebuild left no journal")
    with open(journal, "rb") as f:
        kept = f.read()
    before = disk(s)
    fails(["query", *base(s), "--limit", "5"], 1, BUSY)
    with open(journal, "rb") as f:
        check(f.read() == kept, "a refused query changed the journal")
    check(disk(s) == before, "a refused query changed the store")
    # A committing writable operation recovers the journal and leaves the projection stale.
    ok(["snapshot", *base(s), "--id", "after-stopped-rebuild"])
    check(not os.path.exists(journal), "the journal survived a committed write")
    fails(["query", *base(s), "--limit", "5"], 1, STALE)
    proc = harness(s, "after_commit", "rebuild")
    check(proc.returncode == 77, f"rebuild after commit {proc.returncode}")
    ok(["get", *key_args(s, "a", "k1")], want=b"stopped")
    check(len(rows("--store", s, "--scope", "a", "--limit", "5")) == 3, "the committed rebuild is fresh")
    # A stopped update before and after commit leaves exactly the old or the new state.
    for point in ("after_blob", "after_row"):
        proc = harness(s, point, "put", "a", "k1", "update", 3, "stop-" + point, "lost")
        check(proc.returncode == 77, f"stopped update {point} {proc.returncode}")
        # A hot journal means a read-only query refuses to recover, a base read recovers.
        # Any owned leftover journal is Busy and is preserved byte for byte.
        journal = os.path.join(s, "memory.sqlite-journal")
        if os.path.exists(journal):
            with open(journal, "rb") as f:
                kept = f.read()
            before = disk(s)
            fails(["query", *base(s), "--limit", "5"], 1, BUSY)
            with open(journal, "rb") as f:
                check(f.read() == kept, f"a refused query changed the journal at {point}")
            check(disk(s) == before, f"a refused query changed the store at {point}")
        elif point == "after_row":
            check(False, "a stopped row update left no journal")
        ok(["get", *key_args(s, "a", "k1")], want=b"stopped")
        # A committing snapshot leaves the projection unchanged, so it is still fresh.
        ok(["snapshot", *base(s), "--id", "after-" + point])
        check(not os.path.exists(journal), f"the journal survived a committed write at {point}")
        check(len(rows("--store", s, "--scope", "a", "--limit", "5")) == 3, "the old committed state is still fresh")
    proc = harness(s, "after_commit", "put", "a", "k1", "update", 3, "stop-commit", "landed")
    check(proc.returncode == 77, "update stopped after commit")
    ok(["get", *key_args(s, "a", "k1")], want=b"landed")
    fails(["query", *base(s), "--limit", "5"], 1, STALE)
    ok(["update", *key_args(s, "a", "k1"), "--expected", "3", "--delivery", "stop-commit"], stdin=b"landed",
       want=f"4\t3\tlive\t{sha(b'landed')}\n".encode())


def stage_and_collect_cases():
    s = store("gc")
    put(s, "put", 0, "p1", b"head", key="k1")
    put(s, "update", 1, "p2", b"newer", key="k1")
    put(s, "put", 0, "p3", b"gone", key="k2")
    put(s, "delete", 1, "p4", key="k2")
    put(s, "put", 0, "p5", b"head", scope="b", key="k1")
    unique = b"unique payload"
    ok(["stage", *base(s), "--id", "o1"], stdin=unique, want=(sha(unique) + "\n").encode())
    check(sql(s, "select count(*) from blob_times") == [(1,)], "one creation time recorded")
    # Active outputs survive a restart and are never candidates.
    cands, fields = plan(s)
    check(cands == [], "an active output is a candidate")
    digests = [d.hex() for d, _ in blobs(s)]
    check(fields[0] == digests[-1] and int(fields[2]) == sum(n for _, n in blobs(s)), f"summary {fields}")
    ok(["stage", *base(s), "--id", "o1"], stdin=unique, want=(sha(unique) + "\n").encode())
    fails(["stage", *base(s), "--id", "o1"], 1, CONFLICT, stdin=b"other")
    fails(["release", *base(s), "--id", "missing"], 1, NOT_FOUND)
    ok(["release", *base(s), "--id", "o1"], want=b"")
    ok(["release", *base(s), "--id", "o1"], want=b"")
    fails(["stage", *base(s), "--id", "o1"], 1, CONFLICT, stdin=unique)
    # A dry run lists exactly the released bytes and mutates nothing.
    before = disk(s)
    cands, fields = plan(s)
    check(cands == [sha(unique)], f"candidates {cands}")
    check(disk(s) == before, "a dry run changed the store")
    token = fields[3]
    # Historical, deleted and shared bytes are never candidates.
    for old in (b"head", b"newer", b"gone"):
        check(sha(old) not in cands, f"{old!r} is protected")
    # Wrong token and the wrong limit delete nothing.
    wrong = ("0" if token[0] != "0" else "1") + token[1:]
    code, out, err = apply(s, wrong)
    check(code == 1 and out == b"" and err == CONFLICT and len(blobs(s)) == 4, f"wrong token {code} {err!r}")
    code, out, err = apply(s, token, limit=2)
    check(code == 1 and err == CONFLICT and len(blobs(s)) == 4, "a plan binds its limit")
    # A concurrent writer claims the bytes before admission, the plan is refused.
    put(s, "put", 0, "p6", unique, scope="c", key="claim")
    code, out, err = apply(s, token)
    check(code == 1 and err == CONFLICT, f"stale plan {code} {err!r}")
    check((hashlib.sha256(unique).digest(), len(unique)) in blobs(s), "claimed bytes were collected")
    cands, fields = plan(s)
    check(cands == [], "claimed bytes are a root")
    # A fresh unique blob is collected only by explicit apply.
    ok(["stage", *base(s), "--id", "o2"], stdin=b"second payload")
    ok(["release", *base(s), "--id", "o2"], want=b"")
    cands, fields = plan(s)
    check(cands == [sha(b"second payload")], "released bytes are candidates")
    token = fields[3]
    # Pin and manifest changes between plan and apply invalidate the plan.
    ok(["snapshot", *base(s), "--id", "s"])
    code, out, err = apply(s, token)
    check(code == 1 and err == CONFLICT, "a snapshot after the plan")
    cands, fields = plan(s)
    token = fields[3]
    ok(["pin", *base(s), "--id", "s"])
    code, out, err = apply(s, token)
    check(code == 1 and err == CONFLICT, "a pin after the plan")
    cands, fields = plan(s)
    token = fields[3]
    write_sql(s, "update blob_times set created=created+1")
    code, out, err = apply(s, token)
    check(code == 1 and err == CONFLICT, "a timestamp change after the plan")
    # A missing or future creation time keeps the bytes.
    write_sql(s, "update blob_times set created=4102444800")
    check(plan(s)[0] == [], "a future time was collected")
    write_sql(s, "delete from blob_times")
    check(plan(s)[0] == [], "an unknown time was collected")
    second = sha(b"second payload")
    write_sql(s, f"insert into blob_times(digest, created) values(x'{second}', 1)")
    cands, fields = plan(s)
    check(cands == [second], "a past time restores the candidate")
    # Apply deletes exactly the admitted bytes and prints the same summary.
    code, out, err = apply(s, fields[3])
    want = (second + "\n" + "\t".join(fields) + "\n").encode()
    check(code == 0 and err == b"" and out == want, f"apply {code} {out!r} {err!r}")
    check(sql(s, f"select count(*) from blobs where digest=x'{second}'") == [(0,)] and sql(s, "select count(*) from blob_times where created=1") == [(0,)],
          "the collected blob row or its time remains")
    check(sql(s, "select count(*) from revisions") == [(6,)], "a revision was lost")
    ok(["get", *key_args(s, "a", "k1")], want=b"newer")
    ok(["get", *key_args(s, "a", "k1"), "--version", "1"], want=b"head")
    ok(["get", *key_args(s, "a", "k2"), "--version", "1"], want=b"gone")
    code, out, err = apply(s, fields[3])
    check(code == 1 and err == CONFLICT, "a token is not reusable")
    # Paging advances across fully protected pages and reports the last digest.
    seen, after, args = [], None, []
    for _ in range(10):
        out = ok(["gc", "--store", s, "--dry-run", "--limit", "1", *args]).decode().splitlines()
        last, count, checked, _ = out[-1].split("\t")
        if last == "-":
            break
        seen.append(last)
        args = ["--after", last]
    check(seen == [d.hex() for d, _ in blobs(s)], f"pages {seen}")
    out = ok(["gc", "--store", s, "--dry-run", "--limit", "5", "--after", "f" * 64]).decode().splitlines()
    check(out[-1].split("\t")[0:3] == ["-", "0", "0"], f"empty tail page {out}")
    # Shared bytes across scopes survive the release in one scope.
    ok(["stage", *base(s, "a"), "--id", "sh"], stdin=b"shared bytes")
    ok(["stage", *base(s, "b"), "--id", "sh"], stdin=b"shared bytes")
    ok(["release", *base(s, "a"), "--id", "sh"])
    check(plan(s)[0] == [], "shared bytes collected while another scope holds them")
    ok(["release", *base(s, "b"), "--id", "sh"])
    check(plan(s)[0] == [sha(b"shared bytes")], "released shared bytes are candidates after both releases")
    # A symlinked sidecar and a regular journal refuse the dry run.
    journal = Path(s, "memory.sqlite-journal")
    os.symlink("memory.sqlite", journal)
    fails(["gc", "--store", s, "--dry-run", "--limit", "5"], 1, INVALID)
    journal.unlink()
    journal.write_bytes(b"hot journal bytes")
    os.chmod(journal, 0o600)
    before = disk(s)
    fails(["gc", "--store", s, "--dry-run", "--limit", "5"], 1, BUSY)
    check(disk(s) == before and journal.exists(), "a refused dry run touched the store")
    journal.unlink()
    # Write failures keep the previous state.
    def limit():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        size = os.stat(s + "/memory.sqlite").st_size + 4096
        resource.setrlimit(resource.RLIMIT_FSIZE, (size, size))
    count = len(blobs(s))
    proc = subprocess.run([str(NOKO), "memory", "stage", *base(s), "--id", "big"], input=os.urandom(60000), capture_output=True,
                          env=ENV, timeout=60, preexec_fn=limit)
    check(proc.returncode == 1 and proc.stderr.startswith(b"noko: error: memory "), f"size limit {proc.returncode} {proc.stderr!r}")
    check(len(blobs(s)) == count and not sql(s, "select 1 from outputs where id='big'"), "a failed stage left state")


def race_cases():
    s = store("race")
    put(s, "put", 0, "p1", b"base")
    ok(["stage", *base(s), "--id", "o1"], stdin=b"claimed")
    ok(["release", *base(s), "--id", "o1"])
    cands, fields = plan(s)
    check(cands == [sha(b"claimed")], "setup candidate")
    token = fields[3]
    # A paused blob insertion holds the lock, every other verb fails busy and nothing changes.
    holder = subprocess.Popen([str(HARNESS), s, "hold:after_blob", "stage", "b", "late", "fresh bytes"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=SCRATCH)
    try:
        check(holder.stdout.readline() == b"held\n", "the writer did not pause")
        fails(["gc", "--store", s, "--dry-run", "--limit", "5"], 1, BUSY)
        code, out, err = apply(s, token)
        check(code == 1 and err == BUSY and out == b"", f"apply under a paused writer {code} {err!r}")
        fails(["stage", *base(s, "c"), "--id", "x"], 1, BUSY, stdin=b"claimed")
        fails(["query", *base(s), "--limit", "5"], 1, BUSY)
    finally:
        holder.stdin.close()
        out, err = holder.communicate(timeout=60)
    check(holder.returncode == 0 and out.strip().endswith(b"ok"), f"holder {holder.returncode} {err!r}")
    # The writer committed first, so the old plan is refused and the bytes stay.
    code, out, err = apply(s, token)
    check(code == 1 and err == CONFLICT, "plan after the writer committed")
    check((hashlib.sha256(b"claimed").digest(), 7) in blobs(s) and sql(s, "select active from outputs where scope='b'") == [(1,)], "claimed bytes lost")
    # Collection holds the lock, a writer claiming the same bytes fails busy and retries.
    ok(["release", *base(s, "b"), "--id", "late"])
    cands, fields = plan(s)
    check(sorted(cands) == sorted([sha(b"claimed"), sha(b"fresh bytes")]), "second setup candidates")
    gc = subprocess.Popen([str(HARNESS), s, "hold:after_delete", "gc-apply", fields[3], "100"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=SCRATCH)
    try:
        check(gc.stdout.readline() == b"held\n", "collection did not pause after the first delete")
        fails(["stage", *base(s, "d"), "--id", "x"], 1, BUSY, stdin=b"claimed")
        fails(["snapshot", *base(s), "--id", "s"], 1, BUSY)
    finally:
        gc.stdin.close()
        out, err = gc.communicate(timeout=60)
    check(gc.returncode == 0 and out.strip().endswith(b"ok"), f"collector {gc.returncode} {err!r}")
    check((hashlib.sha256(b"claimed").digest(), 7) not in blobs(s) and len(blobs(s)) == 1, "an admitted blob survived")
    ok(["stage", *base(s, "d"), "--id", "x"], stdin=b"claimed", want=(sha(b"claimed") + "\n").encode())
    check((hashlib.sha256(b"claimed").digest(), 7) in blobs(s), "the writer did not republish the bytes")
    ok(["get", *key_args(s)], want=b"base")


def crash_cases():
    s = store("crash")
    put(s, "put", 0, "p1", b"base")
    ok(["snapshot", *base(s), "--id", "s"])
    # Stopped stage before and after commit.
    proc = harness(s, "after_blob", "stage", "a", "o1", "lostbytes")
    check(proc.returncode == 77, "stage stopped before commit")
    ok(["get", *key_args(s)], want=b"base")
    check(sql(s, "select count(*) from outputs") == [(0,)] and (hashlib.sha256(b"lostbytes").digest(), 9) not in blobs(s),
          "a stopped stage leaked bytes or a root")
    proc = harness(s, "after_commit", "stage", "a", "o1", "keptbytes")
    check(proc.returncode == 77, "stage stopped after commit")
    ok(["stage", *base(s), "--id", "o1"], stdin=b"keptbytes", want=(sha(b"keptbytes") + "\n").encode())
    check(sql(s, "select active from outputs where id='o1'") == [(1,)] and cands_of(s) == [], "committed output is protected")
    # Stopped collection after the first deletion rolls the whole batch back.
    ok(["release", *base(s), "--id", "o1"])
    ok(["stage", *base(s), "--id", "o2"], stdin=b"other bytes")
    ok(["release", *base(s), "--id", "o2"])
    cands, fields = plan(s)
    check(sorted(cands) == sorted([sha(b"keptbytes"), sha(b"other bytes")]), "two candidates")
    proc = harness(s, "after_delete", "gc-apply", fields[3], "100")
    check(proc.returncode == 77, f"collection stopped {proc.returncode}")
    ok(["get", *key_args(s)], want=b"base")
    check(len(blobs(s)) == 3, "a stopped collection kept a partial deletion")
    # Any owned journal left by the crash keeps a read-only dry run Busy and untouched.
    journal = os.path.join(s, "memory.sqlite-journal")
    check(os.path.exists(journal), "a stopped collection left no journal")
    with open(journal, "rb") as f:
        kept = f.read()
    before = disk(s)
    fails(["gc", "--store", s, "--dry-run", "--limit", "100"], 1, BUSY)
    with open(journal, "rb") as f:
        check(f.read() == kept, "a refused dry run changed the journal")
    check(disk(s) == before, "a refused dry run changed the store")
    # A committing writable operation recovers the journal. It advances the generation,
    # so the old token is refused and the candidates are unchanged.
    ok(["snapshot", *base(s), "--id", "after-stopped-gc"])
    check(not os.path.exists(journal), "the journal survived a committed write")
    cands2, fields2 = plan(s)
    check(cands2 == cands and fields2[:3] == fields[:3] and fields2[3] != fields[3], "the recovered plan differs")
    check(len(blobs(s)) == 3, "the recovery changed the blobs")
    code, out, err = apply(s, fields[3])
    check(code == 1 and err == CONFLICT, f"a token from before the recovery {code} {err!r}")
    check(len(blobs(s)) == 3, "a refused token changed the blobs")
    fields = fields2
    proc = harness(s, "after_commit", "gc-apply", fields[3], "100")
    check(proc.returncode == 77, "collection stopped after commit")
    check(len(blobs(s)) == 1 and cands_of(s) == [], "the committed collection is not whole")
    code, out, err = apply(s, fields[3])
    check(code == 1 and err == CONFLICT, "a retried token after the commit")
    ok(["snapshot-get", *base(s), "--id", "s", "--key", "k"], want=b"base")
    # A stopped snapshot leaves no half manifest.
    put(s, "put", 0, "p2", b"two", key="k2")
    proc = harness(s, "after_row", "snapshot", "a", "s2")
    check(proc.returncode == 77, "snapshot stopped before commit")
    journal = Path(s, "memory.sqlite-journal")
    check(journal.is_file(), "a stopped snapshot left no journal")
    cold = journal.read_bytes()
    check(cold.startswith(bytes(12)), "the stopped snapshot did not leave a cold journal")
    before = disk(s)
    inspect_journal(s, "s2", "k2", journal, before, cold)
    ok(["get", *key_args(s)], want=b"base")
    inspect_journal(s, "s2", "k2", journal, before, cold)

    def no_stopped_snapshot_rows():
        for table in ("snapshots", "snapshot_members"):
            check(sql(s, f"select count(*) from {table} where id='s2'") == [(0,)],
                  f"a stopped snapshot left rows in {table}")

    no_stopped_snapshot_rows()
    ok(["snapshot", *base(s), "--id", "after-stopped-snapshot"])
    check(not journal.exists(), "the cold journal survived a committed write")
    fails(["snapshot-get", *base(s), "--id", "s2", "--key", "k2"], 1, NOT_FOUND)
    no_stopped_snapshot_rows()
    ok(["snapshot", *base(s), "--id", "s2"])
    ok(["snapshot-get", *base(s), "--id", "s2", "--key", "k2"], want=b"two")
    ok(["snapshot-get", *base(s), "--id", "s", "--key", "k"], want=b"base")
    hot_journal_case()


def inspect_journal(s, ident, key, journal, before, kept):
    fails(["snapshot-get", *base(s), "--id", ident, "--key", key], 1, BUSY)
    check(disk(s) == before and journal.read_bytes() == kept,
          "a refused snapshot-get changed the store or journal")


def hot_journal_case():
    source = store("hot-source")
    values = {"k": b"base", **{f"spill-{i}": bytes([i + 1]) * 65536 for i in range(12)}}
    for key, value in values.items():
        put(source, "put", 0, key, value, key=key)
    members = [(key, 1, True, hashlib.sha256(value).digest()) for key, value in sorted(values.items())]
    manifest = seal("a", "committed", members)
    ok(["snapshot", *base(source), "--id", "committed"], want=f"{len(members)}\t{manifest}\n".encode())
    queries = ("select * from blobs order by digest", "select * from snapshots order by scope,id",
               "select * from snapshot_members order by scope,id,key")
    committed = [sql(source, query) for query in queries]
    s = clone(source, "hot-copy")
    database = Path(s, "memory.sqlite")
    journal = Path(s, "memory.sqlite-journal")
    original = database.read_bytes()
    check(not journal.exists(), "hot fixture started with a journal")

    # SQLite spills uncommitted updates to existing pages, then the child dies
    # with the transaction open. No SQLite connection runs before product get.
    magic = bytes.fromhex("d9d505f920a163d7")
    stopped = subprocess.run([sys.executable, "-B", "-c", textwrap.dedent("""
        import os
        from pathlib import Path
        import sqlite3
        import sys

        database, journal, magic = sys.argv[1:]
        db = sqlite3.connect(database, isolation_level=None)
        if db.execute("PRAGMA journal_mode=DELETE").fetchone() != ("delete",):
            sys.exit("could not enable rollback journal")
        db.execute("PRAGMA synchronous=FULL")
        db.execute("PRAGMA cache_size=4")
        db.execute("PRAGMA cache_spill=ON")
        db.execute("BEGIN IMMEDIATE")
        db.execute("UPDATE blobs SET bytes=zeroblob(size)")
        with Path(journal).open("rb") as stream:
            if stream.read(8) != bytes.fromhex(magic):
                sys.exit("SQLite did not spill a hot journal")
        os._exit(77)
    """), str(database), str(journal), magic.hex()], env=ENV, cwd=SCRATCH,
        stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
    check(stopped.returncode == 77, f"hot journal writer exit {stopped.returncode}: {stopped.stderr!r}")
    hot = journal.read_bytes()
    before = disk(s)
    check(hot.startswith(magic) and before[0] != original,
          "the hot journal fixture did not spill uncommitted main pages")
    inspect_journal(s, "committed", "k", journal, before, hot)
    ok(["get", *key_args(s)], want=b"base")
    check(not journal.exists(), "the hot journal survived a recovering read")
    check([sql(s, query) for query in queries] == committed, "recovery changed committed rows or manifest")
    ok(["snapshot-get", *base(s), "--id", "committed", "--key", "k"], want=b"base")


def cands_of(s):
    return plan(s)[0]


def clone(s, name, *statements):
    """A private copy of one store, damaged by an independent writer."""
    other = store(name)
    target = Path(other, "memory.sqlite")
    target.write_bytes(Path(s, "memory.sqlite").read_bytes())
    os.chmod(target, 0o600)
    write_sql(other, *statements)
    return other


def refused(s, commands, err):
    before = disk(s)
    for args in commands(s):
        fails(args, 1, err)
        check(disk(s) == before, f"a refused {args} changed the store")


def cross_journey(name, scoped_first):
    """Both snapshot contracts share one store, installed in either order."""
    s = store(name)
    put(s, "put", 0, "p1", b"alpha")
    expires = int(time.time()) + 3600

    def retain(at):
        return ["snapshot", *base(at), "--id", "one"]

    def scoped(at):
        return ["snapshot", "capture", *base(at), "--id", "one", "--expected", "1", "--delivery", "c1",
                "--expires-at", str(expires)]

    def inspect(at):
        return ["snapshot", "inspect", *base(at), "--id", "one"]

    def held(at):
        return ["snapshot-get", *base(at), "--id", "one", "--key", "k"]

    def restore(at, expected, delivery):
        return ["restore", *base(at), "--id", "one", "--expected", str(expected), "--delivery", delivery]

    def listing(at):
        return ["snapshot", "list", *base(at)]

    def dry(at):
        return ["gc", "--store", at, "--dry-run", "--limit", "100"]

    def query(at):
        return ["query", *base(at), "--limit", "5"]

    first, second = (scoped, retain) if scoped_first else (retain, scoped)
    first_out = ok(first(s))
    check(sql(s, "pragma user_version") == [(2,)], "one feature installs a version 2 form")
    # Verbs of the absent feature refuse and install nothing.
    before = disk(s)
    if scoped_first:
        fails(query(s), 1, STALE)
        for args in (held(s), dry(s), ["gc", "--store", s, "--apply", "0" * 64, "--limit", "5"],
                     ["pin", *base(s), "--id", "one"], ["unpin", *base(s), "--id", "one"],
                     ["release", *base(s), "--id", "o"]):
            fails(args, 1, NOT_FOUND)
    else:
        fails(inspect(s), 1, NOT_FOUND)
        fails(restore(s, 1, "r0"), 1, NOT_FOUND)
        ok(listing(s), want=b"epoch\t1\n")
    check(disk(s) == before, "a verb of the absent feature changed a version 2 store")
    # Keep a copy of the single feature form for its own schema negatives.
    single = clone(s, name + "-single")
    refused(clone(single, name + "-relabelled", "pragma user_version=3"),
            lambda at: (["get", *key_args(at)], listing(at), dry(at), first(at), second(at)), CORRUPT)

    second_out = ok(second(s))
    check(sql(s, "pragma user_version") == [(3,)], "the second feature installs the combined form")
    check(ok(first(s)) == first_out and ok(second(s)) == second_out, "exact retries after the upgrade")
    header = first_out if scoped_first else second_out
    # One table of the other feature, in its exact text, is a mixed catalog.
    table = "outputs" if scoped_first else "epochs"
    text = sql(s, "select sql from sqlite_master where type='table' and name=?", (table,))[0][0]
    refused(clone(single, name + "-mixed", text),
            lambda at: (["get", *key_args(at)], listing(at), dry(at), first(at), second(at)), CORRUPT)

    # Share bytes across scopes and outputs, move on, then plan.
    ok(["pin", *base(s), "--id", "one"], want=b"")
    put(s, "put", 0, "pb", b"alpha", scope="b")
    ok(["stage", *base(s), "--id", "shared"], stdin=b"alpha")
    ok(["stage", *base(s), "--id", "unique"], stdin=b"only staged")
    put(s, "update", 1, "u1", b"beta")
    put(s, "put", 0, "p2", b"added", key="new")
    ok(held(s), want=b"alpha")
    member = f"k\t1\tlive\t{sha(b'alpha')}\n".encode()
    ok(inspect(s), want=header + member)
    ok(listing(s), want=b"epoch\t3\n" + header)
    ok(["rebuild", "--store", s])
    cands, fields = plan(s)
    check(cands == [], f"candidates while every byte is rooted {cands}")

    restored = ok(restore(s, 3, "r1"), want=b"one\t3\t4\t2\n")
    ok(["get", *key_args(s)], want=b"alpha")
    ok(["get", *key_args(s), "--version", "2"], want=b"beta")
    fails(["get", *key_args(s, "a", "new")], 1, NOT_FOUND)
    fails(query(s), 1, STALE)
    code, out, err = apply(s, fields[3])
    check(code == 1 and out == b"" and err == CONFLICT, f"a plan from before the restore {code} {err!r}")
    ok(["rebuild", "--store", s])
    page = f"k\t3\t{sha(b'alpha')}\n".encode()
    ok(query(s), want=page)
    ok(restore(s, 3, "r1"), want=restored)
    # A childless restore advances the epoch and keeps the index.
    ok(restore(s, 4, "r2"), want=b"one\t4\t5\t0\n")
    ok(query(s), want=page)

    # An owned journal is Busy for every probe of either feature and stays untouched.
    journal = Path(s, "memory.sqlite-journal")
    journal.write_bytes(b"hot journal bytes")
    os.chmod(journal, 0o600)
    refused(s, lambda at: (inspect(at), listing(at), held(at), query(at), dry(at)), BUSY)
    journal.unlink()

    # Unpin and expiry free nothing. Only the released, dated orphan goes.
    ok(["unpin", *base(s), "--id", "one"], want=b"")
    write_sql(s, "update epochs set floor=9223372036854775807 where scope='a'")
    fails(inspect(s), 1, NOT_FOUND)
    ok(scoped(s), want=header)
    for output in ("shared", "unique"):
        ok(["release", *base(s), "--id", output], want=b"")
    cands, fields = plan(s)
    check(cands == [sha(b"only staged")], f"candidates {cands}")
    code, out, err = apply(s, fields[3])
    check(code == 0 and err == b"", f"apply {code} {err!r}")
    check(len(blobs(s)) == 3, "more than the orphan was collected")
    ok(held(s), want=b"alpha")
    ok(["get", *key_args(s), "--version", "1"], want=b"alpha")
    ok(["get", *key_args(s), "--version", "2"], want=b"beta")
    ok(["get", *key_args(s, "b")], want=b"alpha")

    # Damaged records block the listing or the plan without any effect.
    for i, statement in enumerate(("update restore_children set key='zz' where idx=0",
                                   "update meta set value=value+1")):
        refused(clone(s, f"{name}-record-{i}", statement), lambda at: (listing(at), dry(at)), CORRUPT)
    refused(clone(s, name + "-owner", "update outputs set scope='a b'"), lambda at: (dry(at),), CORRUPT)
    # A damaged combined catalog is refused by every contract before any effect.
    catalogs = (
        ("drop index scoped_members_digest",),
        ("drop index members_digest",
         "create index members_digest on snapshot_members(digest) where digest is not null"),
        ("pragma user_version=2",),
    )
    for i, statements in enumerate(catalogs):
        refused(clone(s, f"{name}-catalog-{i}", *statements),
                lambda at: (["get", *key_args(at)], held(at), retain(at), scoped(at), listing(at), inspect(at),
                            query(at), ["rebuild", "--store", at], dry(at)), CORRUPT)


def main():
    global NOKO, HARNESS, SCRATCH, ENV
    NOKO, HARNESS, SCRATCH = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve()
    check(oct(SCRATCH.stat().st_mode & 0o777) == "0o700", "scratch must be private")
    home, tmp = SCRATCH / "home", SCRATCH / "tmp"
    home.mkdir(mode=0o700)
    tmp.mkdir(mode=0o700)
    ENV = {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(tmp), "LC_ALL": "C"}
    snapshot_flow()
    usage_cases()
    index_cases()
    stage_and_collect_cases()
    race_cases()
    crash_cases()
    cross_journey("cross-scoped-first", True)
    cross_journey("cross-retention-first", False)
    print("memory retention CLI checks ok")


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, subprocess.TimeoutExpired) as error:
        print("FAIL", error, file=sys.stderr)
        sys.exit(1)
