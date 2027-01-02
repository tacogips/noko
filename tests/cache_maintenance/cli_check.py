"""Real `noko cache` child processes over synthetic files.

Usage: cli_check.py NOKO HARNESS SCRATCH [GROUP ...]. Every path stays below SCRATCH.
Without a group name everything runs.
Python's sqlite3 only builds hostile and historical fixtures.
"""
import contextlib
import datetime
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import time

NOKO, HARNESS, SCRATCH = (Path(a).resolve() for a in sys.argv[1:4])
HOME = SCRATCH / "home"
FILES = SCRATCH / "files"
ENV = {"HOME": str(HOME), "XDG_CONFIG_HOME": str(HOME / ".config"), "TMPDIR": str(SCRATCH),
       "TMP": str(SCRATCH), "TEMP": str(SCRATCH), "PATH": "/usr/bin:/bin"}
counter = 0


def require(ok, detail):
    if not ok:
        raise SystemExit(f"cli check failed: {detail}")


def run(*args, code=0, stdin=b""):
    done = subprocess.run([str(NOKO), "cache", *map(str, args)], input=stdin, capture_output=True,
                          env=ENV, cwd=SCRATCH, timeout=120)
    require(done.returncode == code, f"{args} exit {done.returncode} want {code}: {done.stderr[-400:]}")
    if code:
        require(done.stdout == b"" and done.stderr.startswith(b"noko: error: "), f"{args} refusal streams")
    else:
        require(done.stderr == b"", f"{args} stderr {done.stderr[-400:]}")
    return done.stdout.decode()


def value(*args, **kw):
    out = run(*args, **kw)
    require(out.endswith("\n") and out.count("\n") == 1, f"{args} is not one line")
    return json.loads(out)


def document(content):
    global counter
    counter += 1
    path = FILES / f"{counter}.json"
    path.write_text(content if isinstance(content, str) else json.dumps(content))
    return path


def private(name):
    path = SCRATCH / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def now_text():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds")


def put(root, cache, key, payload, scope="s", code=0):
    return run("put", cache, "--cache-root", root, "--scope", scope, "--key", key,
               "--fetched-at", now_text(), "--payload-file", document(payload), code=code)


@contextlib.contextmanager
def database(path):
    db = sqlite3.connect(path, isolation_level=None, timeout=0)
    try:
        yield db
    finally:
        db.close()


def snapshot(root, cache):
    """Bytes and mode of the database and every sidecar."""
    out = {}
    for suffix in ("", "-wal", "-shm", "-journal"):
        path = root / f"{cache}.cache.sqlite{suffix}"
        if os.path.lexists(path):
            st = os.lstat(path)
            data = os.readlink(path) if path.is_symlink() else path.read_bytes()
            out[suffix] = (st.st_mode, st.st_ino, data)
    return out


def refused(root, cache, code=1):
    before = snapshot(root, cache)
    run("prune", cache, "--cache-root", root, code=code)
    put(root, cache, "k", "1", code=code)
    require(snapshot(root, cache) == before, f"{cache} changed while refused")


def keys(root, cache, scope="s"):
    return value("keys", cache, "--cache-root", root, "--scope", scope)


