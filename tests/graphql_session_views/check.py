#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --session-views N --store ROOT --once --allow GRANT`.

    .raven/raven builds run -- python -B tests/graphql_session_views/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko` (the gate passes a checked and an
optimized build). Everything runs against the real executables over real
private stores in RAVEN_RUN_DIR and real ephemeral loopback sockets, with
synthetic clients, a synthetic local provider process and no external service,
account, secret, user workspace or desktop:

* discovery: the mode help is byte-equal to an oracle written here
  independently of the source, and invalid operands exit 2 without reading
  stdin;
* parity: for a singleton run, a family run with a settled child and a
  monitored run, the family, result and progress views equal the reopened
  `noko session family N --store ROOT --output json`, `noko session status`
  and independent monitor expectations, and the store tree is unchanged;
* typed refusals: an ordinary run is UNMONITORED for progress, a missing run is
  MISSING, and damaged stores answer a typed code with a null view;
* isolation: a request for another grant, an argument, an alias of another
  root, a mutation or a second root never returns data. Foreign credentials
  are refused. A second connection finds the listener closed;
* no token, prompt sentinel or store path reaches any channel.

The resolver-boundary read counts are asserted by the Odin tests in
odin/cmd/noko. Logs and scratch stay under .raven. Stdlib only.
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

PROMPT_SENTINEL = "CANARY-VIEWS-PROMPT-8b41"
USAGE = "usage: noko workflow serve --session-views N --store ROOT --once --allow family|result|progress\n"
# Independent byte oracle of `noko workflow serve --session-views --help`.
HELP_ORACLE = "".join([
    "usage: noko workflow serve --session-views N --store ROOT --once --allow family|result|progress\n",
    "Serve one read-only safe view of one saved run on 127.0.0.1 over GraphQL.\n",
    "N is the run id (a positive decimal) and ROOT an absolute private store. The\n",
    "run, the store and the one granted view are fixed at launch and no request can\n",
    "name another. Nothing launches, resumes, repairs or writes a run. stdin carries\n",
    "exactly 64 lowercase hex characters and one LF, then EOF. The request sends it\n",
    'as "Authorization: Bearer <secret>". On success stdout receives one line,\n',
    "http://127.0.0.1:PORT/graphql. Exactly one request is served, the server\n",
    "stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.\n",
    "Query by grant, each with the same envelope { code view { ... } }:\n",
    "  family   { sessionFamily { code view { sessionId revision terminal link\n",
    "             child { ordinal attempt phase terminal } } } }\n",
    "  result   { sessionResult { code view { sessionId revision terminal status } } }\n",
    "  progress { sessionProgress { code view { sessionId revision terminal\n",
    "             engine { engineRevision attempts receipts allowanceUsed allowanceLeft } } } }\n",
    "One root field without arguments and a document of at most 8 KiB. Integers are\n",
    "decimal strings. terminal is the CLI cause or null. code is OK with a view, or\n",
    "one of MISSING, CORRUPT, MIXED, STALE, UNMONITORED, POLICY, UNSUPPORTED, LIMIT\n",
    "and IO with a null view. Result reports receipt status only and promises no\n",
    "result blob or export. No prompt, path, digest or payload is ever returned. An\n",
    "admission, allocation or settlement failure answers with a GraphQL error and\n",
    "null data, with no read detail.\n",
])
QUERIES = {
    "family": "{ sessionFamily { code view { sessionId revision terminal link child { ordinal attempt phase terminal } } } }",
    "result": "{ sessionResult { code view { sessionId revision terminal status } } }",
    "progress": "{ sessionProgress { code view { sessionId revision terminal engine { engineRevision attempts receipts allowanceUsed allowanceLeft } } } }",
}
FIELDS = {"family": "sessionFamily", "result": "sessionResult", "progress": "sessionProgress"}
TYPED = {"MISSING", "CORRUPT", "MIXED", "STALE", "UNMONITORED", "POLICY", "UNSUPPORTED", "LIMIT", "IO"}
SINGLETON = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": PROMPT_SENTINEL}, {"id": "copy", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "end", "nodeId": "copy"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "end"}}],
}
PARENT = {"format": "noko-local-v1", "id": "parent", "entryStepId": "a",
          "nodes": [{"id": "lit", "kind": "literal", "text": "seed"}, {"id": "p", "kind": "pass"}],
          "steps": [{"id": "a", "nodeId": "lit"}, {"id": "b", "nodeId": "p"}, {"id": "c", "nodeId": "p"}],
          "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}},
                          {"fromStepId": "b", "target": {"kind": "local", "toStepId": "c"}}]}
CHILD = {"format": "noko-local-v1", "id": "child", "entryStepId": "a",
         "nodes": [{"id": "p", "kind": "pass"}, {"id": "lit", "kind": "literal", "text": "child-sink"}],
         "steps": [{"id": "a", "nodeId": "p"}, {"id": "b", "nodeId": "lit"}],
         "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}}]}
PROVIDER = (ROOT / "tests" / "run_progress" / "provider.py").read_text()

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(os.path.realpath(tempfile.mkdtemp(prefix="graphql-session-views.", dir=run_dir(ROOT))))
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
                seen[rel] = ("dir", st.st_mode & 0o7777, st.st_ino)
            else:
                seen[rel] = ("file", st.st_mode & 0o7777, st.st_ino, st.st_mtime_ns, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


def fixture_text(body):
    interpreter = sys.executable
    if len(interpreter) < 100 and not any(ch.isspace() for ch in interpreter):
        return f"#!{interpreter}\n{body}"
    if any(ch in interpreter for ch in '"\\$`\n'):
        raise SystemExit("interpreter path cannot be quoted safely for the fixture header")
    return f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"\n{body}'


