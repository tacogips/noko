"""Real `noko memory` version processes over private on-disk databases.

Arguments: the checked or optimized binary, four fault builds (commit,
projection, edges, exit_before_commit) and a private scratch directory. Every
fixture is synthetic. SQLite contents are inspected and damaged independently
with the Python sqlite3 module.
"""
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys

NOKO, F_COMMIT, F_PROJECTION, F_EDGES, F_EXIT = sys.argv[1:6]
SCRATCH = Path(sys.argv[6]).resolve()
ENV = {"PATH": "/usr/bin:/bin"}
TOP = 2**63 - 1
RAW_USAGE = b"noko: error: invalid memory arguments, see noko memory --help\n"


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


def argv(verb, root, *rest):
    return ["memory", verb, "m", "--memory-root", str(root), *map(str, rest)]


def run(args, binary=NOKO, stdout=subprocess.PIPE):
    return subprocess.run([binary, *args], input=b"", stdout=stdout, stderr=subprocess.PIPE, env=ENV, timeout=60)


def ok(args, binary=NOKO):
    result = run(args, binary)
    check(result.returncode == 0 and result.stderr == b"", (str(args)[:300], result.returncode, result.stderr))
    check(result.stdout.endswith(b"\n") and result.stdout.count(b"\n") == 1, result.stdout[:300])
    return result.stdout


def fails(args, code=1, needle="", binary=NOKO):
    result = run(args, binary)
    check(result.returncode == code and result.stdout == b"" and needle.encode() in result.stderr,
          (str(args)[:300], result.returncode, result.stdout[:200], result.stderr))
    check(len(result.stderr) < 250, result.stderr)


def save(root, payload="null", *rest, workflow="w"):
    return ok(argv("save", root, "--workflow-id", workflow, "--payload-json", payload, *rest)).rstrip(b"\n")


def update(root, rid, payload="null", *rest):
    return ok(argv("update", root, "--workflow-id", "w", "--record-id", rid, "--payload-json", payload, *rest)).rstrip(b"\n")


def versions(verb, root, *rest, rid=1, binary=NOKO):
    return ok(argv(verb, root, "--record-id", rid, *rest), binary)


def refused(verb, root, *rest, rid=1, code=1, needle="", binary=NOKO):
    fails(argv(verb, root, "--record-id", rid, *rest), code, needle, binary)


def line(version, revision, written):
    """The exact restore, undo, redo and show-version output."""
    return b'{"version":%d,"revision":%d,"record":%s}\n' % (version, revision, written)


def page(revision, *entries):
    value = {"versions": [{"record": json.loads(written), "revision": revision, "version": v} for v, written in entries]}
    return (compact(value) + "\n").encode()


def listed(root, *rest, rid=1):
    return [v["version"] for v in json.loads(versions("history", root, *rest, rid=rid))["versions"]]


def connect(root):
    return sqlite3.connect(root / "m.sqlite", isolation_level=None)


def sql(root, statement, args=()):
    con = connect(root)
    try:
        return con.execute(statement, args).fetchall()
    finally:
        con.close()


def dump(root):
    con = connect(root)
    try:
        return "\n".join(con.iterdump())
    finally:
        con.close()


def files_of(root):
    return {p.name: (p.lstat().st_mode, p.read_bytes()) for p in sorted(root.iterdir())}


def retire_args(*, workflow="w", node="n", tags=("a",), head=3, through=3):
    out = ["--workflow-id", workflow, "--node-id", node]
    for tag in tags:
        out += ["--tag", tag]
    return [*out, "--expected-head-version", head, "--through-version", through]


def scoped(root, *rest, payload=("1", "2", "3")):
    """One record with node n and tags a and b at the third version."""
    tags = ["--tag", "a", "--tag", "b"]
    first = save(root, payload[0], "--node-id", "n", *tags, *rest)
    second = update(root, 1, payload[1], *tags)
    third = update(root, 1, payload[2], *tags)
    return first, second, third


