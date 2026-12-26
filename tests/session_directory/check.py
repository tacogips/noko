#!/usr/bin/env python3
"""Two-process acceptance for `noko session list`, `latest` and the
`--session-directory` loopback query.

Run through `.raven/raven builds run -- python -B tests/session_directory/check.py
NOKO DRIVER` so RAVEN_RUN_DIR names private scratch. DRIVER is the same source
built with -define:RUNHOST_DRIVER=true and only supplies a second boot id.
Producer processes exit before any reader starts. The expected rows come from
the order and outcome of the producer commands, never from the reader. All
plans are literal and offline. Standard library only.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import select
import shutil
import socket
import subprocess
import sys
import tempfile

SENTINEL = "SENTINEL-PAYLOAD"
USAGE = "noko session: error: usage\n"
UNAVAILABLE = "noko session: error: directory unavailable\n"
SERVE_USAGE = "usage: noko workflow serve --session-directory --store ROOT --once\n"
RUNTIME_USAGE = "usage: noko workflow serve --runtime N --store ROOT --once\n"
CATALOG_USAGE = ("usage: noko workflow serve --catalog [--once] [--read] [--source] [--author] [--delete] "
                 "[--allow-dependency ID ...]\n")
FAILURES = []
CHECKED = [0]

if len(sys.argv) != 3 or not all(os.path.isabs(a) and Path(a).is_file() for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_NOKO ABSOLUTE_DRIVER_NOKO")
if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
BIN, DRIVER = sys.argv[1], sys.argv[2]
WORK = Path(tempfile.mkdtemp(prefix="session-directory-", dir=os.path.realpath(os.environ["RAVEN_RUN_DIR"])))
for sub in ("home", "tmp"):
    (WORK / sub).mkdir(mode=0o700)
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(WORK / "home"), "TMPDIR": str(WORK / "tmp"),
       "TMP": str(WORK / "tmp"), "TEMP": str(WORK / "tmp")}


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL: {what}", flush=True)
    return bool(cond)


def noko(args, binary=None, extra=None):
    r = subprocess.run([binary or BIN, *map(str, args)], capture_output=True, text=True, timeout=60,
                       env=dict(ENV, **(extra or {})), cwd=WORK)
    return r.returncode, r.stdout, r.stderr


def literal_plan(name, text=SENTINEL, kind="literal"):
    node = {"id": "seed", "kind": kind}
    if kind == "literal":
        node["text"] = text
    return {"format": "noko-local-v1", "id": name, "entryStepId": "start", "nodes": [node],
            "steps": [{"id": "start", "nodeId": "seed"}], "transitions": []}


def question_plan(name):
    """The older local question. It parks before its first agent starts."""
    return {"format": "noko-local-v1", "id": name, "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": SENTINEL}, {"id": "ag", "kind": "agent"},
                      {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                "fanoutDecl": {"items": ["left", "right"], "concurrency": 1,
                               "question": {"item": 0, "prompt": "Publish result?", "response": "boolean"}}}}]}


def new_store(name):
    store = WORK / name
    store.mkdir(mode=0o700)
    return store


def host_dir(store, rid):
    return store / f"h-{rid:016x}"


def launch_grant():
    """A grant whose provider records any start. No case here may start one."""
    base = WORK / "grant"
    if not base.exists():
        for d in (base, base / "wd", base / "home"):
            d.mkdir(mode=0o700)
        (base / "claude").write_text(f"#!/bin/sh\necho start >> '{base}/starts'\nexit 1\n")
        (base / "claude").chmod(0o755)
        (base / "model.conf").write_text(secrets.token_hex(8))
        (base / "model.conf").chmod(0o600)
    return ["--authorize-launch", "--claude", base / "claude", "--workdir", base / "wd", "--home", base / "home",
            "--model", (base / "model.conf").read_text()]


def produce(store, rid, plan, binary=None, extra=None):
    wf = WORK / f"{store.name}-{rid}.json"
    wf.write_text(json.dumps(plan))
    code, out, err = noko(["workflow", "run", "--store", store, "--run-id", rid,
                           *(launch_grant() if any(n["kind"] == "agent" for n in plan["nodes"]) else []), wf], binary, extra)
    check((host_dir(store, rid) / "receipt").is_file(), f"producer {rid} publishes a receipt: {code} {err!r}")
    # A later change of the original input file must not matter.
    wf.write_text("{}")
    return out


def cause(store, rid):
    code, out, _ = noko(["session", "status", rid, "--store", store, "--output", "json"])
    if code != 0:
        return "unreadable"
    terminal = json.loads(out)["session"]["terminal"]
    return terminal if terminal is None or isinstance(terminal, str) else terminal.get("cause")


def row(rid, workflow, status):
    return {"sessionId": str(rid), "workflowId": workflow, "status": status}


def compact(value):
    return json.dumps(value, separators=(",", ":")) + "\n"


def table(rows):
    return "SESSION\tWORKFLOW\tSTATUS\n" + "".join(
        f"{r['sessionId']}\t{r['workflowId']}\t{r['status'].title()}\n" for r in rows)


def snapshot(root):
    out = {}
    for p in sorted(Path(root).rglob("*")):
        st = p.lstat()
        digest = hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() and not p.is_symlink() else ""
        out[str(p.relative_to(root))] = (st.st_mode, st.st_ino, st.st_size, st.st_mtime_ns, digest)
    return out


def expect_cli(args, stdout, what):
    got = noko(["session", *args])
    check(got == (0, stdout, ""), f"{what}: {args} -> {got}")


def expect_unavailable(args, what):
    got = noko(["session", *args])
    check(got == (1, "", UNAVAILABLE), f"{what}: {args} -> {got}")


def query(store, document, variables=None, bearer=None, host_header=None):
    """One server process, one request, then its exit and a refused reconnect."""
    token = hashlib.sha256(os.urandom(32)).hexdigest()
    proc = subprocess.Popen([BIN, "workflow", "serve", "--session-directory", "--store", str(store), "--once"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=WORK)
    status, body, port = None, "", None
    try:
        proc.stdin.write(token.encode() + b"\n")
        proc.stdin.close()
        line = proc.stdout.readline().decode() if select.select([proc.stdout], [], [], 20)[0] else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", line)
        if check(m is not None, f"announcement {line!r}"):
            port = int(m.group(1))
            payload = {"query": document}
            if variables is not None:
                payload["variables"] = variables
            data = json.dumps(payload).encode()
            head = ["POST /graphql HTTP/1.1", f"Host: {host_header or f'127.0.0.1:{port}'}",
                    "Content-Type: application/json", f"Content-Length: {len(data)}",
                    f"Authorization: Bearer {bearer or token}"]
            with socket.create_connection(("127.0.0.1", port), timeout=15) as s:
                s.sendall("\r\n".join(head).encode() + b"\r\n\r\n" + data)
                chunks = []
                while True:
                    try:
                        chunk = s.recv(65536)
                    except (socket.timeout, ConnectionResetError):
                        break
                    if not chunk:
                        break
                    chunks.append(chunk)
            text = b"".join(chunks).decode("utf-8", "replace")
            headers, _, body = text.partition("\r\n\r\n")
            found = re.match(r"HTTP/1\.[01] (\d{3}) ", headers)
            status = int(found.group(1)) if found else None
        code = proc.wait(timeout=30)
        rest = proc.stdout.read().decode("utf-8", "replace")
        err = proc.stderr.read().decode("utf-8", "replace")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        proc.stdout.close()
        proc.stderr.close()
    check(rest == "", f"server prints only the announcement: {rest!r}")
    check(SENTINEL not in body + err and token not in body + err, "no payload or token escapes")
    if port is not None:
        try:
            socket.create_connection(("127.0.0.1", port), timeout=5).close()
            check(False, "a second connection is refused")
        except ConnectionRefusedError:
            check(True, "a second connection is refused")
    try:
        parsed = json.loads(body)
    except ValueError:
        parsed = None
    return status, parsed, code


FIELDS = "sessionId workflowId status"


def expect_query(store, args, rows, what):
    inner = ", ".join(f"{k}: {json.dumps(v)}" for k, v in args.items())
    document = f"{{ workflowSessions{'(' + inner + ')' if inner else ''} {{ {FIELDS} }} }}"
    status, parsed, code = query(store, document)
    check((status, parsed, code) == (200, {"data": {"workflowSessions": rows}}, 0),
          f"{what}: {args} -> {status} {parsed} {code}")


def expect_query_refused(store, document, what):
    status, parsed, _ = query(store, document)
    text = json.dumps(parsed)
    check(status == 200 and parsed is not None and parsed.get("data") is None and "RESOLVER" in text
          and "sessionId\"" not in text, f"{what}: {status} {parsed}")


def disconnect_case(store):
    """A client that leaves without a request still uses up the one attempt."""
    token = hashlib.sha256(os.urandom(32)).hexdigest()
    proc = subprocess.Popen([BIN, "workflow", "serve", "--session-directory", "--store", str(store), "--once"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=WORK)
    try:
        proc.stdin.write(token.encode() + b"\n")
        proc.stdin.close()
        line = proc.stdout.readline().decode() if select.select([proc.stdout], [], [], 20)[0] else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", line)
        if not check(m is not None, f"disconnect announcement {line!r}"):
            return
        port = int(m.group(1))
        socket.create_connection(("127.0.0.1", port), timeout=15).close()
        code = proc.wait(timeout=30)
        rest = proc.stdout.read().decode("utf-8", "replace")
        err = proc.stderr.read().decode("utf-8", "replace")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        proc.stdout.close()
        proc.stderr.close()
    # The transport may class an early close as handled or as an IO failure.
    check(code in (0, 1) and rest == "" and token not in err, f"disconnect ends the server: {code} {rest!r}")
    try:
        socket.create_connection(("127.0.0.1", port), timeout=5).close()
        check(False, "no second attempt after a disconnect")
    except ConnectionRefusedError:
        check(True, "no second attempt after a disconnect")


def empty_cases():
    store = new_store("empty")
    base = ["--store", store]
    expect_cli(["list", *base], "[]\n", "empty list")
    expect_cli(["latest", *base], "[]\n", "empty latest default")
    expect_cli(["latest", *base, "--output", "json"], "null\n", "empty latest json")
    expect_cli(["list", *base, "--output", "table"], table([]), "empty table")
    expect_query(store, {}, [], "empty query")


def main_cases():
    store = new_store("main")
    created = []
    produce(store, 1, literal_plan("alpha"))
    created.append(row(1, "alpha", "completed"))
    produce(store, 2, literal_plan("beta", kind="fail"))
    created.append(row(2, "beta", "failed"))
    produce(store, 3, question_plan("waiting"))
    created.append(row(3, "waiting", "nonterminal"))
    produce(store, 4, question_plan("stopped"))
    code, _, err = noko(["workflow", "cancel", "--store", store, "--run-id", 4])
    check(cause(store, 4) == "cancelled", f"run 4 is cancelled: {code} {err!r}")
    created.append(row(4, "stopped", "cancelled"))
    code, _, err = noko(["workflow", "rerun", "--store", store, "--run-id", 5, "--from-run", 1, "--from-step", "start"])
    check((host_dir(store, 5) / "lineage").is_file(), f"run 5 is derived: {code} {err!r}")
    created.append(row(5, "alpha", "completed"))
    # Another definition under the same id, past the default page.
    for rid in range(20, 32):
        produce(store, rid, literal_plan("alpha", f"{SENTINEL}-{rid}"))
        created.append(row(rid, "alpha", "completed"))
    check((host_dir(store, 1) / "instance").is_file() and not (host_dir(store, 3) / "instance").exists(),
          "both pinned and legacy bindings are present")
    check(cause(store, 3) is None and cause(store, 2) == "failed", "producer outcomes")
    check(not (WORK / "grant/starts").exists(), "a parked question started no provider")

    rows = list(reversed(created))
    base = ["--store", store]
    before = snapshot(store)
    expect_cli(["list", *base], compact(rows[:10]), "default ten")
    expect_cli(["list", *base, "--limit", "64", "--scope", "local"], compact(rows), "all rows")
    expect_cli(["list", *base, "--limit", "64", "--output", "json"], compact(rows), "explicit json")
    expect_cli(["list", *base, "--limit", "64", "--output", "table"], table(rows), "table")
    expect_cli(["list", *base, "--limit", "0"], "[]\n", "zero")
    expect_cli(["latest", *base], compact(rows[:1]), "latest default array")
    expect_cli(["latest", *base, "--output", "json"], compact(rows[0]), "latest json object")
    expect_cli(["latest", *base, "--output", "table"], table(rows[:1]), "latest table")
    expect_query(store, {}, rows[:10], "default query")

    for workflow in (None, "alpha", "beta", "waiting", "stopped", "Alpha"):
        matching = [r for r in rows if workflow in (None, r["workflowId"])]
        flag = [] if workflow is None else ["--workflow", workflow]
        expect_cli(["latest", *base, *flag], compact(matching[:1]), "latest filter")
        for status in (None, "nonterminal", "completed", "cancelled", "failed"):
            want = [r for r in matching if status in (None, r["status"])]
            sflag = [] if status is None else ["--status", status]
            args = {k: v for k, v in (("workflow", workflow), ("status", status)) if v is not None}
            expect_cli(["list", *base, *flag, *sflag, "--limit", "64"], compact(want), "filters")
            expect_query(store, dict(args, limit=64), want, "query filters")
    for size in (1, 5, 17):
        for workflow in (None, "alpha"):
            want = [r for r in rows if workflow in (None, r["workflowId"])]
            flag = [] if workflow is None else ["--workflow", workflow]
            args = {} if workflow is None else {"workflow": workflow}
            seen, cursor = [], None
            for _ in range(len(want) + 2):
                page = want[len(seen):len(seen) + size]
                cflag = [] if cursor is None else ["--after", cursor]
                expect_cli(["list", *base, *flag, "--limit", str(size), *cflag], compact(page), "pages")
                if size > 1:
                    expect_query(store, dict(args, limit=size, **({} if cursor is None else {"after": cursor})),
                                 page, "query pages")
                if not page:
                    break
                seen += page
                cursor = page[-1]["sessionId"]
            check(seen == want, f"pages of {size} concatenate exactly")
    expect_unavailable(["list", *base, "--after", "999"], "missing cursor")
    expect_unavailable(["list", *base, "--workflow", "beta", "--after", "1", "--limit", "0"], "filtered cursor")
    expect_query_refused(store, '{ workflowSessions(after: "999") { sessionId } }', "query missing cursor")
    for document in ('{ workflowSessions(limit: 65) { sessionId } }', '{ workflowSessions(status: "running") { sessionId } }',
                     '{ workflowSessions(after: "01") { sessionId } }'):
        expect_query_refused(store, document, "query bad input")

    good = f"{{ workflowSessions {{ {FIELDS} }} }}"
    for label, kwargs in (("bearer", {"bearer": "0" * 64}), ("host", {"host_header": "localhost:1"})):
        status, parsed, _ = query(store, good, **kwargs)
        check(status == 401 and "sessionId\"" not in json.dumps(parsed), f"wrong {label}: {status} {parsed}")
    for document in ("mutation { workflowSessions { sessionId } }", "{ sessionStatus { sessionId } }",
                     "{ workflowSessions { path } }", '{ workflowSessions(store: "/x") { sessionId } }',
                     "{ a: workflowSessions { sessionId } b: workflowSessions { sessionId } }"):
        status, parsed, _ = query(store, document)
        check(parsed is not None and parsed.get("errors") and "sessionId\"" not in json.dumps(parsed.get("data")),
              f"refused document {document}: {status} {parsed}")
    disconnect_case(store)
    check(snapshot(store) == before, "every read leaves the store unchanged")

    (host_dir(store, 3) / "t-staging").write_text("junk")
    (host_dir(store, 3) / "t-staging").chmod(0o600)
    expect_cli(["list", *base, "--limit", "64"], compact(rows), "staging is ignored")
    return store, rows


def refusal_cases(source, rows):
    def damaged(name, mutate, what):
        store = WORK / f"bad-{name}"
        shutil.copytree(source, store, symlinks=True)
        mutate(store)
        before = snapshot(store)
        # The damaged run is old, so the first page alone would look fine.
        expect_unavailable(["list", "--store", store, "--limit", "1"], what)
        expect_unavailable(["latest", "--store", store], what)
        expect_query_refused(store, "{ workflowSessions(limit: 1) { sessionId } }", what)
        check(snapshot(store) == before, f"{what}: refusal leaves the store unchanged")

    def rewrite(path, data):
        path.write_bytes(data)

    def flip(path):
        data = bytearray(path.read_bytes())
        data[-1] ^= 1
        rewrite(path, bytes(data))

    # An untouched copy reads normally, so each refusal below comes from its change.
    control = WORK / "control-copy"
    shutil.copytree(source, control, symlinks=True)
    expect_cli(["list", "--store", control, "--limit", "64"], compact(rows), "untouched copy")

    def acl(path):
        r = subprocess.run(["/bin/chmod", "+a", "everyone allow read", str(path)], capture_output=True, text=True,
                           timeout=30, env=ENV, cwd=WORK)
        # A missing prerequisite fails the gate. It is never skipped.
        check(r.returncode == 0, f"chmod +a applies to {path.name}: {r.stderr!r}")

    damaged("acl-root", lambda s: acl(s), "ACL on root")
    damaged("acl-host", lambda s: acl(host_dir(s, 1)), "ACL on host directory")
    damaged("acl-receipt", lambda s: acl(host_dir(s, 1) / "receipt"), "ACL on receipt")
    damaged("acl-source", lambda s: acl(host_dir(s, 1) / "source"), "ACL on source")
    damaged("shared", lambda s: s.chmod(0o755), "shared root")
    damaged("source", lambda s: flip(host_dir(s, 1) / "source"), "wrong source")
    damaged("pin", lambda s: flip(host_dir(s, 1) / "instance"), "wrong pin")
    damaged("nopin", lambda s: (host_dir(s, 1) / "instance").unlink(), "missing pin")
    damaged("manifest", lambda s: flip(host_dir(s, 5) / "lineage"), "wrong manifest")
    damaged("journal", lambda s: os.truncate(s / f"{1:016x}" / "journal", 100), "truncated journal")
    damaged("orphan", lambda s: (s / f"h-{900:016x}").mkdir(mode=0o700), "orphan host")
    damaged("link", lambda s: (host_dir(s, 1) / "receipt").rename(host_dir(s, 1) / "receipt.real")
            or (host_dir(s, 1) / "receipt").symlink_to("receipt.real"), "linked receipt")

    link = WORK / "root-link"
    link.symlink_to(source)
    expect_unavailable(["list", "--store", link], "linked root")
    expect_unavailable(["list", "--store", WORK / "absent"], "missing root")

    stale = new_store("stale")
    out = produce(stale, 1, question_plan("t"))
    old = (host_dir(stale, 1) / "receipt").read_bytes()
    question = json.loads(out).get("pending_question") if out.startswith("{") else None
    if check(question is not None, f"stale: question parks {out!r}"):
        code, _, err = noko(["workflow", "continue", "--store", stale, "--run-id", 1, "--question-id", question["id"],
                             "--if-revision", question["revision"], "--answer", "true", *launch_grant()],
                            DRIVER, {"RH_CRASH_POINT": "after_answer"})
        check(code == 42, f"stale: the driver stops after the committed answer: {code} {err!r}")
        check((host_dir(stale, 1) / "receipt").read_bytes() != old, "stale: the answer publishes a receipt")
        expect_cli(["list", "--store", stale], compact([row(1, "t", "nonterminal")]), "stale: fresh head")
        check(not (WORK / "grant/starts").exists(), "the answer cut started no provider")
        (host_dir(stale, 1) / "receipt").write_bytes(old)
        expect_unavailable(["list", "--store", stale], "stale receipt after append")


def boot_cases():
    store = new_store("boots")
    produce(store, 1, literal_plan("one"))
    produce(store, 2, literal_plan("two"), DRIVER, {"RH_FAKE_BOOT": "1"})
    boots = {rid: (host_dir(store, rid) / "binding").read_bytes()[152:168] for rid in (1, 2)}
    check(boots[1] != boots[2], "two boot ids")
    names = {1: "one", 2: "two"}
    rows = [row(rid, names[rid], "completed") for rid in sorted((1, 2), key=lambda r: boots[r])]
    expect_cli(["list", "--store", store], compact(rows), "boot groups")
    expect_unavailable(["latest", "--store", store], "latest across boots")
    expect_cli(["latest", "--store", store, "--workflow", "two"], compact([row(2, "two", "completed")]), "one boot")


def usage_cases(store):
    s = ["--store", str(store)]
    # Without --store these two read the default run store below HOME
    # (docs/migration/noko-run-defaults.md). This HOME has none.
    for verb in ("list", "latest"):
        got = noko(["session", verb])
        check(got == (0, "SESSION\tWORKFLOW\tSTATUS\n", ""), f"default store {verb}: {got}")
        check(not (WORK / "home" / ".noko").exists(), f"default store {verb} created folders")
    bad = [["list", "--store"], ["list", "--store", "relative"], ["list", *s, "--limit"],
           ["list", *s, "--limit", "65"], ["list", *s, "--limit", "-1"], ["list", *s, "--limit", "+1"],
           ["list", *s, "--limit", "01"], ["list", *s, "--limit", "18446744073709551616"],
           ["list", *s, "--after", "0"], ["list", *s, "--after", "07"], ["list", *s, "--status", "running"],
           ["list", *s, "--status", "Completed"], ["list", *s, "--scope", "all"], ["list", *s, "--output", "yaml"],
           ["list", *s, "--workflow", "a/b"], ["list", *s, "--workflow", "a" * 129], ["list", *s, "--bogus", "1"],
           ["list", *s, "--limit", "1", "--limit", "1"], ["list", *s, *s], ["list", "--limit", "1", *s],
           ["latest", *s, "--limit", "1"], ["latest", *s, "--status", "failed"], ["latest", *s, "--after", "1"],
           ["latest", *s, "extra"]]
    for args in bad:
        got = noko(["session", *args])
        check(got == (2, "", USAGE), f"usage {args}: {got}")
    feed = WORK / "stdin"
    feed.write_text("0" * 64 + "\n")
    serve = ["workflow", "serve", "--session-directory", *s, "--once"]
    directory = [(args, SERVE_USAGE) for args in
                 (serve[:-1], [*serve, "--models"], [*serve, "--views"], [*serve, "--control"], [*serve, "extra"])]
    # Only the leading mode selects a host, so these two mixtures belong to it.
    leading = [(["workflow", "serve", "--runtime", "1", *s, "--once", "--session-directory"], RUNTIME_USAGE),
               (["workflow", "serve", "--catalog", "--session-directory"], CATALOG_USAGE)]
    before = sorted((str(p.relative_to(store)), p.lstat().st_size, p.lstat().st_mtime_ns) for p in store.rglob("*"))
    for args, wanted in directory + leading:
        with feed.open("rb") as stdin:
            r = subprocess.run([BIN, *args], stdin=stdin, capture_output=True, text=True, timeout=30, env=ENV, cwd=WORK)
            unread = os.lseek(stdin.fileno(), 0, os.SEEK_CUR) == 0
        check((r.returncode, r.stdout, r.stderr) == (2, "", wanted) and unread,
              f"launch refused before stdin or bind {args}: {r.returncode} {r.stderr!r}")
    after = sorted((str(p.relative_to(store)), p.lstat().st_size, p.lstat().st_mtime_ns) for p in store.rglob("*"))
    check(before == after, "a refused launch changed the store")


empty_cases()
main_store, main_rows = main_cases()
refusal_cases(main_store, main_rows)
boot_cases()
usage_cases(main_store)
print(f"checked {CHECKED[0]} conditions, {len(FAILURES)} failures")
sys.exit(1 if FAILURES else 0)
