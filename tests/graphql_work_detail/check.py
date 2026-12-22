#!/usr/bin/env python3
"""Acceptance for `noko work serve --profile show|lanes`.

    .raven/raven builds run -- python -B tests/graphql_work_detail/check.py BINARY [BINARY ...]

Each BINARY is a freshly built or shipped `noko`. Everything runs against the real
executables over real private synthetic boards in RAVEN_RUN_DIR and real ephemeral
loopback sockets, with no external service, account, provider or desktop. Boards
are made only with the shipped `noko work` commands, whose write grants appear only
in fixture setup and between reads. The checks:

* discovery: invalid forms exit 2 before stdin is read and each profile has its
  own offline help;
* parity: for two topics with a folder, a nested project, tasks with several
  placements, comments and related tasks, the GraphQL show and lanes equal the
  independently decoded `noko work show|lanes --json`, pages reassemble across lane
  boundaries and the directory entries, modes and bytes are identical around
  every read and refusal;
* a committed change between two listener processes shows the new version, a
  stale continuation is refused, and a change of only the other topic still
  refuses the old continuation;
* a foreign task, missing task, missing, register-only, unsafe, symlinked and
  truncated boards give RESOLVER with null data;
* hostile requests return neither data nor sentinel text and never change the board.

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

PAGE = 6
# 40 aliases exceed the alias budget of 32. The document stays far below the 8 KiB,
# token and selection limits, so only that budget can refuse it.
OVERFLOW = "{ workShow(offset: 0, limit: 6) { " + " ".join(f"c{i}: comments {{ id }}" for i in range(40)) + " } }"
SHOW_USAGE = "usage: noko work serve --profile show --store ROOT --topic TOPIC --task ID --once\n"
LANES_USAGE = "usage: noko work serve --profile lanes --store ROOT --topic TOPIC --once\n"
SENTINEL = "CANARY-DETAIL-5d1e"
FOREIGN = "CANARY-BETA-9a77"
STATUSES = ["proposed", "backlog", "todo", "in-progress", "waiting-user", "pending_review",
            "approved-for-merge", "verifying-integration", "blocked", "done", "cancelled"]
ROW = "id kind title status revision position depth"

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(tempfile.mkdtemp(prefix="graphql-work-detail.", dir=run_dir(ROOT)))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
LEAKS = []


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
    def __init__(self, binary, path):
        self.binary, self.path = binary, Path(path)
        self.path.mkdir(mode=0o700)
        os.chmod(self.path, 0o700)
        self.version = 0

    def edit(self, topic, action, *pos):
        grant = ["--profile", "local", "--target", "local", "--operation", f"noko.work.{action}", "--write",
                 "--expected", str(self.version)]
        code, out, err = cli(self.binary, ["work", action, "--store", self.path, "--topic", topic, "--json", *grant, *pos])
        j = json.loads(out) if out.strip().startswith("{") else {}
        if not check(code == 0 and j.get("outcome") == "ok", f"fixture {action} {pos}: exit {code} {out[:200]!r} {err!r}"):
            raise SystemExit(1)
        self.version = int(j["store_version"])
        return j

    def revision(self, topic, task):
        code, j = cli_view(self.binary, self.path, topic, "show", task)
        return int(j["view"]["row"]["revision"])

    def create(self, topic, kind, title, parent=None):
        j = self.edit(topic, "create", kind, title, *([str(parent)] if parent else []))
        return int(j["task"]), int(j.get("revision", 0))


def cli_view(binary, path, topic, action, *pos):
    code, out, err = cli(binary, ["work", action, "--store", path, "--topic", topic, "--json", *pos])
    j = json.loads(out) if out.strip().startswith("{") else {}
    return code, j


def show_projection(j, offset, limit):
    v, d = str(j["store_version"]), j["view"]
    row = {k: str(d["row"][k]) if k in ("id", "revision", "position") else d["row"][k]
           for k in ("id", "kind", "title", "status", "revision", "position", "depth")}
    comments = d["comments"]
    page = comments[offset:offset + limit]
    return {"storeVersion": v, "row": row,
            "placements": [{"parent": str(p["parent"]), "position": str(p["position"]), "primary": p["primary"]} for p in d["placements"]],
            "totalComments": len(comments), "truncated": offset + limit < len(comments),
            "comments": [{"id": str(c["id"]), "body": c["body"]} for c in page]}


def lanes_row(r):
    return {"id": str(r["id"]), "kind": r["kind"], "title": r["title"], "status": r["status"],
            "revision": str(r["revision"]), "position": str(r["position"]), "depth": r["depth"]}


def lanes_projection(j, offset, limit):
    rows = j["view"]["rows"]
    counts = j["view"]["counts"]
    return {"storeVersion": str(j["store_version"]), "totalRows": len(rows), "truncated": offset + limit < len(rows),
            "counts": [{"status": s, "count": counts[s]} for s in STATUSES],
            "rows": [lanes_row(r) for r in rows[offset:offset + limit]]}


class Host:
    def __init__(self, binary, args, token):
        self.token = token
        self.proc = subprocess.Popen([str(binary), "work", "serve", *map(str, args)], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        self.proc.stdin.write(token.encode() + b"\n")
        self.proc.stdin.close()
        self.port = None
        ready = select.select([self.proc.stdout], [], [], 20)[0]
        self.line = self.proc.stdout.readline().decode() if ready else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", self.line)
        if m:
            self.port = int(m.group(1))

    def request(self, raw, read=True):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=15)
        try:
            try:
                s.sendall(raw)
            except OSError:
                pass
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


def graphql_body(document, variables=None):
    payload = {"query": document}
    if variables is not None:
        payload["variables"] = variables
    return json.dumps(payload)


def token():
    return hashlib.sha256(os.urandom(32)).hexdigest()


def serve_once(binary, args, send):
    host = Host(binary, args, token())
    if not check(host.port is not None, f"no announced URL for {args[:2]}: {host.line!r}"):
        host.finish(5)
        return None, None
    reply = send(host)
    code, out, err = host.finish()
    gone = False
    try:
        socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
    except OSError:
        gone = True
    check(code is not None, "the one-shot host never exited")
    check(gone, "the listener is still open after exit")
    LEAKS.append((host.token, (reply or b"").decode("utf-8", "replace")))
    return reply, code


def show_args(store, topic, task):
    return ["--profile", "show", "--store", store, "--topic", topic, "--task", task, "--once"]


def lanes_args(store, topic):
    return ["--profile", "lanes", "--store", store, "--topic", topic, "--once"]


def ask(binary, args, document, variables=None):
    reply, code = serve_once(binary, args, lambda h: h.post(graphql_body(document, variables)))
    status, body = parse(reply)
    data = json.loads(body) if status == 200 and body.startswith("{") else {}
    return status, body, data, code


def show_query(offset, limit, version=None):
    arg = f', version: "{version}"' if version is not None else ""
    return (f"{{ workShow(offset: {offset}, limit: {limit}{arg}) {{ storeVersion totalComments truncated row {{ {ROW} }} "
            "placements { parent position primary } comments { id body } } }")


def lanes_query(offset, limit, version=None):
    arg = f', version: "{version}"' if version is not None else ""
    return (f"{{ workLanes(offset: {offset}, limit: {limit}{arg}) {{ storeVersion totalRows truncated counts {{ status count }} "
            f"rows {{ {ROW} }} }} }}")


def expect_show(binary, board, topic, task, offset, limit, label, version=None):
    before = tree(board)
    code, j = cli_view(binary, board, topic, "show", task)
    check(code == 0, f"{label}: CLI show exit {code}")
    status, body, data, exit_code = ask(binary, show_args(board, topic, task), show_query(offset, limit, version))
    expected = show_projection(j, offset, limit) if code == 0 else None
    check(status == 200 and exit_code == 0 and "errors" not in data and data.get("data", {}).get("workShow") == expected,
          f"{label}: show differs from the CLI: {body[:500]}")
    check(tree(board) == before, f"{label}: the board changed")
    return expected


def expect_lanes(binary, board, topic, offset, limit, label, version=None):
    before = tree(board)
    code, j = cli_view(binary, board, topic, "lanes")
    check(code == 0, f"{label}: CLI lanes exit {code}")
    status, body, data, exit_code = ask(binary, lanes_args(board, topic), lanes_query(offset, limit, version))
    expected = lanes_projection(j, offset, limit) if code == 0 else None
    check(status == 200 and exit_code == 0 and "errors" not in data and data.get("data", {}).get("workLanes") == expected,
          f"{label}: lanes differ from the CLI: {body[:500]}")
    check(tree(board) == before, f"{label}: the board changed")
    return expected


def expect_refused(binary, args, document, label, board=None, variables=None):
    before = tree(board) if board is not None and Path(board).is_dir() else None
    status, body, data, exit_code = ask(binary, args, document, variables)
    check(not data.get("data"), f"{label}: data returned: {body[:300]}")
    check(SENTINEL not in body and FOREIGN not in body and "topic:" not in body, f"{label}: the refusal leaks: {body[:300]}")
    check(exit_code == 0, f"{label}: exit {exit_code}")
    if before is not None:
        check(tree(board) == before, f"{label}: the board changed")
    return status, body, data


def expect_resolver(binary, args, document, label, board=None):
    status, body, data = expect_refused(binary, args, document, label, board)
    check(status == 200 and data.get("data") is None and "RESOLVER" in body and str(board or "/nowhere") not in body,
          f"{label}: not a RESOLVER answer: {status} {body[:300]}")


def invalid_forms(binary):
    store = "/x"
    t = "topic:a"
    cases = [
        (SHOW_USAGE, ["--profile", "show"]),
        (SHOW_USAGE, ["--profile", "show", "--store", store, "--topic", t, "--once"]),
        (SHOW_USAGE, ["--profile", "show", "--store", store, "--topic", t, "--task", "0", "--once"]),
        (SHOW_USAGE, ["--profile", "show", "--store", store, "--topic", t, "--task", "07", "--once"]),
        (SHOW_USAGE, ["--profile", "show", "--store", store, "--topic", t, "--task", "-1", "--once"]),
        (SHOW_USAGE, ["--profile", "show", "--store", store, "--topic", t, "--task", "18446744073709551616", "--once"]),
        (SHOW_USAGE, ["--profile", "show", "--store", store, "--task", "1", "--topic", t, "--once"]),
        (SHOW_USAGE, ["--profile", "show", "--store", store, "--topic", t, "--task", "1", "--once", "--write"]),
        (SHOW_USAGE, ["--profile", "show", "--store", store, "--topic", t, "--task", "1", "--task", "2", "--once"]),
        (SHOW_USAGE, ["--profile", "show", "--profile", "lanes", "--store", store, "--topic", t, "--once"]),
        (LANES_USAGE, ["--profile", "lanes", "--store", store, "--topic", t, "--task", "1", "--once"]),
        (LANES_USAGE, ["--profile", "lanes", "--store", store, "--topic", t, "--once", "--once"]),
        (LANES_USAGE, ["--profile", "lanes", "--store", "x", "--topic", t, "--once"]),
        (LANES_USAGE, ["--profile", "lanes", "--store", store, "--topic", "a", "--once"]),
        (LANES_USAGE, ["--profile", "lanes", "--store", store, "--topic", t, "--once", "--json"]),
        (SHOW_USAGE, ["--profile", "list", "--store", store, "--topic", t, "--once"]),
    ]
    for usage, bad in cases:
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
        expected = usage if "lanes" in bad[:2] else SHOW_USAGE
        check(code == 2 and stdout == b"" and stderr.decode() == expected, f"invalid form {bad}: exit {code} {stdout!r} {stderr!r}")


def graphql_data(body):
    """The decoded `data` member of a response body, or None when absent or null."""
    try:
        return json.loads(body).get("data")
    except (ValueError, AttributeError):
        return None


def expect_no_read(binary, args, document, label, board):
    """A request refused before any store read: no data, no resolver error, the board untouched.

    RESOLVER is the answer of a resolver that ran and failed, so it would mean a read was
    started. Any successful data member fails closed.
    """
    before = tree(board)
    status, body, data, exit_code = ask(binary, args, document)
    check(graphql_data(body) is None and '"data":{' not in body.replace(" ", ""), f"{label}: data returned: {body[:300]}")
    check("errors" in data, f"{label}: no error was reported: {body[:300]}")
    check("RESOLVER" not in body, f"{label}: a resolver ran, so a read was started: {body[:300]}")
    check(SENTINEL not in body and FOREIGN not in body and str(board) not in body, f"{label}: the refusal leaks: {body[:300]}")
    check(exit_code == 0, f"{label}: exit {exit_code}")
    check(tree(board) == before, f"{label}: the board changed")


def expect_resolver_null(binary, args, document, label, board):
    """HTTP 200, `data` null and the fixed RESOLVER code, with nothing of either store in the reply."""
    before = tree(board) if Path(board).is_dir() else None
    status, body, data, exit_code = ask(binary, args, document)
    check(status == 200 and "data" in data and data["data"] is None and "RESOLVER" in body,
          f"{label}: not a null-data RESOLVER answer: {status} {body[:300]}")
    check(SENTINEL not in body and FOREIGN not in body and str(board) not in body, f"{label}: the answer leaks: {body[:300]}")
    check(exit_code == 0, f"{label}: exit {exit_code}")
    if before is not None:
        check(tree(board) == before, f"{label}: the board changed")


def strict_suite(binary, board, suite_dir, alpha, beta, first):
    """Deterministic regressions for the committed-read contract.

    * a commit between bind and request must be visible: the answer is never a launch-time
      snapshot, never a refusal, and equals the independently decoded CLI after the commit;
    * sibling order that differs from ID order is kept across pages;
    * conflicting aliases and cost overflow are refused with zero reads and no data;
    * a store replaced after launch answers RESOLVER with null data.
    """
    show, lanes = show_args(board.path, alpha, first), lanes_args(board.path, alpha)

    # Post-bind, pre-request commit visibility. The old lenient race above stays as is.
    for profile in ("show", "lanes"):
        racing = suite_dir / f"strict-race-{profile}"
        shutil.copytree(board.path, racing)
        code, j = cli_view(binary, racing, alpha, "lanes")
        before_version = int(j["store_version"])
        writer = Board.__new__(Board)
        writer.binary, writer.path, writer.version = binary, racing, before_version
        if profile == "show":
            code, j = cli_view(binary, racing, alpha, "show", first)
            comments_before = len(j["view"]["comments"])
            args, query = show_args(racing, alpha, first), show_query(0, 6)
        else:
            args, query = lanes_args(racing, alpha), lanes_query(0, 6)
        host = Host(binary, args, token())
        if not check(host.port is not None, f"strict race {profile}: no announced URL"):
            host.finish(5)
            continue
        if profile == "show":
            writer.edit(alpha, "comment", str(first), f"{SENTINEL} committed after bind")
        else:
            writer.edit(alpha, "retitle", str(first), "Committed after bind")
        body = parse(host.post(graphql_body(query)))[1]
        host.finish()
        root = "workShow" if profile == "show" else "workLanes"
        got = (graphql_data(body) or {}).get(root)
        if not check(got is not None, f"strict race {profile}: the commit after bind was refused or hidden: {body[:300]}"):
            continue
        code, j = cli_view(binary, racing, alpha, profile, *([first] if profile == "show" else []))
        expected = show_projection(j, 0, 6) if profile == "show" else lanes_projection(j, 0, 6)
        check(code == 0 and got == expected, f"strict race {profile}: the answer is not the post-commit CLI view: {body[:300]}")
        check(int(got["storeVersion"]) == int(j["store_version"]) and int(got["storeVersion"]) > before_version,
              f"strict race {profile}: a launch-time version was served: {got['storeVersion']}")
        if profile == "show":
            check(got["totalComments"] == comments_before + 1, f"strict race show: the new comment is missing: {got['totalComments']}")
        else:
            check(any(r["title"] == "Committed after bind" for r in got["rows"]), "strict race lanes: the new title is missing")

    # Non-ID sibling order in lanes. A topic whose tasks share one status and whose sibling
    # order differs from ID order, because the first task is moved away and back (appended last).
    order_topic = "topic:order"
    board.edit(order_topic, "register")
    group, _ = board.create(order_topic, "project", "Order group")
    kids = [board.create(order_topic, "task", f"Order {n}", group)[0] for n in "abc"]
    board.edit(order_topic, "move", str(kids[0]), "none")
    board.edit(order_topic, "move", str(kids[0]), str(group))
    code, j = cli_view(binary, board.path, order_topic, "lanes")
    cli_rows = [lanes_row(r) for r in j["view"]["rows"]]
    same_status = [int(r["id"]) for r in cli_rows if r["kind"] == "task"]
    check(code == 0 and len(same_status) == 3 and same_status != sorted(same_status) and set(same_status) == set(kids),
          f"order fixture: sibling order must differ from ID order: {same_status}")
    first_page = expect_lanes(binary, board.path, order_topic, 0, 2, "order lanes page 0")
    over = first_page["storeVersion"] if first_page else "0"
    paged = list(first_page["rows"]) if first_page else []
    for off in (2, 4):
        page = expect_lanes(binary, board.path, order_topic, off, 2, f"order lanes page {off}", over)
        if page:
            paged += page["rows"]
    check(paged == cli_rows, f"order lanes: pages do not reassemble to the CLI order: {[r['id'] for r in paged]}")
    check([int(r["id"]) for r in paged if r["kind"] == "task"] == same_status and same_status != sorted(same_status),
          "order lanes: sibling order was replaced by ID order")

    # Conflicting aliases and cost overflow: zero reads, no data. Positive controls first, so
    # a refusal here cannot be a dead route.
    control = "{ a: workShow(offset: 0, limit: 2) { totalComments } }"
    status, body, data, code = ask(binary, show, control)
    check(status == 200 and (data.get("data") or {}).get("a", {}).get("totalComments") is not None, f"alias control failed: {body[:300]}")
    refusals = [
        ("conflicting root aliases", "{ a: workShow(offset: 0, limit: 2) { totalComments } a: workShow(offset: 0, limit: 3) { totalComments } }"),
        ("conflicting field aliases", "{ workShow(offset: 0, limit: 2) { x: totalComments x: truncated } }"),
        ("conflicting alias in fragment", "{ workShow(offset: 0, limit: 2) { x: totalComments ...F } } fragment F on WorkShow { x: truncated }"),
        ("cost overflow", OVERFLOW),
    ]
    for label, document in refusals:
        expect_no_read(binary, show, document, f"strict {label}", board.path)
    expect_no_read(binary, lanes, "{ workLanes(offset: 0, limit: 2) { r: rows { x: id } r: rows { x: title } } }", "strict conflicting lane aliases", board.path)

    # Deterministic replacement. The board path is replaced after launch and before the request.
    # The replacement registers only the other topic, so the bound topic is missing there and the
    # read must fail. Neither the old nor the new store may supply data.
    for profile in ("show", "lanes"):
        swap = suite_dir / f"strict-swap-{profile}"
        shutil.copytree(board.path, swap)
        args = show_args(swap, alpha, first) if profile == "show" else lanes_args(swap, alpha)
        query = show_query(0, 6) if profile == "show" else lanes_query(0, 6)
        host = Host(binary, args, token())
        if not check(host.port is not None, f"strict swap {profile}: no announced URL"):
            host.finish(5)
            continue
        os.rename(swap, suite_dir / f"strict-swap-{profile}-old")
        replacement = Board(binary, swap)
        replacement.edit(beta, "register")
        after = tree(swap)
        body = parse(host.post(graphql_body(query)))[1]
        host.finish()
        parsed = json.loads(body) if body.startswith("{") else {}
        check("data" in parsed and parsed["data"] is None and "RESOLVER" in body,
              f"strict swap {profile}: not a null-data RESOLVER answer: {body[:300]}")
        check(SENTINEL not in body and FOREIGN not in body and str(swap) not in body, f"strict swap {profile}: the answer leaks: {body[:300]}")
        check(tree(swap) == after, f"strict swap {profile}: the replacement board changed")


def suite(binary):
    name =Path(binary).parent.name + "/" + Path(binary).name
    print(f"== {name}", flush=True)
    suite_dir = RUN / f"suite-{Path(binary).parent.name}-{abs(hash(str(binary))) % 10**8}"
    suite_dir.mkdir(mode=0o700)

    # Discovery: each profile has its own offline help and the original form is untouched.
    for profile, usage, mention, other in (("show", SHOW_USAGE, "workShow(", "workLanes"), ("lanes", LANES_USAGE, "workLanes(", "workShow")):
        code, out, err = cli(binary, ["work", "serve", "--profile", profile, "--help"], stdin=None)
        check(code == 0 and err == "" and out.startswith(usage) and mention in out and other not in out, f"{profile} help")
    code, out, err = cli(binary, ["work", "serve", "--help"], stdin=None)
    check(code == 0 and out.startswith("usage: noko work serve --store ROOT --topic TOPIC --once\n") and "workShow" not in out, "list help changed")
    invalid_forms(binary)

    # Two topics. Alpha: folder, nested project, tasks with a second placement,
    # comments beyond one page and related tasks. Sibling order differs from ID order.
    board = Board(binary, suite_dir / "board")
    alpha, beta = "topic:alpha", "topic:beta"
    board.edit(alpha, "register")
    board.edit(beta, "register")
    folder, _ = board.create(alpha, "folder", "Alpha folder")
    project, _ = board.create(alpha, "project", "Alpha project", folder)
    bproject, _ = board.create(beta, "project", f"Beta project {FOREIGN}")
    first, _ = board.create(alpha, "task", f"{SENTINEL} first", project)
    second, _ = board.create(alpha, "task", "Second ✓ café", project)
    third, _ = board.create(alpha, "task", "Third", project)
    other, _ = board.create(alpha, "task", "Loose task", folder)
    btask, _ = board.create(beta, "task", f"Beta task {FOREIGN}", bproject)
    board.edit(alpha, "locate", str(first), str(folder))
    board.edit(alpha, "link", str(first), str(second))
    board.edit(alpha, "link", str(third), str(first))
    for i in range(1, 9):
        board.edit(alpha, "comment", str(first), f"{SENTINEL} comment {i} ✓")
    board.edit(beta, "comment", str(btask), f"{FOREIGN} comment")
    # The revision comes from the previous committed answer. Each step must change the row.
    revs = {}
    for task, status in ((second, "in-progress"), (third, "blocked"), (other, "in-progress"), (other, "done")):
        rev = revs[task] if task in revs else board.revision(alpha, task)
        j = board.edit(alpha, "status", str(task), status, str(rev))
        check(j.get("changed") is True and j.get("revision") is not None, f"status {task} {status} did not change the row: {j}")
        revs[task] = int(j.get("revision", rev))

    # Show: first page, the continuation with the returned version, the last page, past the end.
    s0 = expect_show(binary, board.path, alpha, first, 0, 2, "show page 0")
    ver = s0["storeVersion"] if s0 else "0"
    check(s0 is not None and s0["totalComments"] == 8 and s0["truncated"] and len(s0["placements"]) == 2, "show first page shape")
    seen = list(s0["comments"]) if s0 else []
    offset = 2
    while offset < 8:
        page = expect_show(binary, board.path, alpha, first, offset, 2, f"show page {offset}", ver)
        if page:
            seen += page["comments"]
        offset += 2
    code, j = cli_view(binary, board.path, alpha, "show", first)
    check(code == 0 and [c["body"] for c in seen] == [c["body"] for c in j["view"]["comments"]], "reassembled comments differ from the CLI")
    expect_show(binary, board.path, alpha, first, 8, 6, "show past the end", ver)
    expect_show(binary, board.path, alpha, second, 0, 6, "show without comments")
    # Cross-row and cross-topic denials: a sibling task and the other topic's task.
    expect_resolver(binary, show_args(board.path, alpha, btask), show_query(0, 6), "foreign task", board.path)
    expect_resolver(binary, show_args(board.path, alpha, 99999), show_query(0, 6), "missing task", board.path)

    # Lanes: every page across lane boundaries equals the CLI order, counts are complete.
    l0 = expect_lanes(binary, board.path, alpha, 0, 2, "lanes page 0")
    lver = l0["storeVersion"] if l0 else "0"
    check(l0 is not None and l0["totalRows"] == 6 and sum(c["count"] for c in l0["counts"]) == 6 and len(l0["counts"]) == 11, "lanes counts")
    rows = list(l0["rows"]) if l0 else []
    for off in (2, 4, 6):
        page = expect_lanes(binary, board.path, alpha, off, 2, f"lanes page {off}", lver)
        if page:
            rows += page["rows"]
    code, j = cli_view(binary, board.path, alpha, "lanes")
    check(code == 0 and rows == [lanes_row(r) for r in j["view"]["rows"]], "reassembled lanes differ from the CLI")
    check(all(r["kind"] != "topic" for r in rows) and FOREIGN not in json.dumps(rows), "lanes carry an anchor or a foreign row")
    expect_lanes(binary, board.path, beta, 0, 6, "beta lanes")
    expect_lanes(binary, board.path, alpha, 100, 6, "lanes past the end", lver)

    # A committed change: retitle, status and comment. A stale continuation is refused.
    board.edit(alpha, "retitle", str(second), "Second renamed")
    board.edit(alpha, "comment", str(first), f"{SENTINEL} comment 9")
    expect_resolver(binary, lanes_args(board.path, alpha), lanes_query(2, 2, lver), "stale lanes continuation", board.path)
    expect_resolver(binary, show_args(board.path, alpha, first), show_query(2, 2, ver), "stale show continuation", board.path)
    n0 = expect_lanes(binary, board.path, alpha, 0, 6, "lanes after change")
    check(n0 is not None and int(n0["storeVersion"]) > int(lver) and any(r["title"] == "Second renamed" for r in n0["rows"]), "change not visible")
    n1 = expect_show(binary, board.path, alpha, first, 0, 6, "show after change")
    check(n1 is not None and n1["totalComments"] == 9 and n1["truncated"] is True, "comment count after change")
    # Only the other topic changes. The old continuation is still refused.
    nver = n0["storeVersion"] if n0 else "0"
    board.edit(beta, "comment", str(btask), f"{FOREIGN} second")
    expect_resolver(binary, lanes_args(board.path, alpha), lanes_query(1, 2, nver), "other-topic change stales continuation", board.path)
    expect_lanes(binary, board.path, alpha, 0, 6, "fresh lanes after other topic change")

    # Hostile requests never return data or sentinel text and never change the board.
    before = tree(board.path)
    show = show_args(board.path, alpha, first)
    lanes = lanes_args(board.path, alpha)
    hostile = [
        ("wrong profile root", lanes, show_query(0, 2)),
        ("list root", show, "{ workList { totalRows } }"),
        ("mutation", show, "mutation { workShow(offset: 0, limit: 2) { totalComments } }"),
        ("page too big", show, "{ workShow(offset: 0, limit: 7) { totalComments } }"),
        ("page zero", show, "{ workShow(offset: 0, limit: 0) { totalComments } }"),
        ("negative offset", show, "{ workShow(offset: -1, limit: 2) { totalComments } }"),
        ("continuation without version", show, "{ workShow(offset: 2, limit: 2) { totalComments } }"),
        ("null version", show, "{ workShow(offset: 0, limit: 2, version: null) { totalComments } }"),
        ("non canonical version", show, '{ workShow(offset: 0, limit: 2, version: "007") { totalComments } }'),
        ("numeric version", show, "{ workShow(offset: 0, limit: 2, version: 3) { totalComments } }"),
        ("redirect task", show, f"{{ workShow(offset: 0, limit: 2, task: {second}) {{ totalComments }} }}"),
        ("redirect topic", show, '{ workShow(offset: 0, limit: 2, topic: "topic:beta") { totalComments } }'),
        ("redirect store", lanes, '{ workLanes(offset: 0, limit: 2, store: "/") { totalRows } }'),
        ("mixed roots", show, "{ workShow(offset: 0, limit: 2) { totalComments } workLanes(offset: 0, limit: 2) { totalRows } }"),
        ("repeated roots", lanes, "{ a: workLanes(offset: 0, limit: 2) { totalRows } b: workLanes(offset: 0, limit: 2) { truncated } }"),
        ("mixed in fragment", show, "{ workShow(offset: 0, limit: 2) { ...F } } fragment F on WorkShow { totalComments links { id } }"),
        ("related content", show, "{ workShow(offset: 0, limit: 2) { row { ancestors } incoming { id } } }"),
        ("lane comments", lanes, "{ workLanes(offset: 0, limit: 2) { comments { body } } }"),
        ("lane placements", lanes, "{ workLanes(offset: 0, limit: 2) { rows { placements { parent } } } }"),
        ("conflicting aliases", show, "{ a: workShow(offset: 0, limit: 2) { totalComments } a: workShow(offset: 0, limit: 3) { totalComments } }"),
        ("conflicting field aliases", show, "{ workShow(offset: 0, limit: 2) { x: totalComments x: truncated } }"),
        ("cost overflow", show, OVERFLOW),
        ("introspection", show, "{ __schema { types { name } } }"),
        ("oversized document", show, show_query(0, 2) + " " * 9000),
        ("malformed document", show, "{ workShow(offset: 0, limit: 2 { totalComments } }"),
    ]
    for label, args, document in hostile:
        expect_refused(binary, args, document, f"hostile {label}")
    for label, send in (
        ("wrong bearer", lambda h: h.post(graphql_body(show_query(0, 2)), token="0" * 64)),
        ("no bearer", lambda h: h.post(graphql_body(show_query(0, 2)), auth=False)),
        ("wrong host", lambda h: h.post(graphql_body(show_query(0, 2)), host="localhost:1")),
        ("bad json", lambda h: h.post("not json")),
        ("oversized body", lambda h: h.post(b"{" + b" " * (2 * 1024 * 1024))),
    ):
        reply, code = serve_once(binary, show, send)
        status, body = parse(reply)
        check(SENTINEL not in body and '"workShow":{' not in body, f"hostile {label}: data returned")
        check(code is not None, f"hostile {label}: the host did not exit")
    # Valid aliases, fragments and variables answer exactly the selection.
    status, body, data, code = ask(binary, show, "query Q($o: Int!, $l: Int!, $v: String) { s: workShow(offset: $o, limit: $l, version: $v) { ...F } } "
                                   "fragment F on WorkShow { n: totalComments r: row { ident: id } }", {"o": 0, "l": 1, "v": None})
    check(status == 200 and (data.get("data") is None or "errors" in data), f"explicit null variable was accepted: {body[:200]}")
    code, j = cli_view(binary, board.path, alpha, "show", first)
    ver_now = str(j["store_version"])
    status, body, data, code = ask(binary, show, "query Q($o: Int!, $l: Int!, $v: String) { s: workShow(offset: $o, limit: $l, version: $v) { ...F } } "
                                   "fragment F on WorkShow { n: totalComments r: row { ident: id } }", {"o": 3, "l": 1, "v": ver_now})
    check(data.get("data") == {"s": {"n": 9, "r": {"ident": str(first)}}}, f"alias, fragment or variable answer: {body[:300]}")
    check(tree(board.path) == before, "a hostile or valid request changed the board")
    serve_once(binary, show, lambda h: h.request(b"", read=False))
    check(tree(board.path) == before, "a disconnect changed the board")

    # A commit between launch and request. The answer is a refusal or equals the CLI after the commit.
    for profile in ("show", "lanes"):
        racing = suite_dir / f"racing-{profile}"
        shutil.copytree(board.path, racing)
        code, j = cli_view(binary, racing, alpha, "lanes")
        writer = Board.__new__(Board)
        writer.binary, writer.path, writer.version = binary, racing, int(j["store_version"])
        args = show_args(racing, alpha, first) if profile == "show" else lanes_args(racing, alpha)
        query = show_query(0, 6) if profile == "show" else lanes_query(0, 6)
        host = Host(binary, args, token())
        if check(host.port is not None, f"racing {profile}: no announced URL"):
            writer.edit(alpha, "comment", str(first), f"{SENTINEL} raced")
            body = parse(host.post(graphql_body(query)))[1]
            data = json.loads(body) if body.startswith("{") else {}
            root = "workShow" if profile == "show" else "workLanes"
            got = (data.get("data") or {}).get(root)
            if got is not None:
                code, j = cli_view(binary, racing, alpha, profile, *([first] if profile == "show" else []))
                expected = None
                if code == 0:
                    expected = show_projection(j, 0, 6) if profile == "show" else lanes_projection(j, 0, 6)
                check(code == 0 and got == expected,f"racing {profile}: an answer from neither snapshot: {body[:300]}")
        host.finish()

    # The board is replaced after launch. The reply carries nothing from either store.
    swap = suite_dir / "swap"
    shutil.copytree(board.path, swap)
    host = Host(binary, show_args(swap, alpha, first), token())
    if check(host.port is not None, "swap: no announced URL"):
        os.rename(swap, suite_dir / "swap-old")
        replacement = Board(binary, swap)
        replacement.edit(beta, "register")
        after = tree(swap)
        body = parse(host.post(graphql_body(show_query(0, 6))))[1]
        got = ((json.loads(body) if body.startswith("{") else {}).get("data") or {}).get("workShow")
        code, j = cli_view(binary, suite_dir / "swap-old", alpha, "show", first)
        check(FOREIGN not in body and (got is None or (code == 0 and got == show_projection(j, 0, 6))),
              f"swap: an answer from neither store: {body[:300]}")
        check(tree(swap) == after, "swap: the replacement board changed")
    host.finish()

    strict_suite(binary, board, suite_dir, alpha, beta, first)

    # Unavailable boards for both profiles.
    empty =suite_dir / "empty"
    empty.mkdir(mode=0o700)
    only = Board(binary, suite_dir / "register-only")
    only.edit(alpha, "register")
    unsafe = suite_dir / "unsafe"
    shutil.copytree(board.path, unsafe)
    os.chmod(unsafe, 0o755)
    link = suite_dir / "link"
    link.symlink_to(board.path, target_is_directory=True)
    broken = suite_dir / "truncated"
    shutil.copytree(board.path, broken)
    image = broken / "board.img"
    image.write_bytes(image.read_bytes()[: max(1, image.stat().st_size // 2)])
    os.chmod(image, 0o600)
    for label, path in (("missing", suite_dir / "missing"), ("empty", empty), ("register-only", only.path), ("unsafe", unsafe),
                        ("symlink", link), ("truncated", broken)):
        expect_resolver(binary, lanes_args(path, alpha), lanes_query(0, 6), f"lanes {label}", path)
        expect_resolver(binary, show_args(path, alpha, first), show_query(0, 6), f"show {label}", path)
    expect_resolver(binary, lanes_args(board.path, "topic:unknown"), lanes_query(0, 6), "lanes unknown topic", board.path)
    expect_resolver(binary, show_args(board.path, "topic:unknown", first), show_query(0, 6), "show unknown topic", board.path)


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    for binary in binaries:
        if not os.access(binary, os.X_OK):
            sys.exit(f"missing executable {binary}")
        suite(binary)
    for secret, text in LEAKS:
        check(secret not in text, "a launch bearer appeared in host output or a reply")
    check(CHECKED[0] >= 100 * len(binaries), f"only {CHECKED[0]} checks ran")
    print(f"{CHECKED[0]} checks, {len(FAILURES)} failures, scratch {RUN}", flush=True)
    if FAILURES:
        sys.exit(1)
    shutil.rmtree(RUN, ignore_errors=True)


main()