def catalog(extra, root):
    """Rust cache_catalog_operations_execute in separate processes."""
    base = ("c", *extra)
    out = run("configure", *base)
    require(out == '{"deletedCount":0,"results":[],"stats":{"byteCount":0,"entryCount":0,"evictedCount":0,'
                   '"expiredCount":0,"policy":{"maxBytes":268435456,"ttlSeconds":86400},"protectedByteCount":0}}\n',
            "configure bytes " + out)
    require((root / "c.cache.sqlite").stat().st_mode & 0o777 == 0o600, "database mode")
    scoped = (*base, "--scope", "s")
    run("put", *scoped, "--key", "k", "--fetched-at", now_text(), "--payload-file", document('{"value":1,"a":{"z":1,"a":2}}'))
    saved = run("get", *scoped, "--key", "k")
    require('"payload":{"a":{"a":2,"z":1},"value":1}' in saved, "payload order")
    require(saved.startswith('{"results":[{"key":"k","status":"hit","entry":{"key":"k","scope":"s","revision":"'), "field order")
    revision = json.loads(saved)["results"][0]["entry"]["revision"]
    require(value("keys", *scoped) == ["k"], "keys")
    protected = value("protect", *scoped, "--key", "k", "--expected-revision", revision)
    require(protected["results"][0]["status"] == "protected" and "payload" not in protected["results"][0]["entry"], "protect")
    kept = value("reconcile", *scoped, "--references-file", document(saved))
    require(kept["results"] == [] and kept["stats"]["protectedByteCount"] > 0, "saved snapshot retains")
    released = value("reconcile", *scoped, "--references-file", document("[]"))
    require(released["results"] == [{"key": "k", "status": "released"}], "release")
    report = value("maintain", *extra, "--cache-ids-file", document(["c"]))
    require(report["status"] == "ok" and report["cacheCount"] == 1 and report["entryCount"] == 1, "maintain")
    gone = value("delete", *scoped, "--key", "k", "--expected-revision", revision)
    require(gone["deletedCount"] == 1, "delete")
    require(value("delete", *scoped, "--key", "k", "--expected-revision", revision)["deletedCount"] == 0, "missing delete")
    pruned = value("prune", *base)
    require(pruned["results"] == [] and pruned["deletedCount"] == 0 and pruned["stats"]["entryCount"] == 0, "prune")


def grammar():
    root = SCRATCH / "never"
    for args in ((), ("--help",), ("-h",)):
        require(run(*args).startswith("Usage: noko cache {configure|put|get|keys|"), "group help")
    for name in ("configure", "put", "get", "keys", "protect", "reconcile", "maintain", "delete", "prune"):
        out = run(name, "--cache-root", root, "--help")
        require(out.startswith(f"Usage: noko cache {name} [arguments]\nOptions: --cache-root --output"), name + " help")
    at = ("c", "--cache-root", root, "--scope", "s")
    good = {"key": "a", "fetchedAt": now_text(), "payload": 1}
    for args in (
        ("purge", "c"),
        ("configure", "c", "--cache-root", root, "--ttl-seconds", "0"),
        ("configure", "c", "--cache-root", root, "--ttl-seconds", "31536001"),
        ("configure", "c", "--cache-root", root, "--ttl-seconds", "1.5"),
        ("configure", "c", "--cache-root", root, "--max-bytes", "0"),
        ("configure", "c", "--cache-root", root, "--max-bytes", "68719476737"),
        ("configure", "c", "--cache-root", root, "--output", "text"),
        ("configure", ".c", "--cache-root", root),
        ("configure", "x-gateway-c", "--cache-root", root),
        ("get", *at, "--key", "k", "--max-output-bytes", "0"),
        ("get", *at, "--key", "k", "--max-output-bytes", "67108865"),
        ("get", *at, "--key", "k", "--cursor", "1"),
        ("get", *at, "--keys-file", document("[1]")),
        ("put", *at, "--request-file", document("{}")),
        ("put", *at, "--entries-file", document([good, {"key": "b", "fetchedAt": "bad", "payload": 1}])),
        ("put", *at, "--entries-file", document([good, {"key": "a", "fetchedAt": now_text(), "payload": 2}])),
        ("put", *at, "--entries-file", document([{**good, "key": "\u00e9"}, {**good, "key": "e\u0301"}])),
        ("put", *at, "--entries-file", document([])),
        ("put", *at, "--entries-file", document([{**good, "key": f"k{i}"} for i in range(1025)])),
        ("put", *at, "--entries-file", document("[")),
        ("delete", *at, "--key", "k", "--expected-revision", "A" * 64),
        ("reconcile", *at, "--references-file", document("1")),
        ("maintain", "--cache-root", root, "--cache-ids-file", document([])),
        ("maintain", "--cache-root", root, "--cache-ids-file", document(["a", "a"])),
        ("maintain", "--cache-root", root, "--cache-ids-file", document(["a"]), "--max-duration-seconds", "0"),
        ("maintain", "--cache-root", root, "--cache-ids-file", document(["a"]), "--max-duration-seconds", "3601"),
    ):
        run(*args, code=2)
    run("put", *at, "--entries-file", FILES / "absent.json", code=1)
    for seconds in ("1", "3600"):
        report = value("maintain", "--cache-root", root, "--cache-ids-file", document(["a"]), "--max-duration-seconds", seconds)
        require(report["skippedCacheCount"] == 1, "absent root is skipped")
    require(not os.path.lexists(root), "refused or absent input created the root")


