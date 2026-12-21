#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --session-diff LEFT RIGHT --store ROOT --once`.

    .raven/raven builds run -- python -B tests/graphql_diff/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko` (the gate passes the checked and the
optimized build). Everything runs against the real executables over real private
stores made by the production writers (`noko workflow run` and `continue`) with
the offline scripted agent fixture, in RAVEN_RUN_DIR, and real ephemeral loopback
sockets. No provider, account, network, user folder or desktop is used. The checks:

* discovery: the mode help equals an oracle written here independently of the
  source and invalid, mixed or repeated forms exit 2 before stdin is read;
* parity: for self, distinct equal, reversed, added and removed rows, changed
  same-size sealed output, a failed run, incompatible definitions, parked
  questions at two revisions and a maximum list, the GraphQL `sessionDiff` equals
  the `diff` of `noko session diff LEFT RIGHT --store ROOT --output json`,
  byte for byte after parsing, in key order and with the independent expected
  values written here, and nothing under the store changed;
* failures: a live writer, a denied store, absent, torn or swapped receipts, a
  stale or damaged journal and dirty staging on either side are refused by the
  CLI and answered by GraphQL as RESOLVER with null data;
* hostile requests, malformed token framing, duplicate headers, aliases, other
  operations, skipped roots, cyclic fragments, bad directives, bad variables and
  budget boundaries never return data and never change the store;
* a disconnect, a slow reader, the deadline and a second connection;
* every raw reply, header, stdout and stderr is scanned for synthetic path,
  prompt, question, credential, hash and payload sentinels.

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
import signal
import socket
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

USAGE = "usage: noko workflow serve --session-diff LEFT RIGHT --store ROOT --once\n"
# Independent byte oracle of `noko workflow serve --session-diff --help`.
HELP_ORACLE = "".join([
    "usage: noko workflow serve --session-diff LEFT RIGHT --store ROOT --once\n",
    "Serve one confirmed comparison of two saved runs on 127.0.0.1 over GraphQL.\n",
    "LEFT and RIGHT are run ids (positive decimals, equal ids compare a run with\n",
    "itself) and ROOT an absolute private store. The ordered pair and the store are\n",
    "fixed at launch and no request can name another. Nothing launches, resumes,\n",
    "repairs or writes a run. stdin carries exactly 64 lowercase hex characters\n",
    "and one LF, then EOF. The request sends it as\n",
    '"Authorization: Bearer <secret>". On success stdout receives one line,\n',
    "http://127.0.0.1:PORT/graphql. Exactly one request is served, the server\n",
    "stops after 60 seconds (hard alarm at 61), and the response is at most 512 KiB.\n",
    "Query: { sessionDiff {\n",
    "  left { sessionId revision terminal rows }\n",
    "  right { sessionId revision terminal rows }\n",
    "  compatible equal definitionChanged policyChanged terminalChanged\n",
    "  added removed changed unchanged\n",
    "  entries { kind step wave item occurrence left right leftFailure rightFailure\n",
    "            leftAttempt rightAttempt leftIssuances rightIssuances resultChanged } } }\n",
    "One root field without arguments, no aliases, and a document of at most 8 KiB.\n",
    "Any valid subset of the fields may be selected. The answer equals the diff of\n",
    "noko session diff LEFT RIGHT --store ROOT --output json for the same confirmed\n",
    "heads. Ids, revisions and attempts are decimal strings. The four counts are\n",
    "null when the definitions are incompatible. A busy, missing, torn, stale or\n",
    "mismatched run answers with the RESOLVER error and null data, with no read\n",
    "detail.\n",
])
FULL = ("{ sessionDiff { left { sessionId revision terminal rows } right { sessionId revision terminal rows } "
        "compatible equal definitionChanged policyChanged terminalChanged added removed changed unchanged "
        "entries { kind step wave item occurrence left right leftFailure rightFailure leftAttempt rightAttempt "
        "leftIssuances rightIssuances resultChanged } } }")
PROMPT = "Publish result?"
SENTINEL = "SYNTHETIC-DIFF-SECRET-4f1d"
CAUSES = ["none", "succeeded", "failed", "step_limit", "timeout", "cancelled", "stalled", "ambiguous", "exhausted",
          "internal", "out_of_memory"]

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(tempfile.mkdtemp(prefix="graphql-diff.", dir=run_dir(ROOT)))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
LEAKS = []   # (secret, text) pairs scanned at the end
STREAMS = []  # every raw host reply and stream, scanned for sentinels
PROCS = []


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def cli(binary, args, stdin=b"", timeout=90, env=None):
    p = subprocess.run([str(binary), *map(str, args)], input=stdin, capture_output=True, env=env or ENV, cwd=RUN,
                       timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def tree(root):
    """Names, identities, modes, sizes, modification times and bytes under root, links not followed."""
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", st.st_ino, st.st_mode & 0o7777, st.st_mtime_ns)
            else:
                seen[rel] = ("file", st.st_ino, st.st_mode & 0o7777, st.st_size, st.st_mtime_ns,
                             hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


# ---------------------------------------------------------------- fixtures
def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def node(i, kind):
    return {"id": i, "kind": kind}


def step(i, n):
    return {"id": i, "nodeId": n}


def local(src, dst):
    return {"fromStepId": src, "target": {"kind": "local", "toStepId": dst}}


def wf(nodes, steps, transitions, entry="start"):
    return {"format": "noko-local-v1", "id": "t", "entryStepId": entry,
            "nodes": nodes, "steps": steps, "transitions": transitions}


def fanout(items, conc, question=None):
    decl = {"items": items, "concurrency": conc}
    if question:
        decl["question"] = question
    return {"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                "fanoutDecl": decl}}


FANOUT2 = wf([lit("seed", "go"), node("copy", "pass")], [step("start", "seed"), step("each", "copy"), step("end", "copy")],
             [fanout(["left", "right"], 2)])
LINEAR = wf([lit("seed", "go"), node("copy", "pass")], [step("start", "seed"), step("end", "copy")], [local("start", "end")])
OTHER = wf([lit("seed", f"other {SENTINEL}"), node("copy", "pass")], [step("start", "seed"), step("end", "copy")],
           [local("start", "end")])
CHAIN = wf([lit("askn", "ask"), node("ag", "agent"), node("cp", "pass")],
           [step("start", "askn"), step("a", "ag"), step("end", "cp")], [local("start", "a"), local("a", "end")])
WAIT = wf([lit("seed", "go"), node("ag", "agent"), node("cp", "pass")],
          [step("start", "seed"), step("each", "ag"), step("end", "cp")],
          [fanout(["left", "right"], 1, {"item": 1, "prompt": PROMPT, "response": "boolean"})])


def chain(n, text):
    steps = [step("start", "seed")] + [step(f"s{i}", "copy") for i in range(n)] + [step("end", "copy")]
    names = [s["id"] for s in steps]
    return wf([lit("seed", text), node("copy", "pass")], steps, [local(a, b) for a, b in zip(names, names[1:])])


class Case:
    """One private store with its offline scripted agent."""
    _next = 0

    def __init__(self, suite):
        Case._next += 1
        self.dir = suite / f"case{Case._next}"
        self.dir.mkdir(parents=True)
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        os.chmod(self.store, 0o700)
        self.home = self.dir / "home"
        self.home.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir()
        claude = self.dir / "claude"
        claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        claude.chmod(0o755)
        self.claude = claude

    def script(self, rules):
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))

    def grant(self, *extra):
        return ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.wd), "--home", str(self.home), *extra]

    def run(self, binary, rid, obj, *extra, agent=False):
        p = self.dir / f"wf-{rid}.json"
        p.write_text(json.dumps(obj))
        grant = self.grant() if agent else []
        return cli(binary, ["workflow", "run", "--store", self.store, "--run-id", rid, *grant, *extra, p])

    def agent(self, binary, rid, reply, *extra):
        self.script([{"prompt": "ask", "action": "reply", "text": reply}])
        return self.run(binary, rid, CHAIN, *extra, agent=True)

    def cont(self, binary, rid, question, answer):
        return cli(binary, ["workflow", "continue", "--store", self.store, "--run-id", rid, "--question-id", question["id"],
                            "--if-revision", str(question["revision"]), "--answer", answer, *self.grant()])

    def hosts(self):
        return sorted(p for p in self.store.iterdir() if p.is_dir() and p.name.startswith("h-"))

    def journal(self, rid):
        for p in sorted(self.store.iterdir()):
            j = p / "journal"
            if p.is_dir() and j.is_file() and p.name.lstrip("0") == str(rid):
                return j
        return None

    def run_dir_of(self, rid):
        return self.journal(rid).parent


def view(out):
    return json.loads(out) if out.startswith("{") else {}


# ---------------------------------------------------------------- host driver
class Host:
    """One `workflow serve --session-diff` process with its announced URL."""

    def __init__(self, binary, store, left, right, token, tail=None, stdin=None):
        args = tail if tail is not None else ["workflow", "serve", "--session-diff", str(left), str(right), "--store", str(store), "--once"]
        self.token = token
        self.proc = subprocess.Popen([str(binary), *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        PROCS.append(self.proc)
        self.proc.stdin.write(stdin if stdin is not None else token.encode() + b"\n")
        self.proc.stdin.close()
        self.port = None
        ready = select.select([self.proc.stdout], [], [], 20)[0]
        self.line = self.proc.stdout.readline().decode() if ready else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", self.line)
        if m:
            self.port = int(m.group(1))

    def request(self, raw, timeout=20, read=True, pause=0.0):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=timeout)
        try:
            try:
                s.sendall(raw)
            except OSError:
                pass  # the host may refuse and close before the whole body is sent
            if not read:
                return None
            if pause:
                time.sleep(pause)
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

    def post(self, body, token=None, host=None, auth=True, extra=(), pause=0.0, path="/graphql"):
        body = body if isinstance(body, bytes) else body.encode()
        lines = [f"POST {path} HTTP/1.1".encode(), f"Host: {host or '127.0.0.1:%d' % self.port}".encode(),
                 b"Content-Type: application/json", f"Content-Length: {len(body)}".encode()]
        if auth:
            lines.append(f"Authorization: Bearer {token or self.token}".encode())
        lines.extend(x.encode() for x in extra)
        return self.request(b"\r\n".join(lines) + b"\r\n\r\n" + body, pause=pause)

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
        STREAMS.append(self.line + rest + err)
        return code, rest, err


def parse(response):
    head, _, body = (response or b"").partition(b"\r\n\r\n")
    m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    return (int(m.group(1)) if m else None), body.decode("utf-8", "replace")


def gbody(document, **extra):
    return json.dumps({"query": document, **extra})


def token():
    return hashlib.sha256(os.urandom(32)).hexdigest()


def serve_once(binary, store, left, right, send):
    """Start a host, let `send(host)` talk to it, reap it, return (reply, exit, stdout, stderr)."""
    host = Host(binary, store, left, right, token())
    if not check(host.port is not None, f"no announced URL for {Path(store).name} {left} {right}: {host.line!r}"):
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
    text = (reply or b"").decode("utf-8", "replace")
    LEAKS.append((host.token, text))
    STREAMS.append(text)
    return reply, code, out, err


def gql(binary, store, left, right, document=FULL, **extra):
    reply, code, out, err = serve_once(binary, store, left, right, lambda h: h.post(gbody(document, **extra)))
    status, body = parse(reply)
    return status, body, code, out, err


def cli_diff(binary, store, left, right):
    code, out, err = cli(binary, ["session", "diff", left, right, "--store", store, "--output", "json"])
    STREAMS.append(out + err)
    return code, (json.loads(out)["diff"] if code == 0 and out.startswith("{") else None), err


def expect_parity(binary, case, left, right, label):
    """The GraphQL answer equals the CLI diff in value and order, and nothing under the store changed."""
    before = tree(case.store)
    code, want, err = cli_diff(binary, case.store, left, right)
    check(code == 0 and want is not None, f"{label}: CLI diff exit {code} {err!r}")
    status, body, exit_code, out, serr = gql(binary, case.store, left, right)
    check(status == 200 and exit_code == 0 and out == "", f"{label}: HTTP {status}, exit {exit_code}, {out!r} {serr!r}")
    data = json.loads(body) if status == 200 and body.startswith("{") else {}
    got = (data.get("data") or {}).get("sessionDiff")
    check("errors" not in data and want is not None and got is not None, f"{label}: no GraphQL data: {body[:300]}")
    if want is not None and got is not None:
        check(got == want, f"{label}: GraphQL differs from the CLI diff")
        check(json.dumps(got) == json.dumps(want), f"{label}: key or entry order differs from the CLI diff")
    check(tree(case.store) == before, f"{label}: the store changed")
    return want


def expect_unavailable(binary, store, left, right, label):
    """Both interfaces refuse. GraphQL answers RESOLVER with null data and the tree is untouched."""
    before = tree(store) if Path(store).is_dir() and os.access(store, os.R_OK | os.X_OK) else None
    code, _, _ = cli_diff(binary, store, left, right)
    check(code == 1, f"{label}: the CLI diff unexpectedly returned {code}")
    status, body, exit_code, out, err = gql(binary, store, left, right)
    data = json.loads(body) if status == 200 and body.startswith("{") else {}
    check(status == 200 and data.get("data") is None and "RESOLVER" in body, f"{label}: not a RESOLVER answer: {status} {body[:300]}")
    check(exit_code == 0, f"{label}: exit {exit_code}")
    check(str(store) not in body and SENTINEL not in body and PROMPT not in body, f"{label}: the refusal leaks")
    if before is not None:
        check(tree(store) == before, f"{label}: the store changed")


# ---------------------------------------------------------------- suites
def discovery(binary):
    code, out, err = cli(binary, ["workflow", "serve", "--session-diff", "--help"], stdin=None)
    check((code, out, err) == (0, HELP_ORACLE, ""), "mode help differs from the independent oracle")
    code, root, _ = cli(binary, ["--help"])
    check(code == 0 and root.strip() != "", "the root index no longer prints")
    bad_forms = [
        [], ["1"], ["1", "2"], ["1", "2", "--store", "/x"], ["1", "2", "--store", "/x", "--once", "--once"],
        ["1", "2", "--once", "--store", "/x"], ["1", "--store", "/x", "2", "--once"], ["0", "2", "--store", "/x", "--once"],
        ["1", "0", "--store", "/x", "--once"], ["01", "2", "--store", "/x", "--once"], ["+1", "2", "--store", "/x", "--once"],
        ["1", "18446744073709551616", "--store", "/x", "--once"], ["1", "2", "--store", "x", "--once"],
        ["1", "2", "--store", "/x/", "--once"], ["1", "2", "--store", "/x/../y", "--once"], ["1", "2", "--store", "", "--once"],
        ["1", "2", "--store", "/x", "--once", "--write"], ["1", "2", "--store", "/x", "--once", "--runtime", "3"],
        ["1", "2", "--store", "/x", "--store", "/y", "--once"], ["--help", "--once"], ["--help", "1"],
        ["--runtime", "3", "--store", "/x", "--once"], ["--session-diff"],
    ]
    mixed = [["--runtime", "1", "--session-diff", "1", "2", "--store", "/x", "--once"],
             ["--session-diff", "1", "2", "--store", "/x", "--once", "--runtime", "1"],
             ["--session-diff", "--runtime", "1", "--store", "/x", "--once"]]
    for tail in [["--session-diff", *bad] for bad in bad_forms] + mixed:
        # stdin stays open and empty. Only an exit before any read returns in time.
        p = subprocess.Popen([str(binary), "workflow", "serve", *tail], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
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
        STREAMS.append(stdout.decode("utf-8", "replace") + stderr.decode("utf-8", "replace"))
        check(code == 2 and stdout == b"", f"invalid form {tail}: exit {code} {stdout!r} {stderr!r}")
        if tail[0] == "--session-diff" and tail not in mixed:
            check(stderr.decode() == USAGE, f"invalid form {tail}: wrong usage text {stderr!r}")
    # Another mode still reaches its own usage, not this one.
    code, _, err = cli(binary, ["workflow", "serve", "--runtime", "1"])
    check(code == 2 and "--runtime" in err and "--session-diff" not in err, "the runtime mode lost its usage")


def token_framing(binary, store):
    good = token()
    frames = {
        "63 hex": good[:-1].encode() + b"\n", "65 hex": (good + "a").encode() + b"\n", "uppercase": good.upper().encode() + b"\n",
        "no LF": good.encode(), "CRLF": good.encode() + b"\r\n", "trailing byte": good.encode() + b"\nx", "empty": b"",
        "non hex": (good[:-1] + "g").encode() + b"\n", "two lines": good.encode() + b"\n" + good.encode() + b"\n",
    }
    for name, data in frames.items():
        host = Host(binary, store, 1, 2, good, stdin=data)
        code, out, err = host.finish(30)
        check(host.port is None and code == 1 and out == "" and good not in err, f"token framing {name}: exit {code} {err!r}")


def parity_suite(binary, suite):
    c = Case(suite)
    # Distinct equal runs, a budget-cut run, an unrelated definition and agent runs with same-size output.
    for rid in (1, 2):
        check(c.run(binary, rid, LINEAR)[0] == 0, f"fixture run {rid}")
    check(c.run(binary, 3, FANOUT2, "--max-steps", "3")[0] == 1, "budget-cut fixture exits 1")
    check(c.run(binary, 4, FANOUT2)[0] == 0, "full fanout fixture")
    check(c.run(binary, 5, OTHER)[0] == 0, "incompatible fixture")
    check(c.agent(binary, 6, "green")[0] == 0 and c.agent(binary, 7, "greed")[0] == 0, "same-size agent fixtures")
    c.script([])
    failed = c.run(binary, 8, CHAIN, agent=True)
    check(failed[0] == 1, f"failed agent fixture exits 1: {failed[0]} {failed[2]!r}")
    eq = expect_parity(binary, c, "1", "2", "distinct equal")
    check(eq and eq["equal"] is True and eq["compatible"] is True and eq["entries"] == [] and eq["added"] == 0 and eq["unchanged"] > 0,
          "distinct equal runs are equal with no entries")
    slf = expect_parity(binary, c, "1", "1", "self")
    check(slf and slf["equal"] is True and slf["left"] == slf["right"], "self comparison is equal with identical sides")
    expect_parity(binary, c, "2", "1", "equal reversed")
    fwd = expect_parity(binary, c, "3", "4", "added rows")
    rev = expect_parity(binary, c, "4", "3", "removed rows")
    check(fwd and fwd["added"] == 1 and fwd["removed"] == 0 and [e["kind"] for e in fwd["entries"]] == ["added"], "forward added counts exact")
    check(rev and rev["removed"] == 1 and rev["added"] == 0 and [e["kind"] for e in rev["entries"]] == ["removed"], "reverse removed counts exact")
    inc = expect_parity(binary, c, "1", "5", "incompatible")
    check(inc and inc["compatible"] is False and inc["definitionChanged"] is True and all(inc[k] is None for k in ("added", "removed", "changed", "unchanged"))
          and {e["kind"] for e in inc["entries"]} <= {"left", "right"} and len(inc["entries"]) > 0, "incompatible counts are null with ordered sides")
    chg = expect_parity(binary, c, "6", "7", "changed sealed output")
    check(chg and chg["equal"] is False and chg["changed"] >= 1 and any(e["resultChanged"] for e in chg["entries"]), "same-size sealed output change is reported")
    check(chg and all(e["resultChanged"] is False for e in expect_parity(binary, c, "6", "6", "agent self")["entries"]), "self diff has no result change")
    fail = expect_parity(binary, c, "6", "8", "failed run")
    check(fail and fail["right"]["terminal"] != fail["left"]["terminal"] and fail["terminalChanged"] is True, "a confirmed failed run is a comparison, not an error")
    check(all(e["leftFailure"] in CAUSES and e["rightFailure"] in CAUSES for e in fail["entries"]), "failure labels are CLI spellings")
    # Subsets, fragments, variables, operation names and directives on the confirmed pair.
    status, body, code, _, _ = gql(binary, c.store, "1", "5", "{ sessionDiff { compatible added entries { kind step } } }")
    j = json.loads(body) if body.startswith("{") else {}
    want = cli_diff(binary, c.store, "1", "5")[1]
    sub = {"compatible": want["compatible"], "added": None, "entries": [{"kind": e["kind"], "step": e["step"]} for e in want["entries"]]}
    check(status == 200 and (j.get("data") or {}).get("sessionDiff") == sub, f"a valid subset answers exactly the selection: {body[:200]}")
    for label, doc, extra in (
            ("fragment", "{ ...F } fragment F on Query { sessionDiff { equal left { ...S } } } fragment S on SessionSide { sessionId revision }", {}),
            ("variable", "query Compare($f: Boolean!) { sessionDiff { equal compatible @include(if: $f) } }", {"variables": {"f": True}}),
            ("operation name", "query Compare { sessionDiff { equal } }", {"operationName": "Compare"})):
        status, body, code, _, _ = gql(binary, c.store, "1", "2", doc, **extra)
        j = json.loads(body) if body.startswith("{") else {}
        check(status == 200 and (j.get("data") or {}).get("sessionDiff", {}).get("equal") is True and "errors" not in j, f"valid {label} request: {body[:200]}")
    # Longest lists: two incompatible chains at the 128 step plan limit.
    big = Case(suite)
    check(big.run(binary, 1, chain(126, "a"))[0] == 0 and big.run(binary, 2, chain(126, "b"))[0] == 0, "long chain fixtures")
    most = expect_parity(binary, big, "1", "2", "long incompatible lists")
    check(most and len(most["entries"]) >= 200 and most["left"]["rows"] >= 100, "the longest list has hundreds of entries")
    return c


def question_suite(binary, suite):
    c = Case(suite)
    c.script([{"prompt": "left", "action": "reply", "text": "left-out"}, {"prompt": "right", "action": "reply", "text": "right-out"},
              {"prompt": "true", "action": "reply", "text": "true-out"}, {"prompt": "false", "action": "reply", "text": "false-out"}])
    runs = {}
    for rid in (1, 2, 3):
        code, out, err = c.run(binary, rid, WAIT, agent=True)
        runs[rid] = view(out).get("pending_question")
        check(code == 0 and runs[rid] is not None, f"parked question fixture {rid}: {code} {err!r}")
    parked = expect_parity(binary, c, "1", "1", "parked self")
    twins = expect_parity(binary, c, "1", "2", "parked twins")
    check(parked and parked["right"]["terminal"] == "none", "a parked run has no terminal cause")
    check(twins and twins["equal"] is True, "two parked twins are equal")
    if runs[3]:
        code, out, err = c.cont(binary, 3, runs[3], "true")
        check(code == 0 and view(out).get("terminal", {}).get("cause") == "succeeded", f"continuation: {code} {err!r}")
        after = expect_parity(binary, c, "3", "3", "continued self")
        check(after and after["left"]["terminal"] == "succeeded" and int(after["left"]["revision"]) > int(parked["left"]["revision"]),
              "the continued run is at a later revision")
        across = expect_parity(binary, c, "1", "3", "parked against continued")
        check(across and across["terminalChanged"] is True and across["equal"] is False, "two revisions of one definition differ")
        expect_parity(binary, c, "3", "1", "continued against parked")
    for rid, q in runs.items():
        # The question and prompt never reach the wire.
        status, body, _, _, _ = gql(binary, c.store, str(rid), str(rid))
        check(PROMPT not in body and (q is None or q["id"] not in body), f"parked question {rid} leaks into the response")
    return c


def failure_suite(binary, suite, base):
    """Each corruption is applied to a copy and to either side. Both interfaces refuse."""
    def fresh(name):
        dst = suite / f"fail-{name}"
        shutil.copytree(base.store, dst, symlinks=True)
        os.chmod(dst, 0o700)
        return dst

    def damage(name, edit, side):
        dst = fresh(f"{name}-{side}")
        hosts = sorted(p for p in dst.iterdir() if p.is_dir() and p.name.startswith("h-"))
        runs = {p.name.lstrip("0"): p for p in dst.iterdir() if p.is_dir() and not p.name.startswith("h-")}
        host, runp = hosts[0 if side == "left" else 1], runs["1" if side == "left" else "2"]
        edit(host, runp)
        expect_unavailable(binary, dst, "1", "2", f"{name} on the {side}")
        expect_unavailable(binary, dst, "2" if side == "right" else "1", "2" if side == "right" else "1", f"{name} self on the {side}")

    def truncate(path):
        data = path.read_bytes()
        path.write_bytes(data[:-1])

    def flip(path):
        data = path.read_bytes()
        path.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))

    for side in ("left", "right"):
        damage("absent receipt", lambda h, r: (h / "receipt").unlink(), side)
        damage("torn receipt", lambda h, r: truncate(h / "receipt"), side)
        damage("flipped receipt", lambda h, r: flip(h / "receipt"), side)
        damage("absent binding", lambda h, r: (h / "binding").unlink(), side)
        damage("torn journal", lambda h, r: truncate(r / "journal"), side)
        damage("damaged seal", lambda h, r: flip(r / "journal"), side)
        damage("dirty receipt staging", lambda h, r: (h / "t-stale").write_text("x"), side)
        damage("dirty journal staging", lambda h, r: (r / "pending").write_text("x"), side)
        damage("missing journal", lambda h, r: (r / "journal").unlink(), side)
    # Swapped bindings and a stale revision (a receipt of the other run).
    dst = fresh("swapped")
    hosts = sorted(p for p in dst.iterdir() if p.is_dir() and p.name.startswith("h-"))
    a, b = (hosts[0] / "binding").read_bytes(), (hosts[1] / "binding").read_bytes()
    (hosts[0] / "binding").write_bytes(b)
    (hosts[1] / "binding").write_bytes(a)
    expect_unavailable(binary, dst, "1", "2", "swapped bindings")
    dst = fresh("stale")
    hosts = sorted(p for p in dst.iterdir() if p.is_dir() and p.name.startswith("h-"))
    (hosts[0] / "receipt").write_bytes((hosts[1] / "receipt").read_bytes())
    expect_unavailable(binary, dst, "1", "2", "receipt of another run")
    # Missing run, missing store, store as a file and a symlinked store.
    expect_unavailable(binary, base.store, "1", "99", "missing right run")
    expect_unavailable(binary, base.store, "99", "1", "missing left run")
    expect_unavailable(binary, suite / "no-such-store", "1", "2", "missing store")
    link = suite / "linked-store"
    link.symlink_to(base.store, target_is_directory=True)
    expect_unavailable(binary, link, "1", "2", "symlinked store")
    # Denied store access is separate from a confirmed failed run.
    denied = fresh("denied")
    os.chmod(denied, 0)
    try:
        expect_unavailable(binary, denied, "1", "2", "denied store")
    finally:
        os.chmod(denied, 0o700)
    shared = fresh("loosened")
    os.chmod(shared, 0o755)
    expect_unavailable(binary, shared, "1", "2", "world readable store")


def contention_suite(binary, suite):
    c = Case(suite)
    check(c.run(binary, 1, LINEAR)[0] == 0, "contention base run")
    c.script([{"prompt": "ask", "action": "gate", "key": "K", "text": "green"}])
    p = c.dir / "busy.json"
    p.write_text(json.dumps(CHAIN))
    writer = subprocess.Popen([str(binary), "workflow", "run", "--store", str(c.store), "--run-id", "2", *c.grant(), str(p)],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=RUN, start_new_session=True)
    PROCS.append(writer)
    gate = c.home / "launch-K"
    end = time.monotonic() + 25
    while not gate.exists() and time.monotonic() < end:
        time.sleep(0.02)
    if check(gate.exists(), "the writer reaches its gate"):
        before = tree(c.store)
        expect_unavailable(binary, c.store, "1", "2", "live writer holds the owner lock")
        expect_unavailable(binary, c.store, "1", "1", "live writer, self comparison")
        check(tree(c.store) == before, "the busy refusal changed the store")
    try:
        os.killpg(writer.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    writer.wait(timeout=10)
    (c.home / "release-K").touch()


def hostile_suite(binary, c):
    before = tree(c.store)
    big_doc = "{ sessionDiff { equal } }" + " " * 9000
    many = "{ sessionDiff { " + " ".join(["equal"] * 200) + " } }"
    hostile = {
        "wrong bearer": lambda h: h.post(gbody(FULL), token="0" * 64),
        "no bearer": lambda h: h.post(gbody(FULL), auth=False),
        "duplicate bearer": lambda h: h.post(gbody(FULL), extra=[f"Authorization: Bearer {h.token}"]),
        "duplicate host": lambda h: h.post(gbody(FULL), extra=[f"Host: 127.0.0.1:{h.port}"]),
        "wrong host": lambda h: h.post(gbody(FULL), host="localhost:1"),
        "mutation": lambda h: h.post(gbody("mutation { sessionDiff { equal } }")),
        "left argument": lambda h: h.post(gbody("{ sessionDiff(left: 2) { equal } }")),
        "store argument": lambda h: h.post(gbody('{ sessionDiff(store: "/") { equal } }')),
        "other root": lambda h: h.post(gbody("{ sessionStatus { sessionId } }")),
        "work root": lambda h: h.post(gbody("{ workList { totalRows } }")),
        "second root": lambda h: h.post(gbody("{ sessionDiff { equal } sessionStatus { sessionId } }")),
        "duplicate root": lambda h: h.post(gbody("{ sessionDiff { equal } sessionDiff { compatible } }")),
        "alias root": lambda h: h.post(gbody("{ d: sessionDiff { equal } }")),
        "alias field": lambda h: h.post(gbody("{ sessionDiff { e: equal } }")),
        "alias nested": lambda h: h.post(gbody("{ sessionDiff { entries { k: kind } } }")),
        "alias in fragment": lambda h: h.post(gbody("{ ...F } fragment F on Query { d: sessionDiff { equal } }")),
        "skipped root": lambda h: h.post(gbody("{ sessionDiff @skip(if: true) { equal } }")),
        "excluded root": lambda h: h.post(gbody("{ sessionDiff @include(if: false) { equal } }")),
        "hidden forbidden root": lambda h: h.post(gbody("{ sessionDiff { equal } sessionStatus @skip(if: true) { sessionId } }")),
        "invalid directive": lambda h: h.post(gbody("{ sessionDiff @unknown { equal } }")),
        "directive argument": lambda h: h.post(gbody("{ sessionDiff { equal @include(if: 1) } }")),
        "cyclic fragments": lambda h: h.post(gbody("{ ...A } fragment A on Query { ...B } fragment B on Query { ...A }")),
        "self fragment": lambda h: h.post(gbody("{ ...F } fragment F on Query { ...F }")),
        "missing fragment": lambda h: h.post(gbody("{ ...Missing }")),
        "two operations without name": lambda h: h.post(gbody("query A { sessionDiff { equal } } query B { sessionDiff { equal } }")),
        "named operation with another operation": lambda h: h.post(
            gbody("query A { sessionDiff { equal } } query B { sessionStatus { sessionId } }", operationName="A")),
        "unknown operation name": lambda h: h.post(gbody("query A { sessionDiff { equal } }", operationName="Z")),
        "wrong variable type": lambda h: h.post(gbody("query Q($f: Boolean!) { sessionDiff { equal @include(if: $f) } }", variables={"f": "yes"})),
        "missing variable": lambda h: h.post(gbody("query Q($f: Boolean!) { sessionDiff { equal @include(if: $f) } }")),
        "introspection": lambda h: h.post(gbody("{ __schema { types { name } } }")),
        "unknown field": lambda h: h.post(gbody("{ sessionDiff { entries { payload } } }")),
        "bad json": lambda h: h.post("not json"),
        "empty body": lambda h: h.post(""),
        "array body": lambda h: h.post("[1]"),
        "oversized document": lambda h: h.post(gbody(big_doc)),
        "oversized body": lambda h: h.post(b"{" + b" " * (40 * 1024)),
        "too many selections": lambda h: h.post(gbody(many)),
        "too deep": lambda h: h.post(gbody("{ sessionDiff " + "{ left " * 13 + "{ sessionId }" + " }" * 13 + " }")),
        "wrong method": lambda h: h.request(f"GET /graphql HTTP/1.1\r\nHost: 127.0.0.1:{h.port}\r\nAuthorization: Bearer {h.token}\r\n\r\n".encode()),
        "wrong path": lambda h: h.post(gbody(FULL), path="/other"),
        "disconnect": lambda h: h.request(b"", read=False),
        "partial request": lambda h: h.request(b"POST /graphql HTTP/1.1\r\nHost: x\r\n", read=False),
    }
    for name, send in hostile.items():
        reply, code, out, err = serve_once(binary, c.store, "1", "2", send)
        status, body = parse(reply)
        data = json.loads(body) if body.startswith("{") else {}
        check(not data.get("data") and "sessionId\":\"1\"" not in body, f"hostile {name}: data returned: {status} {body[:200]}")
        check(code is not None, f"hostile {name}: the host did not exit")
    check(tree(c.store) == before, "a hostile request changed the store")


def lifetime_suite(binary, c, deadline):
    # A slow reader still gets the whole answer, and a second connection is refused after it.
    reply, code, out, err = serve_once(binary, c.store, "1", "2", lambda h: h.post(gbody(FULL), pause=1.5))
    status, body = parse(reply)
    check(status == 200 and code == 0 and json.loads(body)["data"]["sessionDiff"]["left"]["sessionId"] == "1", "a slow reader receives the answer")
    # A first failed authentication spends the one attempt, so a good request after it is refused.
    host = Host(binary, c.store, 1, 2, token())
    if check(host.port is not None, "spent-attempt host starts"):
        first = host.post(gbody(FULL), token="f" * 64)
        second = None
        try:
            second = host.post(gbody(FULL))
        except OSError:
            pass
        code, out, err = host.finish()
        check(parse(first)[0] == 401 and "sessionDiff" not in parse(first)[1], "the first bad bearer is refused with 401")
        check(second in (None, b"") or "sessionId" not in parse(second)[1], "a good request after the spent attempt gets no data")
        LEAKS.append((host.token, (first or b"").decode("utf-8", "replace") + (second or b"").decode("utf-8", "replace")))
        STREAMS.append((first or b"").decode("utf-8", "replace"))
    if deadline:
        # No connection at all. The host stops after its 60 second lifetime with the timeout status.
        host = Host(binary, c.store, 1, 2, token())
        if check(host.port is not None, "deadline host starts"):
            code, out, err = host.finish(90)
            check(code == 124 and out == "", f"the idle host exits 124 at its deadline: {code} {out!r} {err!r}")


def suite(binary, deadline):
    label = Path(binary).parent.name + "/" + Path(binary).name
    print(f"== {label}", flush=True)
    suite_dir = RUN / f"suite-{Path(binary).parent.name}-{abs(hash(str(binary))) % 10**8}"
    suite_dir.mkdir(mode=0o700)
    discovery(binary)
    base = parity_suite(binary, suite_dir)
    question_suite(binary, suite_dir)
    token_framing(binary, base.store)
    failure_suite(binary, suite_dir, base)
    contention_suite(binary, suite_dir)
    hostile_suite(binary, base)
    lifetime_suite(binary, base, deadline)
    # Denied hosts never leave a descriptor or a child behind.
    for p in PROCS:
        if p.poll() is None:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                p.kill()


def scan_streams():
    secrets = [str(RUN), PROMPT, SENTINEL, "claude_fixture", str(ROOT)]
    for text in STREAMS:
        for secret in secrets:
            check(secret not in text, f"a reply or stream carries the sentinel {secret[:24]!r}")
        # No hash, journal digest or credential-like value appears on the wire.
        check(re.search(r"[0-9a-f]{32}", text) is None, "a reply or stream carries a long hexadecimal value")


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    for binary in binaries:
        if not os.access(binary, os.X_OK):
            sys.exit(f"missing executable {binary}")
    for i, binary in enumerate(binaries):
        suite(binary, deadline=(i == 0))
    for secret, text in LEAKS:
        check(secret not in text, "a launch bearer appeared in host output or a reply")
    scan_streams()
    check(CHECKED[0] >= 150 * len(binaries), f"only {CHECKED[0]} checks ran")
    print(f"{CHECKED[0]} checks, {len(FAILURES)} failures, scratch {RUN}", flush=True)
    if FAILURES:
        sys.exit(1)
    shutil.rmtree(RUN, ignore_errors=True)


main()