def matches(root, written):
    """The visible row, its queries and projections agree with one snapshot."""
    want = json.loads(written)
    got = json.loads(ok(argv("load", root, "--workflow-id", "w", "--record-id", want["recordId"])))["records"]
    check(got == [want], (got, want))
    tags = json.loads(ok(argv("tags", root, "--workflow-id", "w", "--record-id", want["recordId"])))["tags"]
    check(tags == sorted(set(want["tags"])), tags)
    links = json.loads(ok(argv("related-ids", root, "--workflow-id", "w", "--record-id", want["recordId"])))["relatedIds"]
    check(links == sorted(set(want["relatedRecordIds"])), links)
    text = want["payload"]["text"]
    hits = json.loads(ok(argv("search", root, "--workflow-id", "w", "--match", text)))["records"]
    check([r["recordId"] for r in hits] == [want["recordId"]], (text, hits))


def round_trip():
    root = private("round")
    first = save(root, '{"text":"alpha","z":{"y":1,"a":[null,true]}}', "--node-id", "n", "--tag", "t", "--tag", "t", "--file", "x")
    save(root, '{"text":"other"}')
    changed = update(root, 1, '{"text":"beta"}', "--tag", "u", "--related-id", 2, "--related-id", 2, "--clear-files")
    matches(root, changed)

    before = files_of(root)
    check(versions("show-version", root, "--version", 1) == line(1, 2, first), "show first")
    check(versions("show-version", root, "--version", 2) == line(2, 2, changed), "show second")
    check(versions("history", root) == page(2, (2, changed), (1, first)), "history bytes")
    for flags in (["--output", "json"], ["--output=json"]):
        check(versions("history", root, *flags) == page(2, (2, changed), (1, first)), "history json flag")
        check(versions("show-version", root, "--version", 1, *flags) == line(1, 2, first), "show json flag")
    for verb, extra in (("history", []), ("show-version", ["--version", 1]),
                        ("restore-version", ["--version", 1, "--expected-head-version", 2])):
        refused(verb, root, *extra, "--output", "text", code=2)
    check(files_of(root) == before, "a read changed storage")

    for verb, extra, expected in (("undo", ["--expected-head-version", 2], line(1, 3, first)),
                                  ("redo", ["--expected-head-version", 1, "--output", "json"], line(2, 4, changed)),
                                  ("restore-version", ["--version", 1, "--expected-head-version", 2], line(3, 5, first))):
        check(versions(verb, root, *extra) == expected, verb)
        matches(root, expected[expected.index(b'"record":') + 9:-2])
    check(versions("history", root) == page(5, (3, first), (2, changed), (1, first)), "history after restore")
    check(sql(root, "select version,parent from versions where record_id=1 order by version") == [(1, None), (2, 1), (3, 2)], "edges")
    check(sql(root, "select current,last,revision from heads where record_id=1") == [(3, 3, 5)], "head")
    check(sql(root, "select current,last,revision from heads where record_id=2") == [(1, 1, 1)], "unrelated head")
    check(sql(root, "select files from records where id=1") == [('["x"]',)], "files restored")

    references = sql(root, "select count(*) from access")
    versions("history", root)
    versions("show-version", root, "--version", 3)
    check(sql(root, "select count(*) from access") == references, "version reads record no references")

    check(versions("restore-version", root, "--version", 3, "--expected-head-version", 3, "--output=json") == line(4, 6, first),
          "restore current")


def largest_payloads():
    root = private("largest")
    deep = "[" * 64 + "]" * 64
    first = save(root, deep)
    update(root, 1)
    check(versions("restore-version", root, "--version", 1, "--expected-head-version", 2) == line(3, 3, first), "maximum depth")
    wide = private("widest")
    big = save(wide, '"' + "x" * 900_000 + '"')
    update(wide, 1)
    check(versions("undo", wide, "--expected-head-version", 2) == line(1, 3, big), "large payload")


def branches():
    root = private("branches")
    one = save(root, "1")
    save(root, '"other"')
    two = update(root, 1, "2")
    check(versions("undo", root, "--expected-head-version", 2) == line(1, 3, one), "back to one")
    three = update(root, 1, "3")
    ok(argv("update", root, "--workflow-id", "w", "--record-id", 2, "--payload-json", "9"))
    update(root, 1, "4")
    check(versions("undo", root, "--expected-head-version", 4) == line(3, 6, three), "parent of four")
    check(versions("undo", root, "--expected-head-version", 3) == line(1, 7, one), "parent of three")
    check(versions("redo", root, "--expected-head-version", 1) == line(3, 8, three), "greatest direct child")
    check(sql(root, "select version,parent from versions where record_id=1 order by version") ==
          [(1, None), (2, 1), (3, 1), (4, 3)], "branch edges")
    check(versions("show-version", root, "--version", 2) == line(2, 8, two), "other branch stays")
    check(listed(root) == [4, 3, 2, 1], "history includes branches")
    check(listed(root, "--before-version", 4, "--limit", 2) == [3, 2], "bound before limit")
    check(listed(root, rid=2) == [2, 1], "other record")