def boundaries():
    root = private("bounds")
    for ttl, size in (("1", "1"), ("31536000", "68719476736")):
        policy = value("configure", "c", "--cache-root", root, "--ttl-seconds", ttl, f"--max-bytes={size}")["stats"]["policy"]
        require(policy == {"ttlSeconds": int(ttl), "maxBytes": int(size)}, "endpoint")
    at = ("c", "--cache-root", root, "--scope", "s")
    value("configure", "c", "--cache-root", root)
    require(keys(root, "fresh") == [] and (root / "fresh.cache.sqlite").is_file(), "new store persists")
    entries = [{"key": f"k{i:04}", "fetchedAt": now_text(), "payload": None} for i in range(1001)]
    stored = value("put", *at, "--entries-file", "-", stdin=json.dumps(entries).encode())
    require([r["key"] for r in stored["results"]] == [e["key"] for e in entries], "input order")
    listed = keys(root, "c")
    require(len(listed) == 1000 and listed == [f"k{i:04}" for i in range(1000)], "first thousand")
    require('"payload":null,' in run("get", *at, "--key", "k0000"), "null payload")
    require(value("get", *at, "--keys-file", document([]))["results"] == [], "empty get")
    got = value("get", *at, "--keys-file", document(["k0002", "none", "k0001"]))["results"]
    require([(r["key"], r["status"]) for r in got] == [("k0002", "hit"), ("none", "miss"), ("k0001", "hit")], "request order")
    run("get", *at, "--key", "k0000", "--max-output-bytes", "1", code=1)
    value("get", *at, "--key", "k0000", "--max-output-bytes", "67108864")
    # Canonical equivalence keeps the stored spelling.
    put(root, "n", "\u00e9", "1")
    put(root, "n", "e\u0301", "2")
    require(keys(root, "n") == ["\u00e9"], "stored spelling")
    require(value("get", "n", "--cache-root", root, "--scope", "s", "--key", "e\u0301")["results"][0]["status"] == "hit", "composed match")


def output_budget():
    """`get` succeeds exactly when the limit covers the summed charge and the encoded result."""
    root = private("budget")
    at = ("c", "--cache-root", root, "--scope", "s")
    put(root, "c", "k0000", "null")
    # Payload `null`, key, scope and the fixed cost of an entry. The envelope of
    # this entry is smaller, so only the charge can refuse here.
    charge = 4 + 5 + 1 + 512
    run("get", *at, "--key", "k0000", "--max-output-bytes", str(charge - 1), code=1)
    run("get", *at, "--key", "k0000", "--max-output-bytes", str(charge))
    # A long key appears twice in the answer, so the envelope is far above the charge.
    long = ("d", "--cache-root", root, "--scope", "s")
    put(root, "d", "k" * 300, "null")
    size = len(run("get", *long, "--key", "k" * 300).encode()) - 1
    require(size - 1 > 4 + 300 + 1 + 512, f"the envelope bound {size} does not exceed the charge")
    run("get", *long, "--key", "k" * 300, "--max-output-bytes", str(size - 1), code=1)
    run("get", *long, "--key", "k" * 300, "--max-output-bytes", str(size))


