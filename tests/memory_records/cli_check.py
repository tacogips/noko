"""Real `noko memory` record processes over private on-disk databases.

Arguments: the checked or optimized binary, five fault builds (commit, access,
exit_before_commit, publish, exit_before_publish) and a private scratch
directory. Every fixture is synthetic. SQLite contents are inspected and
damaged independently with the Python sqlite3 module.
"""
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys

NOKO, F_COMMIT, F_ACCESS, F_EXIT, F_PUBLISH, F_EXIT_PUBLISH = sys.argv[1:7]
SCRATCH = Path(sys.argv[7]).resolve()
ENV = {"PATH": "/usr/bin:/bin"}
TOP = 2**63 - 1
RAW_USAGE = b"noko: error: invalid memory arguments, see noko memory --help\n"
ORDER = ["recordId", "memoryId", "workflowId", "nodeId", "registeredAt", "tags", "relatedRecordIds", "files", "payload"]
STAMP = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z\Z")
EMPTY = b'{"records":[]}\n'


def check(ok, detail):
    if not ok:
        raise AssertionError(detail)


def compact(value, sort=True):
    return json.dumps(value, sort_keys=sort, separators=(",", ":"), ensure_ascii=False)


def private(name):
    path = SCRATCH / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def argv(verb, root, *rest, workflow="w", memory="m"):
    scope = [] if workflow is None else ["--workflow-id", workflow]
    return ["memory", verb, memory, "--memory-root", str(root), *scope, *map(str, rest)]


def run(args, binary=NOKO, stdin=None):
    kwargs = {"input": b""} if stdin is None else {"stdin": stdin}
    return subprocess.run([binary, *args], capture_output=True, env=ENV, timeout=60, **kwargs)


def ok(args, binary=NOKO):
    result = run(args, binary)
    check(result.returncode == 0 and result.stderr == b"", (args, result.returncode, result.stderr))
    check(result.stdout.endswith(b"\n") and result.stdout.count(b"\n") == 1, result.stdout)
    return result.stdout


def fails(args, code=1, needle="", binary=NOKO):
    result = run(args, binary)
    check(result.returncode == code and result.stdout == b"" and needle.encode() in result.stderr,
          (str(args)[:300], result.returncode, result.stdout[:200], result.stderr))
    check(len(result.stderr) < 200, result.stderr)


def record(line):
    value = json.loads(line)
    check(list(value) == ORDER and compact(value, sort=False).encode() + b"\n" == line, line)
    check(STAMP.match(value["registeredAt"]), value["registeredAt"])
    return value


def save(root, *rest, payload="null", **kw):
    return record(ok(argv("save", root, "--payload-json", payload, *rest, **kw)))


def update(root, rid, *rest, payload="null", **kw):
    return record(ok(argv("update", root, "--record-id", rid, "--payload-json", payload, *rest, **kw)))


def records(root, *rest, verb="load", **kw):
    line = ok(argv(verb, root, *rest, **kw))
    value = json.loads(line)
    check(compact(value).encode() + b"\n" == line, "query output is not recursively sorted")
    return value["records"]


def ids(root, *rest, **kw):
    return [r["recordId"] for r in records(root, *rest, **kw)]


def files_of(root):
    out = {}
    for path in sorted(root.iterdir()):
        st = path.lstat()
        data = path.read_bytes() if path.is_file() else b""
        out[path.name] = (st.st_mode, data)
    return out


def sql(root, statement, args=(), memory="m"):
    con = sqlite3.connect(root / f"{memory}.sqlite", isolation_level=None)
    try:
        return con.execute(statement, args).fetchall()
    finally:
        con.close()


def dump(root):
    con = sqlite3.connect(root / "m.sqlite", isolation_level=None)
    try:
        return "\n".join(con.iterdump())
    finally:
        con.close()