def paging():
    root = private("paging")
    save(root, "0")
    con = connect(root)
    try:
        stamp = con.execute("select registered_at from records where id=1").fetchone()[0]
        con.execute("begin")
        for version in range(2, 1101):
            snapshot = compact({"files": [], "memoryId": "m", "nodeId": None, "payload": 0, "recordId": 1,
                                "registeredAt": stamp, "relatedRecordIds": [], "tags": [], "workflowId": "w"})
            con.execute("insert into versions values(1,?,?,?)", (version, version - 1, snapshot))
        con.execute("update heads set current=1100,last=1100,revision=1100")
        con.execute("commit")
    finally:
        con.close()
    check(listed(root, "--before-version", 4, "--limit", 2) == [3, 2], "bound applies before limit")
    check(listed(root) == list(range(1100, 1070, -1)), "default limit")
    check(listed(root, "--limit", 1000) == list(range(1100, 100, -1)), "largest limit")
    check(versions("history", root, "--before-version", 1) == b'{"versions":[]}\n', "exhausted page")
    for limit in (0, 1001):
        refused("history", root, "--limit", limit, needle="from 1 through 1000")


def output_bound():
    root = private("output")
    save(root, "0")
    for _ in range(17):
        update(root, 1, '"' + "x" * 960_000 + '"')
    before = files_of(root)
    refused("history", root, needle="limit exceeded")
    check(listed(root, "--limit", 2) == [18, 17], "a bounded page still reads")
    check(files_of(root) == before, "a refused page changed storage")


def retirement():
    root = private("retire")
    scoped(root)
    save(root, '"neighbor"', "--node-id", "n", "--tag", "a")
    ok(argv("update", root, "--workflow-id", "w", "--record-id", 2, "--payload-json", "5", "--tag", "a"))
    neighbor = sql(root, "select * from versions where record_id=2 order by version")
    before = files_of(root)

    full = ["--record-id", 1, *retire_args()]
    missing = private("retire-never-opened") / "absent"
    for flag in ("--record-id", "--workflow-id", "--node-id", "--tag", "--expected-head-version", "--through-version"):
        at = full.index(flag)
        partial = full[:at] + full[at + 2:]
        fails(argv("retire-history", root, *partial), 1, "requires")
        fails(argv("retire-history", missing, *partial), 1, "requires")
    fails(["memory", "retire-history", "m", *map(str, full)], 1, "requires")
    fails(argv("retire-history", "relative", *full), 1, "requires")
    for wrong in (dict(workflow="other"), dict(node="other"), dict(tags=("a", "missing"))):
        refused("retire-history", root, *retire_args(**wrong), needle="scope does not match")
    refused("retire-history", root, *retire_args(head=2), needle="head version conflict")
    refused("retire-history", root, *retire_args(), rid=9, needle="not found")
    check(versions("retire-history", root, *retire_args(), "--dry-run") == b'{"retired":2}\n', "preview count")
    check(files_of(root) == before, "a preview or refusal changed storage")

    check(versions("retire-history", root, *retire_args(tags=("b", "a", "a"))) == b'{"retired":2}\n', "retire")
    check(versions("retire-history", root, *retire_args()) == b'{"retired":0}\n', "retire again")
    check(sql(root, "select version,parent from versions where record_id=1") == [(3, None)], "detached survivor")
    check(sql(root, "pragma foreign_key_check") == [], "foreign keys")
    check(sql(root, "select current,last,revision from heads where record_id=1") == [(3, 3, 3)], "counters preserved")
    check(sql(root, "select * from versions where record_id=2 order by version") == neighbor, "neighbor changed")
    check(listed(root) == [3], "only the survivor")
    for verb, extra in (("show-version", ["--version", 2]), ("restore-version", ["--version", 2, "--expected-head-version", 3]),
                        ("undo", ["--expected-head-version", 3]), ("redo", ["--expected-head-version", 3])):
        refused(verb, root, *extra, needle="not found")
    restored = json.loads(versions("restore-version", root, "--version", 3, "--expected-head-version", 3))
    check(restored["version"] == 4 and restored["revision"] == 4, restored)

    detached = private("retire-detach")
    _, second, third = scoped(detached)
    check(versions("retire-history", detached, *retire_args(through=1)) == b'{"retired":1}\n', "oldest")
    check(sql(detached, "select version,parent from versions order by version") == [(2, None), (3, 2)], "one edge cleared")
    check(versions("show-version", detached, "--version", 2) == line(2, 3, second), "detached row reads")
    check(versions("undo", detached, "--expected-head-version", 3) == line(2, 4, second), "undo to survivor")
    refused("undo", detached, "--expected-head-version", 2, needle="not found")
    check(versions("restore-version", detached, "--version", 2, "--expected-head-version", 2) == line(4, 5, second), "restore detached")

    newer = private("retire-newer")
    save(newer, "1", "--node-id", "n", "--tag", "a")
    update(newer, 1, "2", "--tag", "a")
    versions("undo", newer, "--expected-head-version", 2)
    check(versions("retire-history", newer, *retire_args(head=1, through=2)) == b'{"retired":1}\n', "newer version")
    update(newer, 1, "3", "--tag", "a")
    check(listed(newer) == [3, 1], "a version number is never reused")
    refused("show-version", newer, "--version", 2, needle="not found")
    refused("restore-version", newer, "--version", 2, "--expected-head-version", 3, needle="not found")

    nodeless = private("retire-nodeless")
    save(nodeless, "1", "--tag", "a")
    refused("retire-history", nodeless, *retire_args(head=1), needle="scope does not match")


