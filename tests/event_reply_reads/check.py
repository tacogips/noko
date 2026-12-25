#!/usr/bin/env python3
"""Process fixtures for `noko events list` and `noko events replies`.

Usage: check.py SCRATCH DEBUG SPEED CONSUMER_DEBUG CONSUMER_SPEED

SCRATCH is an existing private run directory. Every base, HOME, XDG directory
and database is synthetic and created below it. Standard library only.
"""
import fcntl
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes

os.umask(0o077)
SCRATCH = Path(sys.argv[1]).resolve()
if len(sys.argv) != 6:
    raise SystemExit(__doc__)
# An empty position is a mode that was not built; Path("") would be the working directory.
BINARIES = [Path(a).resolve() for a in check_modes.given(tuple(sys.argv[2:4]))]
CONSUMERS = [Path(a).resolve() for a in check_modes.given(tuple(sys.argv[4:6]))]
if len(BINARIES) != len(CONSUMERS):
    raise SystemExit("the executables and consumers were built in different modes")
SECRET = "SECRET-SENTINEL"
HELP_START = b"Usage: noko events {list|replies} [options]\n"
INVALID = "the receipt log contains an invalid record"
FAILURES = []
COUNT = [0]

HOME = SCRATCH / "home"
HOME.mkdir(mode=0o700)
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "XDG_CONFIG_HOME": str(HOME / "config"),
       "XDG_DATA_HOME": str(HOME / "data"), "XDG_STATE_HOME": str(HOME / "state"), "TMPDIR": str(SCRATCH)}


def check(condition, what):
    COUNT[0] += 1
    if not condition:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)


def noko(binary, *args):
    return subprocess.run([str(binary), "events", *map(str, args)], stdin=subprocess.DEVNULL,
                          capture_output=True, timeout=60, env=ENV, cwd=SCRATCH)


def expect(label, args, code, out=b"", err=""):
    """Run both modes and compare exit, stdout and stderr exactly."""
    for binary in BINARIES:
        p = noko(binary, *args)
        want = (err + "\n").encode() if err else b""
        ok = p.returncode == code and p.stdout == out and p.stderr == want
        check(ok, f"{binary.name} {label}: {p.returncode} {p.stdout[:400]!r} {p.stderr[:400]!r}")


def base(name):
    path = SCRATCH / name
    path.mkdir(mode=0o700)
    return path


def inventory(path):
    rows = []
    for item in [path, *sorted(path.rglob("*"))]:
        s = item.lstat()
        content = item.read_bytes() if item.is_file() and not item.is_symlink() and s.st_size < 1 << 22 else b""
        rows.append((str(item), s.st_mode, s.st_ino, s.st_size, s.st_nlink, s.st_mtime_ns, s.st_ctime_ns, content))
    return rows