def bulk(root, count, payload=None, workflow="w", tags=("bulk",), stamp="2030-01-01T00:00:00.000000Z"):
    """Insert rows that satisfy every persisted invariant."""
    con = sqlite3.connect(root / "m.sqlite", isolation_level=None)
    try:
        last = con.execute("select last_id from identity").fetchone()[0]
        con.execute("begin")
        for rid in range(last + 1, last + count + 1):
            body = compact(payload)
            snapshot = compact({"files": [], "memoryId": "m", "nodeId": None, "payload": payload, "recordId": rid,
                                "registeredAt": stamp, "relatedRecordIds": [], "tags": list(tags), "workflowId": workflow})
            con.execute("insert into records values(?,?,null,?,?,?,'[]','[]')", (rid, workflow, stamp, body, compact(list(tags))))
            con.execute("insert into versions values(?,1,null,?)", (rid, snapshot))
            con.execute("insert into heads values(?,1,1,1)", (rid,))
        con.execute("update identity set last_id=?", (last + count,))
        con.execute("commit")
    finally:
        con.close()


def round_trip():
    root = private("round")
    payload = '{"z":1,"a":{"y":2,"b":"é"}}'
    first = save(root, "--node-id", "n", "--tag", "b", "--tag=é", "--tag", "b", "--file", "x", "--file=y", payload=payload)
    check(first["recordId"] == 1 and first["memoryId"] == "m" and first["nodeId"] == "n", first)
    check(first["tags"] == ["b", "é", "b"] and first["files"] == ["x", "y"], first)
    check(compact(first["payload"], sort=False) == '{"a":{"b":"é","y":2},"z":1}', first)
    st = (root / "m.sqlite").lstat()
    check(st.st_mode & 0o7777 == 0o600 and st.st_nlink == 1 and os.listdir(root) == ["m.sqlite"], "private publication")
    second = save(root, "--related-id", 1, "--related-id", 1, "--tag", "a", payload='"second"')
    check(second["recordId"] == 2 and second["relatedRecordIds"] == [1, 1] and second["nodeId"] is None, second)

    kept = update(root, 1, "--related-id", 1, payload='{"v":2}')
    check(kept["files"] == ["x", "y"] and kept["tags"] == [] and kept["relatedRecordIds"] == [1], kept)
    for field in ("nodeId", "registeredAt", "recordId", "workflowId"):
        check(kept[field] == first[field], field)
    check(update(root, 1, "--clear-files")["files"] == [], "clear")
    check(update(root, 1, "--file", "z", "--tag", "b", "--tag", "c")["files"] == ["z"], "replace")
    update(root, 1, "--tag", "b", "--tag", "c")

    check(sql(root, "select version,parent from versions where record_id=1 order by version") ==
          [(1, None), (2, 1), (3, 2), (4, 3), (5, 4)], "every accepted write adds one version")
    check(sql(root, "select current,last,revision from heads where record_id=1") == [(5, 5, 5)], "head")
    check(sql(root, "select application_id,user_version from pragma_application_id,pragma_user_version") == [(0x4E4B5243, 1)], "stamp")

    before = sql(root, "select count(*) from access")[0][0]
    check(ids(root) == [2, 1], "newest first")
    check(sql(root, "select record_id from access order by seq")[before:] == [(2,), (1,)], "one reference per selected record")
    check(len({row[0] for row in sql(root, "select referenced_at from access")}) == 1, "one clock sample")
    check(ok(argv("tags", root)) == b'{"tags":["a","b","c"]}\n', "tags")
    check(ok(argv("related-ids", root)) == b'{"relatedIds":[1]}\n', "related ids")
    check(ok(argv("tags", root, "--limit", 1)) == b'{"tags":["a"]}\n', "projection after paging")
    meta = ok(argv("metadata", root, workflow=None))
    check(meta == (compact({"databasePath": str(root / "m.sqlite"), "memoryId": "m"}) + "\n").encode(), meta)

    check(ids(root, "--tag", "a", "--tag", "c") == [2, 1], "any tag")
    check(ids(root, "--tag", "a", "--related-id", 1) == [2], "tag and related")
    check(ids(root, "--tag", "c", "--related-id", 99) == [], "both groups")
    check(ids(root, "--record-id", 1) == [1] and ids(root, "--record-id", 1, "--tag", "a") == [], "filtered id miss")
    check(ids(root, "--record-id", 99) == [] and ids(root, workflow="other") == [], "absent and foreign")
    check(ids(root, "--record-id", 1, workflow="other") == [], "foreign record id")