def concurrency():
    root = private("race")
    save(root, "1")
    update(root, 1, "2")
    command = argv("restore-version", root, "--record-id", 1, "--version", 1, "--expected-head-version", 2)
    procs = [subprocess.Popen([NOKO, *command], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV) for _ in range(2)]
    results = []
    for proc in procs:
        out, err = proc.communicate(timeout=60)
        results.append((proc.returncode, out, err))
    results.sort()
    check([r[0] for r in results] == [0, 1], results)
    check(results[0][1].startswith(b'{"version":3,"revision":3,'), results)
    check(results[1][1] == b"" and b"head version conflict" in results[1][2], results)
    check(sql(root, "select count(*) from versions") == [(3,)], "one winner")

    # A read beside a move sees the whole state before it or after it.
    old = versions("history", root)
    new = old.replace(b'"revision":3,', b'"revision":4,')
    check(old.count(b'"revision":3,') == 3 and new != old, old)
    commands = [argv("history", root, "--record-id", 1)] * 3
    commands += [argv("undo", root, "--record-id", 1, "--expected-head-version", 3)]
    commands += [argv("history", root, "--record-id", 1)] * 3
    procs = [subprocess.Popen([NOKO, *item], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV) for item in commands]
    for index, proc in enumerate(procs):
        out, err = proc.communicate(timeout=60)
        check(proc.returncode == 0 and err == b"", (index, proc.returncode, err))
        check(index == 3 or out in (old, new), (index, out))
    check(versions("history", root) == new, "the move is visible afterwards")


