#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --runtime N --store ROOT --once`.

    .raven/raven builds run -- python -B tests/graphql_runtime/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko` (the gate passes a checked and an
optimized build). Everything runs against the real executables over real
private stores in RAVEN_RUN_DIR and real ephemeral loopback sockets, with
synthetic clients and no external service, account, provider or desktop:

* discovery: the root index lists the unique ID and exact syntax; the mode help
  is byte-equal to an oracle written here independently of the source; invalid
  operands exit 2 without reading stdin;
* parity: for two runs in two stores with independent tokens, the GraphQL
  values equal `noko session status N --store ROOT --output json`, and the
  store tree (names, modes, bytes) is identical before and after;
* unavailable state (missing run, truncated or corrupted receipt, symlink,
  unsafe permissions) fails both interfaces, GraphQL as RESOLVER with null data;
* hostile requests (wrong, missing or duplicate bearer, wrong or duplicate
  Host, malformed framing, oversized body, bad JSON, mutation, aliases, path or
  ID arguments, a second root, introspection) never return data, never alter
  the store and never leak the token or the workflow prompt sentinel;
* a disconnect and a stalled client end the one-shot host, which closes its
  listener and is reaped.

The resolver-boundary read counts (zero on rejection, at most one otherwise)
are asserted by the Odin tests in odin/cmd/noko. Logs and scratch stay under
.raven; stdlib only.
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
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

PROMPT_SENTINEL = "CANARY-PROMPT-SENTINEL-5d2e"
ID = "noko.workflow.serve.runtime"
SYNTAX = "noko workflow serve --runtime N --store ROOT --once"
# Independent byte oracle of `noko workflow serve --runtime --help`.
HELP_ORACLE = "".join([
    "usage: noko workflow serve --runtime N --store ROOT --once\n",
    "Serve one confirmed session receipt on 127.0.0.1 over GraphQL. N is the run id\n",
    "(a positive decimal) and ROOT an absolute private store. Nothing launches,\n",
    "resumes, repairs or writes a run. stdin carries exactly 64 lowercase hex\n",
    "characters and one LF, then EOF; the request sends it as\n",
    '"Authorization: Bearer <secret>". On success stdout receives one line,\n',
    "http://127.0.0.1:PORT/graphql. Exactly one request is served, the server\n",
    "stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.\n",
    "Query: { sessionStatus { sessionId revision terminal { cause } } }\n",
    "One root field and a document of at most 8 KiB. sessionId and revision are\n",
    "decimal strings; terminal is null for a confirmed nonterminal receipt,\n",
    "otherwise its cause. A missing, denied, corrupt or stale receipt answers with\n",
    "the RESOLVER error and null data, with no read detail.\n",
])
USAGE = "usage: noko workflow serve --runtime N --store ROOT --once\n"
QUERY = "{ sessionStatus { sessionId revision terminal { cause } } }"
VALUE = re.compile(r'"(sessionId|revision)"\s*:\s*"')  # a returned value, not an echoed field name
WORKFLOW = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": PROMPT_SENTINEL}, {"id": "copy", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "copy"}, {"id": "end", "nodeId": "copy"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                       "fanoutDecl": {"items": ["left", "right"], "concurrency": 2}}}],
}

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(tempfile.mkdtemp(prefix="graphql-runtime.", dir=run_dir(ROOT)))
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


def new_store(binary, name, run_id):
    # One scratch directory serves every binary under test; keep each suite's stores apart.
    suite_dir = RUN / f"suite-{Path(binary).parent.name}-{abs(hash(str(binary))) % 10**8}"
    suite_dir.mkdir(mode=0o700, exist_ok=True)
    store = suite_dir / name
    store.mkdir(mode=0o700)
    wf = suite_dir / f"{name}.json"
    wf.write_text(json.dumps(WORKFLOW))
    code, out, err = cli(binary, ["workflow", "run", "--store", store, "--run-id", run_id, wf])
    check(code == 0 and err == "", f"{name}: durable run exit {code} {err!r}")
    return store


def session_json(binary, store, run_id):
    code, out, err = cli(binary, ["session", "status", run_id, "--store", store, "--output", "json"])
    return code, (json.loads(out)["session"] if code == 0 else None), err


class Host:
    """One `--runtime` process with its announced URL."""

    def __init__(self, binary, store, run_id, token, tail=None):
        args = tail if tail is not None else ["workflow", "serve", "--runtime", str(run_id), "--store", str(store), "--once"]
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

    def post(self, body, token=None, host=None, extra=(), length=None, auth=True):
        body = body if isinstance(body, bytes) else body.encode()
        lines = [b"POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}".encode(),
                 b"Content-Type: application/json", f"Content-Length: {len(body) if length is None else length}".encode()]
        if auth:
            lines.append(f"Authorization: Bearer {token or self.token}".encode())
        lines += [x.encode() for x in extra]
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


def serve_once(binary, store, run_id, send):
    """Start a host, let `send(host)` talk to it, reap it, return (reply, exit, stdout, stderr)."""
    host = Host(binary, store, run_id, token())
    if not check(host.port is not None, f"no announced URL for {store.name}: {host.line!r}"):
        host.finish(5)
        return None, None, "", ""
    reply = send(host)
    code, out, err = host.finish()
    gone = False
    try:
        socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
    except OSError:
        gone = True
    check(code is not None, f"{store.name}: the one-shot host never exited")
    check(gone, f"{store.name}: the listener is still open after exit")
    LEAKS.append((host.token, (reply or b"").decode("utf-8", "replace")))
    return reply, code, out, err


def suite(binary):
    label = Path(binary).parent.name + "/" + Path(binary).name
    print(f"== {label}", flush=True)

    # Discovery: the unique ID and exact syntax, mode help bytes, usage failures.
    code, root, err = cli(binary, ["--help"])
    check(code == 0 and root.count(f"\n  {ID}  ") == 1 and f"syntax:  {SYNTAX}\n" in root, "root index lacks the runtime entry")
    check("noko workflow serve --runtime --help," in root and "\n  RUNTIME  N is the run id" in root, "root index lacks the header or footer text")
    code, out, err = cli(binary, ["workflow", "serve", "--runtime", "--help"], stdin=None)
    check((code, out, err) == (0, HELP_ORACLE, ""), "mode help differs from the independent oracle")
    for bad in (["--runtime"], ["--runtime", "7"], ["--runtime", "07", "--store", "/x", "--once"],
                ["--runtime", "7", "--store", "x", "--once"], ["--runtime", "7", "--store", "/x"],
                ["--runtime", "7", "--store", "/x", "--once", "--once"], ["--runtime", "7", "--store", "/x", "--once", "--read"],
                ["--runtime", "7", "--store", "/x", "--catalog", "--once"], ["--runtime", "--help", "7"]):
        # stdin stays open and empty: only an exit before any read returns in time.
        p = subprocess.Popen([str(binary), "workflow", "serve", *bad], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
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
        check(code == 2 and stdout == b"", f"invalid form {bad}: exit {code} {stdout!r}")
        if "--catalog" not in bad:
            check(stderr.decode() == USAGE, f"invalid form {bad}: stderr {stderr!r}")

    # Parity over two independent runs, stores and tokens.
    first = new_store(binary, "store-a", 7)
    second = new_store(binary, "store-b", 9)
    for store, run_id in ((first, 7), (second, 9)):
        code, expected, err = session_json(binary, store, run_id)
        check(code == 0, f"session status {run_id}: {err!r}")
        before = tree(store)
        reply, exit_code, out, err = serve_once(binary, store, run_id, lambda h: h.post(graphql_body(QUERY)))
        status, body = parse(reply)
        check(status == 200 and exit_code == 0, f"run {run_id}: HTTP {status}, exit {exit_code}, {err!r}")
        data = json.loads(body) if status == 200 else {}
        check("errors" not in data and data.get("data", {}).get("sessionStatus") == {
            "sessionId": expected["sessionId"], "revision": expected["revision"],
            "terminal": {"cause": expected["terminal"]["cause"]}}, f"run {run_id}: GraphQL differs from the CLI: {body}")
        check(tree(store) == before, f"run {run_id}: the store changed")
        check(session_json(binary, store, run_id)[1] == expected, f"run {run_id}: the CLI receipt changed")
    # A bearer minted for one host never opens another.
    host_a = Host(binary, first, 7, token())
    host_b_token = token()
    reply = host_a.post(graphql_body(QUERY), token=host_b_token)
    check(parse(reply)[0] == 401 and not VALUE.search(parse(reply)[1]), "foreign credential accepted")
    host_a.finish()

    # Unavailable state fails both interfaces, never as a confirmed receipt.
    def broken(name, damage):
        # A private copy of the run 7 store with one thing wrong in it.
        target = first.parent / name  # beside the store: one directory per binary under test
        shutil.copytree(first, target, symlinks=True)
        damage(target, target / ("h-%016x" % 7))
        return target

    def truncate(root, host):
        data = (host / "receipt").read_bytes()
        (host / "receipt").write_bytes(data[:-1])

    def flip(root, host):
        data = bytearray((host / "receipt").read_bytes())
        data[len(data) // 2] ^= 1
        (host / "receipt").write_bytes(bytes(data))

    def mismatch(root, host):  # a journal belonging to the other run
        shutil.copy(second / ("h-%016x" % 9) / "receipt", host / "receipt")

    def symlink(root, host):
        target = host / "receipt.real"
        (host / "receipt").rename(target)
        os.symlink(target, host / "receipt")

    def unsafe(root, host):
        os.chmod(root, 0o755)

    for name, damage, run_id in (("truncated", truncate, 7), ("flipped", flip, 7), ("mismatch", mismatch, 7),
                                 ("symlink", symlink, 7), ("unsafe", unsafe, 7), ("missing", lambda r, h: None, 99)):
        store = broken("broken-" + name, damage)
        code, out, err = cli(binary, ["session", "status", run_id, "--store", store, "--output", "json"])
        check(code == 1 and out == "" and "unavailable" in err, f"{name}: the CLI exit {code} {err!r}")
        before = tree(store)
        reply, exit_code, _, _ = serve_once(binary, store, run_id, lambda h: h.post(graphql_body(QUERY)))
        status, body = parse(reply)
        parsed = json.loads(body) if status == 200 else {}
        check(status == 200 and parsed.get("data") is None and parsed.get("errors", [{}])[0].get("extensions", {}).get("code") == "RESOLVER",
              f"{name}: GraphQL did not fail as RESOLVER with null data: {status} {body}")
        check(not VALUE.search(body) and str(store) not in body and str(RUN) not in body, f"{name}: the failure leaked detail")
        check(tree(store) == before, f"{name}: a refused read changed the store")

    # Hostile requests: never data, never a store change, never a leak.
    good = json.dumps({"query": QUERY})
    cases = {
        "wrong bearer": lambda h: h.post(good, token="0" * 64),
        "short bearer": lambda h: h.post(good, token="abc"),
        "missing bearer": lambda h: h.post(good, auth=False),
        "duplicate bearer": lambda h: h.post(good, extra=[f"Authorization: Bearer {h.token}"]),
        "wrong host": lambda h: h.post(good, host="localhost:%d" % h.port),
        "duplicate host": lambda h: h.post(good, extra=["Host: 127.0.0.1:%d" % h.port]),
        "malformed framing": lambda h: h.request(b"\x00\x01garbage\r\n\r\n"),
        "bad method": lambda h: h.request(b"GET /graphql HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n" % h.port),
        "oversized body": lambda h: h.post(b"x" * 40000),
        "lying length": lambda h: h.post(good, length=len(good) + 50),
        "bad json": lambda h: h.post("{not json"),
        "non-string query": lambda h: h.post('{"query":42}'),
        "mutation": lambda h: h.post(graphql_body("mutation { sessionStatus { sessionId } }")),
        "alias amplification": lambda h: h.post(graphql_body("{ " + " ".join(f"a{i}: sessionStatus {{ sessionId }}" for i in range(40)) + " }")),
        "two aliases": lambda h: h.post(graphql_body("{ a: sessionStatus { sessionId } b: sessionStatus { revision } }")),
        "id argument": lambda h: h.post(graphql_body("{ sessionStatus(id: 9) { sessionId } }")),
        "path argument": lambda h: h.post(graphql_body('{ sessionStatus(path: "/etc/passwd") { sessionId } }')),
        "store argument": lambda h: h.post(graphql_body('{ sessionStatus(store: "/tmp") { sessionId } }')),
        "variable argument": lambda h: h.post(json.dumps({"query": "query($i: Int){ sessionStatus(id: $i) { sessionId } }", "variables": {"i": 9}})),
        "extra field": lambda h: h.post(graphql_body("{ sessionStatus { sessionId steps } }")),
        "second root": lambda h: h.post(graphql_body("{ sessionStatus { sessionId } workflows { id } }")),
        "introspection": lambda h: h.post(graphql_body("{ __schema { types { name } } }")),
        "oversized document": lambda h: h.post(graphql_body(QUERY + " " * 8300)),
    }
    for name, send in cases.items():
        before = tree(first)
        reply, exit_code, out, err = serve_once(binary, first, 7, send)
        status, body = parse(reply)
        check(not VALUE.search(body), f"{name}: data in a rejected response: {body[:200]}")
        check(status != 200 or "errors" in body, f"{name}: HTTP 200 without errors")
        check(exit_code in (0, 1), f"{name}: exit {exit_code}")
        check(tree(first) == before, f"{name}: the store changed")

    # A disconnect and a stalled client end the one-shot host and are reaped.
    reply, exit_code, _, _ = serve_once(binary, first, 7, lambda h: h.request(b"", read=False))
    check(exit_code in (0, 1), f"disconnect: exit {exit_code}")
    started = time.monotonic()
    reply, exit_code, _, _ = serve_once(binary, first, 7, lambda h: h.request(b"POST /graphql HTTP/1.1\r\nHost: 127", timeout=10))
    # The client gives up after 10 s (closing its socket); the host must then be reaped well before the 60 s deadline.
    check(exit_code in (0, 1) and time.monotonic() - started < 45, f"stalled client: exit {exit_code}")


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    try:
        for binary in binaries:
            suite(Path(binary).resolve())
        # No stream a host or a client saw may contain a token or the prompt sentinel.
        for secret, text in LEAKS:
            check(secret not in text and PROMPT_SENTINEL not in text, "a secret or prompt sentinel reached a response or log")
    finally:
        print(f"checked={CHECKED[0]} failures={len(FAILURES)} scratch={RUN}", flush=True)
    if FAILURES:
        print("FAILED:", *FAILURES, sep="\n  ")
        return 1
    print("graphql runtime acceptance ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