class Fixtures:
    """Stores for one binary: a singleton, a family and a monitored run, plus their reopened CLI values."""

    def __init__(self, binary):
        self.binary = binary
        self.dir = Path(tempfile.mkdtemp(prefix=f"suite-{binary.parent.name}.", dir=RUN))
        self.stores = {}

    def store(self, name):
        path = self.dir / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def singleton(self):
        store = self.store("singleton")
        wf = self.dir / "singleton.json"
        wf.write_text(json.dumps(SINGLETON))
        code, _, err = cli(self.binary, ["workflow", "run", "--store", store, "--run-id", 7, wf])
        check(code == 0 and err == "", f"singleton run: {code} {err!r}")
        return store, 7

    def family(self):
        store = self.store("family")
        parent, child = self.dir / "parent.json", self.dir / "child.json"
        parent.write_text(json.dumps(PARENT))
        child.write_text(json.dumps(CHILD))
        code, _, err = cli(self.binary, ["workflow", "run-child", "--store", store, "--run-id", 8, "--max-steps", 6, parent, child])
        check(code == 0, f"family run: {code} {err!r}")
        return store, 8

    def monitored(self):
        store = self.store("monitored")
        rec, wd, home, bindir = (self.dir / n for n in ("record", "wd", "home", "bin"))
        for d in (rec, wd, home, bindir):
            d.mkdir(mode=0o700)
        exe = bindir / "claude"
        exe.write_text(fixture_text(PROVIDER.replace("__RECORD__", str(rec))))
        exe.chmod(0o755)
        (rec / "plan-default").write_text("delta ok\neffect\nresult ok\n")
        wf = self.dir / "monitored.json"
        wf.write_text(json.dumps({
            "format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": PROMPT_SENTINEL}, {"id": "ag", "kind": "agent"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}}]}))
        code, _, err = cli(self.binary, ["workflow", "run", "--store", store, "--run-id", 9, "--max-steps", 4,
                                         "--deadline-ms", 60000, "--authorize-launch", "--claude", exe, "--workdir", wd,
                                         "--home", home, "--model", "m-1", "--stall-seconds", 3, "--max-replacements", 1, wf])
        check(code == 0, f"monitored run: {code} {err!r}")
        return store, 9


class Host:
    def __init__(self, binary, store, run_id, grant, token, tail=None):
        args = tail if tail is not None else ["workflow", "serve", "--session-views", str(run_id), "--store", str(store),
                                              "--once", "--allow", grant]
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

    def request(self, raw, timeout=15):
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

    def post(self, document=None, token=None, host=None, extra=(), body=None, auth=True):
        body = body if body is not None else json.dumps({"query": document})
        body = body if isinstance(body, bytes) else body.encode()
        lines = [b"POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}".encode(),
                 b"Content-Type: application/json", f"Content-Length: {len(body)}".encode()]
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


