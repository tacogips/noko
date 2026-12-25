#!/usr/bin/env python3
"""Loopback acceptance for `noko workflow serve --runtime N --store ROOT --once --events`.

Run through `.raven/raven builds run -- python -B tests/graphql_events/check.py BIN...`
so RAVEN_RUN_DIR names private scratch. Each binary gets fresh private stores,
disposable tokens and ephemeral loopback listeners. Every sessionEvents answer
is compared with `noko session events ID --store ROOT --after N --limit N`
on the same quiescent image. Durable boolean question runs (parked, answered
true and false, cancelled while parked, restarted in a new process) are read
back equally by the CLI and the events host, using the offline scripted Claude
fixture of odin/flowrun/tests. Foreground processes only. Standard library only.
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
import types

ROOT = Path(__file__).resolve().parents[2]
# Shared fixtures (durable run, journal decoder, CLI wrapper) come from the
# session events gate. Its source is executed without the final main() call.
SE_PATH = ROOT / "tests" / "session_events" / "check.py"
SE_SOURCE = SE_PATH.read_text().rstrip()
if not SE_SOURCE.endswith("\nmain()"):
    sys.exit("tests/session_events/check.py no longer ends with main()")
se = types.ModuleType("session_events_check")
se.__file__ = str(SE_PATH)
exec(compile(SE_SOURCE[: -len("main()")], str(SE_PATH), "exec"), se.__dict__)

check, cli, tree, events = se.check, se.cli, se.tree, se.events
LEAKS = []


class Host:
    def __init__(self, binary, store, run_id, tok, tail=None):
        args = tail if tail is not None else ["workflow", "serve", "--runtime", str(run_id), "--store", str(store), "--once", "--events"]
        self.token = tok
        self.proc = subprocess.Popen([str(binary), *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=se.ENV, cwd=se.RUN)
        self.proc.stdin.write(tok.encode() + b"\n")
        self.proc.stdin.close()
        self.port = None
        ready = select.select([self.proc.stdout], [], [], 20)[0]
        self.line = self.proc.stdout.readline().decode() if ready else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", self.line)
        if m:
            self.port = int(m.group(1))

    def post(self, body, bearer=None, auth=True):
        body = body.encode()
        lines = [b"POST /graphql HTTP/1.1", f"Host: 127.0.0.1:{self.port}".encode(), b"Content-Type: application/json",
                 f"Content-Length: {len(body)}".encode()]
        if auth:
            lines.append(f"Authorization: Bearer {bearer or self.token}".encode())
        raw = b"\r\n".join(lines) + b"\r\n\r\n" + body
        s = socket.create_connection(("127.0.0.1", self.port), timeout=15)
        try:
            s.sendall(raw)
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

    def finish(self):
        try:
            code = self.proc.wait(timeout=30)
        except Exception:
            self.proc.kill()
            self.proc.wait()
            code = None
        rest = self.proc.stdout.read().decode("utf-8", "replace")
        err = self.proc.stderr.read().decode("utf-8", "replace")
        self.proc.stdout.close()
        self.proc.stderr.close()
        return code, rest, err


def token():
    return hashlib.sha256(os.urandom(32)).hexdigest()


def one(binary, store, rid, document=None, variables=None, tail=None, bearer=None, auth=True, label=""):
    """One fresh host and one request. Returns (HTTP status, parsed body or None, exit code)."""
    host = Host(binary, store, rid, token(), tail)
    if not check(host.port is not None, f"{label}: no announced URL {host.line!r}"):
        host.finish()
        return None, None, None
    payload = {"query": document}
    if variables is not None:
        payload["variables"] = variables
    reply = host.post(json.dumps(payload), bearer=bearer, auth=auth)
    code, out, err = host.finish()
    text = reply.decode("utf-8", "replace")
    LEAKS.append((host.token, text + out + err))
    head, _, body = text.partition("\r\n\r\n")
    m = re.match(r"HTTP/1\.[01] (\d{3}) ", head)
    status = int(m.group(1)) if m else None
    try:
        parsed = json.loads(body)
    except ValueError:
        parsed = None
    check(code is not None, f"{label}: host never exited")
    return status, parsed, code


FIELDS = "sessionId headRevision nextAfter hasMore events { revision kind serial attempt outcome cause }"


def page_query(args=""):
    return f"{{ sessionEvents{args} {{ {FIELDS} }} }}"


def refused(parsed):
    return parsed is not None and parsed.get("data") in (None, {}) and bool(parsed.get("errors"))


def run_binary(binary):
    tag = Path(binary).parent.name
    rid = 7
    store = se.new_store(binary, "g", rid)
    rows, head = se.decode_journal(se.journal_of(store, rid))
    check(head >= 6, f"{tag}: journal head {head} too short")
    before = tree(store)

    # Exact CLI parity across pages, defaults and the final and empty head.
    for after, limit in [(0, 32), (0, 1), (1, 1), (2, 2), (head - 1, 1), (head, 1), (head, 64), (0, 64), (4, 3)]:
        want = json.loads(events(binary, store, rid, "--after", after, "--limit", limit)[1])
        status, parsed, code = one(binary, store, rid, page_query(f"(after: {after}, limit: {limit})"), label=f"{tag}: page {after}/{limit}")
        ok = status == 200 and parsed is not None and "errors" not in parsed and code == 0
        check(ok and parsed["data"]["sessionEvents"] == want, f"{tag}: parity after {after} limit {limit}")
        if ok:
            check(list(parsed["data"]["sessionEvents"].keys()) == list(want.keys()), f"{tag}: key order {after}/{limit}")
    want = json.loads(events(binary, store, rid)[1])
    status, parsed, code = one(binary, store, rid, page_query(), label=f"{tag}: defaults")
    check(status == 200 and parsed["data"]["sessionEvents"] == want, f"{tag}: defaults equal the CLI defaults")

    # Variables, defaults and aliases.
    status, parsed, _ = one(binary, store, rid, "query($a: Int! = 1, $l: Int = 2) { sessionEvents(after: $a, limit: $l) { nextAfter hasMore } }",
                            {"l": 3}, label=f"{tag}: variables")
    want = json.loads(events(binary, store, rid, "--after", 1, "--limit", 3)[1])
    check(status == 200 and parsed["data"]["sessionEvents"] == {"nextAfter": want["nextAfter"], "hasMore": want["hasMore"]}, f"{tag}: variable page")
    status, parsed, _ = one(binary, store, rid, "{ p: sessionEvents(limit: 2) { h: headRevision h2: headRevision events { r: revision r2: revision } } }", label=f"{tag}: alias")
    want = json.loads(events(binary, store, rid, "--limit", 2)[1])
    check(status == 200 and parsed is not None and "errors" not in parsed and parsed["data"]["p"]["h"] == want["headRevision"] == parsed["data"]["p"]["h2"]
          and [e["r"] for e in parsed["data"]["p"]["events"]] == [e["revision"] for e in want["events"]], f"{tag}: single root and nested aliases")

    # Walk at limit 2 without gap or overlap.
    seen, cursor = [], 0
    for _ in range(head + 2):
        _, parsed, _ = one(binary, store, rid, page_query(f"(after: {cursor}, limit: 2)"), label=f"{tag}: walk {cursor}")
        page = parsed["data"]["sessionEvents"]
        seen += page["events"]
        if not page["hasMore"]:
            break
        cursor = int(page["nextAfter"])
    check(seen == rows, f"{tag}: limit-two pages equal the committed order")

    # Zero-read admission errors and everything else that must never answer rows.
    for document, variables in [
        ("{ sessionEvents(after: -1) { headRevision } }", None), ("{ sessionEvents(after: 4097) { headRevision } }", None),
        ("{ sessionEvents(limit: 0) { headRevision } }", None), ("{ sessionEvents(limit: 65) { headRevision } }", None),
        ("{ sessionEvents(limit: null) { headRevision } }", None), ("{ sessionEvents(limit: 1.5) { headRevision } }", None),
        ('{ sessionEvents(limit: "2") { headRevision } }', None), ("{ sessionEvents(limit: true) { headRevision } }", None),
        ("{ sessionEvents(limit: 99999999999999999999) { headRevision } }", None),
        ("{ sessionEvents(id: 8) { headRevision } }", None), ("{ sessionEvents { path } }", None),
        ("{ sessionStatus { sessionId } }", None), ("mutation { sessionEvents { headRevision } }", None),
        ("subscription { sessionEvents { headRevision } }", None),
        ("{ a: sessionEvents { headRevision } b: sessionEvents { headRevision } }", None),
        ("{ sessionEvents { headRevision } sessionEvents { headRevision } }", None),
        ("{ sessionEvents { headRevision } ...F } fragment F on Query { sessionEvents(after: 1) { headRevision } }", None),
        ("query A { sessionEvents { headRevision } } query B { sessionStatus { sessionId } }", None),
        ("query($l: Int!) { sessionEvents(limit: $l) { headRevision } }", None),
        ("query($l: Int!) { sessionEvents(limit: $l) { headRevision } }", {"l": None}),
        ("query($l: Int!) { sessionEvents(limit: $l) { headRevision } }", {"l": 65}),
        ("query($a: Int) { sessionEvents(after: $a) { headRevision } }", {"a": None}),
        ("{ sessionEvents(after: 0, limit: 1, limit: 2) { headRevision } }", None),
    ]:
        _, parsed, _ = one(binary, store, rid, document, variables, label=f"{tag}: {document[:40]}")
        check(refused(parsed), f"{tag}: refused {document!r} {variables!r}")
    # In range beyond the head is a RESOLVER failure and the CLI refuses it too.
    _, parsed, _ = one(binary, store, rid, "{ sessionEvents(after: 4096) { headRevision } }", label=f"{tag}: beyond head")
    check(refused(parsed) and "RESOLVER" in json.dumps(parsed), f"{tag}: beyond head is a resolver failure")
    check(events(binary, store, rid, "--after", 4096)[0] == 1, f"{tag}: CLI refuses beyond head")

    # Authentication. Denial consumes the attempt and reads nothing.
    for kw in ({"auth": False}, {"bearer": "0" * 64}):
        status, parsed, code = one(binary, store, rid, page_query(), label=f"{tag}: auth {kw}", **kw)
        check(status == 401 and (parsed is None or not parsed.get("data")), f"{tag}: unauthenticated {kw} status {status}")

    # The original invocation stays status-only and the events launch is events-only.
    _, parsed, _ = one(binary, store, rid, page_query(), tail=["workflow", "serve", "--runtime", str(rid), "--store", str(store), "--once"], label=f"{tag}: status launch")
    check(refused(parsed), f"{tag}: status launch refuses sessionEvents")
    status, parsed, _ = one(binary, store, rid, "{ sessionStatus { sessionId revision terminal { cause } } }",
                            tail=["workflow", "serve", "--runtime", str(rid), "--store", str(store), "--once"], label=f"{tag}: status launch ok")
    check(status == 200 and parsed["data"]["sessionStatus"]["revision"] == str(head), f"{tag}: status launch unchanged")

    # Launch forms exit 2 before stdin or bind.
    base = ["workflow", "serve", "--runtime", str(rid), "--store", str(store)]
    for tail in [["--once", "--events", "--events"], ["--events", "--once"], ["--once", "--event"],
                 ["--once", "--events", "--catalog"]]:
        code, out, err = cli(binary, [*base, *tail])
        check(code == 2 and out == "" and err.startswith("usage:"), f"{tag}: launch {tail} exit {code} {err!r}")

    # Damaged storage fails closed on both surfaces.
    bad = se.clone(store, f"bad-{tag}")
    se.mutate(se.journal_of(bad, rid), se.HEADER + 40)
    check(events(binary, bad, rid)[0] == 1, f"{tag}: CLI refuses damaged journal")
    _, parsed, _ = one(binary, bad, rid, page_query(), label=f"{tag}: damaged")
    check(refused(parsed) and "RESOLVER" in json.dumps(parsed) and not (parsed or {}).get("data"), f"{tag}: damaged journal answers a resolver failure")
    missing = se.RUN / f"missing-{tag}"
    _, parsed, _ = one(binary, missing, rid, page_query(), label=f"{tag}: missing root")
    check(refused(parsed) or parsed is None, f"{tag}: missing root fails closed")
    check(not missing.exists(), f"{tag}: missing root never created")

    # Appended events: a later request confirms anew. A second durable run is a separate image.
    store2 = se.new_store(binary, "g2", 9)
    rows2, head2 = se.decode_journal(se.journal_of(store2, 9))
    _, parsed, _ = one(binary, store2, 9, page_query(f"(after: {head2})"), label=f"{tag}: run 9 head")
    check(parsed["data"]["sessionEvents"]["events"] == [] and parsed["data"]["sessionEvents"]["sessionId"] == "9", f"{tag}: other run is selected only by the launch")

    # Leak scan and immutability.
    for tok, blob in LEAKS:
        check(tok not in blob and se.CANARY not in blob and str(store) not in blob, f"{tag}: no token, canary or path in output")
    check(tree(store) == before, f"{tag}: store identical after every request")


# ---- Durable boolean question readback (R2-F2 / RC2 over R6 events) ----------
QPROMPT = "Publish result?"
QOPS = se.OPS + ["park", "answer_true", "answer_false"]
KEYED = ("dispatch", "progress", "complete", "park", "answer_true", "answer_false")
FIXTURE = ROOT / "odin" / "flowrun" / "tests" / "claude_fixture.py"
EVENT_OUT = []  # every `session events` byte for question runs
QIDS = []  # every question id, which must never appear in a read answer


def q_workflow():
    fan = {"items": ["left", "right"], "concurrency": 1, "question": {"item": 1, "prompt": QPROMPT, "response": "boolean"}}
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fan}}]}


def decode_rows(store, rid):
    """Expected rows decoded from the committed bytes, including the question operations."""
    raw = se.journal_of(store, rid).read_bytes()
    frames = (len(raw) - se.HEADER - se.SEAL) // se.FRAME
    rows = []
    for i in range(frames):
        body = raw[se.HEADER + i * se.FRAME + 14: se.HEADER + i * se.FRAME + 1056]
        op = body[96]
        keyed = QOPS[op] in KEYED
        rows.append({"revision": str(se.le(body[80:88])), "kind": QOPS[op],
                     "serial": str(se.le(body[177:181])) if keyed else None,
                     "attempt": str(se.le(body[193:201])) if keyed else None,
                     "outcome": se.OUTCOMES[body[201]] if body[201] else None,
                     "cause": se.CAUSES[body[597 + 80]] if body[597 + 80] else None})
    return rows, frames + 1


class QRun:
    """One private fresh store, scripted Claude fixture and run id."""

    def __init__(self, binary, name, rid):
        self.binary, self.rid = binary, rid
        self.dir = se.RUN / f"q-{Path(binary).parent.name}-{name}"
        self.store, self.home, self.wd = self.dir / "store", self.dir / "home", self.dir / "wd"
        self.dir.mkdir(mode=0o700)
        self.store.mkdir(mode=0o700)
        self.home.mkdir()
        self.wd.mkdir()
        self.claude = self.dir / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + FIXTURE.read_text())
        self.claude.chmod(0o755)
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right", "true", "false")]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        self.file = self.dir / "wf.json"
        self.file.write_text(json.dumps(q_workflow()))

    def grant(self):
        return ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.wd), "--home", str(self.home)]

    def base(self):
        return ["--store", str(self.store), "--run-id", str(self.rid)]

    def view(self, args):
        code, out, err = se.cli(self.binary, args)
        return code, (json.loads(out) if out.startswith("{") else {}), err

    def start(self):
        return self.view(["workflow", "run", *self.base(), *self.grant(), self.file])

    def resume(self):
        return self.view(["workflow", "resume", *self.base()])

    def cont(self, q, answer, rev=None):
        return se.cli(self.binary, ["workflow", "continue", *self.base(), "--question-id", q["id"],
                                    "--if-revision", rev if rev is not None else q["revision"], "--answer", answer, *self.grant()])

    def launches(self):
        log = self.home / "launches.log"
        return [json.loads(x)["prompt"] for x in log.read_text().splitlines() if x.strip()] if log.exists() else []

    def image(self):
        return se.journal_of(self.store, self.rid).read_bytes()


def gql_page(q, after, limit, tag):
    status, parsed, code = one(q.binary, q.store, q.rid, page_query(f"(after: {after}, limit: {limit})"), label=f"{tag}: gql {after}/{limit}")
    ok = status == 200 and parsed is not None and "errors" not in parsed and code == 0
    return parsed["data"]["sessionEvents"] if ok else None


def cli_page(q, after, limit):
    code, out, _ = events(q.binary, q.store, q.rid, "--after", after, "--limit", limit)
    EVENT_OUT.append(out)
    return json.loads(out) if code == 0 and out.startswith("{") else None


def walk(fetch, head):
    seen, cursor = [], 0
    for _ in range(head + 2):
        page = fetch(cursor)
        if page is None:
            return None
        seen += page["events"]
        if not page["hasMore"]:
            return seen
        cursor = int(page["nextAfter"])
    return None


def readback(q, what):
    """CLI and GraphQL read one confirmed image equally and write nothing."""
    rows, head = decode_rows(q.store, q.rid)
    before, image = tree(q.store), q.image()
    for after, limit in [(0, 64), (0, 1), (0, 2), (head - 1, 1), (head, 1), (head, 64), (max(head - 2, 0), 64)]:
        want = se.expected_page(rows, head, q.rid, after, limit)
        got_cli, got_gql = cli_page(q, after, limit), gql_page(q, after, limit, what)
        check(got_cli == want, f"{what}: CLI page {after}/{limit} equals the committed rows")
        check(got_gql == want, f"{what}: GraphQL page {after}/{limit} equals the committed rows")
        check(got_gql is None or list(got_gql) == list(want), f"{what}: GraphQL key order {after}/{limit}")
    check(walk(lambda c: cli_page(q, c, 1), head) == rows, f"{what}: CLI cursor walk equals the ordered rows")
    check(walk(lambda c: gql_page(q, c, 1, what), head) == rows, f"{what}: GraphQL cursor walk equals the ordered rows")
    check(tree(q.store) == before and q.image() == image, f"{what}: reads wrote nothing")
    return rows, head


def beyond_head_refused(q, head, what):
    code, out, _ = events(q.binary, q.store, q.rid, "--after", head + 1)
    _, parsed, _ = one(q.binary, q.store, q.rid, page_query(f"(after: {head + 1}, limit: 1)"), label=f"{what}: beyond")
    check(code == 1 and out == "" and refused(parsed) and "RESOLVER" in json.dumps(parsed), f"{what}: cursor past the confirmed head is refused by both")


def park(q, what):
    code, v, err = q.start()
    pq = v.get("pending_question")
    check(code == 0 and pq is not None and v.get("terminal") is None and q.launches() == ["left"], f"{what}: run parks: {code} {err!r}")
    if pq is not None:
        QIDS.append(pq["id"])
    return pq


def case_answer(binary, answer, rid):
    what = f"{Path(binary).parent.name}: question {answer}"
    q = QRun(binary, answer, rid)
    pq = park(q, what)
    if pq is None:
        return
    rows, head = readback(q, f"{what} parked")
    kinds = [r["kind"] for r in rows]
    check(kinds[-1] == "park" and kinds.count("park") == 1 and not any(k.startswith("answer") for k in kinds),
          f"{what}: Park is the last confirmed row and nothing is answered: {kinds}")
    beyond_head_refused(q, head, f"{what} parked")
    first = cli_page(q, 0, 64)
    # A new process redisplays the question without any commit; the readback is unchanged.
    code, v, _ = q.resume()
    check(code == 0 and v.get("pending_question") == pq and decode_rows(q.store, rid) == (rows, head), f"{what}: restart redisplays and commits nothing")
    check(readback(q, f"{what} restarted") == (rows, head), f"{what}: restart reads back the same prefix")
    # Rejected continuations append nothing.
    foreign = dict(pq, id=pq["id"][:-1] + ("0" if pq["id"][-1] != "0" else "1"))
    for bad, why in [(q.cont(foreign, answer), "foreign id"), (q.cont(pq, answer, rev=int(pq["revision"]) + 1), "stale revision")]:
        check(bad[0] == 1 and bad[1] == "" and q.launches() == ["left"], f"{what}: {why} rejected {bad[0]} {bad[2]!r}")
    check(decode_rows(q.store, rid) == (rows, head), f"{what}: rejections leave the journal alone")
    # The exact answer: the old prefix is unchanged and the Park cursor continues with the answer.
    code, out, err = q.cont(pq, answer)
    fv = json.loads(out) if out.startswith("{") else {}
    check(code == 0 and err == "" and fv.get("terminal", {}).get("cause") == "succeeded" and q.launches() == ["left", answer],
          f"{what}: continue completes: {code} {err!r}")
    new_rows, new_head = readback(q, f"{what} answered")
    new_kinds = [r["kind"] for r in new_rows]
    check(new_rows[: len(rows)] == rows and new_head > head, f"{what}: answered journal extends the parked prefix")
    check(new_kinds.count("park") == 1 and new_kinds.count(f"answer_{answer}") == 1
          and new_kinds.count("answer_true") + new_kinds.count("answer_false") == 1
          and new_kinds.index("park") < new_kinds.index(f"answer_{answer}"), f"{what}: one Park then the matching answer: {new_kinds}")
    check(new_rows[-1]["cause"] == "succeeded", f"{what}: terminal cause succeeded")
    tail_cli, tail_gql = cli_page(q, head, 64), gql_page(q, head, 64, what)
    check(tail_cli is not None and tail_cli == tail_gql and tail_cli["events"] == new_rows[len(rows):]
          and tail_cli["events"][0]["kind"] == f"answer_{answer}", f"{what}: the Park cursor continues with the answer on both surfaces")
    later = cli_page(q, 0, 64)
    check(first is not None and later is not None and later["events"][: len(first["events"])] == first["events"],
          f"{what}: the earlier page is a prefix of the later one")
    # The cursor that was beyond the parked head confirms anew once the head moved.
    check(cli_page(q, head + 1, 1) is not None and cli_page(q, head + 1, 1) == gql_page(q, head + 1, 1, what),
          f"{what}: a cursor beyond the old head confirms anew")
    # Retry after completion is stale and changes nothing.
    img = q.image()
    again = q.cont(pq, answer)
    check(again[0] == 1 and again[1] == "" and q.image() == img and q.launches() == ["left", answer], f"{what}: retry after completion is stale")
    check(readback(q, f"{what} after retry") == (new_rows, new_head), f"{what}: retry leaves the readback unchanged")


def case_cancel(binary, rid):
    what = f"{Path(binary).parent.name}: question cancel"
    q = QRun(binary, "cancel", rid)
    pq = park(q, what)
    if pq is None:
        return
    rows, head = readback(q, f"{what} parked")
    code, v, err = q.view(["workflow", "cancel", *q.base()])
    check(code == 0 and v.get("terminal", {}).get("cause") == "cancelled" and "pending_question" not in v, f"{what}: cancel while parked: {code} {err!r}")
    new_rows, new_head = readback(q, f"{what} cancelled")
    kinds = [r["kind"] for r in new_rows]
    check(new_rows[: len(rows)] == rows, f"{what}: cancelled journal keeps the parked prefix")
    check(kinds.count("park") == 1 and not any(k.startswith("answer") for k in kinds), f"{what}: park without any answer: {kinds}")
    check(new_rows[-1]["cause"] == "cancelled", f"{what}: terminal cause cancelled")
    img = q.image()
    late = q.cont(pq, "true")
    check(late[0] == 1 and late[1] == "" and q.image() == img and q.launches() == ["left"], f"{what}: answer after cancel is stale and launches nothing")
    check(readback(q, f"{what} after stale answer") == (new_rows, new_head), f"{what}: stale answer leaves the readback unchanged")


def run_questions(binary):
    tag = Path(binary).parent.name
    case_answer(binary, "true", 31)
    case_answer(binary, "false", 32)
    case_cancel(binary, 33)
    check(len(QIDS) >= 3, f"{tag}: question ids were collected")
    blobs = EVENT_OUT + [blob for _, blob in LEAKS]
    check(all(QPROMPT not in blob for blob in blobs), f"{tag}: the question prompt never appears in a read answer")
    check(all(qid not in blob for blob in blobs for qid in QIDS), f"{tag}: no question id appears in a read answer")
    check(all(tok not in blob for tok, blob in LEAKS), f"{tag}: no token in question output")


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BIN...")
    for b in binaries:
        if not Path(b).is_file():
            sys.exit(f"missing binary {b}")
        run_binary(b)
        run_questions(b)
    print(f"checked {se.CHECKED[0]} conditions, {len(se.FAILURES)} failures")
    shutil.rmtree(se.RUN, ignore_errors=True)
    sys.exit(1 if se.FAILURES else 0)


if __name__ == "__main__":
    main()
