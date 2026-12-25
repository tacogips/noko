"""Real `noko memory snapshot` and `noko memory restore` child processes.

usage: snapshot_cli_check.py NOKO SCRATCH

NOKO is a debug or -o:speed build. SCRATCH is an empty private directory.
Every store and fake home lives under SCRATCH. No network, no provider and no
user data is used. Python's sqlite3 module only inspects or seeds files
independently of the product code. The manifest commitment is recomputed here
from the documented encoding and must equal the product output.

Not covered here. Output failure after commit, kill points inside restore and
a purge integration are native or harness obligations. Old binaries rejecting
the version 2 format are not run because no old binary is built.
"""
import hashlib
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import time

USAGE = b"noko: error: invalid memory arguments, see noko memory --help\n"
NOT_FOUND = b"noko: error: memory key or version not found\n"
CONFLICT = b"noko: error: memory write conflict\n"
INVALID = b"noko: error: memory input or store directory is invalid\n"
RESOURCE = b"noko: error: memory resource limit reached\n"
CORRUPT = b"noko: error: memory store data is invalid\n"

NOKO = SCRATCH = ENV = None


def check(ok, detail):
    if not ok:
        raise AssertionError(detail)


def sha(data):
    return hashlib.sha256(data).digest()


def store(name):
    path = SCRATCH / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return str(path)


def mem(*args, stdin=b""):
    result = subprocess.run([str(NOKO), "memory", *map(str, args)], input=stdin, capture_output=True,
                            timeout=60, env=ENV, cwd=SCRATCH)
    return result.returncode, result.stdout, result.stderr


def ok(args, stdin=b""):
    code, out, err = mem(*args, stdin=stdin)
    check(code == 0 and err == b"", f"{args} exit {code} stderr {err!r}")
    return out


def fails(args, code, err):
    got, out, e = mem(*args)
    check(got == code and out == b"" and e == err, f"{args} gave {got} {out!r} {e!r}")


def u64(v):
    return v.to_bytes(8, "big")


def lp(b):
    return u64(len(b)) + b


def manifest(scope, ident, epoch, expires, entries):
    """entries are (key, version, value or None) in binary key order."""
    h = hashlib.sha256()
    for part in (b"noko.memory.snapshot.v1", scope.encode(), ident.encode()):
        h.update(lp(part))
    h.update(u64(epoch) + u64(expires) + u64(len(entries)))
    for key, version, value in entries:
        h.update(lp(key.encode()) + u64(version) + u64(0 if value is None else 1))
        h.update(b"\0" * 32 if value is None else sha(value))
    return h.hexdigest()


def header(ident, epoch, expires, scope, entries):
    return f"{ident}\t{epoch}\t{expires}\t{len(entries)}\t{manifest(scope, ident, epoch, expires, entries)}\n".encode()


def put(s, verb, key, expected, delivery, value=b"", scope="a"):
    return ok([verb, "--store", s, "--scope", scope, "--key", key, "--expected", expected, "--delivery", delivery], stdin=value)


def get(s, key, version=None, scope="a"):
    args = ["get", "--store", s, "--scope", scope, "--key", key]
    if version:
        args += ["--version", version]
    return ok(args)


def capture(s, ident, expected, delivery, expires, scope="a"):
    return ["snapshot", "capture", "--store", s, "--scope", scope, "--id", ident, "--expected", expected,
            "--delivery", delivery, "--expires-at", expires]


def restore(s, ident, expected, delivery, scope="a"):
    return ["restore", "--store", s, "--scope", scope, "--id", ident, "--expected", expected, "--delivery", delivery]


def listing(s, scope="a", *extra):
    return ["snapshot", "list", "--store", s, "--scope", scope, *extra]


def inspect(s, ident, scope="a"):
    return ["snapshot", "inspect", "--store", s, "--scope", scope, "--id", ident]


def db(s, sql):
    con = sqlite3.connect(f"file:{s}/memory.sqlite?mode=ro", uri=True)
    try:
        return con.execute(sql).fetchall()
    finally:
        con.close()