def batches():
    """Batch forms of protect and delete, put references and name limits."""
    root = private("batches")
    at = ("c", "--cache-root", root, "--scope", "s")
    rows = [{"key": key, "fetchedAt": now_text(), "payload": key} for key in ("a", "b")]
    stored = value("put", *at, "--entries-file", document(rows))["results"]
    a, b = ({"key": r["key"], "revision": r["entry"]["revision"]} for r in stored)
    stale = "0" * 64

    def guard(reference, flag):
        return {**reference, "protectFromEviction": flag}

    def protection():
        got = value("get", *at, "--keys-file", document(["a", "b"]))["results"]
        return [r["entry"]["protectFromEviction"] for r in got]

    changed = value("protect", *at, "--entries-file", document([guard(a, True), guard(b, False)]))["results"]
    require([r["status"] for r in changed] == ["protected", "released"], "batch protect")
    run("protect", *at, "--entries-file", document([a]), code=2)
    run("protect", *at, "--entries-file", document([guard(a, False), guard({**b, "revision": stale}, True)]), code=1)
    require(protection() == [True, False], "late protect conflict published")

    run("delete", *at, "--entries-file", document([a, {**b, "revision": stale}]), code=1)
    require(keys(root, "c") == ["a", "b"], "late delete conflict published")
    run("reconcile", *at, "--references-file", document([a, {**a, "revision": stale}]), code=1)
    other = {"key": "b", "revision": stale, "scope": "other"}
    missing = value("reconcile", *at, "--references-file",
                    document({"nested": [a, a, {**a, "key": "gone"}, other]}))["results"]
    require(missing == [{"key": "gone", "status": "missing", "reason": "notFound"}], f"missing reference {missing}")

    third = ("--key", "c", "--fetched-at", now_text(), "--payload-file", document("3"))
    run("put", *at, *third, "--references-file", document([{**a, "revision": stale}]), code=1)
    require(keys(root, "c") == ["a", "b"] and protection() == [True, False], "stale put references published")
    run("put", *at, *third, "--references-file", document([b]))
    require(protection() == [False, True], "put references")

    gone = value("delete", *at, "--entries-file", document([a, b, {**a, "key": "gone"}]))
    require(gone["deletedCount"] == 2 and gone["results"] == [], "batch delete")
    require(keys(root, "c") == ["c"], "batch delete readback")

    full = [{"key": f"k{i:04}", "fetchedAt": now_text(), "payload": i} for i in range(1024)]
    require(len(value("put", *at, "--entries-file", document(full))["results"]) == 1024, "full batch")
    put(root, "names", "k" * 1024, "1", scope="s" * 512)
    put(root, "names", "k" * 1025, "1", code=2)
    put(root, "names", "k", "1", scope="s" * 513, code=2)
    put(root, "names", " k", "1", code=2)
    require(keys(root, "names", "s" * 512) == ["k" * 1024], "name limits")
    ids = [f"i{i}" for i in range(1025)]
    report = value("maintain", "--cache-root", root, "--cache-ids-file", document(ids[:1024]))
    require(report["skippedCacheCount"] == 1024, "maximum maintenance ids")
    run("maintain", "--cache-root", root, "--cache-ids-file", document(ids), code=2)


def refusals():
    root = private("refusals")
    (root / "empty.cache.sqlite").write_bytes(b"")
    refused(root, "empty")
    with database(root / "foreign.cache.sqlite") as db:
        db.execute("CREATE TABLE valuable(id INTEGER)")
    os.chmod(root / "foreign.cache.sqlite", 0o644)
    refused(root, "foreign")
    run("keys", "foreign", "--cache-root", root, "--scope", "s", code=1)
    for name, pragma in (("copied", "CREATE TABLE valuable(id INTEGER)"), ("future", "PRAGMA user_version=3"),
                         ("trigger", "CREATE TRIGGER t AFTER INSERT ON cache_entries BEGIN SELECT 1; END")):
        put(root, name, "k", "1")
        with database(root / f"{name}.cache.sqlite") as db:
            db.execute(pragma)
        refused(root, name)
    put(root, "real", "k", "1")
    os.symlink(root / "real.cache.sqlite", root / "link.cache.sqlite")
    refused(root, "link")
    os.link(root / "real.cache.sqlite", root / "hard.cache.sqlite")
    refused(root, "hard")
    os.unlink(root / "hard.cache.sqlite")
    keys(root, "real")
    (root / "orphan.cache.sqlite-wal").write_bytes(b"orphan bytes")
    refused(root, "orphan")
    require(not (root / "orphan.cache.sqlite").exists(), "orphan sidecar created a database")
    # A journal with a live header is refused and kept.
    put(root, "hot", "k", "1")
    journal = root / "hot.cache.sqlite-journal"
    journal.write_bytes(bytes.fromhex("d9d505f920a163d7") + bytes(504))
    os.chmod(journal, 0o600)
    refused(root, "hot")
    journal.unlink()
    require(keys(root, "hot") == ["k"], "restored fixture")
    # A directory that is not private is refused.
    os.chmod(root, 0o755)
    run("prune", "real", "--cache-root", root, code=1)
    os.chmod(root, 0o700)
    value("prune", "real", "--cache-root", root)