def compact(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def receipt(rid, kind="failed", detail="test", payload=None, occurred=0, event="event"):
    outcome = {"kind": kind, ("session_id" if kind == "dispatched" else "reason"): detail}
    return {"receipt_id": rid, "event_id": event, "rule_id": "rule", "outcome": outcome,
            "envelope": {"source_id": "source", "event_id": event, "occurred_at": occurred,
                         "payload": {} if payload is None else payload}}


def write_log(root, data):
    (root / "events").mkdir(mode=0o700, exist_ok=True)
    path = root / "events" / "receipts.jsonl"
    if isinstance(data, list):
        data = "".join(compact(r) + "\n" for r in data).encode()
    path.write_bytes(data)
    path.chmod(0o600)
    return path


def forms(rows, name):
    array = "[" + ",".join(rows) + "]"
    return {
        None: (array + "\n").encode(),
        "text": (array + "\n").encode(),
        "table": (array + "\n").encode(),
        "json": ('{"' + name + '":' + array + "}\n").encode(),
        "jsonl": "".join(r + "\n" for r in rows).encode(),
    }


def expect_forms(label, verb, root, rows, *extra):
    name = "events" if verb == "list" else "replies"
    for output, out in forms(rows, name).items():
        flag = [] if output is None else ["--output", output]
        expect(f"{label} {output}", [verb, "--local-root", root, *extra, *flag], 0, out)


def usage():
    missing = SCRATCH / "never-created"
    cases = [
        (["--bogus", "x"], "unknown option --bogus"),
        (["--event-root", "x"], "unknown option --event-root"),
        (["--session-store", "x"], "unknown option --session-store"),
        (["--limit", "1", "--limit", "2"], "duplicate option --limit"),
        (["--limit", "1", "--limit", "0"], "--limit must be between 1 and 1000"),
        (["--local-root", "/a", "--local-root", "/b"], "duplicate option --local-root"),
        (["extra"], "invalid event command arguments"),
        (["--status", "Failed"], "invalid event status"),
        (["--status", "replies"], "invalid event status"),
        (["--status", "list"], "invalid event status"),
        (["--scope", "none"], "invalid scope"),
        (["--output", "yaml"], "invalid output format"),
        (["--limit"], "option requires a value"),
        (["--limit="], "invalid option"),
        (["-x"], "invalid option"),
        (["--limit", "-1"], "option value looks like an option"),
    ]
    cases += [([f"--limit={v}"], "--limit must be between 1 and 1000")
              for v in ("0", "1001", "-1", "abc", "1.5", "99999999999999999999")]
    for verb in ("list", "replies"):
        for args, message in cases:
            expect(f"usage {verb} {args}", [verb, *args], 2, err=message)
        expect(f"{verb} no root", [verb], 2, err="--local-root is required")
        expect(f"{verb} relative root", [verb, "--local-root", "relative"], 2, err="invalid --local-root")
        for binary in BINARIES:
            for args in (["--help"], ["--help", "--local-root", missing], ["extra", "--help"]):
                p = noko(binary, verb, *args)
                check(p.returncode == 0 and p.stdout.startswith(HELP_START) and p.stderr == b"", f"{verb} help {args}: {p}")
    for binary in BINARIES:
        p = noko(binary, "--help")
        check(p.returncode == 0 and not p.stdout.startswith(HELP_START), f"native help changed: {p}")
        # Only the exact third word selects the historical reads.
        p = noko(binary, "--limit", "1", "list")
        check(p.returncode == 2 and b"noko: error: usage" in p.stderr, f"native routing: {p}")
        # An option value named like a historical read stays with the native verb.
        for word in ("list", "replies"):
            p = noko(binary, "ack", "--bogus", word)
            check(p.returncode == 2 and p.stdout == b"" and b"noko: error: usage" in p.stderr,
                  f"native routing with value {word}: {p}")
    check(not missing.exists(), "usage created a base")


def events():
    root = base("absent")
    before = inventory(root)
    expect_forms("no events directory", "list", root, [])
    check(inventory(root) == before, "a missing log was created")
    write_log(root, b"")
    expect_forms("empty log", "list", root, [])
    write_log(root, b"\n\n")
    expect_forms("zero-length segments", "list", root, [])

    root = base("parity")
    rows = [receipt("one", "skipped"), receipt("two"), receipt("three")]
    write_log(root, rows)
    before = inventory(root)
    text = [compact(r) for r in rows]
    expect_forms("failed 1", "list", root, [text[2]], "--status", "failed", "--limit", "1")
    expect_forms("failed 2", "list", root, [text[2], text[1]], "--status=failed", "--limit=2")
    expect_forms("all", "list", root, text[::-1], "--scope", "user", "--dry-run", "--read-only", "--file", "unused")
    expect_forms("none match", "list", root, [], "--status", "dispatched")
    check(inventory(root) == before, "list changed its input")

    root = base("values")
    payload = {"z": [{"b": 1, "a": None}, []], "A": "é€\U0001F600 \"\\\n\t\b\f\r\x01\x7f", "é": True, "a": {}}
    rows = [receipt("dup", "dispatched", "session", payload, -(1 << 63), "x"),
            receipt("dup", "skipped", "r", None, (1 << 63) - 1, "y"),
            receipt("dup", "failed", "r", [1, 2], 5, "z")]
    rows[1]["envelope"]["payload"] = None
    data = "".join(json.dumps(r) + "\r\n\n" for r in rows).rstrip("\r\n").encode()
    write_log(root, data)
    expect_forms("values", "list", root, [compact(r) for r in rows[::-1]])

    template = compact(receipt("f", payload="@"))
    numbers = ('[1.0,1e30,-0.0,-0,0.1,1e-7,1.5E2,0.00001,0.000001,1e15,1e16,-2.5,18446744073709551615,'
               '-9223372036854775808,18446744073709551616]')
    printed = ('[1.0,1e30,-0.0,-0.0,0.1,1e-7,150.0,0.00001,1e-6,1000000000000000.0,1e16,-2.5,18446744073709551615,'
               '-9223372036854775808,1.8446744073709552e19]')
    line = template.replace('"@"', numbers)[:-1] + ',"extra":{"ignored":1}}'
    line = line.replace('"payload":', '"payload":{"k":1,"k":2},"ignored":0,"unused":', 1)
    write_log(root, (template.replace('"@"', numbers) + "\n").encode())
    expect_forms("numbers", "list", root, [template.replace('"@"', printed)])
    write_log(root, (line + "\n").encode())
    expect_forms("ignored and repeated", "list", root, [template.replace('"@"', '{"k":2}')])

    root = base("many")
    rows = [receipt(f"r{i}") for i in range(1105)]
    write_log(root, rows)
    newest = [compact(r) for r in rows[::-1]]
    expect_forms("default", "list", root, newest[:100])
    expect_forms("maximum", "list", root, newest[:1000], "--limit", "1000")
    expect_forms("minimum", "list", root, newest[:1], "--limit", "1")


def corruption():
    root = base("corrupt")
    good = compact(receipt("g", detail=SECRET))
    plain = compact(receipt("g", "skipped", SECRET))
    bad = [
        good[:-1],
        good + "x",
        good + good,
        "   ",
        "[]",
        good.replace('"kind":"failed"', '"kind":"Failed"'),
        good.replace('"kind":"failed"', '"kind":"other"'),
        good.replace('"kind":"failed"', '"kind":"failed","kind":"failed"'),
        good.replace('"kind":"failed"', '"kind":"dispatched"'),
        good.replace('"receipt_id":"g"', '"receipt_id":"g","receipt_id":"g"'),
        good.replace('"receipt_id":"g"', '"receipt_id":1'),
        good.replace(',"rule_id":"rule"', ""),
        good.replace(',"source_id":"source"', ""),
        good.replace('"payload":{},', ""),
        good.replace('"occurred_at":0', '"occurred_at":0.0'),
        good.replace('"occurred_at":0', '"occurred_at":-0'),
        good.replace('"occurred_at":0', '"occurred_at":9223372036854775808'),
        good.replace('"payload":{}', '"payload":"\\ud800"'),
        good.replace('"payload":{}', '"payload":NaN'),
        good.replace('"payload":{}', '"payload":1e999'),
        good.replace('"payload":{}', '"payload":01'),
        good.replace('"payload":{}', '"payload":' + "[" * 200 + "]" * 200),
    ]
    check(good not in bad, "a corruption case left its record unchanged")
    encoded = [b.encode() for b in bad] + [good.encode().replace(b'"g"', b'"\xff"')]
    for index, record in enumerate(encoded):
        # Late, filtered out and already evicted records are all validated.
        layouts = ((plain.encode(), record), (record, plain.encode(), plain.encode()))
        for position, lines in enumerate(layouts):
            write_log(root, b"\n".join(lines) + b"\n")
            expect(f"bad record {index}/{position}", ["list", "--local-root", root, "--limit", "1", "--status", "skipped"],
                   1, err=INVALID)
    write_log(root, (plain + "\n").encode())
    expect_forms("restored", "list", root, [plain], "--limit", "1", "--status", "skipped")


def size_cap():
    root = base("cap")
    line = compact(receipt("big", payload="@"))
    block = 1 << 20
    line = line.replace("@", "a" * (block - len(line)))  # one byte of "@" plus LF
    check(len(line) + 1 == block, "cap fixture arithmetic")
    path = write_log(root, (line + "\n").encode() * 64)
    check(path.stat().st_size == 64 * block, "cap fixture size")
    expect("exact cap", ["list", "--local-root", root, "--limit", "1", "--output", "jsonl"], 0, (line + "\n").encode())
    with path.open("ab") as f:
        f.write(b"\n")
    expect("over cap", ["list", "--local-root", root, "--limit", "1"], 1, err="historical data exceeds the read limit")
    path.unlink()


def unsafe():
    root = base("unsafe")
    path = write_log(root, [receipt("u")])
    good = [compact(receipt("u"))]
    args = ["list", "--local-root", root]
    refused = "historical storage is not private, is linked or is not a regular file"
    kept = root / "kept"
    path.rename(kept)
    for label, make in (("symlink", lambda: path.symlink_to(kept)), ("fifo", lambda: os.mkfifo(path, 0o600)),
                        ("directory", lambda: path.mkdir(mode=0o700)), ("hard link", lambda: os.link(kept, path))):
        make()
        expect(label, args, 1, err=refused)
        path.rmdir() if path.is_dir() and not path.is_symlink() else path.unlink()
    kept.rename(path)
    for target, mode, restore in ((path, 0o644, 0o600), (root, 0o755, 0o700), (root / "events", 0o750, 0o700)):
        target.chmod(mode)
        expect(f"mode {oct(mode)}", args, 1, err=refused)
        target.chmod(restore)
    link = SCRATCH / "unsafe-link"
    link.symlink_to(root)
    expect("linked base", ["list", "--local-root", link], 1, err=refused)
    link.unlink()
    moved = root / "moved"
    (root / "events").rename(moved)
    (root / "events").symlink_to(moved)
    expect("linked directory", args, 1, err=refused)
    (root / "events").unlink()
    moved.rename(root / "events")
    expect("missing base", ["list", "--local-root", SCRATCH / "no-base"], 1, err="historical data was not found")
    with path.open("rb") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        expect("locked log", args, 1, err="the historical data is locked")
    expect_forms("restored after refusals", "list", root, good)
    for binary in BINARIES:
        read_end, write_end = os.pipe()
        os.close(read_end)
        p = subprocess.run([str(binary), "events", *map(str, args)], stdin=subprocess.DEVNULL, stdout=write_end,
                           stderr=subprocess.PIPE, timeout=60, env=ENV)
        os.close(write_end)
        check(p.returncode == 1 and p.stderr == b"writing the result failed\n", f"broken sink: {p}")


BASE_SCHEMA = """CREATE TABLE workflow_inbound_receipt_state (
 origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL,
 session_id TEXT, created_at INTEGER NOT NULL, delivered_at INTEGER,
 PRIMARY KEY (origin, workflow, receipt))"""
MIGRATION = ("ALTER TABLE workflow_inbound_receipt_state ADD COLUMN outcome TEXT NOT NULL DEFAULT 'uncertain'",
             "ALTER TABLE workflow_inbound_receipt_state ADD COLUMN terminal_at INTEGER")


def database(root, rows=(), mode="delete", statements=(BASE_SCHEMA, *MIGRATION)):
    """rows: (origin, receipt, session, created, delivered, outcome, terminal)"""
    (root / "sessions").mkdir(mode=0o700, exist_ok=True)
    path = root / "sessions" / "runtime-message-log.sqlite"
    path.unlink(missing_ok=True)
    db = sqlite3.connect(path, isolation_level=None)
    db.execute(f"PRAGMA journal_mode={mode}")
    for statement in statements:
        db.execute(statement)
    for origin, rid, session, created, delivered, outcome, terminal in rows:
        db.execute("INSERT INTO workflow_inbound_receipt_state (origin,workflow,receipt,session_id,created_at,"
                   "delivered_at,outcome,terminal_at) VALUES (?,?,?,?,?,?,?,?)",
                   (origin, SECRET + "-workflow", rid, session, created, delivered, outcome, terminal))
    db.close()
    path.chmod(0o600)
    return path


def reply(rid, state, created, session="session", delivered=None, terminal=None):
    return compact({"receipt": rid, "session_id": session, "state": state, "created_at": created,
                    "delivered_at": delivered, "terminal_at": terminal})


def row(origin, rid, created, outcome="pending", session="session", delivered=None, terminal=None):
    return (origin, rid, session, created, delivered, outcome, terminal)


def replies():
    for mode in ("delete", "wal"):
        root = base(f"replies-{mode}")
        path = database(root, [row("o", "one", 10), row("o", "two", 10), row("o", "three", 10)], mode)
        check(path.read_bytes()[18:20] == (b"\x02\x02" if mode == "wal" else b"\x01\x01"), f"{mode} header")
        before = inventory(root)
        expect_forms(f"ties {mode}", "replies", root, [reply("three", "claimed", 10), reply("two", "claimed", 10)],
                     "--limit", "2", "--status", "failed")
        check(inventory(root) == before, f"replies changed a {mode} database or added a sidecar")

        rows = [
            row(SECRET + "-a", "newest", 50, "uncertain", None),
            row(SECRET + "-a", "same", 40, "delivered", "s", 0, 0),
            row(SECRET + "-b", "same", 40, "rejected", "", None, -1),
            row("o", "none", 30, "no_effect"),
            row("o", "other", 20, "anything else é\""),
            row("o", "claimed", -(1 << 63), "pending", "s", (1 << 63) - 1),
        ]
        database(root, rows, mode)
        expect_forms(f"mapping {mode}", "replies", root, [
            reply("newest", "dispatch_started", 50, None),
            reply("same", "rejected", 40, "", None, -1),
            reply("same", "delivered", 40, "s", 0, 0),
            reply("none", "rejected", 30),
            reply("other", "dispatch_started", 20),
            reply("claimed", "claimed", -(1 << 63), "s", (1 << 63) - 1),
        ])
        database(root, [], mode)
        expect_forms(f"empty {mode}", "replies", root, [])
        database(root, [row("o", f"r{i}", i) for i in range(1105)], mode)
        newest = [reply(f"r{i}", "claimed", i) for i in range(1104, -1, -1)]
        expect_forms(f"default {mode}", "replies", root, newest[:100])
        expect_forms(f"minimum {mode}", "replies", root, newest[:1], "--limit", "1")
        expect_forms(f"maximum {mode}", "replies", root, newest[:1000], "--limit", "1000")


def reply_refusals():
    root = base("refusals")
    args = ["replies", "--local-root", root]
    expect("no sessions directory", args, 1, err="historical data was not found")
    (root / "sessions").mkdir(mode=0o700)
    expect("no database", args, 1, err="historical data was not found")
    path = root / "sessions" / "runtime-message-log.sqlite"
    check(not path.exists(), "a read created the database")

    def refused(label, message):
        before = inventory(root)
        expect(label, args, 1, err=message)
        check(inventory(root) == before, f"{label} changed its input")

    schema = "the database schema is missing or unsupported"
    database(root, statements=["CREATE TABLE unrelated (x TEXT)"])
    refused("no table", schema)
    database(root, statements=[BASE_SCHEMA])
    refused("before the outcome migration", schema)
    database(root, statements=[
        "CREATE TABLE source (receipt, session_id, outcome, created_at, delivered_at, terminal_at)",
        "CREATE VIEW workflow_inbound_receipt_state AS SELECT * FROM source"])
    refused("view", schema)
    database(root, statements=[BASE_SCHEMA.replace("origin, workflow, receipt))", "origin, workflow, receipt)) WITHOUT ROWID"),
                               *MIGRATION])
    refused("without rowid", schema)

    value = "a database row has an invalid value"
    # A text time sorts first under DESC. Every other case, including the real
    # time, fails after the good row has been read.
    for label, column, literal in (("text time", "created_at", "'x'"), ("real time", "created_at", "1.5"),
                                   ("blob receipt", "receipt", "x'00'"),
                                   ("integer session", "session_id", "x'01'"), ("real delivered", "delivered_at", "1.5"),
                                   ("blob outcome", "outcome", "x'00'"), ("text terminal", "terminal_at", "'x'"),
                                   ("bad text", "receipt", "CAST(x'ff' AS TEXT)")):
        database(root, [row(SECRET, "good", 9000000000), row(SECRET, "bad", 1)])
        db = sqlite3.connect(path, isolation_level=None)
        db.execute(f"UPDATE workflow_inbound_receipt_state SET {column}={literal} WHERE receipt='bad'")
        db.close()
        refused(label, value)

    path.write_bytes(b"not a database " * 100)
    refused("garbage", "the database is corrupt")
    path.write_bytes(b"")
    refused("zero bytes", "the database is corrupt")

    database(root, [row("o", "one", 1)])
    # No inventory while the lock is held. Closing any descriptor of the file in
    # this process would drop the holder's record locks.
    before = inventory(root)
    holder = sqlite3.connect(path, isolation_level=None)
    holder.execute("BEGIN EXCLUSIVE")
    expect("locked", args, 1, err="the historical data is locked")
    holder.close()
    check(inventory(root) == before, "locked changed its input")

    journal = "the database journal state cannot be read without writing"
    database(root, [row("o", "one", 1)], "wal")
    holder = sqlite3.connect(path, isolation_level=None)
    holder.execute("UPDATE workflow_inbound_receipt_state SET created_at=2")
    check(Path(f"{path}-wal").stat().st_size > 0, "live WAL fixture")
    before = inventory(root)
    expect("live WAL", args, 1, err=journal)
    check(inventory(root) == before, "a live WAL was touched")
    holder.close()
    expect_forms("after WAL checkpoint", "replies", root, [reply("one", "claimed", 2)])

    # A writer that dies inside a spilled transaction leaves a hot journal.
    database(root, [row("o", "one", 1)])
    subprocess.run([sys.executable, "-I", "-c", (
        "import os,sqlite3,sys\n"
        "db=sqlite3.connect(sys.argv[1],isolation_level=None)\n"
        "db.execute('PRAGMA cache_size=1')\n"
        "db.execute('BEGIN IMMEDIATE')\n"
        "for i in range(500):\n"
        " db.execute('INSERT INTO workflow_inbound_receipt_state (origin,workflow,receipt,created_at) "
        "VALUES (?,?,?,?)',('o','w',str(i)+'x'*900,i))\n"
        "os._exit(0)\n"), str(path)], check=True, timeout=60, env=ENV)
    check(Path(f"{path}-journal").exists(), "hot journal fixture")
    refused("hot journal", journal)
    Path(f"{path}-journal").unlink()

    database(root, [row("o", "one", 1)])
    for suffix in ("-journal", "-shm", "-wal"):
        os.mkfifo(f"{path}{suffix}", 0o600)
        expect(f"fifo {suffix}", args, 1, err=journal if suffix == "-wal" else
               "historical storage is not private, is linked or is not a regular file")
        os.unlink(f"{path}{suffix}")
    kept = root / "kept"
    path.rename(kept)
    path.symlink_to(kept)
    expect("linked database", args, 1, err="historical storage is not private, is linked or is not a regular file")
    path.unlink()
    kept.rename(path)
    expect_forms("restored", "replies", root, [reply("one", "claimed", 1)])


def consumer():
    root = base("consumer")
    write_log(root, [receipt("c")])
    database(root, [row("o", "one", 1)])
    want = (compact(receipt("c")) + "\n" + reply("one", "claimed", 1) + "\n").encode() * 2
    for binary in CONSUMERS:
        p = subprocess.run([str(binary), str(root)], stdin=subprocess.DEVNULL, capture_output=True, timeout=60, env=ENV)
        check(p.returncode == 0 and p.stdout == want, f"{binary.name}: {p}")


def main():
    for group in (usage, events, corruption, size_cap, unsafe, replies, reply_refusals, consumer):
        print(f"run  {group.__name__}", flush=True)
        group()
    check(sorted(p.name for p in HOME.iterdir()) == [], "a read wrote below HOME")
    shutil.rmtree(SCRATCH / "many")
    if FAILURES:
        print(f"\n{len(FAILURES)} of {COUNT[0]} checks failed", flush=True)
        return 1
    print(f"event reply read fixtures ok: {COUNT[0]} checks")
    return 0


if __name__ == "__main__":
    sys.exit(main())