def token():
    return hashlib.sha256(os.urandom(32)).hexdigest()


def serve_once(binary, store, run_id, grant, send):
    host = Host(binary, store, run_id, grant, token())
    if not check(host.port is not None, f"no announced URL for {store.name}/{grant}: {host.line!r}"):
        host.finish(5)
        return None, None
    reply = host.post(send) if isinstance(send, str) else send(host)
    code, _, _ = host.finish()
    gone = False
    try:
        socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
    except OSError:
        gone = True
    check(code is not None, f"{store.name}/{grant}: the one-shot host never exited")
    check(gone, f"{store.name}/{grant}: the listener is still open after exit")
    LEAKS.append((host.token, (reply or b"").decode("utf-8", "replace")))
    # The documented bound: every response body is at most 64 KiB.
    check(len(parse(reply)[1].encode()) <= 65536, f"{store.name}/{grant}: response body exceeds 64 KiB")
    return reply, code


def view_of(binary, store, run_id, grant):
    """One authenticated read. Returns (envelope or None, raw body, exit code)."""
    before = tree(store)
    reply, code = serve_once(binary, store, run_id, grant, QUERIES[grant])
    status, body = parse(reply)
    check(tree(store) == before, f"{store.name}/{grant}: the store changed")
    if status != 200:
        return None, body, code
    data = json.loads(body)
    if "errors" in data or not data.get("data"):
        return None, body, code
    return data["data"][FIELDS[grant]], body, code


def expected_family(binary, store, run_id):
    code, out, err = cli(binary, ["session", "family", run_id, "--store", store, "--output", "json"])
    check(code == 0, f"session family {store.name}: {code} {err!r}")
    return json.loads(out)["rows"]


def expected_status(binary, store, run_id):
    code, out, err = cli(binary, ["session", "status", run_id, "--store", store, "--output", "json"])
    check(code == 0, f"session status {store.name}: {code} {err!r}")
    return json.loads(out)["session"]