def historical():
    root = private("historical")
    now = int(time.time() * 1000)
    schema = ("PRAGMA application_id=1380533064; PRAGMA user_version=1;"
              "CREATE TABLE cache_policy(id INTEGER PRIMARY KEY,ttl_seconds INTEGER NOT NULL,max_bytes INTEGER NOT NULL,sequence INTEGER NOT NULL);"
              "INSERT INTO cache_policy VALUES(1,86400,10000,1);"
              "CREATE TABLE cache_entries(scope TEXT NOT NULL,key TEXT NOT NULL,payload_json TEXT NOT NULL,fetched_ms INTEGER NOT NULL,revision TEXT NOT NULL,byte_count INTEGER NOT NULL,access_seq INTEGER NOT NULL,PRIMARY KEY(scope,key));")
    for name, rows in (("legacy", ["a"]), ("pairs", ["\u00e9", "e\u0301"]), ("tie", ["b", "a"])):
        with database(root / f"{name}.cache.sqlite") as db:
            db.executescript(schema)
            for key in rows:
                db.execute("INSERT INTO cache_entries VALUES('s',?,'42',?,?,514,1)", (key, now, "a" * 64))
    got = value("get", "legacy", "--cache-root", root, "--scope", "s", "--key", "a")
    require(got["results"][0]["entry"]["payload"] == 42 and got["stats"]["policy"]["maxBytes"] == 10000, "legacy rows")
    require(got["results"][0]["entry"]["protectFromEviction"] is False, "protection defaults off")
    with database(root / "legacy.cache.sqlite") as db:
        require(db.execute("PRAGMA user_version").fetchone()[0] == 2, "upgraded")
    refused(root, "pairs", code=2)
    # Equal access sequences break ties by binary key order.
    value("configure", "tie", "--cache-root", root, "--max-bytes", "600")
    require(keys(root, "tie") == ["b"], "tie order")
    # Sequence exhaustion publishes nothing.
    put(root, "full", "k", "1")
    with database(root / "full.cache.sqlite") as db:
        db.execute("UPDATE cache_policy SET sequence=9223372036854775807")
    before = (root / "full.cache.sqlite").read_bytes()
    put(root, "full", "other", "2", code=2)
    run("get", "full", "--cache-root", root, "--scope", "s", "--key", "k", code=2)
    require((root / "full.cache.sqlite").read_bytes() == before, "exhaustion changed rows")
    # A failing cache is reported while others are maintained.
    put(root, "ok", "k", "1")
    run("protect", "ok", "--cache-root", root, "--scope", "s", "--key", "k", "--expected-revision",
        value("get", "ok", "--cache-root", root, "--scope", "s", "--key", "k")["results"][0]["entry"]["revision"])
    with database(root / "ok.cache.sqlite") as db:
        db.execute("UPDATE cache_policy SET max_bytes=1")
    report = value("maintain", "--cache-root", root, "--cache-ids-file", document(["ok", "legacy", "pairs", "absent"]))
    require((report["status"], report["cacheCount"], report["failedCacheIds"], report["skippedCacheCount"])
            == ("failed", 1, ["ok", "pairs"], 1), f"mixed maintenance {report}")