def search_and_patterns():
    root = private("search")
    save(root, payload='{"text":"abc abc","日本":"語"}')
    save(root, payload='{"z":1,"a":{"y":2,"b":3}}')
    for pattern, want in (("abc", [1]), ("ABC", []), ("abc abc", [1]), ("日本", [1]), ("b", [2, 1]), ("y", [2]), ("zzz", [])):
        check(ids(root, "--match", pattern, verb="search") == want, pattern)
    check(ids(root, "--match", "zzz", "--match", "text") == [1], "any pattern")
    for pattern in ("[", "a*", "a.b", "(?=abc)", r"(abc) \1", "{", '"'):
        fails(argv("search", root, f"--match={pattern}"), 2)
    for payload in ('{"a":1,"\\u0061":2}', "[1,]", "1.5", "1e2", str(TOP + 1), '"\\ud800"', "{} {}", "nope", "[" * 65 + "]" * 65):
        fails(argv("save", root, "--payload-json", payload), 2)
    check(save(root, payload=str(TOP))["payload"] == TOP, "largest integer")


def refusals():
    root = private("refusals")
    save(root)
    before = files_of(root)
    base = argv("save", root, "--payload-json", "null")
    query = argv("load", root)
    bad = [
        [*base, "--payload-file", "/dev/null"], [*base, "--all-workflows"], [*base, "--registered-at", "x"],
        [*base, "--history-retention", "1"], [*base, "--record-id", "1"], [*base, "--clear-files"], [*base, "extra"],
        [*base, "--unknown"], [*base, "--tag"], [*base, "--tag", "--file"], [*base, "--tag="], [*base, "--tag", " "],
        [*base, "--related-id", "0"], [*base, "--related-id", "01"], [*base, "--payload-json", "1"],
        [*query, "--offset", "1"], [*query, "--sort", "id"], [*query, "--payload-json", "null"], [*query, "--node-id", "n"],
        [*query, "--limit", "0"], [*query, "--limit", "101"], [*query, "--max-payload-bytes", "1000001"],
        [*argv("tags", root), "--tag", "x"], [*argv("related-ids", root), "--match", "x"],
        argv("metadata", root), argv("save", root), argv("load", root, workflow=None),
        argv("load", root, memory="../m"), argv("load", root, memory="m.x"), argv("load", "relative"),
    ]
    stdin_path = SCRATCH / "unread"
    stdin_path.write_bytes(b"unread input")
    missing = SCRATCH / "never-created"
    for args in bad + [[a if a != str(root) else str(missing) for a in args] for args in bad]:
        with stdin_path.open("rb") as handle:
            result = run(args, stdin=handle)
            check(result.returncode == 2 and result.stdout == b"", (args, result))
            check(os.lseek(handle.fileno(), 0, os.SEEK_CUR) == 0, "stdin was consumed")
    mixed = [
        ["memory", "update"],
        ["memory", "update", "m", "--store", str(root), "--memory-root", str(root)],
        [*argv("update", root, "--record-id", 1), "--payload-json", "1", "--expected", "1"],
        ["memory", "update", "--store", str(root), "--scope", "w"],
    ]
    for args in mixed:
        result = run(args)
        check(result.returncode == 2 and result.stderr == RAW_USAGE and result.stdout == b"", (args, result))
    for verb in ("save", "load", "search", "tags", "related-ids", "metadata"):
        check(run(["memory", verb, "--help"]).stdout.startswith(f"Usage: noko memory {verb} ID".encode()), verb)
    check(b"--expected" in ok_help(["memory", "update", "--help"]), "raw update help is preserved")
    check(files_of(root) == before and not missing.exists(), "a refusal touched storage")


def ok_help(args):
    result = run(args)
    check(result.returncode == 0 and result.stderr == b"", result)
    return result.stdout


