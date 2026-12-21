#!/usr/bin/env python3
"""Acceptance for `noko work serve --store ROOT --topic TOPIC --once`.

    .raven/raven builds run -- python -B tests/graphql_work/check.py BINARY [BINARY ...]

Each BINARY is a freshly built or shipped `noko` (the gate passes the checked,
the optimized and the shipped CLI). Everything runs against the real executables
over real private synthetic boards in RAVEN_RUN_DIR and real ephemeral loopback
sockets, with no external service, account, provider or desktop. Boards are made
only with the shipped `noko work` commands, whose write grants appear only in
fixture setup. The checks:

* discovery: the root index and the work help list the one ID and syntax, the mode
  help equals an oracle written here independently of the source, and invalid
  forms exit 2 before stdin is read;
* parity: for two interleaved topics with a nested project and tasks of
  different statuses, the GraphQL list equals the independently decoded
  `noko work list --json` projection (exact anchor, order, version, six and seven
  row boundaries), no foreign title appears, and the directory entries, modes and
  bytes are identical before and after;
* a committed retitle between two listener processes shows the new title,
  revision and version, with the other topic's rows unchanged at the new version;
* empty, register-only, unknown-topic, missing, unsafe-mode, symlinked and
  truncated boards fail both interfaces, GraphQL as RESOLVER with null data;
* hostile requests never return data or task text and never change the board.

The zero-read and at-most-one-read counts are asserted by the Odin tests in
odin/cmd/noko. Logs and scratch stay under .raven. Standard library only.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

ID = "noko.work.serve"
SYNTAX = "noko work serve --store ROOT --topic TOPIC --once"
USAGE = "usage: noko work serve --store ROOT --topic TOPIC --once\n"
# Independent byte oracle of `noko work serve --help`.
HELP_ORACLE = "".join([
    "usage: noko work serve --store ROOT --topic TOPIC --once\n",
    "Serve the committed task list of one topic on 127.0.0.1 over GraphQL. ROOT is\n",
    "an absolute private work board directory and TOPIC is topic:SLUG. Both are fixed\n",
    "at launch and no request can name another store or topic. Nothing is created,\n",
    "repaired, written or launched. stdin carries exactly 64 lowercase hex\n",
    "characters and one LF, then EOF. The request sends it as\n",
    '"Authorization: Bearer <secret>". On success stdout receives one line,\n',
    "http://127.0.0.1:PORT/graphql. Exactly one request is served, the server stops\n",
    "after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.\n",
    "Query: { workList { topic storeVersion totalRows truncated\n",
    "         rows { id anchor title status revision } } }\n",
    "One root field without arguments and a document of at most 8 KiB. The answer\n",
    "comes from one committed snapshot, the same read as noko work list --store ROOT\n",
    "--topic TOPIC --json. storeVersion is that board-wide version, so a change in\n",
    "another topic can advance it. rows are the first 6 rows of the list in the same\n",
    "ID order, including the anchor row. totalRows counts all rows and truncated is\n",
    "true when more than 6 exist. id, storeVersion and revision are decimal strings.\n",
    "A missing, empty, unregistered, unsafe or corrupt board answers with the\n",
    "RESOLVER error and null data, with no read detail.\n",
])
QUERY = "{ workList { topic storeVersion totalRows truncated rows { id anchor title status revision } } }"
CANARY = "CANARY-TITLE-0c6f"
LIMIT = 6

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(tempfile.mkdtemp(prefix="graphql-work.", dir=run_dir(ROOT)))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
LEAKS = []  # every byte stream a host produced, scanned for secrets at the end


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def cli(binary, args, stdin=b"", timeout=60):
    p = subprocess.run([str(binary), *map(str, args)], input=stdin, capture_output=True, env=ENV, cwd=RUN, timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def tree(root):
    """Names, modes and content digests of everything under root, links not followed."""
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", st.st_mode & 0o7777)
            else:
                seen[rel] = ("file", st.st_mode & 0o7777, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


class Board:
    """A private synthetic board driven only by the shipped work commands."""

    def __init__(self, binary, path):
        self.binary, self.path = binary, Path(path)
        self.path.mkdir(mode=0o700)
        os.chmod(self.path, 0o700)
        self.version = 0

    def grant(self, action):
        return ["--profile", "local", "--target", "local", "--operation", f"noko.work.{action}", "--write",
                "--expected", str(self.version)]

    def edit(self, topic, action, *pos):
        code, out, err = cli(self.binary, ["work", action, "--store", self.path, "--topic", topic, "--json",
                                           *self.grant(action), *pos])
        j = json.loads(out) if out.strip().startswith("{") else {}
        if not check(code == 0 and j.get("outcome") == "ok", f"fixture {action} {pos}: exit {code} {out[:200]!r} {err!r}"):
            raise SystemExit(1)
        self.version = int(j["store_version"])
        return j

    def create(self, topic, kind, title, parent=None):
        j = self.edit(topic, "create", kind, title, *([str(parent)] if parent else []))
        return int(j["task"]), int(j.get("revision", 0))

    def status(self, topic, task, status, revision):
        return int(self.edit(topic, "status", str(task), status, str(revision)).get("revision", revision))


def list_json(binary, path, topic):
    code, out, err = cli(binary, ["work", "list", "--store", path, "--topic", topic, "--json"])
    return code, (json.loads(out) if out.strip().startswith("{") else {}), err


def projection(topic, j):
    """The GraphQL answer the design derives from the CLI list, decoded independently."""
    rows = j["view"]["rows"]
    return {"topic": topic, "storeVersion": str(j["store_version"]), "totalRows": len(rows), "truncated": len(rows) > LIMIT,
            "rows": [{"id": str(r["id"]), "anchor": r["anchor"], "title": r["title"], "status": r["status"],
                      "revision": str(r["revision"])} for r in rows[:LIMIT]]}


class Host:
    """One `work serve` process with its announced URL."""

    def __init__(self, binary, store, topic, token, tail=None):
        args = tail if tail is not None else ["work", "serve", "--store", str(store), "--topic", topic, "--once"]
        self.token = token
        self.proc = subprocess.Popen([str(binary), *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        self.proc.stdin.write(token.encode() + b"\n")
        self.proc.stdin.close()
        self.port = None
        ready = select.select([self.proc.stdout], [], [], 20)[0]
        self.line = self.proc.stdout.readline().decode() if ready else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", self.line)
        if m:
            self.port = int(m.group(1))

    def request(self, raw, timeout=15, read=True):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=timeout)
        try:
            try:
                s.sendall(raw)
            except OSError:
                pass  # the host may refuse and close before the whole body is sent
            if not read:
                return None
            chunks = []
            while True:
                try:
                    chunk = s.recv(65536)
                except (socket.timeout, ConnectionResetError):
                    break
                if not chunk:
                    break
                chunks.append(chunk)
            return b"".join(chunks)
        finally:
            s.close()

    def post(self, body, token=None, host=None, auth=True):
        body = body if isinstance(body, bytes) else body.encode()
        lines = [b"POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}".encode(),
                 b"Content-Type: application/json", f"Content-Length: {len(body)}".encode()]
        if auth:
            lines.append(f"Authorization: Bearer {token or self.token}".encode())
        return self.request(b"\r\n".join(lines) + b"\r\n\r\n" + body)

    def finish(self, timeout=30):
        try:
            code = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            code = None
        rest = self.proc.stdout.read().decode("utf-8", "replace")
        err = self.proc.stderr.read().decode("utf-8", "replace")
        self.proc.stdout.close()
        self.proc.stderr.close()
        LEAKS.append((self.token, self.line + rest + err))
        return code, rest, err


def parse(response):
    head, _, body = (response or b"").partition(b"\r\n\r\n")
    m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    return (int(m.group(1)) if m else None), body.decode("utf-8", "replace")


def graphql_body(document):
    return json.dumps({"query": document})


def token():
    return hashlib.sha256(os.urandom(32)).hexdigest()


def serve_once(binary, store, topic, send):
    """Start a host, let `send(host)` talk to it, reap it, return (reply, exit, stdout, stderr)."""
    host = Host(binary, store, topic, token())
    if not check(host.port is not None, f"no announced URL for {Path(store).name}: {host.line!r}"):
        host.finish(5)
        return None, None, "", ""
    reply = send(host)
    code, out, err = host.finish()
    gone = False
    try:
        socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
    except OSError:
        gone = True
    check(code is not None, f"{Path(store).name}: the one-shot host never exited")
    check(gone, f"{Path(store).name}: the listener is still open after exit")
    LEAKS.append((host.token, (reply or b"").decode("utf-8", "replace")))
    return reply, code, out, err


def query(binary, store, topic, document=QUERY):
    reply, code, out, err = serve_once(binary, store, topic, lambda h: h.post(graphql_body(document)))
    status, body = parse(reply)
    return status, body, code, err


def expect_list(binary, board, topic, label):
    """The GraphQL list equals the CLI projection, and nothing under the board changed."""
    before = tree(board)
    code, cli_json, err = list_json(binary, board, topic)
    check(code == 0, f"{label}: CLI list exit {code} {err!r}")
    status, body, exit_code, err = query(binary, board, topic)
    check(status == 200 and exit_code == 0, f"{label}: HTTP {status}, exit {exit_code}, {err!r}")
    data = json.loads(body) if status == 200 and body.startswith("{") else {}
    expected = projection(topic, cli_json) if code == 0 else None
    check("errors" not in data and data.get("data", {}).get("workList") == expected, f"{label}: GraphQL differs from the CLI: {body[:400]}")
    check(tree(board) == before, f"{label}: the board changed")
    check(list_json(binary, board, topic)[1] == cli_json, f"{label}: the CLI list changed")
    return expected


def expect_unavailable(binary, store, topic, label):
    """Both interfaces refuse. GraphQL answers RESOLVER with null data and the board is untouched."""
    before = tree(store) if Path(store).is_dir() else None
    code, _, _ = list_json(binary, store, topic)
    check(code != 0, f"{label}: the CLI list unexpectedly succeeded")
    status, body, exit_code, err = query(binary, store, topic)
    data = json.loads(body) if status == 200 and body.startswith("{") else {}
    check(status == 200 and data.get("data") is None and "RESOLVER" in body, f"{label}: not a RESOLVER answer: {status} {body[:300]}")
    check(exit_code == 0, f"{label}: exit {exit_code}")
    check(CANARY not in body and str(store) not in body, f"{label}: the refusal leaks")
    if before is not None:
        check(tree(store) == before, f"{label}: the board changed")


def invalid_forms(binary):
    for bad in ([], ["--store"], ["--store", "/x"], ["--store", "/x", "--topic", "topic:a"],
                ["--store", "/x", "--topic", "topic:a", "--once", "--once"],
                ["--topic", "topic:a", "--store", "/x", "--once"], ["--store", "/x", "--topic", "topic:a", "--once", "--write"],
                ["--store", "/x", "--topic", "topic:a", "--once", "--json"], ["--store", "x", "--topic", "topic:a", "--once"],
                ["--store", "/x", "--topic", "a", "--once"], ["--store", "/x", "--topic", "topic:A", "--once"],
                ["--help", "--once"], ["--catalog"]):
        # stdin stays open and empty: only an exit before any read returns in time.
        p = subprocess.Popen([str(binary), "work", "serve", *bad], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        try:
            code = p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
            code = None
        stdout, stderr = p.stdout.read(), p.stderr.read()
        for stream in (p.stdin, p.stdout, p.stderr):
            stream.close()
        check(code == 2 and stdout == b"" and stderr.decode() == USAGE, f"invalid form {bad}: exit {code} {stdout!r} {stderr!r}")


def suite(binary):
    label = Path(binary).parent.name + "/" + Path(binary).name
    print(f"== {label}", flush=True)
    suite_dir = RUN / f"suite-{Path(binary).parent.name}-{abs(hash(str(binary))) % 10**8}"
    suite_dir.mkdir(mode=0o700)

    # Discovery: the unique ID and exact syntax, mode help bytes, usage failures.
    code, root, err = cli(binary, ["--help"])
    check(code == 0 and root.count(f"\n  {ID}  ") == 1 and f"syntax:  {SYNTAX}\n" in root, "root index lacks the work serve entry")
    check("noko work serve --help," in root and "\nlocal work list over loopback GraphQL:\n" in root, "root index lacks the group or footer")
    code, out, err = cli(binary, ["work", "--help"])
    check(code == 0 and f"  {ID}  " in out and SYNTAX in out, "work help lacks the serve entry")
    code, out, err = cli(binary, ["work", "serve", "--help"], stdin=None)
    check((code, out, err) == (0, HELP_ORACLE, ""), "mode help differs from the independent oracle")
    invalid_forms(binary)

    # Two interleaved topics: alpha has a folder, a nested project and tasks of
    # different statuses (seven rows with the anchor), beta has exactly six rows.
    board = Board(binary, suite_dir / "board")
    alpha, beta = "topic:alpha", "topic:beta"
    board.edit(alpha, "register")
    folder, _ = board.create(alpha, "folder", "Alpha folder")
    board.edit(beta, "register")
    project, _ = board.create(alpha, "project", "Alpha project", folder)
    bproject, _ = board.create(beta, "project", "Beta project")
    t1, r1 = board.create(alpha, "task", f"{CANARY} alpha one", project)
    b1, _ = board.create(beta, "task", "Beta one", bproject)
    t2, r2 = board.create(alpha, "task", "Alpha two ✓ café", project)
    b2, _ = board.create(beta, "task", "Beta two", bproject)
    board.create(alpha, "task", "Alpha three", project)
    board.create(beta, "task", "Beta three", bproject)
    board.create(alpha, "task", "Alpha four", project)
    board.create(beta, "task", "Beta four", bproject)
    board.status(alpha, t1, "in-progress", r1)
    mid = board.status(alpha, t2, "in-progress", r2)
    board.status(alpha, t2, "done", mid)

    a_view = expect_list(binary, board.path, alpha, "alpha")
    b_view = expect_list(binary, board.path, beta, "beta")
    check(a_view and a_view["totalRows"] == 7 and a_view["truncated"] and len(a_view["rows"]) == LIMIT, "alpha is not the seven row boundary")
    check(b_view and b_view["totalRows"] == 6 and not b_view["truncated"] and len(b_view["rows"]) == LIMIT, "beta is not the six row boundary")
    check(a_view and a_view["rows"][0]["anchor"] is True and all(r["anchor"] is False for r in a_view["rows"][1:]), "alpha anchor flags")
    check(b_view and all("Alpha" not in r["title"] and CANARY not in r["title"] for r in b_view["rows"]), "beta shows a foreign title")
    check(a_view and a_view["rows"][-1]["title"] != "Alpha four", "the seventh row leaked into the prefix")
    check(a_view and len({r["status"] for r in a_view["rows"]}) >= 2, "alpha does not mix statuses")

    # A committed retitle between two listener processes. The other topic keeps its rows
    # and the board-wide version advances for both.
    board.edit(alpha, "retitle", str(t1), "Alpha one renamed")
    a_after = expect_list(binary, board.path, alpha, "alpha after retitle")
    b_after = expect_list(binary, board.path, beta, "beta after alpha retitle")
    if a_view and a_after and b_view and b_after:
        check(a_after["rows"][3]["title"] == "Alpha one renamed" and a_after["rows"][3]["revision"] != a_view["rows"][3]["revision"],
              "the retitle is not visible with a new revision")
        check(int(a_after["storeVersion"]) > int(a_view["storeVersion"]), "the version did not advance")
        check(b_after["storeVersion"] == a_after["storeVersion"] and b_after["rows"] == b_view["rows"], "beta rows changed or version differs")
    # Beta grows to seven rows and becomes truncated.
    board.create(beta, "task", "Beta five", bproject)
    b_seven = expect_list(binary, board.path, beta, "beta seven rows")
    check(b_seven and b_seven["totalRows"] == 7 and b_seven["truncated"], "beta did not cross the boundary")

    # Hostile requests: no data, no task text, no board change.
    before = tree(board.path)
    hostile = {
        "wrong bearer": lambda h: h.post(graphql_body(QUERY), token="0" * 64),
        "no bearer": lambda h: h.post(graphql_body(QUERY), auth=False),
        "wrong host": lambda h: h.post(graphql_body(QUERY), host="localhost:1"),
        "mutation": lambda h: h.post(graphql_body("mutation { workList { totalRows } }")),
        "topic argument": lambda h: h.post(graphql_body('{ workList(topic: "topic:beta") { totalRows } }')),
        "store argument": lambda h: h.post(graphql_body('{ workList(store: "/") { totalRows } }')),
        "other root": lambda h: h.post(graphql_body("{ sessionStatus { sessionId } }")),
        "second root": lambda h: h.post(graphql_body("{ a: workList { totalRows } b: workList { truncated } }")),
        "introspection": lambda h: h.post(graphql_body("{ __schema { types { name } } }")),
        "bad json": lambda h: h.post("not json"),
        "unknown field": lambda h: h.post(graphql_body("{ workList { rows { comments } } }")),
        # Byte limits and routing: a document over 8 KiB, a body over any cap, a wrong method and a wrong path.
        "oversized document": lambda h: h.post(graphql_body("{ workList { totalRows } }" + " " * 9000)),
        "oversized body": lambda h: h.post(b"{" + b" " * (2 * 1024 * 1024)),
        "wrong method": lambda h: h.request(f"GET /graphql HTTP/1.1\r\nHost: 127.0.0.1:{h.port}\r\nAuthorization: Bearer {h.token}\r\n\r\n".encode()),
        "wrong path": lambda h: h.request(
            (f"POST /other HTTP/1.1\r\nHost: 127.0.0.1:{h.port}\r\nAuthorization: Bearer {h.token}\r\n"
             f"Content-Type: application/json\r\nContent-Length: {len(graphql_body(QUERY))}\r\n\r\n").encode()
            + graphql_body(QUERY).encode()),
    }
    for name, send in hostile.items():
        reply, code, out, err = serve_once(binary, board.path, alpha, send)
        status, body = parse(reply)
        data = json.loads(body) if body.startswith("{") else {}
        check(not data.get("data") and CANARY not in body and "Alpha" not in body, f"hostile {name}: data or task text returned: {status} {body[:200]}")
        check(code is not None, f"hostile {name}: the host did not exit")
    check(tree(board.path) == before, "a hostile request changed the board")

    # A disconnect before any request ends the one-shot host and changes nothing.
    serve_once(binary, board.path, alpha, lambda h: h.request(b"", read=False))
    check(tree(board.path) == before, "a disconnect changed the board")

    # Unavailable boards: empty directory, register-only topic, unknown topic, missing,
    # unsafe mode, symlink and truncated image. Both interfaces refuse.
    empty = suite_dir / "empty"
    empty.mkdir(mode=0o700)
    expect_unavailable(binary, empty, alpha, "empty directory")
    expect_unavailable(binary, suite_dir / "missing", alpha, "missing root")
    only = Board(binary, suite_dir / "register-only")
    only.edit(alpha, "register")
    expect_unavailable(binary, only.path, alpha, "register-only topic")
    expect_unavailable(binary, board.path, "topic:unknown", "unknown topic")
    unsafe = suite_dir / "unsafe"
    shutil.copytree(board.path, unsafe)
    os.chmod(unsafe, 0o755)
    expect_unavailable(binary, unsafe, alpha, "unsafe mode")
    link = suite_dir / "link"
    link.symlink_to(board.path, target_is_directory=True)
    expect_unavailable(binary, link, alpha, "symlinked root")
    broken = suite_dir / "truncated"
    shutil.copytree(board.path, broken)
    image = broken / "board.img"
    image.write_bytes(image.read_bytes()[: max(1, image.stat().st_size // 2)])
    os.chmod(image, 0o600)
    expect_unavailable(binary, broken, alpha, "truncated image")


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    for binary in binaries:
        if not os.access(binary, os.X_OK):
            sys.exit(f"missing executable {binary}")
        suite(binary)
    # No host stream or reply carries a launch bearer.
    for secret, text in LEAKS:
        check(secret not in text, "a launch bearer appeared in host output or a reply")
    check(CHECKED[0] >= 50 * len(binaries), f"only {CHECKED[0]} checks ran")
    print(f"{CHECKED[0]} checks, {len(FAILURES)} failures, scratch {RUN}", flush=True)
    if FAILURES:
        sys.exit(1)
    shutil.rmtree(RUN, ignore_errors=True)


main()
