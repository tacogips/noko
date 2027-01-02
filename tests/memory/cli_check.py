"""Real `noko memory` child processes against one composed noko binary.

usage: cli_check.py NOKO HARNESS SCRATCH

NOKO is a debug or -o:speed build. HARNESS is the crash harness built with
-define:MEMORY_FAULTS=true. SCRATCH is an empty private directory. Every
store, fixture and fake home lives under SCRATCH. No network, no provider and
no user data is used. Python's sqlite3 module only inspects or seeds files
independently of the product code.
"""
import hashlib
import os
from pathlib import Path
import resource
import signal
import sqlite3
import subprocess
import sys

USAGE = b"noko: error: invalid memory arguments, see noko memory --help\n"
NOT_FOUND = b"noko: error: memory key or version not found\n"
CONFLICT = b"noko: error: memory write conflict\n"
INVALID = b"noko: error: memory input or store directory is invalid\n"
BUSY = b"noko: error: memory store is locked\n"
CORRUPT = b"noko: error: memory store data is invalid\n"
WRITE = b"noko: error: writing the result failed\n"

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


def mem(*args, stdin=b"", binary=None, timeout=30):
    result = subprocess.run([binary or str(NOKO), "memory", *map(str, args)], input=stdin,
                            capture_output=True, timeout=timeout, env=ENV, cwd=SCRATCH)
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


def row(version, parent, value):
    digest = "-" if value is None else sha(value)
    state = "deleted" if value is None else "live"
    return f"{version}\t{parent}\t{state}\t{digest}\n".encode()


def base(s, scope="a", key="k"):
    return ["--store", s, "--scope", scope, "--key", key]


def put(s, verb, expected, delivery, value=b"", scope="a", key="k"):
    return [verb, *base(s, scope, key), "--expected", str(expected), "--delivery", delivery]


def db_rows(s):
    con = sqlite3.connect(f"file:{s}/memory.sqlite?mode=ro", uri=True)
    try:
        return con.execute("select scope,key,version,parent,verb,delivery,state from revisions order by scope,key,version").fetchall()
    finally:
        con.close()


def help_cases(s):
    code, out, err = mem("--help")
    check(code == 0 and err == b"" and out.startswith(b"Usage: noko memory"), "memory help")
    for flag in ("--help", "-h"):
        for verb in ("get", "put", "update", "delete", "history", "diff"):
            missing = str(SCRATCH / "no-such-store")
            code, out, err = mem(verb, flag)
            check(code == 0 and err == b"" and out.startswith(b"Usage: noko memory " + verb.encode()), f"{verb} {flag}")
            check(not os.path.exists(missing), "help touched a store")
    root = subprocess.run([str(NOKO), "--help"], capture_output=True, env=ENV, timeout=30)
    check(root.returncode == 0 and b"noko.memory  " in root.stdout and b"noko memory --help" in root.stdout, "root discovery lists memory")