def usage_cases(s):
    for args in (["snapshot"], ["snapshot", "bogus"], ["snapshot", "list"], ["snapshot", "list", "--store", s],
                 ["snapshot", "capture", "--store", s, "--scope", "a"],
                 ["snapshot", "list", "--store", s, "--scope", "a", "--scope", "a"],
                 ["snapshot", "list", "--store", s, "--scope", "a", "--limit", "0"],
                 ["snapshot", "list", "--store", s, "--scope", "a", "--limit", "101"],
                 ["snapshot", "list", "--store", s, "--scope", "a", "--key", "k"],
                 ["snapshot", "inspect", "--store", s, "--scope", "a", "--id", "a.b"],
                 ["restore", "--store", s, "--scope", "a", "--id", "i", "--expected", "01", "--delivery", "d"],
                 ["restore", "--store", s, "--scope", "a", "--id", "i", "--expected", "9223372036854775808", "--delivery", "d"],
                 ["restore", "--store", s, "--scope", "a", "--id", "i", "--expected", "0", "--delivery", "d", "extra"]):
        code, out, err = mem(*args)
        check(code == 2 and out == b"" and err == USAGE, f"usage {args}: {code} {out!r} {err!r}")
    for args in (["snapshot", "--help"], ["snapshot", "capture", "--help"], ["snapshot", "list", "--help"],
                 ["snapshot", "inspect", "--help"], ["restore", "--help"], ["--help"]):
        code, out, err = mem(*args)
        check(code == 0 and err == b"" and b"Usage" in out, f"help {args}")
    # Standalone help and usage errors open nothing.
    check(not Path(s, "memory.sqlite").exists(), "usage opened the store")


def main_flow(s):
    put(s, "put", "k", 0, "d1", b"alpha")
    check(ok(listing(s)) == b"epoch\t1\n", "v1 list")
    check(not db(s, "pragma user_version") == [(2,)], "list migrated")
    expires = int(time.time()) + 3600
    entries = [("k", 1, b"alpha")]
    first = ok(capture(s, "s1", 1, "c1", expires))
    check(first == header("s1", 1, expires, "a", entries), f"capture header {first!r}")
    check(db(s, "pragma user_version") == [(2,)], "capture did not upgrade")
    check(ok(listing(s)) == b"epoch\t1\n" + first, "list after capture")
    check(ok(inspect(s, "s1")) == first + b"k\t1\tlive\t" + sha(b"alpha").hex().encode() + b"\n", "inspect")
    put(s, "update", "k", 1, "d2", b"beta")
    put(s, "put", "j", 0, "d3", b"extra")
    check(ok(listing(s)).startswith(b"epoch\t3\n"), "epoch after writes")
    out = ok(restore(s, "s1", 3, "r1"))
    check(out == b"s1\t3\t4\t2\n", f"restore {out!r}")
    check(get(s, "k") == b"alpha" and get(s, "k", 2) == b"beta", "restored bytes")
    fails(["get", "--store", s, "--scope", "a", "--key", "j"], 1, NOT_FOUND)
    check(ok(listing(s)).startswith(b"epoch\t4\n"), "epoch 4")
    before = db(s, "select scope,key,version,delivery,state from revisions order by scope,key,version")
    # Retry after restart and after another write returns the first answer.
    check(ok(restore(s, "s1", 3, "r1")) == out, "retry")
    put(s, "update", "k", 3, "d4", b"gamma")
    check(ok(restore(s, "s1", 3, "r1")) == out, "retry after write")
    check(get(s, "k") == b"gamma", "retry reapplied")
    after = db(s, "select scope,key,version,delivery,state from revisions order by scope,key,version")
    check(after[: len(before)] == before and len(after) == len(before) + 1, "heads changed by retry")
    # Children use the internal form that public names cannot take.
    kids = db(s, "select delivery from restore_children order by idx")
    check(kids == [(".r1.0",), (".r1.1",)], f"children {kids}")
    # No values live in snapshot tables.
    for table in ("snapshots", "members", "receipts", "restores", "restore_children", "epochs", "meta"):
        text = repr(db(s, f"select * from {table}"))
        check("alpha" not in text and "beta" not in text, "value in " + table)
    # Changed tuple under the same delivery, stale epoch, wrong scope and unknown ID.
    fails(restore(s, "s1", 4, "r1"), 1, CONFLICT)
    fails(restore(s, "s1", 3, "r9"), 1, CONFLICT)
    fails(restore(s, "nope", 5, "r9"), 1, NOT_FOUND)
    fails(inspect(s, "s1", scope="b"), 1, NOT_FOUND)
    fails(restore(s, "s1", 0, "r9", scope="b"), 1, NOT_FOUND)
    check(ok(listing(s, "b")) == b"epoch\t0\n", "foreign scope list")
    # New no-op restore invalidates once.
    put(s, "update", "k", 4, "d5", b"alpha")
    check(ok(restore(s, "s1", 6, "r2")) == b"s1\t6\t7\t0\n", "no-op restore")
    # The exact retry repeats every argument, including the original expected epoch.
    check(ok(capture(s, "s1", 1, "c1", expires)) == first, "capture retry after writes")
    fails(capture(s, "s1", 7, "c1", expires), 1, CONFLICT)
    fails(capture(s, "s1", 7, "c2", expires), 1, CONFLICT)