def foreign_stores():
    """Raw, foreign, garbage and exposed stores refuse every version command unchanged."""
    template = private("foreign-template")
    scoped(template)
    commands = [("history", []), ("show-version", ["--version", 1]),
                ("restore-version", ["--version", 1, "--expected-head-version", 3]),
                ("undo", ["--expected-head-version", 3]), ("redo", ["--expected-head-version", 3]),
                ("retire-history", retire_args())]

    def all_refuse(root, needle, memory="m"):
        before = files_of(root)
        for verb, extra in commands:
            args = argv(verb, root, "--record-id", 1, *extra)
            args[2] = memory
            fails(args, 1, needle)
        check(files_of(root) == before, (needle, memory, "a refusal changed storage"))

    raw = private("foreign-raw")
    put = ["memory", "put", "--store", str(raw), "--scope", "w", "--key", "k", "--expected", "0", "--delivery", "d1"]
    result = subprocess.run([NOKO, *put], input=b"alpha", capture_output=True, env=ENV, timeout=60)
    check(result.returncode == 0, result)
    entry = private("foreign-entry")
    shutil.copy(raw / "memory.sqlite", entry / "m.sqlite")
    all_refuse(entry, "incompatible")

    renamed = private("foreign-identity")
    shutil.copy(template / "m.sqlite", renamed / "other.sqlite")
    all_refuse(renamed, "incompatible", memory="other")

    garbage = private("foreign-garbage")
    (garbage / "m.sqlite").write_bytes(b"x" * 4096)
    os.chmod(garbage / "m.sqlite", 0o600)
    all_refuse(garbage, "incompatible")

    exposed = private("foreign-exposed")
    shutil.copy(template / "m.sqlite", exposed / "m.sqlite")
    os.chmod(exposed / "m.sqlite", 0o644)
    all_refuse(exposed, "not private")
    os.chmod(exposed / "m.sqlite", 0o600)
    os.chmod(exposed, 0o755)
    all_refuse(exposed, "not private")
    os.chmod(exposed, 0o700)


def refusals():
    root = private("refusals")
    save(root, "1")
    update(root, 1, "2")
    before = files_of(root)
    for verb, extra in (("restore-version", ["--version", 1]), ("undo", []), ("redo", [])):
        refused(verb, root, *extra, "--expected-head-version", 1, needle="head version conflict")
    refused("redo", root, "--expected-head-version", 2, needle="not found")
    refused("show-version", root, "--version", 9, needle="not found")
    refused("restore-version", root, "--version", 9, "--expected-head-version", 2, needle="not found")
    for verb, extra in (("history", []), ("show-version", ["--version", 1]), ("undo", ["--expected-head-version", 2])):
        refused(verb, root, *extra, rid=9, needle="not found")

    missing = private("versions-absent")
    for verb, extra in (("history", []), ("show-version", ["--version", 1]), ("undo", ["--expected-head-version", 1])):
        refused(verb, missing, *extra, needle="not found")
    check(os.listdir(missing) == [], "a version command created a database")

    nowhere = SCRATCH / "versions-never-created"
    one = ["--record-id", 1]
    for args in (argv("show-version", nowhere, *one), argv("undo", nowhere, *one),
                 argv("undo", nowhere, *one, "--expected-head-version", 0),
                 argv("undo", nowhere, *one, "--expected-head-version", -1),
                 argv("undo", nowhere, *one, "--expected-head-version", TOP + 1),
                 argv("undo", nowhere, *one, "--expected-head-version", 1, "--output", "text"),
                 argv("redo", nowhere, *one, "--expected-head-version", 1, "--workflow-id", "w"),
                 argv("history", nowhere, *one, "--diff-against", 1),
                 argv("history", nowhere, *one, "--history-retention", 1),
                 argv("retire-history", nowhere, *one, *retire_args(), "--dry-run=true"),
                 argv("show-version", "relative", *one, "--version", 1)):
        fails(args, 2)
    for args in (["memory", "history", "m", "--store", str(root), "--memory-root", str(root)],
                 ["memory", "history", "--store", str(root), "--scope", "w"]):
        result = run(args)
        check(result.returncode == 2 and result.stderr == RAW_USAGE and result.stdout == b"", (args, result))
    for verb in ("show-version", "restore-version", "undo", "redo", "retire-history"):
        result = run(["memory", verb, "--help"])
        check(result.returncode == 0 and result.stdout.startswith(f"Usage: noko memory {verb} ID".encode()), (verb, result))
    check(files_of(root) == before and not nowhere.exists(), "a refusal touched storage")