def example_flow(s):
    ok(put(s, "put", 0, "d1"), b"alpha", row(1, 0, b"alpha"))
    check(oct(os.stat(s).st_mode & 0o7777) == "0o700" and oct(os.stat(s + "/memory.sqlite").st_mode & 0o7777) == "0o600", "private modes")
    check(not os.path.exists(s + "/memory.sqlite-journal"), "journal left after commit")
    ok(put(s, "update", 1, "d2"), b"beta", row(2, 1, b"beta"))
    ok(["get", *base(s)], want=b"beta")
    ok(["get", *base(s), "--version", 1], want=b"alpha")
    ok(put(s, "delete", 2, "d3"), want=row(3, 2, None))
    ok(["history", *base(s), "--before", 4, "--limit", 3], want=row(3, 2, None) + row(2, 1, b"beta") + row(1, 0, b"alpha"))
    ok(["diff", *base(s), "--from", 1, "--to", 3], want=row(1, 0, b"alpha") + row(3, 2, None) + b"changed\n")
    fails(["get", *base(s)], 1, NOT_FOUND)
    fails(["get", *base(s), "--version", 3], 1, NOT_FOUND)
    # Retry d2 after d3 replays the original row and appends nothing.
    ok(put(s, "update", 1, "d2"), b"beta", row(2, 1, b"beta"))
    check(len(db_rows(s)) == 3, "retry appended")
    # A stale put at zero conflicts against the tombstone, recreation continues.
    fails(put(s, "put", 0, "d4"), 1, CONFLICT, b"gamma")
    ok(put(s, "put", 3, "d5"), b"gamma", row(4, 3, b"gamma"))
    ok(["get", *base(s), "--version", 1], want=b"alpha")
    ok(["get", *base(s), "--version", 2], want=b"beta")
    ok(["get", *base(s)], want=b"gamma")
    ok(["diff", *base(s), "--from", 2, "--to", 4], want=row(2, 1, b"beta") + row(4, 3, b"gamma") + b"changed\n")
    check(len(db_rows(s)) == 4, "history rows")


def value_cases():
    s = store("values")
    ok(put(s, "put", 0, "e1"), b"", row(1, 0, b""))
    ok(["get", *base(s)], want=b"")
    nul = b"a\x00b\x00"
    ok(put(s, "update", 1, "e2"), nul, row(2, 1, nul))
    ok(["get", *base(s)], want=nul)
    # Same content appends a new version and compares as same.
    ok(put(s, "update", 2, "e3"), nul, row(3, 2, nul))
    ok(["diff", *base(s), "--from", 2, "--to", 3], want=row(2, 1, nul) + row(3, 2, nul) + b"same\n")
    ok(["diff", *base(s), "--from", 1, "--to", 3], want=row(1, 0, b"") + row(3, 2, nul) + b"changed\n")
    # Reordered JSON members are different bytes and stay byte exact.
    j1, j2 = b'{"a":1,"b":2}', b'{"b":2,"a":1}'
    ok(put(s, "update", 3, "e4"), j1, row(4, 3, j1))
    ok(put(s, "update", 4, "e5"), j2, row(5, 4, j2))
    ok(["get", *base(s)], want=j2)
    ok(["get", *base(s), "--version", 4], want=j1)
    ok(["diff", *base(s), "--from", 4, "--to", 5], want=row(4, 3, j1) + row(5, 4, j2) + b"changed\n")
    # Bounds.
    top = bytes(range(256)) * 256
    check(len(top) == 65536, "fixture size")
    ok(put(s, "update", 5, "e6"), top, row(6, 5, top))
    ok(["get", *base(s)], want=top)
    fails(put(s, "update", 6, "e7"), 1, INVALID, top + b"x")
    check(len(db_rows(s)) == 6, "oversized input appended")
    # Same value in a second scope and a second key shares one blob.
    ok(put(s, "put", 0, "e8", scope="b"), j1, row(1, 0, j1))
    ok(put(s, "put", 0, "e9", key="other"), j1, row(1, 0, j1))
    ok(["get", *base(s, "b")], want=j1)
    ok(["get", *base(s, "a", "other")], want=j1)
    fails(["history", *base(s, "c")], 1, NOT_FOUND)
    check(db_rows(s)[0][0] == "a", "rows")


