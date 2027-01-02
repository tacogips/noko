"""Real `noko memory` processes over isolated fixture homes.

Arguments: the checked or optimized binary and a private scratch directory.
Every HOME is a new directory below that scratch. Every fixture is synthetic.
"""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys

NOKO = sys.argv[1]
SCRATCH = Path(sys.argv[2]).resolve()
RAW_USAGE = b"noko: error: invalid memory arguments, see noko memory --help\n"
ONE = ["--record-id", "1"]
SCOPE = ["--workflow-id", "w"]
MAX_JSON_BYTES = 1_000_000


def check(ok, detail):
    if not ok:
        raise AssertionError(detail)


def compact(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def private(name, parent=SCRATCH):
    path = parent / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def run(home, args):
    env = {"PATH": "/usr/bin:/bin"}
    if home is not None:
        env["HOME"] = str(home)
    return subprocess.run([NOKO, "memory", *map(str, args)], input=b"", capture_output=True, env=env,
                          timeout=60, cwd=SCRATCH)


def ok(home, args):
    result = run(home, args)
    check(result.returncode == 0 and result.stderr == b"", (args, result.returncode, result.stderr))
    check(result.stdout.endswith(b"\n") and result.stdout.count(b"\n") == 1, result.stdout[:300])
    return result.stdout


def fails(home, args, code=1, needle=""):
    result = run(home, args)
    check(result.returncode == code and result.stdout == b"" and needle.encode() in result.stderr,
          (args, result.returncode, result.stdout[:200], result.stderr))
    check(len(result.stderr) < 250, result.stderr)


def tree(root):
    out = {}
    for path in sorted(root.rglob("*")):
        st = path.lstat()
        data = path.read_bytes() if path.is_file() and not path.is_symlink() else b""
        out[str(path.relative_to(root))] = (st.st_mode, data)
    return out


def ambient(home):
    return home / ".noko" / "nokoapp" / "memory"


def rows(database, statement):
    con = sqlite3.connect(database, isolation_level=None)
    try:
        return con.execute(statement).fetchall()
    finally:
        con.close()


def save(home, *rest, payload="null", memory="m"):
    return json.loads(ok(home, ["save", memory, *SCOPE, "--payload-json", payload, *rest]))


def round_trip():
    home = private("round")
    first = save(home, "--tag", "a", payload='"first"')
    check(first["recordId"] == 1, first)
    for path in (home / ".noko", home / ".noko" / "nokoapp", ambient(home)):
        check(path.lstat().st_mode == 0o040700, path)
    database = ambient(home) / "m.sqlite"
    st = database.lstat()
    check(st.st_mode == 0o100600 and st.st_nlink == 1 and os.listdir(ambient(home)) == ["m.sqlite"], "private database")

    second = save(home, "--related-id", "1", payload='"second"')
    check(second["recordId"] == 2 and second["relatedRecordIds"] == [1], second)
    ok(home, ["update", "m", *SCOPE, *ONE, "--payload-json", '"changed"', "--tag", "b"])
    loaded = json.loads(ok(home, ["load", "m", *SCOPE]))["records"]
    check([r["recordId"] for r in loaded] == [2, 1] and loaded[1]["payload"] == "changed", loaded)
    found = json.loads(ok(home, ["search", "m", *SCOPE, "--match", "changed"]))["records"]
    check([r["recordId"] for r in found] == [1], found)
    check(ok(home, ["tags", "m", *SCOPE]) == b'{"tags":["b"]}\n', "tags")
    check(ok(home, ["related-ids", "m", *SCOPE]) == b'{"relatedIds":[1]}\n', "related ids")
    meta = compact({"databasePath": str(database), "memoryId": "m"}) + "\n"
    check(ok(home, ["metadata", "m"]) == meta.encode(), "metadata")

    history = json.loads(ok(home, ["history", "m", *ONE, "--output", "json"]))["versions"]
    check([v["version"] for v in history] == [2, 1], history)
    # The fence is the current version number. The revision only counts moves.
    head = history[0]["version"]
    shown =json.loads(ok(home, ["show-version", "m", *ONE, "--version", "1", "--output=json"]))
    check(shown["version"] == 1 and shown["record"]["payload"] == "first", shown)

    def move(verb, *rest):
        nonlocal head
        out = json.loads(ok(home, [verb, "m", *ONE, *rest, "--expected-head-version", head, "--output", "json"]))
        head = out["version"]
        return out["version"], out["record"]["payload"]

    check(move("undo") == (1, "first"), "undo")
    check(move("redo") == (2, "changed"), "redo")
    check(move("restore-version", "--version", "1") == (3, "first"), "restore")
    check(rows(database, "select version,parent from versions where record_id=1 order by version") ==
          [(1, None), (2, 1), (3, 2)], "versions")
    check(rows(database, "select current,last from heads where record_id=1") == [(3, 3)], "head")
    check(rows(database, "pragma application_id") == [(0x4E4B5243,)], "stamp")

    before = tree(home)
    for verb, extra in (("history", []), ("show-version", ["--version", "1"]),
                        ("restore-version", ["--version", "1", "--expected-head-version", str(head)]),
                        ("undo", ["--expected-head-version", str(head)]),
                        ("redo", ["--expected-head-version", str(head)])):
        fails(home, [verb, "m", *ONE, *extra, "--output", "text"], 2)
    retire = ["retire-history", "m", *ONE, *SCOPE, "--node-id", "n", "--tag", "a",
              "--expected-head-version", str(head), "--through-version", "1"]
    fails(home, retire, 1, "requires an absolute --memory-root")
    fails(home, [*retire, "--memory-root", "relative"], 1, "requires an absolute --memory-root")
    check(tree(home) == before, "a refusal touched storage")


def narrow_umask():
    # mkdir honors the umask, so the first save must restore the private modes.
    home = private("umask")
    args = [NOKO, "memory", "save", "m", *SCOPE, "--payload-json", "1"]
    result = subprocess.run(args, input=b"", capture_output=True, env={"PATH": "/usr/bin:/bin", "HOME": str(home)},
                            timeout=60, cwd=SCRATCH, umask=0o277)
    check(result.returncode == 0 and result.stderr == b"", result)
    for path in (home / ".noko", home / ".noko" / "nokoapp", ambient(home)):
        check(path.lstat().st_mode == 0o040700, path)
    check((ambient(home) / "m.sqlite").lstat().st_mode == 0o100600, "database mode")
    check(len(json.loads(ok(home, ["load", "m", *SCOPE]))["records"]) == 1, "reload")


def explicit_precedence():
    home, root = private("precedence-home"), private("precedence-root")
    for candidate in (home, None, "relative", SCRATCH / "no-home"):
        ok(candidate, ["save", "m", "--memory-root", root, *SCOPE, "--payload-json", "1"])
    check(tree(home) == {}, "an explicit root touched the ambient root")
    check(rows(root / "m.sqlite", "select count(*) from records") == [(4,)], "explicit rows")
    fails(home, ["load", "m", "--memory-root", "relative", *SCOPE], 2)
    for candidate in (None, "relative"):
        check(len(json.loads(ok(candidate, ["load", "m", "--memory-root", root, *SCOPE]))["records"]) == 4, candidate)
    # Only the ambient root is ever created.
    missing = SCRATCH / "precedence-missing"
    fails(home, ["save", "m", "--memory-root", missing, *SCOPE, "--payload-json", "1"], 1, "not private")
    check(not missing.exists() and tree(home) == {}, "a missing explicit root was created")


def payload_files():
    home = private("payload")
    source = SCRATCH / "payload.json"
    source.write_text('{"z":1,"日本":"語 🎈","a":"\\u00e9"}\n', encoding="utf-8")
    want = {"a": "é", "z": 1, "日本": "語 🎈"}
    made = json.loads(ok(home, ["save", "m", *SCOPE, "--payload-file", source]))
    check(made["payload"] == want and list(made["payload"]) == ["a", "z", "日本"], made)
    source.write_text('["更新"]', encoding="utf-8")
    changed = json.loads(ok(home, ["update", "m", *SCOPE, *ONE, "--payload-file", "payload.json"]))
    check(changed["payload"] == ["更新"], changed)

    empty = private("payload-empty")
    write = ["save", "m", *SCOPE]
    fails(empty, [*write, "--payload-file", source, "--payload-json", "1"], 2)
    fails(empty, write, 2)
    for verb, extra in (("load", SCOPE), ("metadata", []), ("history", ONE)):
        fails(empty, [verb, "m", *extra, "--payload-file", source], 2)
    link = SCRATCH / "payload-link"
    link.symlink_to(source)
    pipe = SCRATCH / "payload-pipe"
    os.mkfifo(pipe)
    large = SCRATCH / "payload-large"
    large.write_bytes(b'"' + b"x" * MAX_JSON_BYTES + b'"')
    for path in (SCRATCH / "payload-missing", link, pipe, SCRATCH, "/dev/null", large):
        fails(empty, [*write, "--payload-file", path], 1, "reading payload file failed")
    for name, data in (("bytes", b'"\xff"'), ("json", b"{"), ("none", b""), ("float", b"1.5")):
        path = SCRATCH / ("payload-invalid-" + name)
        path.write_bytes(data)
        fails(empty, [*write, "--payload-file", path], 2, "invalid memory record arguments")
    check(tree(empty) == {}, "a refused payload created storage")


def absent_state():
    home = private("absent")
    path = compact({"databasePath": str(ambient(home) / "m.sqlite"), "memoryId": "m"}) + "\n"
    check(ok(home, ["metadata", "m"]) == path.encode(), "absent metadata")
    for verb, want in (("load", b'{"records":[]}\n'), ("search", b'{"records":[]}\n'), ("tags", b'{"tags":[]}\n'),
                       ("related-ids", b'{"relatedIds":[]}\n')):
        check(ok(home, [verb, "m", *SCOPE]) == want, verb)
    absent = [
        ["update", "m", *SCOPE, *ONE, "--payload-json", "1"],
        ["history", "m", *ONE],
        ["show-version", "m", *ONE, "--version", "1"],
        ["restore-version", "m", *ONE, "--version", "1", "--expected-head-version", "1"],
        ["undo", "m", *ONE, "--expected-head-version", "1"],
        ["redo", "m", *ONE, "--expected-head-version", "1"],
    ]
    for args in absent:
        fails(home, args, 1, "not found")
    fails(home, ["save", "m", *SCOPE, "--payload-json", "1", "--related-id", "1"], 1, "does not resolve")
    check(tree(home) == {}, "an absent ambient root was created")

    # The same answers hold when the private directories exist without this database.
    used = private("absent-database")
    save(used)
    before = tree(used)
    other = compact({"databasePath": str(ambient(used) / "n.sqlite"), "memoryId": "n"}) + "\n"
    check(ok(used, ["metadata", "n"]) == other.encode(), "metadata beside another database")
    check(ok(used, ["load", "n", *SCOPE]) == b'{"records":[]}\n', "load beside another database")
    for args in absent:
        fails(used, [args[0], "n", *args[2:]], 1, "not found")
    fails(used, ["save", "n", *SCOPE, "--payload-json", "1", "--related-id", "1"], 1, "does not resolve")
    check(tree(used) == before, "an absent database was created")

    root = private("absent-explicit")
    explicit = compact({"databasePath": str(root / "m.sqlite"), "memoryId": "m"}) + "\n"
    check(ok(home, ["metadata", "m", "--memory-root", root]) == explicit.encode(), "explicit absent metadata")
    check(tree(root) == {} and tree(home) == {}, "metadata created a file")


def damaged_metadata():
    for name, needle in (("mode", "not private"), ("link", "not private"), ("schema", "incompatible"),
                         ("identity", "incompatible"), ("corrupt", "incompatible")):
        home = private("damaged-" + name)
        save(home)
        database = ambient(home) / "m.sqlite"
        memory = "m"
        if name == "mode":
            os.chmod(database, 0o644)
        elif name == "link":
            database.rename(database.with_name("real"))
            database.symlink_to("real")
        elif name == "schema":
            rows(database, "create table extra (y)")
        elif name == "identity":
            database.rename(database.with_name("other.sqlite"))
            memory = "other"
        else:
            database.write_bytes(b"not a database" * 64)
        before = tree(home)
        fails(home, ["metadata", memory], 1, needle)
        check(tree(home) == before, name)


def unsafe_homes():
    good = private("unsafe-good")
    linked = SCRATCH / "unsafe-linked"
    linked.symlink_to(good)
    wide = private("unsafe-wide")
    os.chmod(wide, 0o770)
    other = private("unsafe-other")
    os.chmod(other, 0o702)
    write = ["save", "m", *SCOPE, "--payload-json", "1"]
    reads = (["load", "m", *SCOPE], ["metadata", "m"])
    for home in (None, "", "relative", linked, f"{good}/", SCRATCH / "unsafe-missing", wide, other):
        for args in (write, *reads):
            fails(home, args, 1, "not private")
    check(tree(good) == {} and tree(wide) == {} and tree(other) == {}, "an unsafe home was written")

    parts = [".noko", "nokoapp", "memory"]
    for depth in range(len(parts)):
        for kind in ("link", "mode", "file"):
            home = private(f"unsafe-{depth}-{kind}")
            parent = home
            for part in parts[:depth]:
                parent = private(part, parent)
            entry = parent / parts[depth]
            if kind == "link":
                entry.symlink_to(private(f"unsafe-target-{depth}"))
            elif kind == "mode":
                private(parts[depth], parent)
                os.chmod(entry, 0o755)
            else:
                entry.write_bytes(b"")
            before = tree(home)
            for args in (write, *reads):
                fails(home, args, 1, "not private")
            check(tree(home) == before, (depth, kind))


def raw_coexists():
    home, raw = private("coexist"), private("coexist-raw")
    save(home)
    flags = ["--store", raw, "--scope", "w", "--key", "k"]
    for verb, expected, delivery, value in (("put", "0", "d1", b"alpha"), ("update", "1", "d2", b"beta")):
        result = subprocess.run([NOKO, "memory", verb, *map(str, flags), "--expected", expected, "--delivery", delivery],
                                input=value, capture_output=True, env={"PATH": "/usr/bin:/bin", "HOME": str(home)},
                                timeout=60)
        check(result.returncode == 0, result)
    before = tree(ambient(home))
    check(run(home, ["history", *flags]).returncode == 0, "raw history")
    check(tree(ambient(home)) == before, "raw history touched records")
    ok(home, ["update", "m", *SCOPE, *ONE, "--payload-json", "2"])
    check(len(json.loads(ok(home, ["history", "m", *ONE]))["versions"]) == 2, "record history")
    check(run(home, ["get", *flags]).stdout == b"beta", "raw value")
    mixed = run(home, ["history", "m", "--store", raw])
    check(mixed.returncode == 2 and mixed.stderr == RAW_USAGE, mixed)


for case in (round_trip, narrow_umask, explicit_precedence, payload_files, absent_state, damaged_metadata, unsafe_homes,
             raw_coexists):
    case()
    print("ok", case.__name__, flush=True)
print("legacy memory CLI checks ok")