def parity(binary, fx):
    singleton, sid = fx.singleton()
    family, fid = fx.family()
    monitored, mid = fx.monitored()

    # Family grant against the reopened CLI rows.
    for store, run_id in ((singleton, sid), (family, fid)):
        rows = expected_family(binary, store, run_id)
        root = rows[0]
        env, body, code = view_of(binary, store, run_id, "family")
        check(code == 0 and env is not None and env["code"] == "OK" and env["view"] is not None, f"family {store.name}: {body}")
        if not env or not env["view"]:
            continue
        view = env["view"]
        check(view["sessionId"] == root["sessionId"] and view["revision"] == root["revision"], f"family {store.name}: id or revision differs")
        check(view["terminal"] == root["terminal"] and view["link"] == root["link"], f"family {store.name}: terminal or link differs")
        if len(rows) > 1:
            child = rows[1]
            want = {k: child[k] for k in ("ordinal", "attempt", "phase", "terminal")}
            check(view["child"] == want, f"family {store.name}: child differs {view['child']} {want}")
        else:
            check(view["child"] is None, f"family {store.name}: unexpected child")
        check(set(view) == {"sessionId", "revision", "terminal", "link", "child"}, f"family {store.name}: extra keys")
        check("digest" not in body and "definition" not in body, f"family {store.name}: private fields leaked")
    # A settled family has a child past the reserved phase. The singleton has none.
    fam_env, _, _ = view_of(binary, family, fid, "family")
    check(bool(fam_env and fam_env["view"] and fam_env["view"]["child"] and fam_env["view"]["link"] == "consumed"), "family run shows a consumed child")
    single_env, _, _ = view_of(binary, singleton, sid, "family")
    check(bool(single_env and single_env["view"] and single_env["view"]["link"] is None and single_env["view"]["child"] is None), "singleton has a null link and child")

    # Result grant: receipt status only.
    for store, run_id in ((singleton, sid), (family, fid), (monitored, mid)):
        if store is family:
            # session status reads singleton receipts only. A family root comes from the family rows.
            status = expected_family(binary, store, run_id)[0]
            cause = status["terminal"]
        else:
            status = expected_status(binary, store, run_id)
            cause = status["terminal"]["cause"] if status.get("terminal") else None
        env, body, code = view_of(binary, store, run_id, "result")
        check(code == 0 and env is not None and env["code"] == "OK", f"result {store.name}: {body}")
        if not env or not env["view"]:
            continue
        want = "pending" if cause is None else ("succeeded" if cause == "succeeded" else "failed")
        check(env["view"] == {"sessionId": status["sessionId"], "revision": status["revision"], "terminal": cause, "status": want},
              f"result {store.name}: {env['view']} differs from {status}")
        for word in ("digest", "blob", "export", "path", "source", "answer"):
            check(word not in body.lower(), f"result {store.name}: {word} in the response")

    # Progress grant: a monitored chain has an engine, an ordinary run is UNMONITORED.
    env, body, code = view_of(binary, monitored, mid, "progress")
    check(code == 0 and env is not None and env["code"] == "OK" and env["view"] is not None, f"progress monitored: {body}")
    if env and env["view"]:
        view, engine = env["view"], env["view"]["engine"]
        check(view["sessionId"] == str(mid) and view["terminal"] == "succeeded", f"progress monitored: {view}")
        check(engine is not None and all(re.fullmatch(r"0|[1-9][0-9]*", v) for v in engine.values()), f"progress engine decimals: {engine}")
        if engine:
            check(int(engine["engineRevision"]) >= 1 and int(engine["attempts"]) >= 1, f"progress engine counts: {engine}")
            check(int(engine["allowanceUsed"]) + int(engine["allowanceLeft"]) == 1, f"progress allowance: {engine}")
    for store, run_id in ((singleton, sid), (family, fid)):
        env, body, code = view_of(binary, store, run_id, "progress")
        # A family journal is not a monitored singleton and never downgrades to one.
        refused = env is not None and env["code"] in TYPED and env["view"] is None
        check(code == 0 and refused, f"progress {store.name}: expected a typed refusal: {body}")
    env, _, _ = view_of(binary, singleton, sid, "progress")
    check(bool(env) and env["code"] == "UNMONITORED", f"ordinary run progress is UNMONITORED: {env}")
    return singleton, sid, family, fid, monitored, mid