def raw_and_records_coexist():
    records_root, raw = private("coexist"), private("coexist-raw")
    rid = save(records_root)["recordId"]
    flags = ["--store", str(raw), "--scope", "w", "--key", "k"]
    for verb, expected, delivery, value in (("put", "0", "d1", b"alpha"), ("update", "1", "d2", b"beta")):
        result = subprocess.run([NOKO, "memory", verb, *flags, "--expected", expected, "--delivery", delivery],
                                input=value, capture_output=True, env=ENV, timeout=60)
        check(result.returncode == 0, result)
    check(run(["memory", "get", *flags]).stdout == b"beta", "raw value")
    check(run(["memory", "diff", *flags, "--from", "1", "--to", "2"]).stdout.endswith(b"changed\n"), "raw diff")
    check(run(["memory", "history", *flags]).returncode == 0, "raw history")
    update(records_root, rid, payload="null")
    check(sorted(os.listdir(raw)) != sorted(os.listdir(records_root)), "separate stores")
    before = files_of(raw)
    shutil.copy(raw / "memory.sqlite", records_root / "raw.sqlite")
    fails(argv("load", records_root, memory="raw"), 1, "incompatible")
    check(files_of(raw) == before, "raw store changed")


def ownership():
    root = private("owners")
    save(root, payload='"mine"')
    save(root, payload='"theirs"', workflow="other")
    before = files_of(root)
    fails(argv("update", root, "--record-id", 1, "--payload-json", "1", workflow="other"), 1, "owned elsewhere")
    fails(argv("update", root, "--record-id", 9, "--payload-json", "1"), 1, "not found")
    for link in (2, 99):
        fails(argv("save", root, "--payload-json", "1", "--related-id", link), 1, "does not resolve")
        fails(argv("update", root, "--record-id", 1, "--payload-json", "1", "--related-id", link), 1, "does not resolve")
    check(files_of(root) == before, "a refused write changed storage")
    check(update(root, 1, "--related-id", 1)["relatedRecordIds"] == [1], "self link")
    check(sql(root, "select last_id from identity") == [(2,)], "refusals allocate nothing")

    empty = private("absent")
    check(ok(argv("load", empty)) == EMPTY and ok(argv("tags", empty)) == b'{"tags":[]}\n', "absent queries")
    check(ok(argv("related-ids", empty)) == b'{"relatedIds":[]}\n', "absent links")
    absent = compact({"databasePath": str(empty / "m.sqlite"), "memoryId": "m"}) + "\n"
    check(ok(argv("metadata", empty, workflow=None)) == absent.encode(), "absent metadata")
    fails(argv("update", empty, "--record-id", 1, "--payload-json", "1"), 1, "not found")
    fails(argv("save", empty, "--payload-json", "1", "--related-id", 1), 1, "does not resolve")
    check(os.listdir(empty) == [], "accidental creation")


def isolation():
    root = private("isolation")
    save(root, "--tag", "shared", "--tag", "mine", payload='"a"')
    save(root, "--tag", "shared", "--tag", "theirs", payload='"b"', workflow="other")
    update(root, 1, "--tag", "shared", "--tag", "mine", "--related-id", 1)
    update(root, 2, "--tag", "shared", "--tag", "theirs", "--related-id", 2, workflow="other")
    check(ok(argv("tags", root)) == b'{"tags":["mine","shared"]}\n', "foreign tags leak")
    check(ok(argv("related-ids", root)) == b'{"relatedIds":[1]}\n', "foreign links leak")
    check(ids(root, "--tag", "shared") == [1] and ids(root, "--tag", "theirs") == [], "tag crosses workflows")
    check(ids(root, "--related-id", 2) == [] and ids(root, "--match", "b", verb="search") == [], "filter crosses workflows")


def many(flag, value, count):
    # Raw argument vectors bypass argv(), so render integer IDs here; other types still fail in subprocess.
    text = str(value) if type(value) is int else value
    return [part for _ in range(count) for part in (flag, text)]