def paging_cases():
    s = store("paging")
    ok(put(s, "put", 0, "p1"), b"v1", row(1, 0, b"v1"))
    for n in range(2, 6):
        ok(put(s, "update", n - 1, f"p{n}"), f"v{n}".encode(), row(n, n - 1, f"v{n}".encode()))
    rows = [row(n, n - 1, f"v{n}".encode()) for n in range(5, 0, -1)]
    ok(["history", *base(s)], want=b"".join(rows))
    ok(["history", *base(s), "--limit", 2], want=b"".join(rows[:2]))
    ok(["history", *base(s), "--before", 4, "--limit", 2], want=b"".join(rows[2:4]))
    ok(["history", *base(s), "--before", 2], want=rows[4])
    ok(["history", *base(s), "--before", 1], want=b"")
    fails(["history", *base(s), "--limit", 0], 2, USAGE)
    fails(["history", *base(s), "--limit", 101], 2, USAGE)
    ok(["history", *base(s), "--limit", 100], want=b"".join(rows))
    fails(["get", *base(s), "--version", 9], 1, NOT_FOUND)
    fails(["diff", *base(s), "--from", 1, "--to", 9], 1, NOT_FOUND)

    for missing in (2, 1):
        s = store(f"paging-missing-{missing}")
        ok(put(s, "put", 0, "a1"), b"a1", row(1, 0, b"a1"))
        ok(put(s, "update", 1, "a2"), b"a2", row(2, 1, b"a2"))
        ok(put(s, "update", 2, "a3"), b"a3", row(3, 2, b"a3"))
        ok(put(s, "put", 0, "b1", scope="b"), b"b1", row(1, 0, b"b1"))
        ok(put(s, "delete", 1, "b2", scope="b"), want=row(2, 1, None))
        ok(put(s, "put", 2, "b3", scope="b"), b"b3", row(3, 2, b"b3"))
        history = ["history", *base(s)]
        ok(history, want=row(3, 2, b"a3") + row(2, 1, b"a2") + row(1, 0, b"a1"))

        original = db_rows(s)
        con = sqlite3.connect(s + "/memory.sqlite")
        try:
            check(con.execute("PRAGMA user_version").fetchone() == (1,), "history fixture schema")
            deleted = con.execute("DELETE FROM revisions WHERE scope='a' AND key='k' AND version=?", (missing,))
            check(deleted.rowcount == 1, f"delete exactly one revision {missing}")
            con.commit()
            blobs = con.execute("SELECT bytes FROM blobs ORDER BY bytes").fetchall()
            check(blobs == [(b"a1",), (b"a2",), (b"a3",), (b"b1",), (b"b3",)], "history fixture blobs")
        finally:
            con.close()
        check(db_rows(s) == [r for r in original if r[:3] != ("a", "k", missing)], "history fixture revisions")

        if missing == 2:
            # A full page must detect both an omitted parent and an omitted first row.
            fails(history, 1, CORRUPT)
            fails([*history, "--limit", 2], 1, CORRUPT)
            fails([*history, "--before", 3], 1, CORRUPT)
            fails([*history, "--before", 3, "--limit", 1], 1, CORRUPT)
        else:
            # The query can end early after a valid prefix or before any row.
            fails([*history, "--before", 3, "--limit", 2], 1, CORRUPT)
            fails([*history, "--before", 2], 1, CORRUPT)

        ok([*history, "--limit", 1], want=row(3, 2, b"a3"))
        ok([*history, "--before", 1], want=b"")
        intact = ["history", *base(s, "b")]
        ok([*intact, "--before", 5], want=row(3, 2, b"b3") + row(2, 1, None) + row(1, 0, b"b1"))
        ok([*intact, "--before", 2, "--limit", 2], want=row(1, 0, b"b1"))