def refusals(binary, fx, singleton, sid, family, fid, monitored, mid):
    def copy(name, source):
        target = fx.dir / name
        shutil.copytree(source, target, symlinks=True)
        return target

    # A run that was never created.
    for grant in FIELDS:
        env, body, code = view_of(binary, singleton, 99, grant)
        check(code == 0 and env is not None and env["code"] == "MISSING" and env["view"] is None, f"missing run {grant}: {body}")

    def host(store, run_id):
        return store / ("h-%016x" % run_id)

    def damage_receipt(store, run_id):
        path = host(store, run_id) / "receipt"
        data = bytearray(path.read_bytes())
        data[len(data) // 2] ^= 1
        path.write_bytes(bytes(data))

    def truncate_receipt(store, run_id):
        path = host(store, run_id) / "receipt"
        path.write_bytes(path.read_bytes()[:-1])

    def remove_receipt(store, run_id):
        (host(store, run_id) / "receipt").unlink()

    def symlink_receipt(store, run_id):
        path = host(store, run_id) / "receipt"
        real = host(store, run_id) / "receipt.real"
        path.rename(real)
        os.symlink(real, path)

    def unsafe_root(store, run_id):
        os.chmod(store, 0o755)

    for name, damage, expect in (("flipped", damage_receipt, {"CORRUPT", "MIXED"}), ("truncated", truncate_receipt, {"CORRUPT"}),
                                 ("absent", remove_receipt, {"MISSING"}), ("symlink", symlink_receipt, {"POLICY"}),
                                 ("unsafe", unsafe_root, {"POLICY"})):
        for grant in ("family", "result"):
            store = copy(f"broken-{name}-{grant}", singleton)
            damage(store, sid)
            code_cli, out, err = cli(binary, ["session", "status", sid, "--store", store, "--output", "json"])
            check(code_cli == 1 and out == "", f"{name}: the CLI also refuses: {code_cli} {err!r}")
            before = tree(store)
            env, body, code = view_of(binary, store, sid, grant)
            check(code == 0 and env is not None and env["view"] is None and env["code"] in TYPED, f"{name}/{grant}: typed refusal with null view: {body}")
            if env:
                check(env["code"] in expect, f"{name}/{grant}: code {env['code']} not in {sorted(expect)}")
            check(tree(store) == before, f"{name}/{grant}: a refused read changed the store")
            check(str(store) not in body and str(RUN) not in body and not re.search(r'"sessionId"\s*:\s*"', body), f"{name}/{grant}: detail or data leaked")

    # Damaged family files keep the code of the check that detects them.
    def absent(path):
        path.unlink()

    def linked(path):
        real = path.with_name(path.name + ".real")
        path.rename(real)
        os.symlink(real, path)

    def short(path):
        os.truncate(path, path.stat().st_size - 1)

    for file in ("fbind", "frcpt"):
        for name, damage, expect in (("absent", absent, "MISSING"), ("symlink", linked, "POLICY"), ("truncated", short, "CORRUPT")):
            for grant in ("family", "result"):
                store = copy(f"family-{file}-{name}-{grant}", family)
                damage(host(store, fid) / file)
                before = tree(store)
                env, body, code = view_of(binary, store, fid, grant)
                check(code == 0 and env is not None and env["view"] is None and env["code"] == expect,
                      f"family {file} {name}/{grant}: {body}")
                check(tree(store) == before, f"family {file} {name}/{grant}: the store changed")

    # Monitored damage for the progress grant.
    def monitor_file(store):
        return host(store, mid) / "monitor"

    def evidence_files(store):
        return sorted(host(store, mid).glob("e-*"))

    cases = []
    cases.append(("manifest-missing", lambda s: monitor_file(s).unlink(), {"MISSING"}))
    cases.append(("manifest-flipped", lambda s: monitor_file(s).write_bytes(bytes(b ^ (1 if i == 40 else 0) for i, b in enumerate(monitor_file(s).read_bytes()))), {"CORRUPT", "MIXED"}))
    cases.append(("evidence-missing", lambda s: evidence_files(s)[0].unlink(), {"MISSING", "STALE"}))
    cases.append(("evidence-flipped", lambda s: evidence_files(s)[0].write_bytes(bytes(b ^ (1 if i == 40 else 0) for i, b in enumerate(evidence_files(s)[0].read_bytes()))), {"CORRUPT", "STALE", "MIXED"}))
    for name, damage, expect in cases:
        store = copy(f"broken-{name}", monitored)
        damage(store)
        before = tree(store)
        env, body, code = view_of(binary, store, mid, "progress")
        check(code == 0 and env is not None and env["view"] is None and env["code"] in expect, f"{name}: {env} {body[:200]}")
        check(tree(store) == before, f"{name}: the store changed")
    # A stray manifest beside an ordinary run is a mixed layout.
    stray = copy("stray-manifest", singleton)
    shutil.copy(monitor_file(monitored), host(stray, sid) / "monitor")
    env, body, code = view_of(binary, stray, sid, "progress")
    check(env is not None and env["code"] == "MIXED" and env["view"] is None, f"stray manifest: {body}")


def isolation(binary, singleton, sid):
    good = QUERIES["family"]
    documents = {
        "other grant": QUERIES["result"],
        "third grant": QUERIES["progress"],
        "status root": "{ sessionStatus { sessionId } }",
        "mutation": "mutation { sessionFamily { code } }",
        "subscription": "subscription { sessionFamily { code } }",
        "id argument": "{ sessionFamily(id: 9) { code } }",
        "path argument": '{ sessionFamily(path: "/etc/passwd") { code } }',
        "private field": "{ sessionFamily { code view { digest } } }",
        "prompt field": "{ sessionFamily { code view { prompt } } }",
        "second root": "{ sessionFamily { code } sessionResult { code } }",
        "forbidden first": "{ sessionResult { code } sessionFamily { code } }",
        "repeated root": "{ sessionFamily { code } sessionFamily { code } }",
        "alias of other root": "{ sessionFamily: sessionResult { code } }",
        "alias amplification": "{ " + " ".join(f"a{i}: sessionFamily {{ code }}" for i in range(40)) + " }",
        "introspection": "{ __schema { types { name } } }",
        "oversized document": good + " " * 8300,
    }
    for name, document in documents.items():
        before = tree(singleton)
        reply, code = serve_once(binary, singleton, sid, "family", document)
        status, body = parse(reply)
        check(not re.search(r'"sessionId"\s*:\s*"', body), f"{name}: data in a rejected response: {body[:200]}")
        check(status != 200 or "errors" in body, f"{name}: HTTP 200 without errors")
        check(code in (0, 1), f"{name}: exit {code}")
        check(tree(singleton) == before, f"{name}: the store changed")

    hostile = {
        "wrong bearer": lambda h: h.post(good, token="0" * 64),
        "missing bearer": lambda h: h.post(good, auth=False),
        "duplicate bearer": lambda h: h.post(good, extra=[f"Authorization: Bearer {h.token}"]),
        "wrong host": lambda h: h.post(good, host="localhost:%d" % h.port),
        "duplicate host": lambda h: h.post(good, extra=["Host: 127.0.0.1:%d" % h.port]),
        "malformed framing": lambda h: h.request(b"\x00\x01garbage\r\n\r\n"),
        "bad method": lambda h: h.request(b"GET /graphql HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n" % h.port),
        "oversized body": lambda h: h.post(body=b"x" * 40000),
        "bad json": lambda h: h.post(body="{not json"),
    }
    for name, send in hostile.items():
        before = tree(singleton)
        reply, code = serve_once(binary, singleton, sid, "family", send)
        status, body = parse(reply)
        check(not re.search(r'"sessionId"\s*:\s*"', body), f"{name}: data in a rejected response: {body[:200]}")
        check(status != 200 or "errors" in body, f"{name}: HTTP 200 without errors")
        check(code in (0, 1), f"{name}: exit {code}")
        check(tree(singleton) == before, f"{name}: the store changed")
    # A credential minted for one host never opens another.
    host_a = Host(binary, singleton, sid, "family", token())
    reply = host_a.post(good, token=token())
    check(parse(reply)[0] == 401, "foreign credential accepted")
    host_a.finish()


def discovery(binary):
    code, out, err = cli(binary, ["workflow", "serve", "--session-views", "--help"], stdin=None)
    check((code, out, err) == (0, HELP_ORACLE, ""), "mode help differs from the independent oracle")
    bad_forms = (
        ["--session-views"], ["--session-views", "7"], ["--session-views", "7", "--store", "/x", "--once"],
        ["--session-views", "7", "--store", "/x", "--allow", "family", "--once"],
        ["--session-views", "07", "--store", "/x", "--once", "--allow", "family"],
        ["--session-views", "0", "--store", "/x", "--once", "--allow", "family"],
        ["--session-views", "7", "--store", "x", "--once", "--allow", "family"],
        ["--session-views", "7", "--store", "/x", "--once", "--allow", "all"],
        ["--session-views", "7", "--store", "/x", "--once", "--allow", "family", "--allow", "result"],
        ["--session-views", "7", "--store", "/x", "--once", "--allow", "family", "--once"],
        ["--session-views", "7", "--store", "/x", "--once", "--allow", "family", "--events"],
        ["--session-views", "--help", "7"],
    )
    for bad in bad_forms:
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
        check(code == 2 and stdout == b"" and stderr.decode() == USAGE, f"invalid form {bad}: exit {code} {stdout!r} {stderr!r}")


def suite(binary):
    print(f"== {binary.parent.name}/{binary.name}", flush=True)
    discovery(binary)
    fx = Fixtures(binary)
    singleton, sid, family, fid, monitored, mid = parity(binary, fx)
    refusals(binary, fx, singleton, sid, family, fid, monitored, mid)
    isolation(binary, singleton, sid)


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    try:
        for binary in binaries:
            suite(Path(binary).resolve())
        for secret, text in LEAKS:
            check(secret not in text and PROMPT_SENTINEL not in text, "a secret or prompt sentinel reached a response or log")
    finally:
        print(f"checked={CHECKED[0]} failures={len(FAILURES)} scratch={RUN}", flush=True)
    if FAILURES:
        print("FAILED:", *FAILURES, sep="\n  ")
        return 1
    print("graphql session views acceptance ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