def linked_plans(root, pages):
    done = subprocess.run([str(HARNESS), "plans", str(root), *pages], capture_output=True,
                          env=ENV, cwd=SCRATCH, timeout=120)
    require(done.returncode == 0 and not done.stderr, f"linked plan observation failed: {done.stderr!r}")
    lines = done.stdout.decode("utf-8").splitlines()
    require(len(lines) >= 6 and lines[0].startswith("SQLite ") and lines[1] == "first"
            and lines.count("continued") == 1 and lines[-1] == "plans complete",
            f"linked plan output malformed: {lines}")
    print(lines[0], flush=True)
    split = lines.index("continued")
    for label, details in (("first", lines[2:split]), ("continued", lines[split+1:-1])):
        require(not any("TEMP B-TREE" in row.upper() for row in details), f"{label} linked sort: {details}")
        access = [row for row in details if re.match(r"(?:SCAN|SEARCH) cache_entries\b", row)]
        operation = "SCAN" if label == "first" else "SEARCH"
        pattern = rf"{operation} cache_entries USING (?:COVERING )?INDEX cache_lru"
        if label == "continued":
            pattern += r" \(\(access_seq,scope,key\)>\(\?,\?,\?\)\)"
        require(len(access) == 1 and re.fullmatch(pattern, access[0]), f"{label} linked access: {details}")
    print("linked eviction plans:", lines[2:split], lines[split+1:-1], flush=True)


def linked_plan_controls(root, pages):
    def rejected(test_root, statements, diagnostic):
        try:
            linked_plans(test_root, statements)
        except SystemExit as error:
            require(diagnostic in str(error), f"incorrect linked-plan refusal: {error}")
            print(error, flush=True)
        else:
            require(False, f"linked plan accepted {diagnostic}")

    first, continued = pages
    require(first.count("ORDER BY access_seq") == 1, "first-read order mutation anchor")
    require(continued.count("(access_seq,scope,key)") == 1, "continuation mutation anchor")
    rejected(root, (first.replace("ORDER BY access_seq", "ORDER BY +access_seq"), continued), "first linked sort")
    rejected(root, (first, continued.replace("(access_seq,scope,key)", "(+access_seq,scope,key)", 1)),
             "continued linked access")

    altered = private("layouts-linked-index")
    shutil.copyfile(root / "plain.cache.sqlite", altered / "plain.cache.sqlite")
    with database(altered / "plain.cache.sqlite") as db:
        db.executescript("DROP INDEX cache_lru; CREATE INDEX cache_lru ON cache_entries(access_seq,key,scope);")
    rejected(altered, pages, "first linked sort")


