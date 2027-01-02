#!/usr/bin/env python3
"""Acceptance for `noko work serve --write-once ...` (docs/migration/noko-graphql-work-control.md).

    .raven/raven builds run -- python -B tests/graphql_work_control/check.py [--refusals] SIGNER BINARY [BINARY ...]

With --refusals only the refusal checks run for each binary.

SIGNER is the ephemeral offline signing helper built from
tests/workhandover/processes/signer. Each BINARY is a freshly built `noko` (the
gate passes the checked and the optimized CLI). Everything runs against the real
executables over real private synthetic boards in RAVEN_RUN_DIR and real
ephemeral loopback sockets. No provider, account, network service, desktop or
user data is used. Keys are synthetic seeds. Boards are made only with the
shipped `noko work` commands. The checks:

* discovery: the standalone write help equals an oracle written here
  independently of the source, the read help is unchanged and every invalid
  launch exits 2 with no output before stdin is read;
* journeys: assign, deliver, reject, retry, deliver, accept and reopen on one
  task and supersede on another, each over its own loopback host. Every reply
  equals the reopened CLI handover state, task revision, phase, status and board
  version. An unrelated task and topic keep their rows;
* refusals: missing consent, bad bearer, bad Host, a query on the write host,
  aliases, duplicates including an escaped key, fragments, directives, extra
  arguments and variables, oversized bodies, an altered signature, a valid
  alternate proof, a spoofed actor, every launch scope mismatch, a stale board,
  a replayed commit, wrong roles, a copied store, damaged evidence and an early
  disconnect. Each leaves the board bytes exactly as they were and answers with
  no data and no request, proof or key bytes;
* expiry: a grant of one second refuses after it passed;
* a race of two hosts for equal versions has exactly one winner.

The zero-open and at-most-one-apply counts are asserted by the Odin tests in
odin/cmd/noko with native counters. Logs and scratch stay under RAVEN_RUN_DIR.
Standard library only.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(ROOT / "tests"))
import refusal  # noqa: E402
import owned  # noqa: E402
import store_snapshot  # noqa: E402
import check_modes  # noqa: E402
from turn_proposals.check import concurrent_decisions  # noqa: E402
from store_snapshot import tree  # noqa: E402
import race_verdict  # noqa: E402
from race_verdict import parse  # noqa: E402

DOCUMENT = ("mutation Work($operation:String!,$expected:String!,$revision:String!,$request:String!,$signature:String!)"
            "{workHandover(operation:$operation,expected:$expected,revision:$revision,request:$request,signature:$signature)"
            "{storeVersion revision generation attempt phase entry}}")
USAGE = ("usage: noko work serve --store ROOT --topic TOPIC --write-once --profile local --target local "
         "--operation noko.work.ACTION --write --task ID --caller KEY --expected V --if-revision R --entry E --ttl SECONDS\n")
# Independent byte oracle of `noko work serve --write-once --help`.
HELP_ORACLE = "".join([
    USAGE,
    "Serve exactly one confirmed signed handover edit on 127.0.0.1 over GraphQL.\n",
    "ACTION is assign, deliver, reject, retry, supersede, accept or reopen. ROOT is\n",
    "an absolute private work board directory and TOPIC is topic:SLUG. ID is the\n",
    "task. KEY is the 64 hex digit public key of the signer. V is the expected\n",
    "board version and R the expected task revision, both positive decimals. E is\n",
    "the 64 hex digit history entry ID of the exact offline request and detached\n",
    "signature, the SHA-256 over the canonical request and the signature. SECONDS is\n",
    "1 through 60 and counts from startup. The launch is the grant. Nothing signs\n",
    "for you. stdin carries exactly 64 lowercase hex characters and one LF, then\n",
    "EOF. The request sends it as \"Authorization: Bearer <secret>\". On success\n",
    "stdout receives one line, http://127.0.0.1:PORT/graphql. Exactly one request\n",
    "is served, the server stops after the grant expires or 60 seconds (hard alarm\n",
    "at 61), and the response is at most 64 KiB.\n",
    "Mutation: mutation Work($operation:String!,$expected:String!,$revision:String!,\n",
    "$request:String!,$signature:String!){workHandover(operation:$operation,\n",
    "expected:$expected,revision:$revision,request:$request,signature:$signature)\n",
    "{storeVersion revision generation attempt phase entry}}\n",
    "The document must be exactly that text without line breaks. The five\n",
    "variables are strings. operation, expected and revision must equal the launch\n",
    "values. request and signature are the lowercase hex of the canonical signed\n",
    "request and its detached signature, as for noko work ACTION --request\n",
    "--signature. They must decode to the launch action, topic, task, caller, V and\n",
    "R and to the launch entry. The result is six strings in that order and matches\n",
    "the fence of the CLI JSON, with storeVersion V + 1 and revision R + 1. Queries\n",
    "are never served. A refused, stale, busy, unconfirmed or expired edit answers\n",
    "with a fixed RESOLVER or request error and no data. After a lost reply or an\n",
    "unconfirmed result, inspect with noko work handover-show before granting\n",
    "again. Legacy request, answer, takeover, lease, cancellation and export\n",
    "scopes are not available.\n",
])
READ_USAGE_PREFIX = "usage: noko work serve --store ROOT --topic TOPIC --once\n"
OWNER, WORKER, REVIEW, OTHER, SPARE = 10, 50, 90, 130, 170
ZERO32 = "00" * 32
ACTIONS = ["assign", "deliver", "reject", "retry", "supersede", "accept", "reopen"]
PHASE = {"assign": "active", "deliver": "pending", "reject": "returned", "retry": "active", "supersede": "active",
         "accept": "accepted", "reopen": "active"}
PAYLOAD = b"CANARY-work-control-payload-5e21 report v1"

REFUSALS_ONLY = sys.argv[1:2] == ["--refusals"]
if REFUSALS_ONLY:
    del sys.argv[1]
if len(sys.argv) < 3:
    sys.exit("usage: check.py [--refusals] SIGNER BINARY [BINARY ...]")
if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
SIGNER = Path(sys.argv[1]).resolve()
BINARIES = [Path(a).resolve() for a in sys.argv[2:]]
RUN = Path(tempfile.mkdtemp(prefix="graphql-work-control.", dir=run_dir(ROOT)))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
LEAKS = []  # (secret, produced bytes) pairs scanned at the end
SECRETS = []  # request and signature hex of every signed fixture


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def cli(binary, args, stdin=b"", timeout=60):
    p = subprocess.run([str(binary), *map(str, args)], input=stdin, capture_output=True, env=ENV, cwd=RUN, timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def signer(*args):
    p = subprocess.run([str(SIGNER), *map(str, args)], capture_output=True, timeout=60, env={"PATH": "/usr/bin:/bin"}, cwd=RUN)
    if p.returncode != 0:
        raise SystemExit(f"signer failed: {p.stderr[:200]!r}")
    return p.stdout.decode().split()


KEYS = {}


def key(seed):
    if seed not in KEYS:
        KEYS[seed] = signer("pub", seed)[0]
    return KEYS[seed]


def entry_of(req, sig):
    return hashlib.sha256(bytes.fromhex(req) + bytes.fromhex(sig)).hexdigest()


class Board:
    """A private synthetic board driven by the shipped work commands and offline signing."""

    def __init__(self, binary, name, topic="topic:wc"):
        self.binary, self.topic = binary, topic
        self.path = RUN / name
        self.path.mkdir(mode=0o700)
        os.chmod(self.path, 0o700)

    def run(self, args):
        return cli(self.binary, args)

    def version(self, topic=None):
        code, out, _ = self.run(["work", "list", "--store", self.path, "--topic", topic or self.topic, "--json"])
        j = json.loads(out) if out.strip().startswith("{") else {}
        return 0 if j.get("store_version") is None else int(j["store_version"])

    def plain(self, action, *pos, topic=None):
        grant = ["--profile", "local", "--target", "local", "--operation", f"noko.work.{action}", "--write",
                 "--expected", str(self.version(topic))]
        code, out, err = self.run(["work", action, "--store", self.path, "--topic", topic or self.topic, "--json", *grant, *pos])
        j = json.loads(out) if out.strip().startswith("{") else {}
        if not check(code == 0 and j.get("outcome") == "ok", f"fixture {action} {pos}: exit {code} {out[:200]!r} {err!r}"):
            raise SystemExit(1)
        return j

    def task(self, title, topic=None):
        j = self.plain("create", "task", title, topic=topic)
        task, rev = int(j["task"]), int(j["revision"])
        j = self.plain("status", str(task), "todo", str(rev), topic=topic)
        return task, int(j["revision"])

    def show(self, task, topic=None):
        code, out, err = self.run(["work", "handover-show", "--store", self.path, "--topic", topic or self.topic, "--json", str(task)])
        if not check(code == 0, f"handover-show {task}: exit {code} {out[:200]!r} {err!r}"):
            raise SystemExit(1)
        j = json.loads(out)
        h = dict(j["handover"])
        h["store_version"] = int(j["store_version"])
        return h

    def rows(self, topic=None):
        code, out, _ = self.run(["work", "list", "--store", self.path, "--topic", topic or self.topic, "--json"])
        return json.loads(out)["view"]["rows"]

    def sign(self, action, seed, task, *, worker=None, reviewer=None, payload=None, finding=None, state=None, topic=None, **over):
        h = state or self.show(task)
        f = {"topic": topic or self.topic, "task": task, "version": h["store_version"], "device": h["device"],
             "inode": h["inode"], "nonce": h.get("nonce") or h["nonce_offered"], "revision": h["revision"], "content": h["content"]}
        m = h["managed"]
        if m:
            f.update(generation=m["generation"], attempt=m["attempt"], prev=m["head"])
            if action in ("reject", "accept"):
                f["ref"] = m["delivery"] or ZERO32
            if action == "retry":
                f["ref_seq"] = m["finding_seq"] or 0
        f.update(over)
        f["actor"] = f.get("actor") or key(seed)
        if worker is not None:
            f["worker"] = key(worker)
        if reviewer is not None:
            f["reviewer"] = key(reviewer)
        if payload is not None:
            f["payload"] = payload.hex()
        if finding is not None:
            f["finding"] = finding
        argv = ["sign", "--signer", seed, "--action", action]
        for name, value in f.items():
            argv += ["--" + name.replace("_", "-"), value]
        req, sig = signer(*argv)
        SECRETS.extend([req, sig])
        return req, sig, int(f["version"]), int(f["revision"]), int(f["task"])


def token():
    return hashlib.sha256(os.urandom(32)).hexdigest()


def launch_args(board, action, task, caller, version, revision, entry, ttl=30, topic=None, store=None, operation=None):
    return ["work", "serve", "--store", str(store or board.path), "--topic", topic or board.topic, "--write-once",
            "--profile", "local", "--target", "local", "--operation", operation or f"noko.work.{action}", "--write",
            "--task", str(task), "--caller", caller, "--expected", str(version), "--if-revision", str(revision),
            "--entry", entry, "--ttl", str(ttl)]


class Host:
    """One `work serve` process with its announced URL."""

    def __init__(self, binary, args, tok):
        self.token = tok
        # Unbuffered, so that reading the URL line takes nothing from the drain.
        self.proc = subprocess.Popen([str(binary), *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=ENV, cwd=RUN, bufsize=0)
        owned.reap_at_exit(self.proc)
        self.line, self.port, failure, self.left = owned.announce(self.proc, tok.encode() + b"\n")
        if failure:
            LEAKS.append((tok, (self.left.out + self.left.err).decode("utf-8", "replace")))
            check(False, f"host start: {failure}")

    def raw(self, data, timeout=15, read=True):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=timeout)
        try:
            try:
                s.sendall(data)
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

    def post(self, body, tok=None, host=None, auth=True):
        body = body if isinstance(body, bytes) else body.encode()
        lines = [b"POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}".encode(),
                 b"Content-Type: application/json", f"Content-Length: {len(body)}".encode()]
        if auth:
            lines.append(f"Authorization: Bearer {tok or self.token}".encode())
        return self.raw(b"\r\n".join(lines) + b"\r\n\r\n" + body)

    def finish(self, timeout=30):
        """(exit code, rest of stdout, stderr). The code is None for a host that
        had to be killed."""
        ended = self.left or owned.settle(self.proc, timeout)
        rest = ended.out.decode("utf-8", "replace")
        err = ended.err.decode("utf-8", "replace")
        LEAKS.append((self.token, self.line + rest + err))
        check(not ended.errors, f"host cleanup: {ended.errors}")
        return None if ended.timed_out else ended.code, rest, err


def mutation_body(operation, version, revision, req, sig, document=DOCUMENT, variables=None):
    if variables is None:
        variables = {"operation": operation, "expected": str(version), "revision": str(revision), "request": req, "signature": sig}
    return json.dumps({"query": document, "variables": variables})


def serve(binary, board, args, send, label, ok_codes=(0, 1)):
    """Launch a host, let `send(host)` talk to it, reap it. Returns (reply bytes, exit code)."""
    host = Host(binary, args, token())
    if not check(host.port is not None, f"{label}: no announced URL: {host.line!r}"):
        host.finish(5)
        return None, None
    try:
        with owned.exchanging(host.proc):
            reply = send(host)
    except BaseException as error:
        LEAKS.append((host.token, host.line + (error.left.out + error.left.err).decode("utf-8", "replace")))
        raise
    code, out, err = host.finish()
    gone = False
    try:
        socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
    except OSError:
        gone = True
    check(code is not None and code in ok_codes, f"{label}: unexpected exit {code} {err!r}")
    check(gone, f"{label}: the listener is still open after exit")
    LEAKS.append((host.token, (reply or b"").decode("utf-8", "replace")))
    return reply, code


def refused(binary, board, label, action, task, caller, version, revision, entry, body_of, expect_unchanged=True, **launch):
    """One refused attempt. The reply has no data and the board bytes are unchanged."""
    before = tree(board.path)
    reply, code = serve(binary, board, launch_args(board, action, task, caller, version, revision, entry, **launch),
                        lambda h: h.post(body_of(h)), label)
    status, body = parse(reply)
    # A large refused upload can lose its reply to a reset. No other refusal may.
    if body:
        why = refusal.problem(body)
        check(why is None and "storeVersion" not in body, f"{label}: not a plain refusal ({why}): {body[:200]!r}")
    else:
        check(label.endswith(" oversized body"), f"{label}: a refused request got no reply")
    if expect_unchanged:
        check(tree(board.path) == before, f"{label}: the refusal changed the board")
    return status, body


def journey(binary, label):
    b = Board(binary, f"journey-{label}")
    t1, _ = b.task("deliver the report")
    other, _ = b.task("unrelated task")
    other_topic = "topic:elsewhere"
    ot, _ = b.task("elsewhere task", topic=other_topic)
    other_rows_before = b.rows(other_topic)
    untouched = [r for r in b.rows() if r["id"] == other]

    def step(action, seed, task, **kw):
        h = b.show(task)
        req, sig, version, revision, _ = b.sign(action, seed, task, state=h, **kw)
        entry = entry_of(req, sig)

        def send(host):
            return host.post(mutation_body(f"noko.work.{action}", version, revision, req, sig))

        reply, code = serve(binary, b, launch_args(b, action, task, key(seed), version, revision, entry), send, f"{label} {action}", ok_codes=(0,))
        after = b.show(task)
        m = after["managed"]
        if not check(m is not None, f"{label} {action}: the task is not managed after the write"):
            return None
        want = race_verdict.expected(version + 1, revision + 1, m["generation"], m["attempt"], PHASE[action], entry)
        why = race_verdict.confirmation(reply, want)
        if not check(why is None, f"{label} {action}: {why}: {(reply or b'')[:300]!r}"):
            return None
        wh = json.loads(parse(reply)[1])["data"]["workHandover"]
        check(after["store_version"] == version + 1, f"{label} {action}: board version {after['store_version']}")
        check(int(after["revision"]) == revision + 1, f"{label} {action}: task revision {after['revision']}")
        check(m["phase"] == PHASE[action], f"{label} {action}: board phase {m['phase']}")
        check(m["head"] == entry, f"{label} {action}: board head {m['head']} vs {entry}")
        check(code == 0, f"{label} {action}: exit {code}")
        return {"req": req, "sig": sig, "entry": entry, "version": version, "revision": revision, "wh": wh}

    # The assign enrolls the store. The owner is the signer, so the caller key is the owner's.
    a = step("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW)
    d1 = step("deliver", WORKER, t1, payload=PAYLOAD)
    r1 = step("reject", REVIEW, t1, finding="needs another pass")
    step("retry", WORKER, t1)
    step("deliver", WORKER, t1, payload=PAYLOAD + b" v2")
    step("accept", REVIEW, t1)
    step("reopen", OWNER, t1, worker=OTHER, reviewer=SPARE)
    # Supersede an active attempt of a second task.
    t2, _ = b.task("second task")
    step("assign", OWNER, t2, worker=WORKER, reviewer=REVIEW)
    step("supersede", OWNER, t2, worker=OTHER, reviewer=SPARE)
    check(b.rows(other_topic) == other_rows_before, f"{label}: the other topic changed")
    check([r for r in b.rows() if r["id"] == other] == untouched, f"{label}: the unrelated task changed")
    # Interleave a CLI write between two graphql edits. The next signature uses the new version.
    b.plain("comment", str(other), "a CLI note between two edits")
    step("deliver", OTHER, t1, payload=b"third attempt payload")
    # Retired proofs: the first committed bytes can never be granted again.
    if a:
        refused(binary, b, f"{label} replay of a committed assign", "assign", t1, key(OWNER), a["version"], a["revision"], a["entry"],
                lambda h: mutation_body("noko.work.assign", a["version"], a["revision"], a["req"], a["sig"]))
    if d1:
        refused(binary, b, f"{label} replay of a retired delivery", "deliver", t1, key(WORKER), d1["version"], d1["revision"], d1["entry"],
                lambda h: mutation_body("noko.work.deliver", d1["version"], d1["revision"], d1["req"], d1["sig"]))
    if r1:
        refused(binary, b, f"{label} replay of a retired rejection", "reject", t1, key(REVIEW), r1["version"], r1["revision"], r1["entry"],
                lambda h: mutation_body("noko.work.reject", r1["version"], r1["revision"], r1["req"], r1["sig"]))
    return b


def refusals(binary, label):
    b = Board(binary, f"refuse-{label}")
    t1, _ = b.task("refusal task")
    spare, _ = b.task("spare task")
    state = b.show(t1)
    req, sig, V, R, _ = b.sign("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, state=state)
    entry = entry_of(req, sig)
    owner = key(OWNER)
    op = "noko.work.assign"
    good_vars = {"operation": op, "expected": str(V), "revision": str(R), "request": req, "signature": sig}

    def attempt(name, body_of, **launch):
        args = dict(action="assign", task=t1, caller=owner, version=V, revision=R, entry=entry)
        args.update(launch)
        return refused(binary, b, f"{label} {name}", args.pop("action"), args.pop("task"), args.pop("caller"), args.pop("version"),
                       args.pop("revision"), args.pop("entry"), body_of, **args)

    def exact(h):
        return mutation_body(op, V, R, req, sig)

    # Missing consent: the read-only host never serves a mutation.
    before = tree(b.path)
    reply, code = serve(binary, b, ["work", "serve", "--store", str(b.path), "--topic", b.topic, "--once"], lambda h: h.post(mutation_body(op, V, R, req, sig)), f"{label} read host mutation")
    status, body = parse(reply)
    check('"storeVersion":"' not in body.replace(" ", ""), f"{label}: read host returned write data {body[:120]!r}")
    check(tree(b.path) == before, f"{label}: read host changed the board")
    # A query on the write host, including the schema placeholder.
    for q in ("{ workList { topic } }", "{ workUnavailable }", "query { workHandover }"):
        attempt(f"query {q}", lambda h, q=q: json.dumps({"query": q}))
    # Bad bearer and bad Host.
    before = tree(b.path)
    for name, send in (
        ("bad bearer", lambda h: h.post(exact(h), tok=token())),
        ("no bearer", lambda h: h.post(exact(h), auth=False)),
        ("bad host", lambda h: h.post(exact(h), host="evil.example:80")),
    ):
        reply, code = serve(binary, b, launch_args(b, "assign", t1, owner, V, R, entry), send, f"{label} {name}")
        status, body = parse(reply)
        check(status != 200 and "storeVersion" not in body and '"workHandover"' not in body, f"{label}: {name} answered {status} {body[:120]!r}")
        check(tree(b.path) == before, f"{label}: {name} changed the board")
    # Document variants.
    alias = DOCUMENT.replace("workHandover(", "x:workHandover(", 1)
    variants = {
        "alias": alias,
        "duplicate selection": DOCUMENT.replace("{storeVersion", "{storeVersion storeVersion", 1),
        "narrower selection": DOCUMENT.replace(" attempt phase entry", ""),
        "directive": DOCUMENT.replace("{storeVersion", "@include(if:true){storeVersion", 1),
        "fragment": "mutation Work($operation:String!,$expected:String!,$revision:String!,$request:String!,$signature:String!){...F} "
                    "fragment F on Mutation{workHandover(operation:$operation,expected:$expected,revision:$revision,request:$request,"
                    "signature:$signature){storeVersion revision generation attempt phase entry}}",
        "default value": DOCUMENT.replace("$expected:String!", '$expected:String!="5"', 1),
        "extra argument": DOCUMENT.replace("signature:$signature)", "signature:$signature,path:$operation)", 1),
        "trailing space": DOCUMENT + " ",
        "literal arguments": DOCUMENT.replace("operation:$operation", f'operation:"{op}"', 1),
    }
    for name, doc in variants.items():
        attempt(name, lambda h, doc=doc: mutation_body(op, V, R, req, sig, document=doc))
    # Duplicate keys, including an escaped spelling, and extra keys.
    base = json.dumps({"query": DOCUMENT, "variables": good_vars})
    attempt("duplicate query key", lambda h: base[:-1] + ', "query": ' + json.dumps(DOCUMENT) + "}")
    attempt("escaped duplicate query key", lambda h: base[:-1] + ', "qu\\u0065ry": ' + json.dumps(DOCUMENT) + "}")
    attempt("duplicate variables", lambda h: base[:-1] + ', "variables": ' + json.dumps(good_vars) + "}")
    dup_var = base.replace('"operation"', '"operation": "x", "operation"', 1)
    attempt("duplicate variable", lambda h: dup_var)
    esc_var = base.replace('"operation"', '"operation": "x", "\\u006fperation"', 1)
    attempt("escaped duplicate variable", lambda h: esc_var)
    attempt("operation name", lambda h: base[:-1] + ', "operationName": "Work"}')
    attempt("extensions", lambda h: base[:-1] + ', "extensions": {}}')
    attempt("extra variable", lambda h: mutation_body(op, V, R, req, sig, variables={**good_vars, "path": "/etc"}))
    attempt("numeric variable", lambda h: mutation_body(op, V, R, req, sig, variables={**good_vars, "expected": V}))
    attempt("missing variable", lambda h: mutation_body(op, V, R, req, sig, variables={k: v for k, v in good_vars.items() if k != "signature"}))
    attempt("not json", lambda h: "not json")
    attempt("oversized body", lambda h: mutation_body(op, V, R, req + "ab" * 20000, sig))
    attempt("odd request hex", lambda h: mutation_body(op, V, R, req[:-1], sig))
    attempt("short signature", lambda h: mutation_body(op, V, R, req, sig[:-2]))
    attempt("uppercase request hex", lambda h: mutation_body(op, V, R, req.upper(), sig))
    # Binding variables that differ from the launch.
    attempt("operation variable", lambda h: mutation_body("noko.work.deliver", V, R, req, sig))
    attempt("expected variable", lambda h: mutation_body(op, V + 1, R, req, sig))
    attempt("revision variable", lambda h: mutation_body(op, V, R + 1, req, sig))
    attempt("padded expected", lambda h: mutation_body(op, f"0{V}", R, req, sig))
    # Altered, alternate and spoofed proofs.
    flipped = ("0" if sig[0] != "0" else "1") + sig[1:]
    attempt("altered signature", lambda h: mutation_body(op, V, R, req, flipped))
    alt_req, alt_sig, _, _, _ = b.sign("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, state=state, generation=2)
    attempt("valid alternate proof", lambda h: mutation_body(op, V, R, alt_req, alt_sig))
    spoof_req, spoof_sig, _, _, _ = b.sign("assign", OTHER, t1, worker=WORKER, reviewer=REVIEW, state=state, actor=owner)
    attempt("actor spoof", lambda h: mutation_body(op, V, R, spoof_req, spoof_sig), entry=entry_of(spoof_req, spoof_sig))
    # Every launch scope mismatch against the exact request.
    attempt("launch caller", exact, caller=key(OTHER))
    attempt("launch task", exact, task=spare)
    attempt("launch version", exact, version=V + 1)
    attempt("launch revision", exact, revision=R + 1)
    attempt("launch entry", exact, entry="11" * 32)
    deliver_req, deliver_sig, _, _, _ = b.sign("deliver", WORKER, t1, state=state, payload=PAYLOAD)
    refused(binary, b, f"{label} request action differs from launch", "assign", t1, owner, V, R, entry_of(deliver_req, deliver_sig),
            lambda h: mutation_body(op, V, R, deliver_req, deliver_sig))
    other_topic_req, other_topic_sig, _, _, _ = b.sign("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, state=state, topic="topic:elsewhere")
    refused(binary, b, f"{label} request topic differs from launch", "assign", t1, owner, V, R, entry_of(other_topic_req, other_topic_sig),
            lambda h: mutation_body(op, V, R, other_topic_req, other_topic_sig))
    # A wrong-role request. The reviewer cannot deliver. A foreign nonce is another store.
    refusals_checked = []
    state_assigned = None
    # Stale board: another topic changes after the signing, so the version moves.
    ot, _ = b.task("elsewhere", topic="topic:elsewhere")
    stale_before = tree(b.path)
    reply, code = serve(binary, b, launch_args(b, "assign", t1, owner, V, R, entry), lambda h: h.post(exact(h)), f"{label} stale board")
    status, body = parse(reply)
    check('"data":null' in body.replace(" ", "") and "RESOLVER" in body and "storeVersion" not in body, f"{label}: stale board {body[:200]!r}")
    check(tree(b.path) == stale_before, f"{label}: a stale refusal changed the board")
    check(b.show(t1)["managed"] is None, f"{label}: a stale attempt committed")
    # The exact grant now needs the fresh version. The refusal never unlocks it for retry.
    state = b.show(t1)
    req, sig, V, R, _ = b.sign("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, state=state)
    entry = entry_of(req, sig)
    # Disconnect before the body: the attempt is spent and nothing changes.
    before = tree(b.path)
    reply, code = serve(binary, b, launch_args(b, "assign", t1, owner, V, R, entry),
                        lambda h: h.raw(b"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1\r\n", read=False), f"{label} disconnect")
    check(tree(b.path) == before and b.show(t1)["managed"] is None, f"{label}: a disconnect changed the board")
    # Copied store: the foreign directory identity refuses the same request.
    copy = RUN / f"copy-{label}"
    subprocess.run(["/bin/cp", "-Rp", str(b.path), str(copy)], check=True, env=ENV)
    copy_before = tree(copy)
    reply, code = serve(binary, b, launch_args(b, "assign", t1, owner, V, R, entry, store=copy), lambda h: h.post(mutation_body(op, V, R, req, sig)), f"{label} copied store")
    status, body = parse(reply)
    check("storeVersion" not in body and tree(copy) == copy_before, f"{label}: a copied store accepted the request")
    # The original still accepts the exact grant. A refusal elsewhere never spent this launch.
    reply, code = serve(binary, b, launch_args(b, "assign", t1, owner, V, R, entry), lambda h: h.post(mutation_body(op, V, R, req, sig)), f"{label} exact", ok_codes=(0,))
    status, body = parse(reply)
    check(status == 200 and '"workHandover"' in body and "errors" not in body, f"{label}: the exact request failed {body[:200]!r}")
    # Wrong role and damaged evidence on the enrolled task.
    state = b.show(t1)
    bad_role, bad_sig, V2, R2, _ = b.sign("deliver", REVIEW, t1, state=state, payload=PAYLOAD)
    refused(binary, b, f"{label} wrong role", "deliver", t1, key(REVIEW), V2, R2, entry_of(bad_role, bad_sig),
            lambda h: mutation_body("noko.work.deliver", V2, R2, bad_role, bad_sig))
    d_req, d_sig, V3, R3, _ = b.sign("deliver", WORKER, t1, state=state, payload=PAYLOAD)
    refused(binary, b, f"{label} delivery with the wrong operation", "deliver", t1, key(WORKER), V3, R3, entry_of(d_req, d_sig),
            lambda h: mutation_body("noko.work.assign", V3, R3, d_req, d_sig))
    # Deliver for real, then damage the evidence of the review.
    reply, code = serve(binary, b, launch_args(b, "deliver", t1, key(WORKER), V3, R3, entry_of(d_req, d_sig)),
                        lambda h: h.post(mutation_body("noko.work.deliver", V3, R3, d_req, d_sig)), f"{label} deliver", ok_codes=(0,))
    check('"workHandover"' in parse(reply)[1], f"{label}: delivery failed")
    state = b.show(t1)
    damaged, damaged_sig, V4, R4, _ = b.sign("reject", REVIEW, t1, state=state, finding="x", ref="33" * 32)
    refused(binary, b, f"{label} damaged evidence", "reject", t1, key(REVIEW), V4, R4, entry_of(damaged, damaged_sig),
            lambda h: mutation_body("noko.work.reject", V4, R4, damaged, damaged_sig))
    return b


def expiry(binary, label):
    b = Board(binary, f"expiry-{label}")
    t1, _ = b.task("expiry task")
    req, sig, V, R, _ = b.sign("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW)
    entry = entry_of(req, sig)
    before = tree(b.path)

    def late(host):
        time.sleep(2.5)
        return host.post(mutation_body("noko.work.assign", V, R, req, sig))

    reply, code = serve(binary, b, launch_args(b, "assign", t1, key(OWNER), V, R, entry, ttl=1), late, f"{label} expired grant")
    status, body = parse(reply)
    check("storeVersion" not in body and tree(b.path) == before, f"{label}: an expired grant wrote {body[:200]!r}")
    check(b.show(t1)["managed"] is None, f"{label}: an expired grant enrolled the task")


def conflicting_framing(replies, wants, winner_index, label):
    """The real pair is judged again with a transfer coding beside the length of
    one reply, the winner's and then the loser's, in both writer orders."""
    for who, changed in (("winner", winner_index), ("loser", 1 - winner_index)):
        head, end, body = replies[changed].partition(b"\r\n\r\n")
        pair = list(replies)
        pair[changed] = head + b"\r\ntRaNsFeR-EnCoDiNg: Chunked" + end + body
        for order in ((0, 1), (1, 0)):
            original = race_verdict.judge([replies[i] for i in order], [wants[i] for i in order])
            check(original == (order.index(winner_index), None), f"{label}: the real pair in order {order}: {original}")
            index, why = race_verdict.judge([pair[i] for i in order], [wants[i] for i in order])
            check(index is None and why is not None,
                  f"{label}: conflicting framing of the {who} passed in order {order}")


def race(binary, label):
    b = Board(binary, f"race-{label}")
    t1, _ = b.task("race task")
    state = b.show(t1)
    owner = key(OWNER)
    first = b.sign("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, state=state)
    second = b.sign("assign", OWNER, t1, worker=OTHER, reviewer=SPARE, state=state)
    V, R = first[2], first[3]
    hosts = []
    codes = []
    replies = []
    try:
        for req, sig, *_ in (first, second):
            hosts.append((Host(binary, launch_args(b, "assign", t1, owner, V, R, entry_of(req, sig)), token()), req, sig))
        check(all(h.port is not None for h, _, _ in hosts), f"{label}: race hosts did not start")

        def post(i):
            h, req, sig = hosts[i]
            return h.post(mutation_body("noko.work.assign", V, R, req, sig))

        replies = owned.race_threads([lambda i=i: post(i) for i in range(2)],
                                     unblock=[h.proc.kill for h, _, _ in hosts])
    finally:
        for (h, _, _), (value, error, left) in zip(hosts, owned.finish_hosts([h for h, _, _ in hosts])):
            codes.append(value)
            if left is not None:
                LEAKS.append((h.token, h.line + (left.out + left.err).decode("utf-8", "replace")))
            check(error is None, f"{label}: race cleanup {error}")
    for (h, _, _), reply in zip(hosts, replies):
        LEAKS.append((h.token, (reply or b"").decode("utf-8", "replace")))
    # A fresh board: the winner starts generation 1 with attempt 1.
    wants = [race_verdict.expected(V + 1, R + 1, 1, 1, PHASE["assign"], entry_of(req, sig)) for req, sig, *_ in (first, second)]
    winner_index, why = race_verdict.judge(replies, wants)
    check(why is None, f"{label}: {why}")
    exits = [None if value is None else value[0] for value in codes]
    check(all(code in (0, 1) for code in exits), f"{label}: race exits {exits}")
    if winner_index is None:
        return
    conflicting_framing(replies, wants, winner_index, label)
    m = b.show(t1)["managed"]
    winner = (first, second)[winner_index]
    check(m is not None and m["head"] == entry_of(winner[0], winner[1]) and int(m["generation"]) == 1, f"{label}: board does not hold the winner")
    check(b.show(t1)["store_version"] == V + 1, f"{label}: the loser committed")


def usage_and_help(binary, label):
    code, out, err = cli(binary, ["work", "serve", "--write-once", "--help"])
    check(code == 0 and out == HELP_ORACLE and err == "", f"{label}: write help differs from the oracle (exit {code})")
    code, out, err = cli(binary, ["work", "serve", "--help"])
    check(code == 0 and out.startswith(READ_USAGE_PREFIX) and "--write-once" not in out, f"{label}: the read help changed")
    board = RUN / f"usage-{label}"
    board.mkdir(mode=0o700)
    good_tail = ["--store", str(board), "--topic", "topic:wc", "--write-once", "--profile", "local", "--target", "local",
                 "--operation", "noko.work.accept", "--write", "--task", "2", "--caller", "ab" * 32, "--expected", "5",
                 "--if-revision", "3", "--entry", "cd" * 32, "--ttl", "10"]
    # stdin closed would make a launched host exit 1 with "secret". Exit 2 proves parsing came first.
    bad = {
        "missing ttl": good_tail[:-2],
        "extra token": good_tail + ["--once"],
        "mixed once": ["--store", str(board), "--topic", "topic:wc", "--once", "--write-once"],
        "unknown action": [*good_tail[:9], "--operation", "noko.work.takeover", *good_tail[11:]],
        "read action": [*good_tail[:9], "--operation", "noko.work.list", *good_tail[11:]],
        "request scope": [*good_tail[:9], "--operation", "noko.work.request", *good_tail[11:]],
        "reordered": [*good_tail[4:], *good_tail[:4]],
        "repeat": [*good_tail[:4], "--write-once", *good_tail[4:]],
        "zero ttl": [*good_tail[:-1], "0"],
        "long ttl": [*good_tail[:-1], "61"],
        "padded ttl": [*good_tail[:-1], "030"],
        "zero version": [*good_tail[:17], "0", *good_tail[18:]],
        "relative store": ["--store", "relative", *good_tail[2:]],
        "write help extra": ["--write-once", "--help", "x"],
    }
    for name, tail in bad.items():
        code, out, err = cli(binary, ["work", "serve", *tail])
        check(code == 2 and out == "" and err.startswith("usage: noko work serve"), f"{label}: {name}: exit {code} {out!r} {err[:80]!r}")
    check(not any(board.iterdir()), f"{label}: a usage failure touched the directory")


def main():
    store_snapshot.controls(RUN)
    if not REFUSALS_ONLY:
        turn_forge, turn_catalog = RUN / "turn-forge", RUN / "turn-catalog"
        for package, binary in ((ROOT / "tests/topicdelegation/forge", turn_forge),
                                (ROOT / "tests/definition_edits/consumer", turn_catalog)):
            args = ["odin", "build", package, "-vet", check_modes.tool(), f"-out:{binary}"]
            with (RUN / (binary.name + "-build.log")).open("w") as log:
                print(args, file=log, flush=True)
                result = subprocess.run(args, stdout=log, stderr=subprocess.STDOUT, timeout=1800)
                print("exit", result.returncode, file=log, flush=True)
                result.check_returncode()
    for binary in BINARIES:
        label = binary.parent.name
        print(f"== {label}: {binary}", flush=True)
        if REFUSALS_ONLY:
            refusals(binary, label)
            continue
        usage_and_help(binary, label)
        journey(binary, label)
        refusals(binary, label)
        expiry(binary, label)
        race(binary, label)
        concurrent_decisions(RUN, binary, turn_forge, turn_catalog)
    # No host output carried a bearer, a request, a signature or a store path.
    for secret, produced in LEAKS:
        check(secret not in produced, "a bearer token leaked into host output")
        for s in SECRETS:
            check(s not in produced, "a signed request or signature leaked into host output")
        check("CANARY" not in produced and str(RUN) not in produced, "a payload or path leaked into host output")
    print(f"checked {CHECKED[0]} assertions", flush=True)
    if FAILURES:
        print("\nFAILED:", *FAILURES, sep="\n  ")
        sys.exit(1)
    print("graphql work control acceptance ok")


main()