def usage_cases():
    s = str(SCRATCH / "never-created")
    good = base(s)
    bad = [
        [], ["bogus"], ["get"], ["get", *good, "extra"], ["get", *good, "--store", s], ["get", "--store", s, "--scope", "a"],
        ["get", *good, "--version", 0], ["get", *good, "--version", "01"], ["get", *good, "--version", "-1"],
        ["get", *good, "--version", "+1"], ["get", *good, "--version", "1x"], ["get", *good, "--version", "9223372036854775808"],
        ["get", "--store", s, "--scope", "a b", "--key", "k"], ["get", "--store", s, "--scope", "", "--key", "k"],
        ["get", "--store", s, "--scope", "a" * 129, "--key", "k"], ["get", "--store", s, "--scope", "é", "--key", "k"],
        ["get", *good, "--expected", 1], ["put", *good, "--expected", 0], ["put", *good, "--delivery", "d"],
        ["put", *good, "--expected", "00", "--delivery", "d"], ["put", *good, "--expected", 0, "--delivery", "d x"],
        ["delete", *good, "--expected", 0, "--delivery", "d", "--version", 1], ["history", *good, "--before", 0],
        ["history", *good, "--limit"], ["diff", *good, "--from", 1], ["diff", *good, "--from", 1, "--to", 0],
        ["update", *good, "--expected", 0, "--delivery", "d", "--"], ["--help", "x"], ["get", "--help", "x"],
    ]
    for args in bad:
        fails(args, 2, USAGE, stdin=b"x")
    check(not os.path.exists(s), "usage failure created a store")
    # Accepted extremes parse and then fail on the missing store only.
    top = "9223372036854775807"
    fails(["get", *good, "--version", top], 1, NOT_FOUND)
    fails(put(s, "update", top, "d"), 1, NOT_FOUND, b"x")
    # Other verbs never read stdin.
    t = store("stdin")
    ok(put(t, "put", 0, "d1"), b"x", row(1, 0, b"x"))
    for args in (["get", *base(t)], ["history", *base(t)], ["diff", *base(t), "--from", 1, "--to", 1], put(t, "delete", 1, "d2")):
        proc = subprocess.Popen([str(NOKO), "memory", *map(str, args)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=ENV, cwd=SCRATCH)
        # The pipe stays open and silent, so a read would block until the timeout.
        out = proc.stdout.read()
        err = proc.stderr.read()
        proc.wait(timeout=30)
        proc.stdin.close()
        check(proc.returncode == 0 and err == b"" and out != b"", f"{args[0]} waited on stdin")


def safety_cases():
    # Unsafe directory modes, links and a wrong schema fail without repair.
    s = store("modes")
    ok(put(s, "put", 0, "d1"), b"x", row(1, 0, b"x"))
    os.chmod(s, 0o755)
    fails(["get", *base(s)], 1, INVALID)
    fails(put(s, "update", 1, "d2"), 1, INVALID, b"y")
    os.chmod(s, 0o700)
    os.chmod(s + "/memory.sqlite", 0o644)
    fails(["get", *base(s)], 1, INVALID)
    os.chmod(s + "/memory.sqlite", 0o600)
    ok(["get", *base(s)], want=b"x")
    link = SCRATCH / "link-store"
    os.symlink(s, link)
    fails(["get", *base(str(link))], 1, INVALID)
    link_db = store("linkdb")
    os.symlink(s + "/memory.sqlite", link_db + "/memory.sqlite")
    fails(["get", *base(link_db)], 1, INVALID)
    fails(put(link_db, "put", 0, "d1"), 1, INVALID, b"x")
    hard = store("hard")
    ok(put(hard, "put", 0, "d1"), b"x", row(1, 0, b"x"))
    os.link(hard + "/memory.sqlite", SCRATCH / "hardlink.sqlite")
    fails(["get", *base(hard)], 1, INVALID)
    fails(["get", *base(str(SCRATCH / "missing"))], 1, NOT_FOUND)
    fails(["get", *base(str(SCRATCH / "link-store" / "memory.sqlite"))], 1, INVALID)
    # Only put initializes.
    empty = store("empty")
    fails(put(empty, "update", 0, "d1"), 1, NOT_FOUND, b"x")
    fails(["get", *base(empty)], 1, NOT_FOUND)
    check(not os.path.exists(empty + "/memory.sqlite"), "non-put initialized a store")
    # Foreign formats stay byte identical.
    foreign = store("foreign")
    con = sqlite3.connect(foreign + "/memory.sqlite")
    con.execute("create table other(x)")
    con.commit()
    con.close()
    os.chmod(foreign + "/memory.sqlite", 0o600)
    before = Path(foreign + "/memory.sqlite").read_bytes()
    fails(put(foreign, "put", 0, "d1"), 1, CORRUPT, b"x")
    fails(["get", *base(foreign)], 1, CORRUPT)
    check(Path(foreign + "/memory.sqlite").read_bytes() == before, "foreign store changed")
    wrong = store("wrong")
    ok(put(wrong, "put", 0, "d1"), b"x", row(1, 0, b"x"))
    con = sqlite3.connect(wrong + "/memory.sqlite")
    con.execute("pragma user_version=7")
    con.commit()
    con.close()
    fails(["get", *base(wrong)], 1, CORRUPT)
    # Seeded corruption fails closed.
    bad = store("corrupt")
    ok(put(bad, "put", 0, "d1"), b"alpha", row(1, 0, b"alpha"))
    ok(put(bad, "update", 1, "d2"), b"beta", row(2, 1, b"beta"))
    con = sqlite3.connect(bad + "/memory.sqlite")
    con.execute("update blobs set bytes=zeroblob(4) where size=4")
    con.commit()
    con.close()
    fails(["get", *base(bad)], 1, CORRUPT)
    fails(["history", *base(bad)], 1, CORRUPT)
    ok(["get", *base(bad), "--version", 1], want=b"alpha")


def delivery_cases():
    s = store("delivery")
    ok(put(s, "put", 0, "d1"), b"alpha", row(1, 0, b"alpha"))
    ok(put(s, "update", 1, "d2"), b"beta", row(2, 1, b"beta"))
    variants = [
        (put(s, "put", 0, "d1"), b"other"), (put(s, "update", 0, "d1"), b"alpha"), (put(s, "put", 1, "d1"), b"alpha"),
        (put(s, "put", 0, "d1", scope="b"), b"alpha"),
        (put(s, "put", 0, "d1", key="j"), b"alpha"), (put(s, "delete", 0, "d1"), b""),
        (put(s, "update", 1, "d2"), b"beta!"), (put(s, "delete", 1, "d2"), b""),
    ]
    for args, value in variants:
        fails(args, 1, CONFLICT, value)
    check(len(db_rows(s)) == 2, "a changed delivery appended")
    fails(["history", *base(s, "b")], 1, NOT_FOUND)
    # Independent scopes both advance with the same key and delivery names unused.
    ok(put(s, "put", 0, "d3", scope="b"), b"alpha", row(1, 0, b"alpha"))
    ok(["get", *base(s, "a")], want=b"beta")
    ok(["get", *base(s, "b")], want=b"alpha")


def barrier(commands, tag):
    """Start every command only after all of them are spawned and blocked."""
    fifos, procs = [], []
    for i, (argv, stdin_bytes) in enumerate(commands):
        fifo = SCRATCH / f"{tag}-go-{i}"
        os.mkfifo(fifo)
        fifos.append(fifo)
        value = SCRATCH / f"{tag}-val-{i}"
        value.write_bytes(stdin_bytes)
        script = 'read go < "$1"; shift; f="$1"; shift; exec "$@" < "$f"'
        procs.append(subprocess.Popen(["sh", "-c", script, "sh", str(fifo), str(value), str(NOKO), "memory", *map(str, argv)],
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=SCRATCH))
    for fifo in fifos:
        with open(fifo, "w") as gate:
            gate.write("go\n")
    results = []
    for proc in procs:
        out, err = proc.communicate(timeout=60)
        results.append((proc.returncode, out, err))
    return results


def race_cases():
    # Distinct deliveries against one parent on a fresh store, including initialization.
    s = store("race1")
    results = barrier([(put(s, "put", 0, "r1"), b"one"), (put(s, "put", 0, "r2"), b"two")], "race1")
    codes = sorted(r[0] for r in results)
    check(codes == [0, 1], f"distinct deliveries gave {codes}")
    loser = [r for r in results if r[0] == 1][0]
    check(loser[2] == CONFLICT and loser[1] == b"", f"loser {loser}")
    check(len(db_rows(s)) == 1, "two appends from one parent")
    winner = [r for r in results if r[0] == 0][0]
    check(winner[1] in (row(1, 0, b"one"), row(1, 0, b"two")), "winner row")
    # Identical deliveries give two identical successes and one row.
    s = store("race2")
    results = barrier([(put(s, "put", 0, "same"), b"same"), (put(s, "put", 0, "same"), b"same")], "race2")
    check([r[0] for r in results] == [0, 0] and results[0][1] == results[1][1] == row(1, 0, b"same"), f"identical {results}")
    check(len(db_rows(s)) == 1, "identical deliveries appended twice")
    # Independent scopes both advance, then a third process inspects.
    s = store("race3")
    results = barrier([(put(s, "put", 0, "a1", scope="sa"), b"A"), (put(s, "put", 0, "b1", scope="sb"), b"B"),
                       (put(s, "put", 0, "c1", scope="sc", key="z"), b"C")], "race3")
    check([r[0] for r in results] == [0, 0, 0], f"scopes {results}")
    ok(["get", *base(s, "sa")], want=b"A")
    ok(["get", *base(s, "sb")], want=b"B")
    ok(["get", *base(s, "sc", "z")], want=b"C")
    check(len(db_rows(s)) == 3, "scope rows")
    # Many writers on one stream. Exactly one append per parent wins.
    s = store("race4")
    ok(put(s, "put", 0, "base"), b"base", row(1, 0, b"base"))
    results = barrier([(put(s, "update", 1, f"w{i}"), f"v{i}".encode()) for i in range(4)], "race4")
    codes = sorted(r[0] for r in results)
    check(codes == [0, 1, 1, 1], f"four writers gave {codes}")
    check(len(db_rows(s)) == 2, "four writers appended more than once")


def crash_cases():
    for point, new in (("after_blob", False), ("after_row", False), ("after_commit", True)):
        s = store("crash-" + point)
        ok(put(s, "put", 0, "d1"), b"alpha", row(1, 0, b"alpha"))
        proc = subprocess.run([str(HARNESS), s, point, "a", "k", "update", "1", "d2"], input=b"beta", capture_output=True, env=ENV, timeout=30)
        check(proc.returncode == 77, f"{point} harness exit {proc.returncode} {proc.stderr!r}")
        # Reopen with the real CLI. Recovery runs through SQLite, nothing is discarded by hand.
        if new:
            ok(["get", *base(s)], want=b"beta")
            ok(put(s, "update", 1, "d2"), b"beta", row(2, 1, b"beta"))
        else:
            ok(["get", *base(s)], want=b"alpha")
            ok(["history", *base(s)], want=row(1, 0, b"alpha"))
            ok(put(s, "update", 1, "d2"), b"beta", row(2, 1, b"beta"))
        ok(put(s, "update", 1, "d2"), b"beta", row(2, 1, b"beta"))
        ok(["history", *base(s)], want=row(2, 1, b"beta") + row(1, 0, b"alpha"))
        check(len(db_rows(s)) == 2, f"{point} left {len(db_rows(s))} rows")
    # An interrupted first publication leaves no partial store.
    for point in ("after_blob", "after_row", "after_commit"):
        s = store("init-" + point)
        proc = subprocess.run([str(HARNESS), s, point, "a", "k", "put", "0", "d1"], input=b"alpha", capture_output=True, env=ENV, timeout=30)
        check(proc.returncode == 77, f"init {point} harness exit {proc.returncode}")
        if point == "after_commit":
            ok(["get", *base(s)], want=b"alpha")
        else:
            code, out, err = mem("get", *base(s))
            check(code == 1 and out == b"", f"{point} read of an interrupted init")
        ok(put(s, "put", 0, "d1"), b"alpha", row(1, 0, b"alpha"))
        ok(["get", *base(s)], want=b"alpha")
        check(len(db_rows(s)) == 1, f"init {point} left {len(db_rows(s))} rows")


def failure_cases():
    s = store("fail")
    ok(put(s, "put", 0, "d1"), b"alpha", row(1, 0, b"alpha"))
    # Lock exhaustion fails closed within a bounded wait and changes nothing.
    con = sqlite3.connect(s + "/memory.sqlite", isolation_level=None)
    con.execute("BEGIN EXCLUSIVE")
    fails(put(s, "update", 1, "d2"), 1, BUSY, b"beta")
    fails(["get", *base(s)], 1, BUSY)
    con.execute("ROLLBACK")
    con.close()
    check(len(db_rows(s)) == 1, "locked write appended")
    ok(put(s, "update", 1, "d2"), b"beta", row(2, 1, b"beta"))
    # A held reader blocks the commit, then the same delivery appends once.
    con = sqlite3.connect(s + "/memory.sqlite", isolation_level=None)
    con.execute("BEGIN")
    con.execute("select count(*) from revisions").fetchall()
    fails(put(s, "update", 2, "d3"), 1, BUSY, b"gamma")
    con.execute("ROLLBACK")
    con.close()
    ok(put(s, "update", 2, "d3"), b"gamma", row(3, 2, b"gamma"))
    ok(put(s, "update", 2, "d3"), b"gamma", row(3, 2, b"gamma"))
    check(len(db_rows(s)) == 3, "reader case appended twice")
    # A closed stdout fails after a durable commit and never undoes it.
    r, w = os.pipe()
    os.close(r)
    proc = subprocess.run([str(NOKO), "memory", *map(str, put(s, "update", 3, "d4"))], input=b"delta", stdout=w, stderr=subprocess.PIPE, env=ENV, timeout=30)
    os.close(w)
    check(proc.returncode == 1 and proc.stderr == WRITE, f"broken pipe {proc.returncode} {proc.stderr!r}")
    ok(["get", *base(s)], want=b"delta")
    r, w = os.pipe()
    os.close(r)
    proc = subprocess.run([str(NOKO), "memory", "get", *base(s)], stdout=w, stderr=subprocess.PIPE, env=ENV, timeout=30)
    os.close(w)
    check(proc.returncode == 1 and proc.stderr == WRITE, "broken pipe on get")
    # A file size limit makes the write fail, the old snapshot survives.
    def limit():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        size = os.stat(s + "/memory.sqlite").st_size + 4096
        resource.setrlimit(resource.RLIMIT_FSIZE, (size, size))
    proc = subprocess.run([str(NOKO), "memory", *map(str, put(s, "update", 4, "d5"))], input=os.urandom(60000), capture_output=True,
                          env=ENV, timeout=60, preexec_fn=limit)
    check(proc.returncode == 1 and proc.stdout == b"" and proc.stderr.startswith(b"noko: error: memory "), f"size limit {proc.returncode} {proc.stderr!r}")
    ok(["get", *base(s)], want=b"delta")
    check(len(db_rows(s)) == 4, "failed write appended")


def main():
    global NOKO, HARNESS, SCRATCH, ENV
    NOKO, HARNESS, SCRATCH = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve()
    check(oct(SCRATCH.stat().st_mode & 0o777) == "0o700", "scratch must be private")
    home, tmp = SCRATCH / "home", SCRATCH / "tmp"
    home.mkdir(mode=0o700)
    tmp.mkdir(mode=0o700)
    ENV = {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(tmp), "LC_ALL": "C"}
    s = store("main")
    help_cases(s)
    example_flow(s)
    value_cases()
    paging_cases()
    usage_cases()
    safety_cases()
    delivery_cases()
    race_cases()
    crash_cases()
    failure_cases()
    print("memory CLI checks ok")


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, subprocess.TimeoutExpired) as error:
        print("FAIL", error, file=sys.stderr)
        sys.exit(1)