def argument_bounds():
    longest = private("longest")
    name = "n" * 128
    wide = "é" * 128
    save(longest, "--node-id", wide, "--tag", wide, workflow=wide, memory=name)
    check(ids(longest, workflow=wide, memory=name) == [1], "longest names")

    root = private("bounds")
    save(root)
    full = save(root, *many("--tag", "t", 128), *many("--related-id", 1, 128), *many("--file", "f", 128))
    check(len(full["tags"]) == len(full["relatedRecordIds"]) == len(full["files"]) == 128, "largest lists")
    check(ids(root, *many("--match", "null", 32)) == [2, 1], "most patterns")
    check(ids(root, "--match", "x" * 1024) == [], "longest pattern")
    before = files_of(root)
    write = argv("save", root, "--payload-json", "null")
    for extra in (many("--tag", "t", 129), many("--related-id", 1, 129), many("--file", "f", 129),
                  ["--tag", wide + "a"], ["--node-id", wide + "a"], ["--file", "f" * 1025]):
        fails([*write, *extra], 2)
    fails(argv("load", root, *many("--match", "a", 33)), 2)
    fails(argv("load", root, "--match", "x" * 1025), 2)
    fails(argv("load", root, workflow=wide + "a"), 2)
    fails(argv("load", root, memory=name + "n"), 2)
    check(files_of(root) == before, "a refused bound touched storage")

    reordered = ["memory", "save", "--payload-json=-1", f"--memory-root={root}", "--tag=a=b", "--workflow-id=w", "m"]
    made = record(ok(reordered))
    check(made["payload"] == -1 and made["tags"] == ["a=b"], made)


def step_errors():
    """A damaged B-tree page fails a real prepare or step after validation."""
    for name in ("records", "records_scope", "access"):
        root = private("page-" + name)
        save(root)
        page = sql(root, "select rootpage from sqlite_master where name=?", (name,))[0][0]
        size = sql(root, "pragma page_size")[0][0]
        with (root / "m.sqlite").open("r+b") as handle:
            handle.seek((page - 1) * size)
            handle.write(b"\xff" * size)
        before = files_of(root)
        fails(argv("load", root), 1, "data is invalid")
        check(files_of(root) == before, "a failed step changed " + name)


def ties_and_limits():
    root = private("ties")
    save(root)
    bulk(root, 9)
    check(ids(root, "--limit", 3) == [10, 9, 8], "numeric ties")
    check(ids(root) == [10, 9, 8, 7, 6, 5, 4, 3, 2, 1], "ten above two")

    rows = private("rows")
    save(rows)
    bulk(rows, 999)
    check(ok(argv("load", rows, "--tag", "nomatch")) == EMPTY, "1000 candidates")
    bulk(rows, 1, stamp="2000-01-01T00:00:00.000000Z")
    refs = sql(rows, "select count(*) from access")
    fails(argv("load", rows, "--tag", "nomatch"), 1, "limit exceeded")
    check(sql(rows, "select count(*) from access") == refs, "failed scan recorded references")
    check(len(ids(rows)) == 30 and len(ids(rows, "--limit", 100)) == 100, "early stop before row 1001")

    size = private("bytes")
    save(size)
    bulk(size, 10, payload="x" * 999_000)
    check(ok(argv("load", size, "--tag", "nomatch")) == EMPTY, "below the byte budget")
    bulk(size, 1, payload="x" * 999_000)
    fails(argv("load", size, "--tag", "nomatch"), 1, "limit exceeded")
    check(ids(size, "--record-id", 2) == [2], "record selection precedes the scan")

    big = private("row")
    save(big)
    bulk(big, 1, payload="x" * 1_000_000)
    fails(argv("load", big), 1, "limit exceeded")

    ceiling = private("ceiling")
    files = [f"--file={'f' * 1024}"] * 128
    fails(argv("save", ceiling, "--payload-json", '"' + "x" * 870_000 + '"', *files), 1, "limit exceeded")
    check(os.listdir(ceiling) == [], "refused creation left files")
    check(save(ceiling, *files, payload='"' + "x" * 800_000 + '"')["recordId"] == 1, "below the row ceiling")

    payload = private("payload")
    save(payload, "--tag", "t", payload='"abcdef"')
    fails(argv("load", payload, "--max-payload-bytes", 7), 1, "limit exceeded")
    check(ids(payload, "--max-payload-bytes", 8) == [1], "exact payload bound")
    check(ok(argv("load", payload, "--max-payload-bytes", 1, "--tag", "other")) == EMPTY, "filtered oversized")


