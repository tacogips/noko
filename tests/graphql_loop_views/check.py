#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --loop-views`.

    .raven/raven builds run -- python -B tests/graphql_loop_views/check.py PRODUCER NOKO [PRODUCER NOKO ...]

PRODUCER is the built tests/graphql_loop_views/producer and NOKO a freshly built
`noko`, one pair per optimization mode. Runs are written by the real review host
into private stores under RAVEN_RUN_DIR and read over real ephemeral loopback
sockets. Expected values are written here by hand from the fixture scripts. No
provider, account, network, user folder or desktop is used.

The zero-read, load count and settlement faults are asserted by the Odin tests in
odin/cmd/noko. Standard library only.
"""
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests"))
import owned  # noqa: E402
from noko_simulation import run_dir  # noqa: E402

USAGE = "usage: noko workflow serve --loop-views DEFINITION ID@REV [ID@REV ...] --store ROOT --once\n"
# Independent byte oracle of `noko workflow serve --loop-views --help`.
HELP_ORACLE = USAGE + "".join([
    "Serve one read of saved review runs on 127.0.0.1 over GraphQL. DEFINITION is the\n",
    "64 lowercase hex source digest, each ID@REV one of 1 to 8 distinct run ids with\n",
    "its confirmed revision (1 to 4096) and ROOT an absolute private store. Nothing\n",
    "launches, resumes, repairs or writes a run. stdin carries exactly 64 lowercase\n",
    "hex characters and one LF, then EOF. The request sends it as\n",
    '"Authorization: Bearer <secret>". On success stdout receives one line,\n',
    "http://127.0.0.1:PORT/graphql. Exactly one request is served, the server\n",
    "stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.\n",
    "Query roots:\n",
    "  loopEvidence(sessionId: String!) {\n",
    "    sessionId revision workflow status\n",
    "    steps { stepId executionId status } gates { decision stepId executionId } }\n",
    "  loopSessions(workflow: String, status: String, gateDecision: String, limit: Int)\n",
    "    { sessionId revision workflow status gates { decision stepId executionId } }\n",
    "  loopWorkflowStats(workflow: String, status: String, gateDecision: String, limit: Int)\n",
    "    { sessions gates }\n",
    "  loopEvidenceDiff(sessionId: String!, baselineSessionId: String!) { path before after }\n",
    "Lists are ordered by run id and hold 1 to 50 sessions. A run that is busy,\n",
    "missing, damaged, stale or mismatched answers with the RESOLVER error and null\n",
    "data, with no read detail.\n",
])
SENTINELS = ["SYNTHETIC-LOOP-PROMPT", "SYNTHETIC-FINDING", "SYNTHETIC-PATH", "SYNTHETIC-RULE", "SYNTHETIC-MEMORY-VALUE"]
UNAVAILABLE = '{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER"}}]}'

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(tempfile.mkdtemp(prefix="loop-views.", dir=run_dir(ROOT))).resolve()
HOME = RUN / "home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
STREAMS = []
TOKENS = []


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def run(args, stdin=b"", timeout=90):
    p = subprocess.run([str(a) for a in args], input=stdin, capture_output=True, env=ENV, cwd=RUN, timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def tree(root):
    """Names, identities, modes, sizes, modification times and bytes under root."""
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            rel = os.path.relpath(path, root)
            if os.path.isdir(path):
                seen[rel] = ("dir", st.st_ino, st.st_mode & 0o7777, st.st_mtime_ns)
            else:
                seen[rel] = ("file", st.st_ino, st.st_mode & 0o7777, st.st_size, st.st_mtime_ns,
                             hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


def host_dir(store, rid):
    return Path(store) / f"h-{rid:016x}"


def revision(store, rid):
    return int.from_bytes((host_dir(store, rid) / "receipt").read_bytes()[240:248], "little")


class Store:
    def __init__(self, producer, name, runs):
        self.path = RUN / name
        self.path.mkdir(mode=0o700)
        os.chmod(self.path, 0o700)
        for rid, scenario in runs:
            code, out, err = run([producer, self.path, rid, scenario])
            if code != 0:
                raise SystemExit(f"fixture {rid} {scenario} failed: {code} {out} {err}")
        self.definition = hashlib.sha256((host_dir(self.path, runs[0][0]) / "source").read_bytes()).hexdigest()

    def grants(self, *ids):
        return [f"{i}@{revision(self.path, i)}" for i in ids]


class Host:
    def __init__(self, noko, definition, grants, store, stdin=None):
        self.token = hashlib.sha256(os.urandom(32)).hexdigest()
        TOKENS.append(self.token)
        args = [str(noko), "workflow", "serve", "--loop-views", definition, *grants, "--store", str(store), "--once"]
        self.proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     env=ENV, cwd=RUN)
        owned.reap_at_exit(self.proc)

        secret = stdin if stdin is not None else self.token.encode() + b"\n"
        # Given stdin, the frame is wrong and the host is expected to refuse it.
        self.line, self.port, failure, self.left = owned.announce(self.proc, secret, refusable=stdin is not None)
        if failure:
            check(False, f"host start: {failure}")

    def request(self, raw):
        with socket.create_connection(("127.0.0.1", self.port), timeout=20) as s:
            try:
                s.sendall(raw)
            except OSError:
                pass
            chunks = []
            while True:
                try:
                    chunk = s.recv(65536)
                except (socket.timeout, ConnectionResetError):
                    break
                if not chunk:
                    break
                chunks.append(chunk)
        return b"".join(chunks).decode("utf-8", "replace")

    def post(self, body, token=None, host=None):
        data = body.encode()
        head = (f"POST /graphql HTTP/1.1\r\nHost: {host or '127.0.0.1:%d' % self.port}\r\n"
                f"Content-Type: application/json\r\nContent-Length: {len(data)}\r\n"
                f"Authorization: Bearer {token or self.token}\r\n\r\n")
        return self.request(head.encode() + data)

    def finish(self, timeout=30):
        """(exit code, rest of stdout, stderr). The code is None for a host that
        had to be killed."""
        ended = self.left or owned.settle(self.proc, timeout)
        out = ended.out.decode("utf-8", "replace")
        err = ended.err.decode("utf-8", "replace")
        STREAMS.append(self.line + out + err)
        check(not ended.errors, f"host cleanup: {ended.errors}")
        return (None if ended.timed_out else ended.code), out, err

    def exchanging(self):
        """finish() is still due after the block. If it raises, the host is
        reaped at once and its output kept for the token check."""
        return kept(self)


@contextlib.contextmanager
def kept(host):
    try:
        with owned.exchanging(host.proc):
            yield
    except BaseException as error:
        STREAMS.append(host.line + (error.left.out + error.left.err).decode("utf-8", "replace"))
        raise


def ask(noko, store, ids, document, variables=None, definition=None, grants=None):
    """One fresh listener, one request. Returns the HTTP status and body."""
    host = Host(noko, definition or store.definition, grants or store.grants(*ids), store.path)
    if not check(host.port is not None, f"no announced URL for {ids}: {host.line!r}"):
        host.finish(5)
        return None, ""
    body = {"query": document}
    if variables is not None:
        body["variables"] = variables
    with host.exchanging():
        reply = host.post(json.dumps(body))
    code, out, err = host.finish()
    check(code == 0 and out == "", f"host exit {code} {out!r} {err!r}")
    STREAMS.append(reply)
    head, _, text = reply.partition("\r\n\r\n")
    m = re.match(r"HTTP/1\.[01] (\d{3}) ", head)
    return (int(m.group(1)) if m else None), text


def data(noko, store, ids, document, variables=None):
    status, text = ask(noko, store, ids, document, variables)
    value = json.loads(text) if text.startswith("{") else {}
    check(status == 200 and "errors" not in value, f"{document[:80]}: {status} {text[:300]}")
    return value.get("data") or {}


def steps(*rows):
    return [{"stepId": s, "executionId": str(e), "status": "success"} for s, e in rows]


def gates(*rows):
    return [{"decision": d, "stepId": s, "executionId": str(e)} for d, s, e in rows]


REPAIRED = gates(("rejected", 2, 2), ("passed", 2, 5), ("accepted", 4, 6))
CLEAN = gates(("passed", 2, 2), ("accepted", 4, 3))
EVIDENCE = "sessionId revision workflow status steps { stepId executionId status } gates { decision stepId executionId }"
EXAMPLE = ("query Compare($id: String!, $base: String!, $n: Int!) {"
           " current: loopEvidence(sessionId: $id) { sessionId revision workflow status"
           " steps { stepId executionId status } gates { decision stepId executionId } }"
           " loopSessions(limit: $n) { sessionId status gates { decision } }"
           " loopWorkflowStats(limit: $n) { sessions gates }"
           " loopEvidenceDiff(sessionId: $id, baselineSessionId: $base) { path before after } }")


def compact(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def values(noko, store):
    ids = (10, 2, 1, 11, 12)
    before = tree(store.path)

    def evidence(rid, status, step_rows, gate_rows):
        got = data(noko, store, ids, "query($id: String!) { loopEvidence(sessionId: $id) { %s } }" % EVIDENCE, {"id": str(rid)})
        want = {"sessionId": str(rid), "revision": str(revision(store.path, rid)), "workflow": store.definition,
                "status": status, "steps": step_rows, "gates": gate_rows}
        check(got.get("loopEvidence") == want, f"evidence {rid}: {got} want {want}")

    evidence(2, "succeeded", steps((1, 1), (2, 2), (3, 3), (1, 4), (2, 5), (4, 6)), REPAIRED)
    evidence(10, "succeeded", steps((1, 1), (2, 2), (4, 3)), CLEAN)
    evidence(1, "incomplete", [], [])
    evidence(11, "incomplete", steps((1, 1), (2, 2)), gates(("passed", 2, 2)))
    evidence(12, "incomplete", [], [])

    got = data(noko, store, (10, 2), EXAMPLE, {"id": "2", "base": "10", "n": 50})
    check(got.get("current", {}).get("gates") == REPAIRED, "example evidence")
    check(got.get("loopSessions") == [
        {"sessionId": "2", "status": "succeeded", "gates": [{"decision": g["decision"]} for g in REPAIRED]},
        {"sessionId": "10", "status": "succeeded", "gates": [{"decision": g["decision"]} for g in CLEAN]},
    ], f"example sessions are ordered by numeric id: {got.get('loopSessions')}")
    check(got.get("loopWorkflowStats") == {"sessions": 2, "gates": 5}, "example totals")
    check(got.get("loopEvidenceDiff") == [
        {"path": "/0/decision", "before": '"passed"', "after": '"rejected"'},
        {"path": "/1/decision", "before": '"accepted"', "after": '"passed"'},
        {"path": "/1/executionId", "before": '"3"', "after": '"5"'},
        {"path": "/1/stepId", "before": "4", "after": "2"},
        {"path": "/2", "before": None, "after": compact(REPAIRED[2])},
    ], f"repaired diff: {got.get('loopEvidenceDiff')}")

    for label, argument, want in (
            ("rejected", 'gateDecision: "rejected"', (1, 3)), ("lowest id first", "limit: 1, gateDecision: null", (1, 0)),
            ("incomplete", 'status: "incomplete"', (3, 1)), ("no match", 'status: "cancelled"', (0, 0)),
            ("workflow", f'workflow: "{store.definition}"', (5, 6))):
        got = data(noko, store, ids, "{ loopWorkflowStats(%s) { sessions gates } }" % argument)
        check(got.get("loopWorkflowStats") == {"sessions": want[0], "gates": want[1]}, f"stats {label}: {got}")
    got = data(noko, store, (10, 2), "{ loopWorkflowStats(limit: 1) { sessions gates } }")
    check(got.get("loopWorkflowStats") == {"sessions": 1, "gates": 3}, f"limit applies after the numeric order: {got}")
    got = data(noko, store, ids, '{ loopSessions(status: "cancelled") { sessionId } }')
    check(got.get("loopSessions") == [], "no match gives an empty list")

    pair = "query($a: String!, $b: String!) { loopEvidenceDiff(sessionId: $b, baselineSessionId: $a) { path before after } }"
    added = data(noko, store, ids, pair, {"a": "1", "b": "10"}).get("loopEvidenceDiff")
    check(added == [{"path": f"/{i}", "before": None, "after": compact(g)} for i, g in enumerate(CLEAN)], f"additions: {added}")
    removed = data(noko, store, ids, pair, {"a": "10", "b": "1"}).get("loopEvidenceDiff")
    check(removed == [{"path": f"/{i}", "before": compact(g), "after": None} for i, g in enumerate(CLEAN)], f"removals: {removed}")
    equal = data(noko, store, ids, pair, {"a": "1", "b": "12"}).get("loopEvidenceDiff")
    check(equal == [], "equal empty arrays have no change")
    got = data(noko, store, (2,), "query($n: Int = 1) { a: loopSessions(limit: $n) { ...F } b: loopSessions { ...F } }"
               " fragment F on LoopSession { sessionId }")
    check(got == {"a": [{"sessionId": "2"}], "b": [{"sessionId": "2"}]}, f"defaults, aliases and fragments: {got}")
    check(tree(store.path) == before, "a successful read changed the store")


def stopped(noko, store):
    """Runs stopped by repeated rejection (5) and by a changed tree (6). Neither accepts."""
    before = tree(store.path)
    got = data(noko, store, (6, 5),
               "{ loopSessions { sessionId status gates { decision stepId executionId } }"
               ' passed: loopSessions(gateDecision: "passed") { sessionId }'
               ' accepted: loopWorkflowStats(gateDecision: "accepted") { sessions gates } }')
    check(got == {
        "loopSessions": [
            {"sessionId": "5", "status": "failed", "gates": gates(("rejected", 2, 2), ("rejected", 2, 5))},
            {"sessionId": "6", "status": "failed", "gates": gates(("passed", 2, 2))},
        ],
        "passed": [{"sessionId": "6"}],
        "accepted": {"sessions": 0, "gates": 0},
    }, f"stopped runs: {got}")
    check(tree(store.path) == before, "a read of stopped runs changed the store")


def refusals(noko, store):
    before = tree(store.path)
    two = '{ loopEvidence(sessionId: "2") { sessionId } }'
    for label, document in (
            ("ungranted", '{ loopEvidence(sessionId: "10") { sessionId } }'),
            ("ungranted baseline", '{ loopEvidenceDiff(sessionId: "2", baselineSessionId: "10") { path } }'),
            ("skipped forbidden root", '{ loopSessions { sessionId } x: loopEvidence(sessionId: "10") @skip(if: true) { sessionId } }'),
            ("foreign workflow", '{ loopSessions(workflow: "%s") { sessionId } }' % ("0" * 64))):
        status, text = ask(noko, store, (2,), document)
        check(status == 200 and "FORBIDDEN" in text and '"data"' not in text, f"{label}: {status} {text}")
    for label, document, kwargs in (
            ("mutation", "mutation { loopSessions { sessionId } }", {}),
            ("cost field", '{ loopEvidence(sessionId: "2") { cost } }', {}),
            ("severity filter", '{ loopSessions(severity: "high") { sessionId } }', {}),
            ("wrong variable type", "query($n: Int!) { loopSessions(limit: $n) { sessionId } }", {"variables": {"n": "1"}}),
            ("nine roots", "{ " + " ".join(f"a{i}: loopWorkflowStats {{ gates }}" for i in range(9)) + " }", {}),
            ("oversized document", two + " " * 9000, {})):
        status, text = ask(noko, store, (2,), document, **kwargs)
        value = json.loads(text) if text.startswith("{") else {}
        check(value.get("errors") and not value.get("data"), f"{label}: {status} {text[:200]}")
    eight = data(noko, store, (2,), "{ " + " ".join(f"a{i}: loopWorkflowStats {{ sessions }}" for i in range(8)) + " }")
    check(eight == {f"a{i}": {"sessions": 1} for i in range(8)}, f"eight roots are within the budget: {eight}")
    host = Host(noko, store.definition, store.grants(2), store.path)
    if check(host.port is not None, "duplicate key host starts"):
        with host.exchanging():
            reply = host.post('{"query":"{ loopSessions { sessionId } }","query":"{ loopSessions { status } }"}')
        code, out, _ = host.finish()
        check(code == 0 and out == "" and '"loopSessions"' not in reply, f"duplicate request key: {code} {reply[:200]}")
        STREAMS.append(reply)
    host = Host(noko, store.definition, store.grants(2), store.path)
    if check(host.port is not None, "single request host starts"):
        with host.exchanging():
            first = host.post(json.dumps({"query": two}))
            try:
                second = host.post(json.dumps({"query": two}))
            except OSError:
                second = ""
        host.finish()
        check('"sessionId":"2"' in first and "sessionId" not in second, f"a second request was served: {second[:100]}")
        STREAMS.extend([first, second])
    stale = [f"2@{revision(store.path, 2) - 1}"]
    status, text = ask(noko, store, (2,), two, grants=stale)
    check(status == 200 and text == UNAVAILABLE, f"stale revision: {status} {text}")
    status, text = ask(noko, store, (2,), two, definition="0" * 64)
    check(status == 200 and text == UNAVAILABLE, f"mismatched definition: {status} {text}")
    check(tree(store.path) == before, "a refusal changed the store")

    # A cooperating writer holds the exclusive lock.
    with open(store.path / "owner.lock", "r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        status, text = ask(noko, store, (2,), two)
        check(status == 200 and text == UNAVAILABLE, f"live writer: {status} {text}")

    def damaged(name, edit, want=UNAVAILABLE):
        copy = Store.__new__(Store)
        copy.path = RUN / f"damaged-{name}-{Path(noko).parent.name}"
        shutil.copytree(store.path, copy.path)
        os.chmod(copy.path, 0o700)
        copy.definition = store.definition
        grants = copy.grants(2)
        edit(host_dir(copy.path, 2), copy.path / f"{2:016x}")
        status, text = ask(noko, copy, (2,), two, grants=grants)
        check(status == 200 and text == want, f"{name}: {status} {text}")

    def flip(path):
        raw = path.read_bytes()
        os.chmod(path, 0o600)
        path.write_bytes(raw[:-1] + bytes([raw[-1] ^ 1]))

    def payloads(host, _):
        for blob in host.glob("r-*"):
            flip(blob)

    # Positive control. An untouched copy reads, so each refusal below comes from its damage.
    damaged("untouched copy", lambda h, r: None, '{"data":{"loopEvidence":{"sessionId":"2"}}}')
    damaged("receipt", lambda h, r: flip(h / "receipt"))
    damaged("binding", lambda h, r: flip(h / "binding"))
    damaged("header", lambda h, r: flip(h / "review"))
    damaged("source", lambda h, r: flip(h / "source"))
    damaged("seal", lambda h, r: flip(r / "journal"))
    damaged("payloads", payloads)
    damaged("torn", lambda h, r: (r / "journal").write_bytes((r / "journal").read_bytes()[:-1]))
    damaged("pending", lambda h, r: (r / "pending").write_text("x"))
    damaged("staging", lambda h, r: (h / "t-stale").write_text("x"))
    damaged("absent", lambda h, r: (h / "receipt").unlink())
    damaged("shared-mode", lambda h, r: os.chmod(h / "receipt", 0o644))


def transport(noko, store, deadline):
    two = json.dumps({"query": '{ loopSessions { sessionId } }'})
    for label, send in (
            ("wrong bearer", lambda h: h.post(two, token="0" * 64)),
            ("wrong host", lambda h: h.post(two, host="localhost:1"))):
        host = Host(noko, store.definition, store.grants(2), store.path)
        if not check(host.port is not None, f"{label}: host starts"):
            host.finish(5)
            continue
        with host.exchanging():
            first = send(host)
            try:
                second = host.post(two)
            except OSError:
                second = ""
        host.finish()
        check(" 401 " in first.split("\r\n")[0] and "sessionId" not in first, f"{label}: {first[:100]}")
        check("sessionId" not in second, f"{label}: the attempt was not spent")
        STREAMS.extend([first, second])
    # A client that connects and closes before sending any byte spends the attempt.
    host = Host(noko, store.definition, store.grants(2), store.path)
    if check(host.port is not None, "silent client host starts"):
        with host.exchanging():
            socket.create_connection(("127.0.0.1", host.port), timeout=20).close()
        code, out, err = host.finish()
        check(code == 1 and out == "" and '"data"' not in err, f"silent client: {code} {out!r} {err!r}")
    else:
        host.finish(5)
    good = "a" * 64
    for name, frame in (("short", good[:-1].encode() + b"\n"), ("uppercase", good.upper().encode() + b"\n"),
                        ("no LF", good.encode()), ("trailing", good.encode() + b"\nx")):
        host = Host(noko, store.definition, store.grants(2), store.path, stdin=frame)
        code, out, _ = host.finish()
        check(host.port is None and code == 1 and out == "", f"token framing {name}: {code}")
    if deadline:
        host = Host(noko, store.definition, store.grants(2), store.path)
        if check(host.port is not None, "deadline host starts"):
            code, out, err = host.finish(90)
            check(code == 124 and out == "", f"the idle host exits 124: {code} {err!r}")


def discovery(noko):
    code, out, err = run([noko, "workflow", "serve", "--loop-views", "--help"])
    check((code, out, err) == (0, HELP_ORACLE, ""), "mode help differs from the independent oracle")
    code, root_help, _ = run([noko, "--help"])
    check(code == 0 and "--loop-views" not in root_help, "the default help changed")
    d = "0" * 64
    for tail in ([], [d, "--store", "/x", "--once"], [d, "1@0", "--store", "/x", "--once"],
                 [d, "1@4097", "--store", "/x", "--once"], [d, "1@1", "1@1", "--store", "/x", "--once"],
                 [d, "1@1", "--store", "x", "--once"], [d, "1@1", "--store", "/x", "--once", "--once"],
                 [d, "1@1", "--store", "/x", "--once", "--runtime"], [d.replace("0", "A"), "1@1", "--store", "/x", "--once"]):
        p = subprocess.Popen([str(noko), "workflow", "serve", "--loop-views", *tail], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        try:
            code = p.wait(timeout=10)  # stdin stays open, so only an exit before any read returns
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
            code = None
        out, err = p.stdout.read(), p.stderr.read().decode()
        for stream in (p.stdin, p.stdout, p.stderr):
            stream.close()
        check(code == 2 and out == b"" and err == USAGE, f"invalid form {tail}: {code} {err!r}")
    code, _, err = run([noko, "workflow", "serve", "--control"])
    check(code == 2 and "--loop-views" not in err, "another mode reaches the loop view host")


# The stored tuples of the finding scenarios as id, severity, filePath, message,
# written by hand from the fixture hooks in canonical visit order.
LOW = ("a", "low", "src/a.odin", "low-é")
MEDIUM = ("b", "medium", "src/b.odin", "mid")
CRITICAL = ("c", "critical", "src/c.odin", 'q"uote\\slash')
SHARED = ("d", "high", "src/d.odin", "shared")
LATER = ("e", "low", "src/e.odin", "later-visit")
VISITS = (LOW, MEDIUM, CRITICAL, SHARED, SHARED, LATER)
TARGETED = (("a", "medium", "src/a.odin", "to-implementation"), ("b", "critical", "src/b.odin", "to-design"))
REPAIRED_FINDING = ("SYNTHETIC-RULE", "high", "src/SYNTHETIC-PATH.odin", "SYNTHETIC-FINDING")
TUPLE_TEXT = [VISITS[0][3], CRITICAL[2], SHARED[2], LATER[3], TARGETED[0][3], TARGETED[1][3], "SYNTHETIC-FINDING"]
TWICE = gates(("rejected", 2, 2), ("rejected", 2, 5), ("passed", 2, 8), ("accepted", 4, 9))


def report(rows):
    value = {"findings": [dict(zip(("id", "severity", "filePath", "message"), row, strict=True)) for row in rows]}
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False) + "\n"


def loop_argv(noko, store, words, grants):
    argv = [noko, "loop", *words, "--root", store.path, "--definition", store.definition]
    for grant in grants:
        argv += ["--grant", grant]
    return argv


def findings_of(noko, store, rid, *tail, grants=None):
    """A separate real process. Its output holds finding text on purpose."""
    return run(loop_argv(noko, store, ["findings", str(rid), *tail], store.grants(rid) if grants is None else grants))


def refused(got, text, label):
    code, out, err = got
    check(code == 1 and out == "" and err.startswith("noko loop: error: ") and text in err, f"{label}: {got}")


def other_reads(noko, store, rid):
    """The loop readers that never print tuple text."""
    grant = f"{rid}:{revision(store.path, rid)}:{store.definition}"
    seen = {}
    for verb in ("gates", "list", "stats"):
        operand = [str(rid)] if verb == "gates" else []
        code, out, err = run([noko, "loop", verb, *operand, "--root", store.path, "--run", grant])
        STREAMS.append(out + err)
        for text in TUPLE_TEXT:
            check(text not in out + err, f"loop {verb} {rid} carries tuple text")
        seen[verb] = (code, out, err)
    return seen


def finding_reads(producer, noko, label):
    runs = [(20, "Visits"), (21, "Targeted"), (22, "Clean"), (23, "Passed_Only"), (24, "Repaired"),
            (25, "Unprintable"), (26, "Initial")]
    store = Store(producer, f"findings-{label}", runs)
    ids = tuple(rid for rid, _ in runs)
    before = tree(store.path)

    for rid, rows in ((20, VISITS), (21, TARGETED), (22, ()), (23, ()), (24, (REPAIRED_FINDING,)), (26, ())):
        got = findings_of(noko, store, rid)
        check(got == (0, report(rows), ""), f"findings {rid}: {got}")
    for tail, rows in (
            (["--severity", "low"], (LOW, LATER)), (["--severity", "medium"], (MEDIUM,)),
            (["--severity", "high"], (SHARED, SHARED)), (["--severity", "critical"], (CRITICAL,)),
            (["--gate", "review"], VISITS), (["--gate", "accept"], ()),
            (["--gate=review", "--severity=high"], (SHARED, SHARED)), (["--severity", "high", "--gate", "accept"], ())):
        got = findings_of(noko, store, 20, *tail)
        check(got == (0, report(rows), ""), f"findings 20 {tail}: {got}")
    got = findings_of(noko, store, 21, "--severity", "high")
    check(got == (0, report(()), ""), f"no matching severity: {got}")

    refused(findings_of(noko, store, 25), "cannot be represented", "unprintable text")
    refused(findings_of(noko, store, 20, grants=[]), "has no grant", "missing grant")
    refused(findings_of(noko, store, 20, grants=store.grants(20, 21)), "does not use", "extra grant")
    refused(findings_of(noko, store, 20, grants=[f"20@{revision(store.path, 20) - 1}"]), "granted revision", "stale")
    with open(store.path / "owner.lock", "r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        refused(findings_of(noko, store, 20), "run store is busy", "live writer")
    # The reader end is closed, so the report cannot be written.
    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        p = subprocess.run([str(a) for a in loop_argv(noko, store, ["findings", "20"], store.grants(20))],
                           stdout=write_end, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, env=ENV, cwd=RUN,
                           timeout=60)
    finally:
        os.close(write_end)
    check(p.returncode == 1 and b"writing the result failed" in p.stderr, f"closed output: {p.returncode} {p.stderr!r}")

    # The same sessions through the readers that never print tuple text.
    for rid, _ in runs:
        for verb, (code, out, err) in other_reads(noko, store, rid).items():
            check(code == 0 and err == "" and out != "", f"loop {verb} {rid}: {code} {err!r}")
    for rid in (20, 21):
        code, out, err = other_reads(noko, store, rid)["gates"]
        check(code == 0 and err == "" and out != "" and json.loads(out) == TWICE, f"loop gates {rid}: {code} {out!r} {err!r}")
    got = data(noko, store, (20, 21), "{ loopSessions { sessionId gates { decision stepId executionId } }"
               " loopWorkflowStats { sessions gates }"
               ' loopEvidenceDiff(sessionId: "21", baselineSessionId: "20") { path } }')
    check(got == {"loopSessions": [{"sessionId": "20", "gates": TWICE}, {"sessionId": "21", "gates": TWICE}],
                  "loopWorkflowStats": {"sessions": 2, "gates": 8}, "loopEvidenceDiff": []}, f"finding sessions: {got}")
    check(tree(store.path) == before, "a finding or summary read changed the store")

    # A real SQLite baseline over the same sessions keeps decisions and no text.
    def baseline(words, *grant_ids, code=0, out=""):
        got = run(loop_argv(noko, store, words, store.grants(*grant_ids)))
        STREAMS.append(got[1] + got[2])
        check(got == (code, out, ""), f"{words}: {got}")

    baseline(["baseline", "set", "--session", "20"], 20)
    baseline(["baseline", "show"], 20, out='{"note":null,"session":"20"}\n')
    # The last baseline decision of the review step passed, so the earlier
    # rejections of the candidate are a regression.
    baseline(["regress"], 20, 21, code=3, out='{"baseline":"20","compared":4,"regressed":true,"session":"21"}\n')
    stored = (store.path / "loop-baseline.sqlite").read_bytes()
    for text in TUPLE_TEXT:
        check(text.encode() not in stored, "the baseline store holds tuple text")
    got = findings_of(noko, store, 20)
    check(got == (0, report(VISITS), ""), f"findings beside a baseline: {got}")
    check((store.path / "loop-baseline.sqlite").read_bytes() == stored, "findings changed the baseline")
    damage(noko, store, label)
    replaced_before_confirmation(Path(producer).parent / "reader_probe", store)


def replaced_before_confirmation(probe, store):
    """Evidence that changes after a load fails the final fence and drops the rows."""
    blobs = [p for p in host_dir(store.path, 20).glob("r-*") if LATER[3].encode() in p.read_bytes()]
    assert len(blobs) == 1, blobs
    blob, original = blobs[0], blobs[0].read_bytes()
    aside = RUN / f"aside-{Path(probe).parent.name}"

    def restore():
        if aside.exists():
            aside.rename(blob)
        blob.write_bytes(original)

    for label, edit, want in (
            ("unchanged", lambda: None, "confirm None findings=true\n"),
            ("changed", lambda: blob.write_bytes(original[:-1] + bytes([original[-1] ^ 1])),
             "confirm Corrupt findings=false\n"),
            ("removed", lambda: blob.rename(aside), "confirm Missing_Evidence findings=false\n")):
        p = subprocess.Popen([str(probe), str(store.path), "20", str(revision(store.path, 20)), store.definition],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        try:
            first = owned.read_line(p.stdout).decode("utf-8", "replace")
            check(first == "loaded 2\n", f"probe {label} load: {first!r}")
            edit()
            out, err = p.communicate(b"\n", timeout=30)
        finally:
            owned.reap([p], grace=0.0)
            restore()
        check(p.returncode == 0 and out.decode() == want, f"probe {label}: {p.returncode} {out!r} {err!r}")
    # Every reader allocation fails once. No partial set is ever exposed.
    got = run([probe, store.path, "20", str(revision(store.path, 20)), store.definition, "exhaust"], timeout=600)
    check(got == (0, "exhausted\n", ""), f"probe allocation failures: {got}")


def damage(noko, store, label):
    """Each copy gets one fault. Every consumer refuses without partial output."""
    def set_blob(path, rid, text):
        found = [p for p in host_dir(path, rid).glob("r-*") if text.encode() in p.read_bytes()]
        assert len(found) == 1, (rid, text, found)
        return found[0]

    def flip(path, at=-1):
        raw = bytearray(path.read_bytes())
        raw[at] ^= 1
        path.write_bytes(bytes(raw))

    later = "later-visit"
    faults = (
        ("removed", 20, "review evidence is missing", lambda p: set_blob(p, 20, later).unlink()),
        ("truncated", 20, "corrupt", lambda p: os.truncate(set_blob(p, 20, later), 8)),
        ("changed", 20, "corrupt", lambda p: flip(set_blob(p, 20, later))),
        ("swapped", 20, "corrupt",
         lambda p: set_blob(p, 20, later).write_bytes(set_blob(p, 20, CRITICAL[2]).read_bytes())),
        # The first byte of a typed blob names the destination.
        ("retagged", 21, "corrupt", lambda p: flip(set_blob(p, 21, TARGETED[1][3]), 0)),
        ("journal", 20, "corrupt", lambda p: flip(p / f"{20:016x}" / "journal")),
        ("receipt", 20, "noko loop: error: ", lambda p: flip(host_dir(p, 20) / "receipt")),
    )
    for name, rid, message, edit in faults:
        copy = Store.__new__(Store)
        copy.path = RUN / f"finding-{name}-{label}"
        shutil.copytree(store.path, copy.path, ignore=shutil.ignore_patterns("loop-baseline.sqlite*"))
        os.chmod(copy.path, 0o700)
        copy.definition = store.definition
        grants = copy.grants(rid)
        got = findings_of(noko, copy, rid, grants=grants)
        check(got[0] == 0 and got[1] != "", f"{name}: the untouched copy reads: {got}")
        edit(copy.path)
        after = tree(copy.path)
        # A filter that excludes the damaged visit changes nothing.
        for tail in ([], ["--severity", "critical"], ["--gate", "accept"]):
            refused(findings_of(noko, copy, rid, *tail, grants=grants), message, f"{name} {tail}")
        status, text = ask(noko, copy, (rid,), '{ loopEvidence(sessionId: "%d") { sessionId } }' % rid, grants=grants)
        check(status == 200 and text == UNAVAILABLE, f"{name} GraphQL: {status} {text}")
        code, out, err = run([noko, "loop", "gates", str(rid), "--root", copy.path, "--run",
                              f"{grants[0].replace('@', ':', 1)}:{copy.definition}"])
        check((code, out, err) == (1, "", "noko loop: read unavailable\n"), f"{name} loop gates: {code} {out!r} {err!r}")
        code, out, err = run(loop_argv(noko, copy, ["baseline", "set", "--session", str(rid)], grants))
        check(code == 1 and out == "", f"{name} baseline: {code} {out!r} {err!r}")
        check(tree(copy.path) == after, f"{name}: a refused read changed the store")


def suite(producer, noko, deadline):
    label = Path(noko).parent.name
    print(f"== {label}", flush=True)
    store = Store(producer, f"store-{label}", [(2, "Repaired"), (10, "Clean"), (1, "Initial"), (11, "Passed_Only"),
                                                (12, "Dispatched")])
    # A real Hako-backed store beside the runs. It supplies no review facts and stays untouched.
    hako = RUN / f"hako-{label}"
    hako.mkdir(mode=0o700)
    os.chmod(hako, 0o700)
    code, _, err = run([noko, "memory", "put", "--store", hako, "--scope", "s", "--key", "k", "--expected", "0",
                        "--delivery", "d1"], stdin=b"SYNTHETIC-MEMORY-VALUE")
    check(code == 0, f"Hako fixture: {code} {err!r}")
    hako_before = tree(hako)
    discovery(noko)
    values(noko, store)
    stopped(noko, Store(producer, f"stopped-{label}", [(5, "Repeat"), (6, "Drift")]))
    refusals(noko, store)
    transport(noko, store, deadline)
    finding_reads(producer, noko, label)
    check(tree(hako) == hako_before, "the neighbouring Hako store changed")


def main():
    args = sys.argv[1:]
    findings_only = args[:1] == ["--findings"]
    if findings_only:
        del args[0]
    if not args or len(args) % 2:
        sys.exit("usage: check.py [--findings] PRODUCER NOKO [PRODUCER NOKO ...]")
    for binary in args:
        if not os.access(binary, os.X_OK):
            sys.exit(f"missing executable {binary}")
    for i in range(0, len(args), 2):
        producer, noko = Path(args[i]).resolve(), Path(args[i + 1]).resolve()
        if findings_only:
            finding_reads(producer, noko, noko.parent.name)
        else:
            suite(producer, noko, deadline=(i == 0))
    for text in STREAMS:
        for secret in SENTINELS + TOKENS + [str(RUN), str(ROOT)]:
            check(secret not in text, f"a reply or stream carries {secret[:24]!r}")
    pairs = len(args) // 2
    check(CHECKED[0] >= 100 * pairs, f"only {CHECKED[0]} checks ran")
    print(f"{CHECKED[0]} checks, {len(FAILURES)} failures, scratch {RUN}", flush=True)
    if FAILURES:
        sys.exit(1)
    shutil.rmtree(RUN, ignore_errors=True)


main()