def isolation_and_names(s):
    long = "x" * 128
    put(s, "put", long, 0, long, b"v", scope=long)
    expires = int(time.time()) + 60
    ok(capture(s, long, 1, long, expires, scope=long))
    put(s, "update", long, 1, "u1", b"w", scope=long)
    # The capture owns this delivery in the scope. Another verb under it conflicts.
    fails(restore(s, long, 2, long, scope=long), 1, CONFLICT)
    check(get(s, long, scope=long) == b"w", "a refused restore changes nothing")
    check(ok(restore(s, long, 2, "y" * 128, scope=long)) == f"{long}\t2\t3\t1\n".encode(), "long names")
    check(get(s, long, scope=long) == b"v", "long value")
    # Same ID and key in a second scope is independent.
    put(s, "put", "k", 0, "o1", b"other", scope="b")
    ok(capture(s, long, 1, "cb", expires, scope="b"))
    check(get(s, "k", scope="b") == b"other", "scope b")


def paging_and_expiry(s):
    put(s, "put", "z", 0, "d1", b"1")
    expires = int(time.time()) + 3600
    for i, ident in enumerate(["b", "B", "a", "_"]):
        ok(capture(s, ident, 1, f"c{i}", expires))
    out = ok(listing(s, "a", "--limit", 2))
    lines = out.split(b"\n")
    check(lines[0] == b"epoch\t1" and [l.split(b"\t")[0] for l in lines[1:3]] == [b"B", b"_"], f"page {out!r}")
    out = ok(listing(s, "a", "--after", "_"))
    check([l.split(b"\t")[0] for l in out.split(b"\n")[1:3]] == [b"a", b"b"], f"page 2 {out!r}")
    # Expiry hides the entry and denies use. The exact retry still answers.
    soon = int(time.time()) + 2
    first = ok(capture(s, "short", 1, "cs", soon))
    time.sleep(3.2)
    fails(inspect(s, "short"), 1, NOT_FOUND)
    fails(restore(s, "short", 1, "rs"), 1, NOT_FOUND)
    check(b"short" not in ok(listing(s)), "expired listed")
    check(ok(capture(s, "short", 1, "cs", soon)) == first, "expired retry")
    # A past or too distant expiry is invalid.
    fails(capture(s, "late", 1, "cl", int(time.time()) - 5), 1, INVALID)
    fails(capture(s, "far", 1, "cf", int(time.time()) + 2592000 + 100), 1, INVALID)


def quota_and_corruption(s):
    put(s, "put", "k", 0, "d1", b"alpha")
    expires = int(time.time()) + 3600
    for i in range(64):
        ok(capture(s, f"s{i}", 1, f"c{i}", expires))
    fails(capture(s, "over", 1, "cover", expires), 1, RESOURCE)
    check(len(ok(listing(s, "a", "--limit", 100)).split(b"\n")) == 66, "64 listed")
    put(s, "update", "k", 1, "d2", b"beta")
    # Corruption fails closed on every snapshot form and never invents a shorter history.
    con = sqlite3.connect(f"{s}/memory.sqlite")
    con.execute("update snapshots set manifest=zeroblob(32) where id='s0'")
    con.commit()
    con.close()
    fails(inspect(s, "s0"), 1, CORRUPT)
    fails(restore(s, "s0", 2, "rc"), 1, CORRUPT)
    fails(listing(s), 1, CORRUPT)
    check(get(s, "k") == b"beta", "corruption changed data")