def layouts():
    """Eviction orders names as bytes: a layout that would not is refused before
    anything changes, and the continuation of a page stays an index range."""
    root = private("layouts")
    table = ("CREATE TABLE cache_entries(scope TEXT{scope} NOT NULL,key TEXT{key} NOT NULL,payload_json TEXT NOT NULL,"
             "fetched_ms INTEGER NOT NULL,revision TEXT NOT NULL,byte_count INTEGER NOT NULL,access_seq INTEGER NOT NULL,"
             "{extra}PRIMARY KEY({primary}));")

    bound = ("CREATE TABLE durable_bindings(scope TEXT NOT NULL,key TEXT NOT NULL,value TEXT NOT NULL,"
             "{extra}PRIMARY KEY(scope,key));")

    def build(name, scope="", key="", primary="scope,key", index="", encoding="", extra="",
              policy_extra="", binding_extra=None):
        with database(root / f"{name}.cache.sqlite") as db:
            db.executescript(
                encoding + "PRAGMA application_id=1380533064; PRAGMA user_version=1;"
                "CREATE TABLE cache_policy(id INTEGER PRIMARY KEY,ttl_seconds INTEGER NOT NULL,max_bytes INTEGER NOT NULL,sequence INTEGER NOT NULL"
                + policy_extra + ");"
                "INSERT INTO cache_policy VALUES(1,86400,10000,1);"
                + table.format(scope=scope, key=key, primary=primary, extra=extra) + index
                + ("" if binding_extra is None else bound.format(extra=binding_extra)))
            db.execute("INSERT INTO cache_entries VALUES('s','a','42',?,?,514,1)", (int(time.time() * 1000), "a" * 64))
        os.chmod(root / f"{name}.cache.sqlite", 0o644)

    lru = "CREATE INDEX cache_lru ON cache_entries"
    for name, change in (
            ("nocase-key", {"key": " COLLATE NOCASE"}),
            ("nocase-scope", {"primary": "scope COLLATE NOCASE,key"}),
            ("nocase-column", {"scope": " COLLATE NOCASE", "primary": "scope COLLATE BINARY,key"}),
            ("nocase-key-column", {"key": " COLLATE NOCASE", "primary": "scope,key COLLATE BINARY"}),
            ("descending-key", {"primary": "scope,key DESC"}),
            ("folded-lru", {"index": lru + "(access_seq,scope,key COLLATE NOCASE);"}),
            ("descending-lru", {"index": lru + "(access_seq,scope DESC,key);"}),
            ("partial-lru", {"index": lru + "(access_seq,scope,key) WHERE byte_count>0;"}),
            # table_info leaves generated columns out; the last one looks like
            # the optional protected column.
            ("generated-nocase", {"extra": "extra TEXT COLLATE NOCASE GENERATED ALWAYS AS (key) VIRTUAL,"}),
            ("generated-stored", {"extra": "extra TEXT GENERATED ALWAYS AS (key) STORED,"}),
            ("generated-protected", {"extra": "protected INTEGER NOT NULL GENERATED ALWAYS AS (0) STORED,"}),
            ("generated-sequence", {"extra": "extra INTEGER GENERATED ALWAYS AS (access_seq) VIRTUAL,"}),
            *((f"policy-{kind.lower()}",
               {"policy_extra": f",extra INTEGER GENERATED ALWAYS AS (sequence) {kind}"}) for kind in ("VIRTUAL", "STORED")),
            *((f"binding-{kind.lower()}",
               {"binding_extra": f"extra TEXT GENERATED ALWAYS AS (value) {kind},"}) for kind in ("VIRTUAL", "STORED")),
            ("wide", {"encoding": "PRAGMA encoding='UTF-16le';"})):
        build(name, **change)
        refused(root, name)
    # Every spelling SQLite reads as binary is the same legacy layout.
    for name, change in (("plain", {}), ("spelled", {"key": " COLLATE BINARY"}),
                         ("spaced", {"key": " COLLATE  BINARY"}), ("quoted", {"scope": ' COLLATE "BINARY"'}),
                         ("cased", {"scope": " collate BiNaRy", "key": " Collate binary"}),
                         ("bound", {"binding_extra": ""})):
        build(name, **change)
        require(keys(root, name) == ["a"], f"{name} layout was refused")

    # The statements eviction prepares, planned on the index admission created.
    source = (Path(__file__).resolve().parents[2] / "odin/cache/evict_darwin.odin").read_text()
    pages = re.findall(r'"(SELECT [^"]*ORDER BY access_seq[^"]*)"', source)
    require(len(pages) == 2 and sum("?4" in sql for sql in pages) == 1, f"page statements {pages}")
    pages.sort(key=lambda sql: "?4" in sql)
    value("prune", "plain", "--cache-root", root)  # commits the created index
    with database(root / "plain.cache.sqlite") as db:
        for sql in pages:
            continued = "?4" in sql
            plan = " ".join(row[3] for row in db.execute("EXPLAIN QUERY PLAN " + sql,
                                                          (0, "s", "a", 64) if continued else (64,)))
            require("cache_lru" in plan and "TEMP B-TREE" not in plan, f"page plan {plan}")
            require(not continued or "(access_seq,scope,key)>(?,?,?)" in plan, f"continuation range {plan}")
    linked_plan_controls(root, pages)
    linked_plans(root, pages)