def damaged():
    template = private("template")
    save(template, "--tag", "t", payload='{"a":1,"b":2}')
    update(template, 1, payload='{"a":1,"b":2}')
    save(template, payload="1")

    def copy(name):
        root = private(name)
        shutil.copy(template / "m.sqlite", root / "m.sqlite")
        return root

    def refused(root, needle, memory="m", writes=True):
        before = files_of(root)
        fails(argv("load", root, memory=memory), 1, needle)
        if writes:
            fails(argv("save", root, "--payload-json", "1", memory=memory), 1, needle)
        check(files_of(root) == before, f"{root.name} changed")

    corrupt = {
        "noncanonical": "update records set payload='{\"b\":2,\"a\":1}' where id=1",
        "badtags": "update records set tags='[1' where id=1",
        "snapshot": "update records set payload='7' where id=1",
        "highwater": "update heads set current=1,last=1 where record_id=1",
        "missinghead": "update heads set current=9,last=9 where record_id=1",
        "badtime": "update records set registered_at='0yesterday' where id=1",
    }
    for name, statement in corrupt.items():
        root = copy(name)
        sql(root, statement)
        refused(root, "invalid", writes=False)
        fails(argv("update", root, "--record-id", 1, "--payload-json", "1"), 1, "invalid")
        check(sql(root, "select count(*) from access") == [(0,)], "a failed page kept references")
        check(ids(root, "--limit", 1) == [2], "early stop never reads the damaged row")

    foreign = {
        "appid": "pragma application_id=7",
        "userversion": "pragma user_version=2",
        "trigger": "create trigger x after insert on access begin select 1; end",
        "view": "create view x as select 1",
        "table": "create table x (y)",
        "index": "create index x on records(payload)",
        "noindex": "drop index records_scope",
    }
    for name, statement in foreign.items():
        root = copy(name)
        sql(root, statement)
        refused(root, "incompatible")
    for name, data in (("empty", b""), ("garbage", b"not a database" * 64)):
        root = private(name)
        (root / "m.sqlite").write_bytes(data)
        os.chmod(root / "m.sqlite", 0o600)
        refused(root, "incompatible")
    for name, version in (("rust7", 7), ("rust8", 8), ("preindex", 8)):
        root = private(name)
        con = sqlite3.connect(root / "m.sqlite", isolation_level=None)
        con.execute("create table memory_entries(id integer primary key, workflow_id text not null, data text not null)")
        con.execute(f"pragma user_version={version}")
        con.close()
        os.chmod(root / "m.sqlite", 0o600)
        refused(root, "incompatible")
    spoofed = copy("spoofed")
    sql(spoofed, "drop index records_scope")
    sql(spoofed, "create index records_scope on records(workflow)")
    refused(spoofed, "incompatible")
    identity = copy("identity")
    os.rename(identity / "m.sqlite", identity / "other.sqlite")
    refused(identity, "incompatible", memory="other")

    exhausted = copy("lastid")
    sql(exhausted, "update identity set last_id=?", (TOP,))
    fails(argv("save", exhausted, "--payload-json", "1"), 1, "exhausted")
    for column in ("last", "revision"):
        root = copy("head-" + column)
        sql(root, f"update heads set {column}=? where record_id=1", (TOP,))
        before = dump(root)
        fails(argv("update", root, "--record-id", 1, "--payload-json", "1"), 1, "exhausted")
        check(dump(root) == before, "exhaustion changed state")


def paths():
    good = private("paths")
    save(good)

    def unsafe(root, **kw):
        fails(argv("load", root, **kw), 1, "not private")
        fails(argv("save", root, "--payload-json", "1", **kw), 1, "not private")

    link = SCRATCH / "rootlink"
    link.symlink_to(good)
    unsafe(link)
    unsafe(f"{good}/../paths")
    unsafe(f"{good}/")
    unsafe(SCRATCH / "nowhere")
    wide = private("wide")
    os.chmod(wide, 0o755)
    unsafe(wide)
    for name in ("filelink", "hardlink", "mode", "journal"):
        root = private(name)
        target = root / "m.sqlite"
        if name == "filelink":
            target.symlink_to(good / "m.sqlite")
        elif name == "hardlink":
            shutil.copy(good / "m.sqlite", root / "original")
            os.link(root / "original", target)
        else:
            shutil.copy(good / "m.sqlite", target)
            if name == "mode":
                os.chmod(target, 0o644)
            else:
                (root / "m.sqlite-journal").symlink_to(good / "m.sqlite")
        before = files_of(root)
        unsafe(root)
        check(files_of(root) == before, name)
    wal = private("wal")
    shutil.copy(good / "m.sqlite", wal / "m.sqlite")
    (wal / "m.sqlite-wal").touch(mode=0o600)
    os.chmod(wal / "m.sqlite-wal", 0o600)
    fails(argv("load", wal), 1, "incompatible")