def tamper_and_schema(s):
    """Corrupt or unknown stores fail closed on the CLI and keep their bytes."""
    put(s, "put", "k", 0, "d1", b"alpha")
    expires = int(time.time()) + 3600
    ok(capture(s, "s1", 1, "c1", expires))
    # A dropped member row is corruption, never a shorter capture.
    con = sqlite3.connect(f"{s}/memory.sqlite")
    con.execute("delete from members")
    con.commit()
    con.close()
    fails(inspect(s, "s1"), 1, CORRUPT)
    fails(restore(s, "s1", 1, "r1"), 1, CORRUPT)
    check(get(s, "k") == b"alpha", "tamper changed data")
    # An unknown schema version is refused and left untouched.
    other = store("future")
    put(other, "put", "k", 0, "d1", b"alpha")
    ok(capture(other, "s1", 1, "c1", expires))
    con = sqlite3.connect(f"{other}/memory.sqlite")
    con.execute("pragma user_version=3")
    con.commit()
    con.close()
    fails(listing(other), 1, CORRUPT)
    fails(capture(other, "s2", 1, "c2", expires), 1, CORRUPT)
    fails(restore(other, "s1", 1, "r1"), 1, CORRUPT)
    check(db(other, "pragma user_version") == [(3,)], "unknown schema was rewritten")


def race(s):
    put(s, "put", "k", 0, "d1", b"alpha")
    expires = int(time.time()) + 3600
    ok(capture(s, "s1", 1, "c1", expires))
    put(s, "update", "k", 1, "d2", b"beta")
    procs = [subprocess.Popen([str(NOKO), "memory", *map(str, restore(s, "s1", 2, d))], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=ENV, cwd=SCRATCH) for d in ("ra", "rb")]
    results = [(p.wait(timeout=60), p.stdout.read(), p.stderr.read()) for p in procs]
    wins = [r for r in results if r[0] == 0]
    check(len(wins) == 1, f"exactly one restore must win {results}")
    losers = [r for r in results if r[0] != 0]
    check(losers[0][1] == b"" and losers[0][2] in (CONFLICT, b"noko: error: memory store is locked\n"), f"loser {losers}")
    check(ok(listing(s)).startswith(b"epoch\t3\n"), "one invalidation")
    check(get(s, "k") == b"alpha", "winner applied")


def unsafe(s):
    bad = SCRATCH / "wide"
    bad.mkdir()
    os.chmod(bad, 0o755)
    fails(listing(str(bad)), 1, INVALID)
    fails(listing(str(SCRATCH / "missing")), 1, NOT_FOUND)
    link = SCRATCH / "link"
    link.symlink_to(s)
    fails(listing(str(link)), 1, INVALID)
    empty = store("empty")
    fails(listing(empty), 1, NOT_FOUND)
    check(not Path(empty, "memory.sqlite").exists(), "read created a store")


def main():
    global NOKO, SCRATCH, ENV
    NOKO, SCRATCH = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    check(oct(SCRATCH.stat().st_mode & 0o777) == "0o700", "scratch must be private")
    home, tmp = SCRATCH / "home", SCRATCH / "tmp"
    home.mkdir(mode=0o700)
    tmp.mkdir(mode=0o700)
    ENV = {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(tmp), "LC_ALL": "C"}
    usage_cases(store("usage"))
    main_flow(store("main"))
    isolation_and_names(store("names"))
    paging_and_expiry(store("paging"))
    quota_and_corruption(store("quota"))
    tamper_and_schema(store("tamper"))
    race(store("race"))
    unsafe(store("unsafe"))
    print("memory snapshot CLI checks ok")


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, subprocess.TimeoutExpired) as error:
        print("FAIL", error, file=sys.stderr)
        sys.exit(1)