def recovery():
    root = private("recovery")
    put(root, "wal", "old", "1")
    main = root / "wal.cache.sqlite"
    with database(main) as db:
        require(db.execute("PRAGMA journal_mode=WAL").fetchone()[0] == "wal", "clean WAL")
    put(root, "wal", "new", "2")
    with database(main) as db:
        require(db.execute("PRAGMA journal_mode").fetchone()[0] == "delete", "returned to DELETE")
    wal, shm = (root / f"wal.cache.sqlite{s}" for s in ("-wal", "-shm"))
    with database(main) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("PRAGMA wal_autocheckpoint=0")
        before = main.read_bytes()
        db.execute("INSERT INTO cache_entries SELECT scope,'wal-row',payload_json,fetched_ms,revision,byte_count,access_seq,protected FROM cache_entries WHERE key='old'")
        frames, index = wal.read_bytes(), shm.read_bytes()
    require(frames, "no committed frames")
    for path, data in ((main, before), (wal, frames), (shm, index)):
        path.write_bytes(data)
        os.chmod(path, 0o600)
    require(keys(root, "wal") == ["new", "old", "wal-row"], "committed WAL rows survive")
    require(not wal.exists(), "WAL removed")
    require(not list(root.glob(".probe-*")), "probe copy left behind")
    journal = root / "wal.cache.sqlite-journal"
    journal.write_bytes(b"")
    os.chmod(journal, 0o600)
    put(root, "wal", "after", "3")
    require("after" in keys(root, "wal"), "empty journal")


def contention():
    root = private("contention")
    put(root, "locked", "first", "1")
    before = (root / "locked.cache.sqlite").read_bytes()
    fd = os.open(root / ".cache-open.lock", os.O_RDWR)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        put(root, "locked", "second", "2", code=1)
    finally:
        os.close(fd)
    with database(root / "locked.cache.sqlite") as db:
        db.execute("BEGIN IMMEDIATE")
        put(root, "locked", "second", "2", code=1)
        report = value("maintain", "--cache-root", root, "--cache-ids-file", document(["locked"]))
        require(report["status"] == "deferred", "busy cache is deferred")
        db.execute("ROLLBACK")
    require((root / "locked.cache.sqlite").read_bytes() == before, "excluded writer changed bytes")
    put(root, "locked", "second", "2")
    require(keys(root, "locked") == ["first", "second"], "retry and readback")


def crashes():
    root = private("crash")
    for mode, cache, kept in (("fault-publish", "crash", []), ("fault-commit", "staged", ["kept"])):
        done = subprocess.run([str(HARNESS), mode, str(root)], capture_output=True, env=ENV, timeout=120)
        require(done.returncode == 86, f"{mode} exit {done.returncode} {done.stderr[-400:]}")
        require((root / f"{cache}.cache.sqlite").exists() == (mode == "fault-commit"), mode + " publication")
        require(keys(root, cache) == kept, mode + " uncommitted rows are invisible")
        put(root, cache, "retry", "1", scope="s")
        require(keys(root, cache) == sorted(kept + ["retry"]), mode + " retry")


def lost_output():
    root = private("lost")
    read, write = os.pipe()
    os.close(read)
    try:
        done = subprocess.run([str(NOKO), "cache", "keys", "c", "--cache-root", str(root), "--scope", "s"],
                              stdout=write, stderr=subprocess.PIPE, env=ENV, timeout=120)
    finally:
        os.close(write)
    require(done.returncode == 1 and b"writing the result failed" in done.stderr, f"lost output {done.returncode}")
    require((root / "c.cache.sqlite").is_file(), "committed state is kept")


def main():
    HOME.mkdir(mode=0o700)
    FILES.mkdir(mode=0o700)
    groups = {g.__name__: g for g in (grammar, boundaries, output_budget, batches, refusals, historical, layouts,
                                      recovery, contention, crashes, lost_output)}
    names = sys.argv[4:]
    if names:
        unknown = [name for name in names if name not in groups]
        require(not unknown, f"unknown groups {unknown}")
        for name in names:
            groups[name]()
    else:
        default = HOME / ".noko/nokoapp/cache"
        catalog((), default)
        require(default.stat().st_mode & 0o777 == 0o700, "default root mode")
        explicit = SCRATCH / "explicit"
        catalog(("--cache-root", explicit), explicit)
        for group in groups.values():
            group()
    print("cache CLI checks ok")


if __name__ == "__main__":
    main()