def locks():
    root = private("locks")
    save(root)
    before = files_of(root)
    handle = os.open(root, os.O_RDONLY)
    try:
        fcntl.flock(handle, fcntl.LOCK_EX)
        fails(argv("save", root, "--payload-json", "1"), 1, "locked")
    finally:
        os.close(handle)
    con = sqlite3.connect(root / "m.sqlite", isolation_level=None)
    try:
        con.execute("begin exclusive")
        fails(argv("load", root), 1, "locked")
    finally:
        con.close()
    check(files_of(root) == before, "contention changed storage")


def parallel(commands):
    procs = [subprocess.Popen([NOKO, *c], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV) for c in commands]
    out = []
    for proc in procs:
        stdout, stderr = proc.communicate(timeout=60)
        check(proc.returncode == 0 and stderr == b"", (proc.returncode, stderr))
        out.append(json.loads(stdout))
    return out


def concurrency():
    root = private("race")
    made = parallel([argv("save", root, "--payload-json", i) for i in range(8)])
    check(sorted(r["recordId"] for r in made) == list(range(1, 9)), "unique ids from racing creators")
    check(os.listdir(root) == ["m.sqlite"], "scratch remains")
    other = sql(root, "select * from records where id<>1 order by id")
    pair = '{"left":%d,"right":%d}'
    update(root, 1, payload=pair % (0, 0))
    mixed = []
    for i in range(1, 9):
        mixed.append(argv("update", root, "--record-id", 1, "--payload-json", pair % (i, i)))
        mixed.append(argv("load", root, "--record-id", 1))
    for result in parallel(mixed):
        for item in result.get("records", [result]):
            check(item["payload"]["left"] == item["payload"]["right"], "torn page")
    check(sql(root, "select version,parent from versions where record_id=1 order by version") ==
          [(1, None)] + [(v, v - 1) for v in range(2, 11)], "complete version chain")
    check(sql(root, "select * from records where id<>1 order by id") == other, "unrelated rows changed")


def faults():
    root = private("faults")
    save(root, payload='"kept"')
    save(root, payload='"also"')
    before = dump(root)
    write = argv("save", root, "--payload-json", "1")
    change = argv("update", root, "--record-id", 1, "--payload-json", "1")
    for args in (write, change, argv("load", root)):
        fails(args, 1, "io failed", binary=F_COMMIT)
        check(dump(root) == before, "failed commit changed state")
    fails(argv("load", root), 1, "io failed", binary=F_ACCESS)
    check(dump(root) == before, "partial references remain")
    for args in (write, change):
        result = run(args, binary=F_EXIT)
        check(result.returncode == 86 and result.stdout == b"", result)
        check(ids(root, "--tag", "none") == [] and dump(root) == before, "interrupted write is visible")

    fresh = private("publish")
    fails(argv("save", fresh, "--payload-json", "1"), 1, "io failed", binary=F_PUBLISH)
    check(os.listdir(fresh) == [], "failed publication left files")
    fails(argv("save", fresh, "--payload-json", "1"), 1, "io failed", binary=F_COMMIT)
    check(os.listdir(fresh) == [], "failed initialization left files")
    result = run(argv("save", fresh, "--payload-json", "1"), binary=F_EXIT_PUBLISH)
    check(result.returncode == 86 and result.stdout == b"" and not (fresh / "m.sqlite").exists(), result)
    check(save(fresh)["recordId"] == 1, "recovery after interrupted creation")

    closed_read, closed_write = os.pipe()
    os.close(closed_read)
    result = subprocess.run([NOKO, *write], stdout=closed_write, stderr=subprocess.PIPE, env=ENV, timeout=60)
    os.close(closed_write)
    check(result.returncode == 1 and b"after the change was committed" in result.stderr, result)


for case in (round_trip, search_and_patterns, refusals, raw_and_records_coexist, ownership, isolation,
             argument_bounds, ties_and_limits, step_errors, damaged, paths, locks, concurrency, faults):
    case()
    print("ok", case.__name__, flush=True)
print("memory record CLI checks ok")
