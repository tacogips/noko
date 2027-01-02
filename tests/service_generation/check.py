#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --generation G --runtime N --store ROOT`.

    .raven/raven builds run -- python -B tests/service_generation/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko` (the gate passes a checked and an
optimized build). Everything runs against the real executables over real
private stores in RAVEN_RUN_DIR, real private pipes and real ephemeral
loopback sockets, with synthetic clients and no external service, account,
provider or desktop. Waits are bounded polls on pipe events and socket
readiness. No assertion depends on a sleep.

* discovery: the root index lists the ID and exact syntax, the mode help is
  byte-equal to an oracle written here, existing modes keep their help, invalid
  argv exits 2 before stdin is read;
* cold failure: a bad bearer line, an early end of input, a file instead of a
  pipe and an unreadable launch never announce READY;
* the authorized reader returns exactly what `noko session status` prints;
  wrong generation, a missing, duplicate or wrong credential and a wrong Host
  return no data and are never queued;
* control: exact ACK lines and counts, a stale generation is silent and leaves
  the current one usable, malformed control ends the host with failure;
* barriers: headers are sent and the body withheld. After QUEUED the parent
  closes, retires, or ends control. The completed request gets no data, no
  later ACK appears even with trailing controls, and after a reopen a fresh
  reader is served;
* limits: a partial request does not block control, a disconnect is harmless,
  16 calls end the host cleanly, a trickling peer ends it with failure, a
  terminate signal ends it, and every ended host releases its port;
* restart: a higher generation with a fresh bearer. The old generation and the
  old credential are refused independently before the new reader works;
* unavailable receipts answer RESOLVER with null data, stores are unchanged in
  names, modes and bytes, and no stream carries a private canary.

The decision procedures themselves are covered by odin/servingadmission and the
native host tests. Logs and scratch stay under .raven; stdlib only.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

PROMPT_SENTINEL = "CANARY-PROMPT-SENTINEL-7c41"
ID = "noko.workflow.serve.generation"
SYNTAX = "noko workflow serve --generation G --runtime N --store ROOT"
USAGE = "usage: noko workflow serve --generation G --runtime N --store ROOT\n"
# Independent byte oracle of `noko workflow serve --generation --help`.
HELP_ORACLE = "".join([
    "usage: noko workflow serve --generation G --runtime N --store ROOT\n",
    "Serve the confirmed session receipt of run N on 127.0.0.1 over GraphQL for one\n",
    "trusted parent. G is a positive decimal generation that the parent never reuses\n",
    "and ROOT an absolute private store. stdin and stdout must be private pipes.\n",
    "stdin carries 64 lowercase hex characters and one LF, then stays open for\n",
    "control lines. stdout receives READY G PORT once, QUEUED G K for each request\n",
    "and ACK G R STATE RUNNING QUEUED for each acknowledged control. Controls are\n",
    "CLOSE G R [S], CONFIRM G R, OPEN G R and RETIRE G. A request sends\n",
    '"Authorization: Bearer <secret>" and "X-Noko-Generation: G". RETIRE or the end of\n',
    "stdin revokes the generation for good. At most 16 requests and 64 controls are\n",
    "served within 60 seconds. Nothing launches, resumes, repairs or writes a run.\n",
    "Query: { sessionStatus { sessionId revision terminal { cause } } }\n",
])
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
RUN = Path(tempfile.mkdtemp(prefix="service-generation.", dir=run_dir(ROOT)))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
LEAKS = []  # (secret, text) of every stream a host produced, scanned at the end
STORES = []


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def cli(binary, args, timeout=60):
    p = subprocess.run([str(binary), *map(str, args)], stdin=subprocess.DEVNULL, capture_output=True, env=ENV, cwd=RUN,
                       timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def observed(path):
    """Type, mode and content of one entry. A link is its target and is never followed."""
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode):
        return ("link", os.readlink(path))
    if stat.S_ISDIR(st.st_mode):
        return ("dir", stat.S_IMODE(st.st_mode))
    if stat.S_ISREG(st.st_mode):
        return ("file", stat.S_IMODE(st.st_mode), hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return ("other", stat.S_IFMT(st.st_mode), stat.S_IMODE(st.st_mode))


def tree(root):
    """Root and everything under it, by relative name. A walk that cannot finish raises."""
    def refuse(error):
        raise error

    seen = {".": observed(root)}
    if seen["."][0] != "dir":
        return seen
    for base, dirs, files in os.walk(root, onerror=refuse):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            seen[os.path.relpath(path, root)] = observed(path)
    return seen


def tree_controls():
    """The observation above must see every change the store checks depend on."""
    base = Path(tempfile.mkdtemp(prefix="tree-controls.", dir=RUN))
    empty, full = base / "empty", base / "full"
    for root in (empty, full):
        root.mkdir(mode=0o700)
    (full / "inner").mkdir(mode=0o700)
    child = full / "inner" / "file"
    child.write_text("content")
    child.chmod(0o600)
    link = full / "link"
    link.symlink_to("first")
    check(tree(empty) != tree(full), "tree: empty and populated look alike")
    before = tree(full)
    check(tree(full) == before, "tree: an unchanged tree differs")
    for root in (empty, full):
        plain = tree(root)
        root.chmod(0o750)
        check(tree(root) != plain, f"tree: a root mode change on {root.name} was missed")
        root.chmod(0o700)
    child.chmod(0o640)
    check(tree(full) != before, "tree: a child mode change was missed")
    child.chmod(0o600)
    link.unlink()
    link.symlink_to("second")
    check(tree(full) != before, "tree: a link target change was missed")

    scandir = os.scandir

    def refuse(path="."):
        if os.fspath(path) == str(full / "inner"):
            raise PermissionError(13, "forced listing failure")
        return scandir(path)

    os.scandir = refuse
    try:
        for attempt in (1, 2):
            try:
                tree(full)
                check(False, f"tree: a failed walk was observed, attempt {attempt}")
            except PermissionError:
                check(True, "tree: failed walk refused")
    finally:
        os.scandir = scandir


SCRATCH = {}


def scratch(binary):
    key = str(binary)
    if key not in SCRATCH:
        SCRATCH[key] = Path(tempfile.mkdtemp(prefix=f"suite-{Path(binary).parent.name}.", dir=RUN))
    return SCRATCH[key]


def new_store(binary, name, run_id):
    suite_dir = scratch(binary)
    store = suite_dir / name
    store.mkdir(mode=0o700)
    wf = suite_dir / f"{name}.json"
    wf.write_text(json.dumps(WORKFLOW))
    code, _, err = cli(binary, ["workflow", "run", "--store", store, "--run-id", run_id, wf])
    check(code == 0 and err == "", f"{name}: durable run exit {code} {err!r}")
    STORES.append(str(store))
    return store


def session_json(binary, store, run_id):
    code, out, err = cli(binary, ["session", "status", run_id, "--store", store, "--output", "json"])
    return code, (json.loads(out)["session"] if code == 0 else None), err


def token():
    return hashlib.sha256(os.urandom(32)).hexdigest()


def want_of(session):
    return {"sessionId": session["sessionId"], "revision": session["revision"],
            "terminal": {"cause": session["terminal"]["cause"]} if session.get("terminal") else None}


def parse(response):
    head, _, body = (response or b"").partition(b"\r\n\r\n")
    m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    return (int(m.group(1)) if m else None), body.decode("utf-8", "replace")


def free_after(port):
    """True when nothing listens on the port any more."""
    try:
        socket.create_connection(("127.0.0.1", port), timeout=2).close()
    except OSError:
        return True
    return False


class Host:
    """One `--generation` process with its private pipes and announced port."""

    def __init__(self, binary, store, run_id, generation, secret=None, tail=None, start=True):
        self.generation = generation
        self.secret = secret or token()
        self.tail = tail if tail is not None else ["workflow", "serve", "--generation", str(generation),
                                                   "--runtime", str(run_id), "--store", str(store)]
        self.buf = b""
        self.lines = []
        self.port = None
        self.ready = None
        self.proc = subprocess.Popen([str(binary), *self.tail], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        self.fd = self.proc.stdout.fileno()
        self.stdin_open = True
        if start:
            self.send_raw(self.secret + "\n")
            self.ready = self.line(20)
            m = re.fullmatch(rf"READY {generation} ([0-9]{{1,5}})", self.ready or "")
            if m:
                self.port = int(m.group(1))

    def send_raw(self, text):
        try:
            os.write(self.proc.stdin.fileno(), text.encode())
        except OSError:
            pass

    def send(self, text):
        self.send_raw(text + "\n")

    def end_control(self):
        if self.stdin_open:
            self.proc.stdin.close()
            self.stdin_open = False

    def line(self, timeout=15):
        """The next complete stdout line, or None at EOF or after the bound."""
        deadline = time.monotonic() + timeout
        while b"\n" not in self.buf:
            left = deadline - time.monotonic()
            if left <= 0:
                return None
            ready = select.select([self.fd], [], [], left)[0]
            if not ready:
                return None
            chunk = os.read(self.fd, 4096)
            if not chunk:
                return None
            self.buf += chunk
        text, _, self.buf = self.buf.partition(b"\n")
        self.lines.append(text.decode("utf-8", "replace"))
        return self.lines[-1]

    def silent(self, timeout=0.5):
        """No further stdout line within the bound (an upper bound for the absence of an event)."""
        if b"\n" in self.buf:
            return False
        ready = select.select([self.fd], [], [], timeout)[0]
        if not ready:
            return True
        chunk = os.read(self.fd, 4096)
        self.buf += chunk
        return not chunk  # end of output counts as silent

    def connect(self, timeout=15):
        return socket.create_connection(("127.0.0.1", self.port), timeout=timeout)

    def head(self, body, secret="", generation="", host=None, extra=(), auth=True, gen=True, length=None):
        lines = [b"POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}".encode(),
                 b"Content-Type: application/json", f"Content-Length: {len(body) if length is None else length}".encode()]
        if auth:
            lines.append(f"Authorization: Bearer {secret or self.secret}".encode())
        if gen:
            lines.append(f"X-Noko-Generation: {generation or self.generation}".encode())
        lines += [x.encode() for x in extra]
        return b"\r\n".join(lines) + b"\r\n\r\n"

    @staticmethod
    def read_all(sock):
        chunks = []
        while True:
            try:
                chunk = sock.recv(65536)
            except (socket.timeout, ConnectionResetError, OSError):
                break
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks)

    def post(self, document=QUERY, **kw):
        body = json.dumps({"query": document}).encode()
        s = self.connect()
        try:
            try:
                s.sendall(self.head(body, **kw) + body)
            except OSError:
                pass
            reply = self.read_all(s)
        finally:
            s.close()
        LEAKS.append((self.secret, reply.decode("utf-8", "replace")))
        return reply

    def finish(self, timeout=30):
        try:
            code = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            code = None
        while True:
            more = self.line(1)
            if more is None:
                break
        tail = self.buf.decode("utf-8", "replace")
        self.buf = b""
        err = self.proc.stderr.read().decode("utf-8", "replace")
        self.proc.stdout.close()
        self.proc.stderr.close()
        if self.stdin_open:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
            self.stdin_open = False
        out = "".join(line + "\n" for line in self.lines) + tail
        LEAKS.append((self.secret, out + err))
        return code, out, err


def data_of(reply):
    status, body = parse(reply)
    try:
        return status, body, json.loads(body) if status == 200 else {}
    except ValueError:
        return status, body, {}


def gives_no_data(reply, label):
    """No returned value: a refusal status, or a 200 whose data is null."""
    status, body = parse(reply)
    refused = status is not None and status != 200
    squeezed = body.replace(" ", "")
    nulled = status == 200 and '"data":null' in squeezed
    # The GraphQL transport reports an authentication refusal as 200 with errors and no data key.
    errored = status == 200 and '"errors":[' in squeezed and '"data":' not in squeezed
    return check(not VALUE.search(body) and (refused or nulled or errored), f"{label}: returned data: {status} {body[:200]}")


def started(binary, store, run_id, generation, label):
    host = Host(binary, store, run_id, generation)
    if not check(host.port is not None, f"{label}: no READY line: {host.ready!r}"):
        host.finish(5)
        return None
    return host


def reap(host, label, want_code=0):
    """The host ended with want_code, was reaped and released its port and descriptors."""
    code, out, err = host.finish()
    check(code == want_code, f"{label}: exit {code}, wanted {want_code}; stderr {err!r}")
    check(host.port is None or free_after(host.port), f"{label}: the port is still open after exit")
    check(len(out) <= 12 * 1024 and len(err) <= 256, f"{label}: stream bounds exceeded {len(out)} {len(err)}")
    return code, out, err


def discovery(binary, label):
    pre = f"discovery/{label}"
    p = subprocess.run([str(binary), "--help"], stdin=subprocess.DEVNULL, capture_output=True, env=ENV, cwd=RUN, timeout=30)
    text = p.stdout.decode()
    check(p.returncode == 0 and ID in text and SYNTAX in text, f"{pre}: the root index lacks the ID or syntax")
    check(text.count(f"  {ID}  ") == 1, f"{pre}: the ID is not listed exactly once")
    code, out, err = cli(binary, ["workflow", "serve", "--generation", "--help"])
    check(code == 0 and out == HELP_ORACLE and err == "", f"{pre}: the help differs from the oracle: {code} {out!r} {err!r}")
    # The existing modes keep their own help.
    code, out, err = cli(binary, ["workflow", "serve", "--runtime", "--help"])
    check(code == 0 and out.startswith("usage: noko workflow serve --runtime N --store ROOT --once\n"),
          f"{pre}: the runtime help changed")
    root = str(scratch(binary))
    bad = [
        ["--generation"], ["--generation", "1"], ["--generation", "1", "--runtime", "7"],
        ["--generation", "0", "--runtime", "7", "--store", root],
        ["--generation", "01", "--runtime", "7", "--store", root],
        ["--generation", "-1", "--runtime", "7", "--store", root],
        ["--generation", "18446744073709551616", "--runtime", "7", "--store", root],
        ["--generation", "1", "--runtime", "0", "--store", root],
        ["--generation", "1", "--store", root, "--runtime", "7"],
        ["--generation", "1", "--runtime", "7", "--store", root, "--once"],
        ["--generation", "1", "--runtime", "7", "--store", "relative/root"],
        ["--generation", "1", "--runtime", "7", "--store", ""],
        ["--generation", "1", "--runtime", "7", "--store", root, "--generation", "2"],
        ["--generation", "--help", "extra"],
    ]
    for tail in bad:
        held_read, held_write = os.pipe()  # an open, never written stdin: reading it would hit the timeout
        try:
            started_at = time.monotonic()
            p = subprocess.run([str(binary), "workflow", "serve", *tail], stdin=held_read, capture_output=True, env=ENV,
                               cwd=RUN, timeout=15)
            check(p.returncode == 2 and p.stdout == b"" and p.stderr.decode() == USAGE and time.monotonic() - started_at < 10,
                  f"{pre}: {tail}: exit {p.returncode} {p.stdout!r} {p.stderr!r}")
        except subprocess.TimeoutExpired:
            check(False, f"{pre}: {tail}: waited for stdin or hung")
        finally:
            os.close(held_read)
            os.close(held_write)


def cold_failures(binary, label):
    pre = f"cold/{label}"
    store = new_store(binary, "store-cold", 7)
    # A bad first line, an early end of input and a short line never announce READY.
    for name, first in (("short", "a" * 63 + "\n"), ("upper", "A" * 64 + "\n"), ("nonhex", "g" * 64 + "\n"),
                        ("nolf", "a" * 64 + "x"), ("empty", "")):
        host = Host(binary, store, 7, 3, start=False)
        host.send_raw(first)
        host.end_control()
        line = host.line(15)
        check(line is None, f"{pre}/{name}: announced {line!r}")
        reap(host, f"{pre}/{name}", 1)
    # A file is not a private pipe, on either side.
    path = RUN / "file-stdin"
    path.write_text("a" * 64 + "\n")
    with open(path, "rb") as fin:
        p = subprocess.run([str(binary), "workflow", "serve", "--generation", "3", "--runtime", "7", "--store", str(store)],
                           stdin=fin, capture_output=True, env=ENV, cwd=RUN, timeout=20)
    check(p.returncode == 1 and b"READY" not in p.stdout, f"{pre}: a file stdin was accepted: {p.returncode} {p.stdout!r}")
    with open(RUN / "file-stdout", "wb") as fout:
        proc = subprocess.Popen([str(binary), "workflow", "serve", "--generation", "3", "--runtime", "7", "--store", str(store)],
                                stdin=subprocess.PIPE, stdout=fout, stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        os.write(proc.stdin.fileno(), (token() + "\n").encode())
        code = proc.wait(timeout=20)
        proc.stdin.close()
        proc.stderr.close()
    check(code == 1 and (RUN / "file-stdout").read_bytes() == b"", f"{pre}: a file stdout was accepted: {code}")


def reader_and_credentials(binary, label):
    pre = f"reader/{label}"
    store = new_store(binary, "store-reader", 11)
    code, expected, err = session_json(binary, store, 11)
    check(code == 0 and expected is not None, f"{pre}: baseline status: {code} {err!r}")
    if expected is None:
        return
    want = want_of(expected)
    before = tree(store)
    host = started(binary, store, 11, 3, pre)
    if not host:
        return
    # Authorized reader: exactly the CLI projection, and the exact QUEUED line.
    status, body, data = data_of(host.post())
    check(status == 200 and "errors" not in data and data.get("data", {}).get("sessionStatus") == want,
          f"{pre}: GraphQL differs from the CLI: {status} {body}")
    check(host.line(15) == "QUEUED 3 1", f"{pre}: no QUEUED 3 1")
    # Everything below must return no data and must never be queued.
    refused = {
        "wrong-token": dict(secret=token()),
        "wrong-generation": dict(generation="4"),
        "old-generation": dict(generation="2"),
        "leading-zero-generation": dict(generation="03"),
        "no-generation": dict(gen=False),
        "no-bearer": dict(auth=False),
        "wrong-host": dict(host="127.0.0.1:1"),
        "duplicate-generation": dict(extra=("X-Noko-Generation: 3",)),
        "duplicate-bearer": dict(extra=(f"Authorization: Bearer {host.secret}",)),
        "duplicate-host": dict(extra=(f"Host: 127.0.0.1:{host.port}",)),
    }
    calls = 1
    for name, kw in refused.items():
        reply = host.post(**kw)
        calls += 1
        status, body = parse(reply)
        check(status in (400, 401, 403) and not VALUE.search(body), f"{pre}/{name}: {status} {body[:160]}")
    check(host.silent(0.3), f"{pre}: a refused request was announced as QUEUED")
    # Hostile documents and bodies on the right credentials: no data, no write.
    documents = ["mutation { sessionStatus { sessionId } }", "{ sessions { sessionId } }",
                 "{ sessionStatus(id: 8) { sessionId } }", "{ sessionStatus { sessionId steps } }",
                 "{ a: sessionStatus { sessionId } b: sessionStatus { revision } }", "{ __schema { types { name } } }"]
    for document in documents:
        if calls >= 15:
            break
        reply = host.post(document)
        calls += 1
        status, body = parse(reply)
        check(not VALUE.search(body) and host.line(15) is not None, f"{pre}: hostile document answered data: {document}")
    reap_host_early(host, binary, pre)
    check(tree(store) == before, f"{pre}: the store changed")


def reap_host_early(host, binary, label):
    host.proc.send_signal(signal.SIGTERM)
    code, out, err = host.finish()
    check(code in (143, -15), f"{label}: SIGTERM ended with {code}")
    check(host.port is None or free_after(host.port), f"{label}: the port is still open after SIGTERM")


def control_lines(binary, label):
    pre = f"control/{label}"
    store = new_store(binary, "store-control", 12)
    host = started(binary, store, 12, 5, pre)
    if not host:
        return
    script = [
        ("CLOSE 5 10", "ACK 5 10 CLOSED 0 0"),
        ("CONFIRM 5 10", "ACK 5 10 CLOSED 0 0"),
        ("CONFIRM 5 11", "ACK 5 11 EXPIRED 0 0"),
        ("CLOSE 6 1", None),      # stale: silent
        ("OPEN 4 1", None),
        ("RETIRE 7", None),
        ("CLOSE 5 12 600", "ACK 5 12 CLOSED 0 0"),
        ("CLOSE 5 13 -5", "ACK 5 13 CLOSED 0 0"),
        ("CONFIRM 5 12", "ACK 5 12 EXPIRED 0 0"),
        ("OPEN 5 14", "ACK 5 14 OPEN 0 0"),
        ("CONFIRM 5 13", "ACK 5 13 EXPIRED 0 0"),
    ]
    for text, ack in script:
        host.send(text)
        if ack is None:
            continue
        check(host.line(15) == ack, f"{pre}: {text!r} did not answer {ack!r}: {host.lines[-1:]}")
    check(host.silent(0.3), f"{pre}: a stale control was acknowledged")
    # A stale control left the current generation usable.
    status, body, data = data_of(host.post())
    check(status == 200 and "sessionStatus" in body, f"{pre}: the reader is not usable after stale controls: {status}")
    check(host.line(15) == "QUEUED 5 1", f"{pre}: no QUEUED line")
    # A malformed control ends the host with failure and no ACK.
    host.send("CLOSE 05 1")
    code, out, err = reap(host, f"{pre}/malformed", 1)
    check(out.endswith("QUEUED 5 1\n"), f"{pre}: output after a malformed control: {out!r}")


def barrier(binary, label, kind):
    """Headers sent and body withheld; the parent acts after QUEUED; then the body completes."""
    pre = f"barrier-{kind}/{label}"
    store = new_store(binary, f"store-barrier-{kind}", 13)
    code, expected, err = session_json(binary, store, 13)
    check(code == 0 and expected is not None, f"{pre}: baseline status")
    if expected is None:
        return
    want = want_of(expected)
    before = tree(store)
    host = started(binary, store, 13, 3, pre)
    if not host:
        return
    body = json.dumps({"query": QUERY}).encode()
    sock = host.connect()
    sock.sendall(host.head(body))
    check(host.line(15) == "QUEUED 3 1", f"{pre}: the request was not announced")
    if kind == "close":
        host.send("CLOSE 9 1")        # stale, silent
        host.send("CLOSE 3 5")
        check(host.line(15) == "ACK 3 5 CLOSED 0 1", f"{pre}: no exact ACK with the queued count: {host.lines[-1:]}")
    elif kind == "retire":
        host.send_raw("RETIRE 3\nCLOSE 3 5\nOPEN 3 5\nCONFIRM 3 5\n")
    elif kind == "eof":
        host.end_control()
    sock.sendall(body)
    reply = Host.read_all(sock)
    sock.close()
    LEAKS.append((host.secret, reply.decode("utf-8", "replace")))
    gives_no_data(reply, f"{pre}: the completed request")
    check(tree(store) == before, f"{pre}: the store changed")
    if kind == "close":
        # The lease dies on reopen. The next reader is served fresh.
        host.send("OPEN 3 6")
        check(host.line(15) == "ACK 3 6 OPEN 0 0", f"{pre}: reopen was not acknowledged")
        status, body_text, data = data_of(host.post())
        check(status == 200 and data.get("data", {}).get("sessionStatus") == want, f"{pre}: fresh reader after reopen: {status} {body_text}")
        check(host.line(15) == "QUEUED 3 2", f"{pre}: the fresh reader was not queued as 2")
        host.end_control()
        reap(host, pre, 0)
    else:
        code, out, err = reap(host, pre, 0)
        check(out == f"{host.ready}\nQUEUED 3 1\n", f"{pre}: output after revocation: {out!r}")
        check(err == "", f"{pre}: stderr after revocation: {err!r}")


def limits(binary, label):
    pre = f"limits/{label}"
    store = new_store(binary, "store-limits", 14)
    code, expected, _ = session_json(binary, store, 14)
    want = want_of(expected) if expected else None
    # A partial request does not block control. A disconnect is harmless.
    host = started(binary, store, 14, 3, pre)
    if host:
        part = host.connect()
        part.sendall(b"POST /graphql HTTP/1.1\r\nHo")
        host.send("CLOSE 3 1")
        check(host.line(15) == "ACK 3 1 CLOSED 0 0", f"{pre}: control did not answer while a request stalled")
        host.send("OPEN 3 2")
        check(host.line(15) == "ACK 3 2 OPEN 0 0", f"{pre}: second control during a stalled request")
        part.close()
        gone = host.connect()
        gone.close()
        status, body, data = data_of(host.post())
        check(status == 200 and data.get("data", {}).get("sessionStatus") == want, f"{pre}: reader after a disconnect: {status} {body}")
        host.end_control()
        reap(host, f"{pre}/disconnect", 0)
    # 16 calls end the host cleanly, and a 17th connection finds no listener.
    host = started(binary, store, 14, 3, pre)
    if host:
        for _ in range(16):
            host.post(secret=token())
        reap(host, f"{pre}/budget", 0)
    # More than 64 controls fail closed after the 64th is served.
    host = started(binary, store, 14, 3, pre)
    if host:
        for i in range(64):
            host.send(f"OPEN 3 {i + 1}")
        for i in range(64):
            if host.line(15) != f"ACK 3 {i + 1} OPEN 0 0":
                check(False, f"{pre}: control {i + 1} was not acknowledged exactly")
                break
        host.send("OPEN 3 65")
        reap(host, f"{pre}/controls", 1)
    # A trickling peer cannot hold the host: it fails closed within the absolute call bound.
    host = started(binary, store, 14, 3, pre)
    if host:
        sock = host.connect()
        started_at = time.monotonic()
        sock.sendall(b"POST /graphql HTTP/1.1\r\n")
        # Each pass sends one more header line, then waits on the host's stdout. The host ending closes
        # that pipe, which is the event waited for. The wait is an upper bound, never an assertion.
        while time.monotonic() - started_at < 12:
            try:
                sock.sendall(b"X-A: b\r\n")
            except OSError:
                pass
            if host.silent(0.5) is True and host.proc.poll() is not None:
                break
        ended = host.proc.poll()
        check(ended == 1, f"{pre}: the trickling peer was not cut off with failure: {ended}")
        sock.close()
        code, out, err = reap(host, f"{pre}/trickle", 1)
        check(time.monotonic() - started_at < 12, f"{pre}: the trickle bound was exceeded")
    # A terminate signal ends the host and releases the port.
    host = started(binary, store, 14, 3, pre)
    if host:
        reap_host_early(host, binary, f"{pre}/signal")


def restart(binary, label):
    pre = f"restart/{label}"
    store = new_store(binary, "store-restart", 15)
    code, expected, _ = session_json(binary, store, 15)
    want = want_of(expected) if expected else None
    first = started(binary, store, 15, 3, pre)
    if not first:
        return
    old_secret, old_port = first.secret, first.port
    status, body, data = data_of(first.post())
    check(status == 200 and data.get("data", {}).get("sessionStatus") == want, f"{pre}: first reader: {status}")
    first.send("RETIRE 3")
    reap(first, f"{pre}/retired", 0)
    # A controlled restart: a higher generation and a fresh bearer.
    second = started(binary, store, 15, 4, pre)
    if not second:
        return
    check(second.secret != old_secret and second.port is not None, f"{pre}: the restart reused the credential")
    # The old generation with the new credential, and the old credential with the new generation.
    r1 = second.post(generation="3")
    r2 = second.post(secret=old_secret)
    for name, reply in (("old generation", r1), ("old credential", r2)):
        status, body = parse(reply)
        check(status in (400, 401, 403) and not VALUE.search(body), f"{pre}: {name} was accepted: {status} {body[:160]}")
    check(second.silent(0.3), f"{pre}: a refused request was queued")
    status, body, data = data_of(second.post())
    check(status == 200 and data.get("data", {}).get("sessionStatus") == want, f"{pre}: new reader: {status} {body}")
    check(second.line(15) == "QUEUED 4 3", f"{pre}: the new reader was not queued as call 3")
    second.end_control()
    reap(second, f"{pre}/second", 0)
    check(old_port is None or free_after(old_port), f"{pre}: the first port is still open")


def unavailable(binary, label):
    pre = f"unavailable/{label}"
    store = new_store(binary, "store-unavailable", 16)
    receipt = store / ("h-%016x" % 16) / "receipt"
    cases = {"missing-run": 99}
    for name, run_id in cases.items():
        host = started(binary, store, run_id, 3, f"{pre}/{name}")
        if not host:
            continue
        before = tree(store)
        status, body, data = data_of(host.post())
        check(status == 200 and data.get("data") is None
              and data.get("errors", [{}])[0].get("extensions", {}).get("code") == "RESOLVER",
              f"{pre}/{name}: not RESOLVER with null data: {status} {body}")
        check(not VALUE.search(body) and str(store) not in body and str(RUN) not in body, f"{pre}/{name}: the failure leaked detail")
        check(tree(store) == before, f"{pre}/{name}: the host wrote to the store")
        host.end_control()
        reap(host, f"{pre}/{name}", 0)
    # A corrupt then a deleted receipt, each refused by the CLI and the host alike.
    original = receipt.read_bytes()
    for name, mutate in (("truncated", lambda: receipt.write_bytes(original[: len(original) // 2])),
                         ("deleted", lambda: receipt.unlink())):
        mutate()
        damaged = tree(store)
        code, out, err = cli(binary, ["session", "status", 16, "--store", store, "--output", "json"])
        check(code == 1 and out == "", f"{pre}/{name}: the CLI did not fail: {code} {err!r}")
        host = started(binary, store, 16, 3, f"{pre}/{name}")
        if host:
            status, body, data = data_of(host.post())
            check(status == 200 and data.get("data") is None
                  and data.get("errors", [{}])[0].get("extensions", {}).get("code") == "RESOLVER",
                  f"{pre}/{name}: not RESOLVER with null data: {status} {body}")
            check(not VALUE.search(body), f"{pre}/{name}: data from a damaged receipt")
            check(tree(store) == damaged, f"{pre}/{name}: the host changed the damaged store")
            host.end_control()
            reap(host, f"{pre}/{name}", 0)
        if name == "truncated":
            receipt.write_bytes(original)


def run_all(binary):
    label = Path(binary).parent.name
    discovery(binary, label)
    cold_failures(binary, label)
    reader_and_credentials(binary, label)
    control_lines(binary, label)
    for kind in ("close", "retire", "eof"):
        barrier(binary, label, kind)
    limits(binary, label)
    restart(binary, label)
    unavailable(binary, label)


if len(sys.argv) < 2:
    sys.exit("usage: check.py BINARY [BINARY ...]")
tree_controls()
for exe in sys.argv[1:]:
    if not os.access(exe, os.X_OK):
        sys.exit(f"missing executable {exe}")
    run_all(exe)

# No private value left any stream or any response.
for secret, text in LEAKS:
    check(secret not in text, "a bearer token appeared in a stream or a response")
    check(PROMPT_SENTINEL not in text, "the workflow prompt sentinel appeared in a stream or a response")
    for path in STORES:
        check(path not in text, "a store path appeared in a stream or a response")
print(f"checked {CHECKED[0]} assertions", flush=True)
if FAILURES:
    print("FAILURES:", flush=True)
    for f in FAILURES:
        print(" -", f, flush=True)
    sys.exit(1)
print("service generation acceptance ok", flush=True)
