#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --control ID --store ROOT --once --allow OP`.

    .raven/raven builds run -- python -B tests/graphql_control/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko` (the gate passes a checked and an
optimized build). Everything runs against the real executables over fresh
private stores in RAVEN_RUN_DIR and real ephemeral loopback sockets. The only
launched program is the offline scripted Claude fixture, and launches are counted
from the fixture's own log. No network, provider, credential, user data or UI.

Cases: invalid forms exit 2 before stdin; a parked run is resumed without
consent (redisplay, no change, zero launches); continue with true and false
through typed variables and fragments, each launching exactly one answered item;
cancel of a parked run launches nothing; every confirmed revision equals the one
a fresh `session status` process reports; wrong or stale revision, a question of
another run, missing or wrong consent, a missing owner.lock, bad Host or bearer,
oversized and malformed bodies, aliases, duplicate and mixed roots, wrong
variable types, extra scope arguments and the wrong mounted mutation change
nothing and launch nothing; a second connection is refused after the one
attempt. Stdlib only.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) < 2 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO [...]")
RUN = Path(tempfile.mkdtemp(prefix="graphql-control.", dir=run_dir(ROOT)))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
PROMPT = "Publish result?"
FAILURES = []
CHECKED = [0]
LEAKS = []
CASES = [0]


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def wait_wf():
    fan = {"items": ["left", "right"], "concurrency": 1, "question": {"item": 1, "prompt": PROMPT, "response": "boolean"}}
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [lit("seed", "go"), {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fan}}]}


def tree(root):
    """Names, modes and content digests of everything under root, links not followed."""
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", os.lstat(path).st_mode & 0o7777)
            else:
                seen[rel] = ("file", os.lstat(path).st_mode & 0o7777, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


class Case:
    """A fresh private store with one run parked at its durable question."""

    def __init__(self, binary, run_id=7):
        CASES[0] += 1
        self.binary, self.rid = binary, run_id
        self.dir = Path(tempfile.mkdtemp(prefix=f"case{CASES[0]}.", dir=RUN))
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        self.home = self.dir / "home"
        self.home.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir()
        self.claude = self.dir / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        self.claude.chmod(0o755)
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right", "true", "false")]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        self.file = self.dir / "wf.json"
        self.file.write_text(json.dumps(wait_wf()))
        r = self.cli(["workflow", "run", "--store", self.store, "--run-id", run_id, *self.grant(), self.file])
        check(r[0] == 0, f"case{CASES[0]}: parking run exit {r[0]} {r[2]!r}")
        self.view = json.loads(r[1]) if r[1].startswith("{") else {}
        self.question = self.view.get("pending_question", {})
        check(bool(self.question.get("id")), f"case{CASES[0]}: the run parked at a question")

    def grant(self):
        return ["--authorize-launch", "--claude", self.claude, "--workdir", self.wd, "--home", self.home]

    def cli(self, args, stdin=b""):
        p = subprocess.run([str(self.binary), *map(str, args)], input=stdin, capture_output=True, env=ENV, cwd=RUN, timeout=60)
        return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")

    def launches(self):
        log = self.home / "launches.log"
        return [json.loads(x) for x in log.read_text().splitlines() if x.strip()] if log.exists() else []

    def session(self):
        code, out, err = self.cli(["session", "status", self.rid, "--store", self.store, "--output", "json"])
        return json.loads(out)["session"] if code == 0 else None

    def revision(self):
        s = self.session()
        return s["revision"] if s else None

    def status(self):
        code, out, _ = self.cli(["workflow", "status", "--store", self.store, "--run-id", self.rid])
        return json.loads(out) if code == 0 and out.startswith("{") else {}

    def serve(self, allow, revision, question=None, grant=False, rid=None):
        tail = ["workflow", "serve", "--control", rid or self.rid, "--store", self.store, "--once", "--allow", allow,
                "--if-revision", revision]
        if question is not None:
            tail += ["--question-id", question]
        if grant:
            tail += self.grant()
        return Host(self.binary, tail)


class Host:
    """One `--control` process with its announced URL."""

    def __init__(self, binary, tail, token=None):
        self.token = token or hashlib.sha256(os.urandom(32)).hexdigest()
        self.proc = subprocess.Popen([str(binary), *map(str, tail)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        self.proc.stdin.write(self.token.encode() + b"\n")
        self.proc.stdin.close()
        ready = select.select([self.proc.stdout], [], [], 20)[0]
        self.line = self.proc.stdout.readline().decode() if ready else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", self.line)
        self.port = int(m.group(1)) if m else None

    def request(self, raw, timeout=60):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=timeout)
        try:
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
            return b"".join(chunks)
        finally:
            s.close()

    def post(self, body, token=None, host=None, length=None, auth=True):
        body = body if isinstance(body, bytes) else body.encode()
        lines = [b"POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}".encode(),
                 b"Content-Type: application/json", f"Content-Length: {len(body) if length is None else length}".encode()]
        if auth:
            lines.append(f"Authorization: Bearer {token or self.token}".encode())
        return self.request(b"\r\n".join(lines) + b"\r\n\r\n" + body)

    def finish(self, timeout=60):
        try:
            code = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            code = None
        out = self.proc.stdout.read().decode("utf-8", "replace")
        err = self.proc.stderr.read().decode("utf-8", "replace")
        self.proc.stdout.close()
        self.proc.stderr.close()
        LEAKS.append((self.token, self.line + out + err))
        return code, out, err


def parse(reply):
    head, _, body = (reply or b"").partition(b"\r\n\r\n")
    m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    return (int(m.group(1)) if m else None), body.decode("utf-8", "replace")


def doc(field, revision, question=None, answer=None):
    args = [f'ifRevision: "{revision}"']
    if question is not None:
        args.append(f'questionId: "{question}"')
    if answer is not None:
        args.append(f"answer: {'true' if answer else 'false'}")
    return json.dumps({"query": f"mutation {{ {field}({', '.join(args)}) }}"})


def exchange(srv, body, **kw):
    """Send one request, reap the host and prove the listener is gone."""
    if not check(srv.port is not None, f"no announced URL: {srv.line!r}"):
        srv.finish(5)
        return None, None, None
    reply = srv.post(body, **kw)
    code, out, err = srv.finish()
    check(code is not None, "the one-shot host never exited")
    try:
        socket.create_connection(("127.0.0.1", srv.port), timeout=2).close()
        check(False, "the listener is still open after exit")
    except OSError:
        check(True, "listener closed")
    LEAKS.append((srv.token, (reply or b"").decode("utf-8", "replace")))
    status, text = parse(reply)
    return status, text, code


def confirmed(text):
    m = re.search(r'"data"\s*:\s*\{\s*"workflow(?:Cancel|Resume|Continue)"\s*:\s*"([0-9]+)"\s*\}', text or "")
    return m.group(1) if m else None


def unchanged(case, before, launches, what):
    check(tree(case.store) == before, f"{what}: the store changed")
    check(len(case.launches()) == launches, f"{what}: launches changed")


def run_suite(binary):
    tag = Path(binary).parent.name

    # Help and usage.
    c = Case(binary)
    code, out, err = c.cli(["workflow", "serve", "--control", "--help"])
    check(code == 0 and out.startswith("usage: noko workflow serve --control ID --store ROOT --once") and err == "", f"{tag}: help")
    base = ["workflow", "serve", "--control", "7", "--store", c.store, "--once", "--allow", "cancel", "--if-revision", "1"]
    bad = [
        base[:6] + base[7:], base + ["--authorize-launch"], base + ["--once"],
        ["workflow", "serve", "--control", "07", *base[4:]], ["workflow", "serve", "--control", "7", "--store", "rel", *base[6:]],
        base[:8] + ["status"] + base[9:], base[:10] + ["0"], base[:10] + ["4097"],
        ["workflow", "serve", "--control", "7", "--runtime", "7", "--store", c.store, "--once"],
        base[:8] + ["continue"] + base[9:],
    ]
    for argv in bad:
        r = subprocess.run([str(binary), *map(str, argv)], stdin=subprocess.DEVNULL, capture_output=True, env=ENV, cwd=RUN, timeout=20)
        check(r.returncode == 2 and r.stdout == b"", f"{tag}: invalid form exit {r.returncode}: {argv}")

    # Parked resume without consent: redisplay, no change, zero launches, equal revision.
    c = Case(binary)
    rev = c.revision()
    before, count = tree(c.store), len(c.launches())
    status, text, code = exchange(c.serve("resume", rev), doc("workflowResume", rev))
    check(status == 200 and confirmed(text) == rev and code == 0, f"{tag}: parked resume confirms revision {rev}: {text!r}")
    check(tree(c.store) == before and len(c.launches()) == count, f"{tag}: parked redisplay changed state")
    check(c.revision() == rev and c.status().get("pending_question", {}).get("id") == c.question["id"], f"{tag}: question still pending")

    # Wrong, stale and foreign scope: no effect.
    c = Case(binary)
    rev = c.revision()
    before, count = tree(c.store), len(c.launches())
    stale = str(int(rev) + 1)
    probes = [
        (c.serve("resume", stale), doc("workflowResume", stale)),  # launch R is not the head
        (c.serve("resume", rev), doc("workflowResume", stale)),  # request revision differs from the launch tuple
        (c.serve("resume", rev), doc("workflowCancel", rev)),  # another mutation than the granted one
        (c.serve("resume", rev), json.dumps({"query": f'mutation {{ a: workflowResume(ifRevision: "{rev}") }}'})),
        (c.serve("resume", rev), json.dumps({"query": f'mutation {{ workflowResume(ifRevision: "{rev}") workflowResume(ifRevision: "{rev}") }}'})),
        (c.serve("resume", rev), json.dumps({"query": f'mutation {{ workflowResume(ifRevision: "{rev}", runId: "8") }}'})),
        (c.serve("resume", rev), json.dumps({"query": 'mutation($r: Int!) { workflowResume(ifRevision: $r) }', "variables": {"r": 12}})),
        (c.serve("resume", rev), json.dumps({"query": "mutation { ...F ...F } fragment F on Mutation { __typename }"})),
        (c.serve("resume", rev), json.dumps({"query": "mutation { ...A } fragment A on Mutation { ...B } fragment B on Mutation { ...A }"})),  # cyclic spreads
        (c.serve("resume", rev), json.dumps({"query": "mutation { ...Missing }"})),  # undefined fragment
        (c.serve("resume", rev), json.dumps({"query": f'mutation {{ workflowResume(ifRevision: "{rev}") @skip(if: "yes") }}'})),  # wrong directive type
        (c.serve("resume", rev), json.dumps({"query": f'mutation {{ workflowResume(ifRevision: "{rev}") @include(if: 1) }}'})),  # wrong directive type
        (c.serve("resume", rev), json.dumps({"query": f'mutation {{ workflowResume(ifRevision: "{rev}") @nope }}'})),  # unknown directive
        (c.serve("resume", rev), json.dumps({"query": f'{{ sessionStatus {{ sessionId }} }}'})),
        (c.serve("resume", rev), b"{" + b"x" * 40000 + b"}"),
        (c.serve("resume", rev), b"not json"),
    ]
    for host, body in probes:
        status, text, code = exchange(host, body)
        check(confirmed(text) is None, f"{tag}: refused request returned a revision: {text!r}")
        unchanged(c, before, count, f"{tag}: refused request")
    status, text, _ = exchange(c.serve("resume", rev), doc("workflowResume", rev), token="f" * 64)
    check(confirmed(text) is None and status in (401, 403), f"{tag}: bad bearer {status}")
    status, text, _ = exchange(c.serve("resume", rev), doc("workflowResume", rev), host="localhost")
    check(confirmed(text) is None, f"{tag}: bad Host")
    unchanged(c, before, count, f"{tag}: transport refusals")

    # A missing owner.lock is never created.
    c = Case(binary)
    rev = c.revision()
    (c.store / "owner.lock").unlink()
    before = tree(c.store)
    status, text, _ = exchange(c.serve("resume", rev), doc("workflowResume", rev))
    check(confirmed(text) is None and tree(c.store) == before and not (c.store / "owner.lock").exists(),
          f"{tag}: missing lock was repaired or succeeded")

    # Continue both answers with typed variables and fragments, exact driver input, one launch.
    for answer in (True, False):
        c = Case(binary)
        rev = c.question["revision"]
        q = c.question["id"]
        # Wrong consent first: no effect.
        before, count = tree(c.store), len(c.launches())
        wrong = ["--authorize-launch", "--claude", c.claude, "--workdir", c.wd, "--home", c.dir / "elsewhere"]
        host = Host(binary, ["workflow", "serve", "--control", "7", "--store", c.store, "--once", "--allow", "continue",
                             "--if-revision", rev, "--question-id", q, *wrong])
        status, text, _ = exchange(host, doc("workflowContinue", rev, q, answer))
        check(confirmed(text) is None, f"{tag}: wrong consent confirmed")
        unchanged(c, before, count, f"{tag}: wrong consent")
        # Foreign question id: no effect.
        # A question of another revision or key. The id of an equal fixture would
        # be the same bytes, so the foreign id flips the last digit.
        foreign = q[:-1] + ("0" if q[-1] != "0" else "1")
        host = c.serve("continue", rev, foreign, grant=True)
        status, text, _ = exchange(host, doc("workflowContinue", rev, foreign, answer))
        check(confirmed(text) is None, f"{tag}: foreign question confirmed")
        unchanged(c, before, count, f"{tag}: foreign question")
        # The real answer through variables and a fragment.
        body = json.dumps({
            "query": "mutation($r: String!, $q: String!, $a: Boolean!) { ...F } fragment F on Mutation { workflowContinue(ifRevision: $r, questionId: $q, answer: $a) }",
            "variables": {"r": rev, "q": q, "a": answer}})
        host = c.serve("continue", rev, q, grant=True)
        status, text, code = exchange(host, body)
        got = confirmed(text)
        check(status == 200 and got is not None and code == 0, f"{tag}: continue {answer} confirmed: {text!r}")
        check(got == c.revision(), f"{tag}: continue {answer} revision {got} equals session status {c.revision()}")
        prompts = [rec["prompt"] for rec in c.launches()]
        check(prompts == ["left", "true" if answer else "false"], f"{tag}: continue {answer} driver prompts {prompts}")
        # Stale retry on a new listener: the question is consumed, nothing changes.
        before, count = tree(c.store), len(c.launches())
        host = c.serve("continue", rev, q, grant=True)
        status, text, _ = exchange(host, doc("workflowContinue", rev, q, answer))
        check(confirmed(text) is None, f"{tag}: stale retry confirmed")
        unchanged(c, before, count, f"{tag}: stale retry")

    # Cancel of a parked run launches nothing and matches the CLI readers.
    c = Case(binary)
    rev = c.revision()
    count = len(c.launches())
    status, text, code = exchange(c.serve("cancel", rev), doc("workflowCancel", rev))
    got = confirmed(text)
    check(status == 200 and got is not None and code == 0, f"{tag}: cancel confirmed: {text!r}")
    check(got == c.revision(), f"{tag}: cancel revision equals session status")
    check(len(c.launches()) == count, f"{tag}: cancel launched work")
    check(c.status().get("terminal", {}).get("cause") is not None, f"{tag}: cancelled run is terminal")
    # A repeat on a terminal head is stale.
    before = tree(c.store)
    status, text, _ = exchange(c.serve("cancel", got), doc("workflowCancel", got))
    check(confirmed(text) is None and tree(c.store) == before, f"{tag}: cancel of a terminal run")

    # Resume of the parked run with the right consent but no pending change keeps one question.
    c = Case(binary)
    rev = c.revision()
    status, text, _ = exchange(c.serve("resume", rev, grant=True), doc("workflowResume", rev))
    check(confirmed(text) == c.revision(), f"{tag}: granted resume revision equals session status")

    # A competing write between host start and the request makes the launch revision stale.
    c = Case(binary)
    rev = c.revision()
    waiting = c.serve("resume", rev)
    check(waiting.port is not None, f"{tag}: competing-write host announced")
    status, text, _ = exchange(c.serve("cancel", rev), doc("workflowCancel", rev))
    check(confirmed(text) is not None, f"{tag}: competing cancel confirmed")
    before, count = tree(c.store), len(c.launches())
    reply = waiting.post(doc("workflowResume", rev))
    waiting.finish()
    _, text = parse(reply)
    LEAKS.append((waiting.token, text))
    check(confirmed(text) is None, f"{tag}: resume after a competing write confirmed: {text!r}")
    unchanged(c, before, count, f"{tag}: competing write")

    # SIGTERM and SIGINT while idle stop cooperatively: signal exit status, listener closed, no change.
    for sig, want in ((signal.SIGTERM, 143), (signal.SIGINT, 130)):
        c = Case(binary)
        rev = c.revision()
        before, count = tree(c.store), len(c.launches())
        host = c.serve("resume", rev)
        check(host.port is not None, f"{tag}: signal host announced")
        host.proc.send_signal(sig)
        code, out, err = host.finish(20)
        check(code == want, f"{tag}: signal {sig.name} exit {code}")
        try:
            socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
            check(False, f"{tag}: listener open after {sig.name}")
        except OSError:
            check(True, "listener closed")
        unchanged(c, before, count, f"{tag}: idle {sig.name}")


for binary in sys.argv[1:]:
    run_suite(binary)

for token, data in LEAKS:
    check(token not in data, "a token leaked into a host stream or reply")
    check(PROMPT not in data, "the question prompt leaked into a host stream or reply")
check(CHECKED[0] > 100, f"too few checks ran: {CHECKED[0]}")
if FAILURES:
    print(f"\n{len(FAILURES)} of {CHECKED[0]} checks failed", flush=True)
    sys.exit(1)
print(f"graphql-control acceptance ok: {CHECKED[0]} checks over {CASES[0]} stores")