def damaged():
    template = private("versions-template")
    save(template, '{"a":1}', "--node-id", "n", "--tag", "a")
    update(template, 1, '{"a":2}', "--tag", "a")
    save(template, "7")

    def copy(name):
        root = private(name)
        shutil.copy(template / "m.sqlite", root / "m.sqlite")
        return root

    reads = [("history", []), ("show-version", ["--version", 1])]
    writes = [("undo", ["--expected-head-version", 2]), ("restore-version", ["--version", 1, "--expected-head-version", 2]),
              ("retire-history", retire_args(head=2, through=1))]
    old = "update versions set record=%s where record_id=1 and version=1"
    cases = {
        "snapshot-owner": old % "replace(record,'\"workflowId\":\"w\"','\"workflowId\":\"v\"')",
        "snapshot-node": old % "replace(record,'\"nodeId\":\"n\"','\"nodeId\":\"o\"')",
        "snapshot-id": old % "replace(record,'\"recordId\":1','\"recordId\":2')",
        "snapshot-spelling": old % "record || ' '",
        "snapshot-link": old % "replace(record,'\"relatedRecordIds\":[]','\"relatedRecordIds\":[9]')",
    }
    for name, statement in cases.items():
        root = copy(name)
        sql(root, statement)
        before = files_of(root)
        for verb, extra in [*reads, *writes[:2]]:
            refused(verb, root, *extra, needle="data is invalid")
        check(files_of(root) == before, name)
    for name, statement in {
        "dangling": "delete from versions where record_id=1 and version=1",
        "low-revision": "update heads set revision=1 where record_id=1",
        "visible": "update records set payload='3' where id=1",
    }.items():
        root = copy(name)
        sql(root, statement)
        before = files_of(root)
        for verb, extra in [("history", []), *writes]:
            refused(verb, root, *extra, needle="data is invalid")
        check(files_of(root) == before, name)

    full = copy("exhausted")
    sql(full, "update heads set last=?, revision=? where record_id=1", (TOP, TOP))
    before = files_of(full)
    for verb, extra in writes[:2]:
        refused(verb, full, *extra, needle="exhausted")
    check(files_of(full) == before, "an exhausted counter changed storage")

    for name, statement in {"rust-v7": "pragma user_version=7", "rust-v8": "pragma user_version=8",
                            "extra-object": "create table extra(x)"}.items():
        root = copy(name)
        sql(root, statement)
        before = files_of(root)
        for verb, extra in [*reads, *writes]:
            refused(verb, root, *extra, needle="incompatible")
        check(files_of(root) == before, name)


def interrupted():
    template = private("fault-template")
    scoped(template)
    commands = [("undo", ["--expected-head-version", 3]),
                ("restore-version", ["--version", 1, "--expected-head-version", 3]),
                ("retire-history", retire_args())]

    def copy(name):
        root = private(name)
        shutil.copy(template / "m.sqlite", root / "m.sqlite")
        return root

    for index, (verb, extra) in enumerate(commands):
        faults = [(F_COMMIT, 1), (F_EXIT, 86), (F_EDGES if verb == "retire-history" else F_PROJECTION, 1)]
        for number, (binary, code) in enumerate(faults):
            root = copy(f"fault-{index}-{number}")
            before = dump(root)
            result = run(argv(verb, root, "--record-id", 1, *extra), binary)
            check(result.returncode == code and result.stdout == b"", (verb, binary, result))
            check(dump(root) == before, (verb, binary, "partial state"))
            versions(verb, root, *extra)

    redo = copy("fault-redo")
    versions("undo", redo, "--expected-head-version", 3)
    before = dump(redo)
    for binary in (F_COMMIT, F_PROJECTION):
        refused("redo", redo, "--expected-head-version", 2, binary=binary, needle="io failed")
        check(dump(redo) == before, "partial redo")

    # A failed output write cannot undo a commit and says so.
    for extra, needle, changed in ((["--dry-run"], b"writing the result failed\n", False),
                                   ([], b"after the change was committed\n", True)):
        root = copy("closed-output" + str(changed))
        before = dump(root)
        with open(os.devnull, "rb") as unwritable:
            result = run(argv("retire-history", root, "--record-id", 1, *retire_args(), *extra), stdout=unwritable)
        check(result.returncode == 1 and result.stderr.endswith(needle), result)
        check((dump(root) != before) == changed, "committed state")


def main():
    for case in (round_trip, largest_payloads, branches, paging, output_bound, retirement, concurrency, refusals, damaged,
                 foreign_stores, interrupted):
        case()
        print("ok", case.__name__, flush=True)
    print("memory version CLI checks ok")


if __name__ == "__main__":
    main()
