#!/usr/bin/env python3
"""Gate for `noko events emit` and `noko events serve`.

Run through `.raven/raven builds run -- python -B tests/events_emit_serve/check.py`
so RAVEN_RUN_DIR names private scratch. Stages are package boundaries, the Lean
proof with a failure control, the Quint model with named runs and simulation,
production replay with targeted mutants, native tests in both builds and real
debug and speed executables driven over private files and owned loopback
sockets. Standard library only.
"""
import atexit
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "eventsserve"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if not __debug__:
    sys.exit("assertions are required")
os.chdir(ROOT)
# Parent directories created by the fixtures must not be writable by others.
os.umask(0o077)


def private_run_dir():
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


RUN = run_dir(ROOT) / "events-emit-serve-check"
RUN.mkdir()
PRIVATE = private_run_dir()
CHILD_ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout, env=CHILD_ENV)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        print(out.decode("utf-8", "replace")[-4000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# ---------------------------------------------------------------------------
# CLI and loopback fixtures
# ---------------------------------------------------------------------------

def mkdir(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path, 0o700)
    return path


def put(path, data, mode=0o600):
    if os.path.lexists(path):
        os.unlink(path)
    path.write_bytes(data.encode() if isinstance(data, str) else data)
    os.chmod(path, mode)


def compact(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True).encode()


def tree(*bases):
    rows = []
    for base in bases:
        for folder, names, files in os.walk(base):
            for name in sorted(names + files):
                path = os.path.join(folder, name)
                st = os.lstat(path)
                digest = ""
                if name in files:
                    with open(path, "rb") as handle:
                        digest = hashlib.sha256(handle.read()).hexdigest()
                rows.append((path, st.st_mode, digest))
    return sorted(rows)


def receipt_id(source, event, rule):
    digest = hashlib.sha256()
    for part in (source, event, rule):
        digest.update(len(part.encode()).to_bytes(8, "big") + part.encode())
    return "evt-" + digest.hexdigest()[:32]


class Fixture:
    number = 0

    def __init__(self, binary, label, rules=None):
        Fixture.number += 1
        self.binary = binary
        self.job = mkdir(PRIVATE / f"{Fixture.number:03d}-{label}")
        self.home = mkdir(self.job / "home")
        self.base = mkdir(self.home / ".noko" / "nokoapp")
        self.events = mkdir(self.base / "events")
        self.project = mkdir(self.job / "project")
        self.config = mkdir(self.project / ".noko")
        self.store = mkdir(self.job / "store")
        self.tmp = mkdir(self.job / "tmp")
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(self.tmp), "TMP": str(self.tmp),
                    "TEMP": str(self.tmp), "NOKO_CATALOG_CONFIG": str(self.config),
                    "NOKO_CATALOG_STORE": str(self.store), "NOKO_CATALOG_PROJECT": str(self.project)}
        if rules is None:
            rules = [self.rule("r1", "local-demo")]
        put(self.events / "events.json",
            compact({"sources": [{"kind": "webhook", "id": "hook"}], "rules": rules}))
        self.seed("local-demo")

    @staticmethod
    def rule(ident, workflow, template=None):
        return {"id": ident, "source": "hook", "workflow": workflow,
                "input_template": {} if template is None else template}

    def command(self, *args):
        done = subprocess.run([self.binary, *args], cwd=self.project, env=self.env, capture_output=True,
                              stdin=subprocess.DEVNULL, timeout=120)
        return done.returncode, done.stdout, done.stderr

    def catalog(self, *args):
        code, out, err = self.command("workflow", "catalog", *args)
        assert code == 0, (args[:2], code, err[:300])
        return out

    def seed(self, ident):
        self.catalog("init")
        put(self.project / f"{ident}.json", compact({
            "format": "noko-local-v1", "id": ident, "entryStepId": "s",
            "nodes": [{"id": "n", "kind": "literal", "text": "hi"}], "steps": [{"id": "s", "nodeId": "n"}],
            "transitions": []}))
        self.catalog("import", ident, f"{ident}.json", "--request", secrets.token_hex(16), "--reason", "fixture")

    def payload(self, name, value):
        path = self.job / name
        put(path, value if isinstance(value, (bytes, str)) else compact(value))
        return str(path)

    def emit(self, *args):
        return self.command("events", "emit", "hook", *args)

    @property
    def log(self):
        return self.events / "receipts.jsonl"


def emit_fixtures(binary):
    fx = Fixture(binary, "emit")
    event = fx.payload("event.json", {"eventId": "e1", "n": 1})
    code, out, err = fx.emit("--event-file", event)
    assert code == 0 and err == b"", (code, out, err)
    rows = json.loads(out)
    assert len(rows) == 1 and rows[0]["duplicate"] is False, rows
    assert rows[0]["outcome"]["kind"] == "dispatched", rows
    assert rows[0]["receipt_id"] == receipt_id("hook", "e1", "r1"), rows
    assert rows[0]["envelope"]["payload"] == {"eventId": "e1", "n": 1}, rows
    before = fx.log.read_bytes()

    # A second process suppresses the same event and appends nothing.
    code, out, err = fx.emit("--file", event, "--output", "jsonl")
    assert code == 0, (code, out, err)
    again = [json.loads(line) for line in out.splitlines()]
    assert again[0]["duplicate"] is True and again[0]["outcome"] == rows[0]["outcome"], again
    assert fx.log.read_bytes() == before

    code, out, err = fx.command("events", "list", "--local-root", str(fx.base), "--output", "json")
    assert code == 0 and json.loads(out)["events"][0]["receipt_id"] == rows[0]["receipt_id"], (code, out, err)

    for name, value, reason in (
            ("other.json", {"source_id": "other", "event_id": "x", "occurred_at": 1, "payload": {}},
             b"event source does not match"),
            ("bad.json", b"{", b"invalid event payload"),
            ("empty.json", {"source_id": "hook", "event_id": "", "occurred_at": 1, "payload": {}},
             b"event_id must not be empty")):
        code, out, err = fx.emit("--event-file", fx.payload(name, value))
        assert code == 1 and out == b"" and reason in err, (name, code, out, err)
        assert fx.log.read_bytes() == before, name
    code, out, err = fx.command("events", "emit", "nosuch", "--event-file", event)
    assert code == 1 and out == b"" and b"source not found" in err, (code, out, err)
    code, out, err = fx.emit()
    assert code == 1 and b"--event-file is required" in err, (code, out, err)

    good = fx.payload("scenario.json", {"mode": "strict", "nodes": {"n": [{"output": "x"}]}})
    bad = fx.payload("broken.json", {"mode": "loose", "nodes": {}})
    fresh = fx.payload("fresh.json", {"eventId": "e2"})
    code, out, err = fx.emit("--event-file", fresh, "--mock-scenario", bad, "--dry-run")
    assert code == 1 and out == b"" and b"invalid mock scenario" in err, (code, out, err)
    assert fx.log.read_bytes() == before

    stores = tree(fx.store, fx.config)
    code, out, err = fx.emit("--event-file", fresh, "--mock-scenario", good, "--dry-run")
    assert code == 0, (code, out, err)
    assert json.loads(out)[0]["outcome"] == {"kind": "skipped", "reason": "read-only"}, out
    assert tree(fx.store, fx.config) == stores

    # A missing workflow and a missing template field fail the rule, not the command.
    for label, rules, reason in (
            ("missing", [Fixture.rule("r1", "absent-flow")], "workflow not found"),
            ("template", [Fixture.rule("r1", "local-demo", {"a": "{{ event.payload.gone }}"})],
             "invalid input template")):
        other = Fixture(binary, label, rules)
        code, out, err = other.emit("--event-file", other.payload("event.json", {"eventId": "e1"}))
        assert code == 0 and json.loads(out)[0]["outcome"] == {"kind": "failed", "reason": reason}, (code, out, err)


class Server:
    def __init__(self, fx, *args, stdin=subprocess.DEVNULL):
        self.process = subprocess.Popen([fx.binary, "events", "serve", *args], cwd=fx.project, env=fx.env,
                                        stdin=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        ready, _, _ = select.select([self.process.stderr], [], [], 60)
        assert ready, "the listener did not become ready"
        line = self.process.stderr.readline()
        info = json.loads(line)
        assert info["ready"] is True and info["host"] == "127.0.0.1", info
        assert re.fullmatch("[0-9a-f]{64}", info["probe_token"]), info
        self.port, self.token = info["port"], info["probe_token"]

    def request(self, method, path, body=None, token=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        try:
            sent = {"Content-Type": "application/json", "Authorization": f"Bearer {token or self.token}"}
            sent.update(headers or {})
            connection.request(method, path, body=body, headers=sent)
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()

    def event(self, ident):
        return self.request("POST", "/events/emit", compact({"source_id": "hook", "event_id": ident, "payload": {}}))

    def finish(self, code=0):
        out, err = self.process.communicate(timeout=60)
        assert self.process.returncode == code, (self.process.returncode, out, err)
        assert out == (b'{"stopped":true}\n' if code == 0 else b""), (out, err)
        return err

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait()


def serve_fixtures(binary):
    fx = Fixture(binary, "serve")
    server = Server(fx, "--limit", "3")
    try:
        assert server.request("GET", "/healthz") == (200, {"ok": True})
        assert server.request("POST", "/events/emit", b"{}", token="0" * 64)[0] == 401
        assert server.request("POST", "/events/emit", b"{}", headers={"Origin": "http://example.invalid"})[0] == 403
        assert server.request("POST", "/events/emit", b"{")[0] == 400
        assert server.request("POST", "/events/emit",
                              compact({"source_id": "no", "payload": {}})) == (400, {"error": "unknown_source"})
        assert server.request("POST", "/graphql", b" " * 65537)[0] == 413
        assert server.request("GET", "/nosuch")[0] == 404
        assert server.request("GET", "/graphql")[0] == 405
        assert server.request("POST", "/events/emit", b"{}", headers={"Content-Type": "text/plain"})[0] == 415
        mutation = compact({"query": "mutation { eventsServeStatus { readOnly } }"})
        status, reply = server.request("POST", "/graphql", mutation)
        assert "errors" in reply and not reply.get("data"), (status, reply)
        query = compact({"query": "{ eventsServeStatus { readOnly limitRemaining processedCount sourceCount ruleCount } }"})
        status, reply = server.request("POST", "/graphql", query)
        assert status == 200 and reply["data"]["eventsServeStatus"] == {
            "readOnly": False, "limitRemaining": 3, "processedCount": 0, "sourceCount": 1, "ruleCount": 1}, reply
        status, reply = server.request("POST", "/graphql", compact({"query": "{ eventSources { id kind } }"}))
        assert status == 200 and reply["data"]["eventSources"] == [{"id": "hook", "kind": "webhook"}], reply

        status, reply = server.event("s1")
        assert status == 200 and reply["remaining"] == 2 and reply["suppressed"] is False, reply
        assert reply["receipts"][0]["outcome"]["kind"] == "dispatched", reply
        status, reply = server.event("s1")
        assert status == 200 and reply["remaining"] == 1 and reply["suppressed"] is True, reply
        assert reply["receipts"][0]["duplicate"] is True, reply
        status, reply = server.event("s2")
        assert status == 200 and reply["remaining"] == 0, reply
        server.finish()
    finally:
        server.close()
    assert len(fx.log.read_bytes().splitlines()) == 2

    for flag in ("--read-only", "--dry-run"):
        fx = Fixture(binary, "quiet")
        before = tree(fx.home, fx.store, fx.config)
        server = Server(fx, flag, "--limit", "2")
        try:
            for remaining in (1, 0):
                status, reply = server.event("q1")
                assert status == 200 and reply["remaining"] == remaining and reply["suppressed"] is True, reply
                assert reply["receipts"][0]["outcome"] == {"kind": "skipped", "reason": "read-only"}, reply
            server.finish()
        finally:
            server.close()
        assert tree(fx.home, fx.store, fx.config) == before, flag
        assert list(fx.tmp.iterdir()) == [], "the temporary store remains"

    for sig in (signal.SIGINT, signal.SIGTERM):
        fx = Fixture(binary, "cancel")
        server = Server(fx)
        try:
            server.process.send_signal(sig)
            server.finish()
        finally:
            server.close()

    fx = Fixture(binary, "channel")
    code, out, err = fx.command("events", "serve", "--runtime-environment-channel", "file")
    assert code == 1 and out == b"" and b"invalid runtime environment channel" in err, (code, out, err)
    server = Server(fx, "--runtime-environment-channel", "stdin", stdin=subprocess.PIPE)
    try:
        server.process.stdin.write(b'{"generation":1,"values":{"A":"secret-value"}}\n')
        server.process.stdin.flush()
        assert server.request("GET", "/healthz")[0] == 200
        # A repeated generation is refused and ends the listener.
        server.process.stdin.write(b'{"generation":1,"values":{}}\n')
        server.process.stdin.flush()
        server.process.wait(timeout=60)
        assert server.process.returncode == 1
        assert server.process.stdout.read() == b""
        assert b"secret-value" not in server.process.stderr.read()
    finally:
        server.close()


def seed_parameterized(fx, ident):
    put(fx.project / f"{ident}.json", compact({
        "format": "noko-plan-1", "id": ident, "entryStepId": "s",
        "parameters": [{"name": "p", "type": "text"}],
        "nodes": [{"id": "n", "kind": "literal", "text": {"param": "p"}}], "steps": [{"id": "s", "nodeId": "n"}],
        "transitions": []}))
    fx.catalog("import", ident, f"{ident}.json", "--request", secrets.token_hex(16), "--reason", "fixture",
               "--param", "p=seed")


def binding_fixtures(binary):
    # The parameter has no default, so only a bound template value lets the run dispatch.
    for label, template, reason in (
            ("bound", {"p": "{{ event.payload.word }}"}, None),
            ("unbound", {}, "workflow admission failed"),
            ("overflow", {f"k{i}": "v" for i in range(65)}, "invalid input template")):
        fx = Fixture(binary, label, [Fixture.rule("r1", "param-flow", template)])
        seed_parameterized(fx, "param-flow")
        code, out, err = fx.emit("--event-file", fx.payload("event.json", {"eventId": "e1", "word": "hello"}))
        assert code == 0, (label, code, out, err)
        got = json.loads(out)[0]["outcome"]
        if reason is None:
            assert got["kind"] == "dispatched", (label, got)
        else:
            assert got == {"kind": "failed", "reason": reason}, (label, got)


def scope_fixtures(binary):
    # The catalog configuration is the project one, so only the user scope is refused.
    for scope, admitted in (("project", True), ("auto", True), ("all", True), ("user", False)):
        fx = Fixture(binary, f"scope-{scope}")
        code, out, err = fx.emit("--event-file", fx.payload("event.json", {"eventId": "e1"}), "--scope", scope)
        assert code == 0, (scope, code, out, err)
        got = json.loads(out)[0]["outcome"]
        if admitted:
            assert got["kind"] == "dispatched", (scope, got)
        else:
            assert got == {"kind": "failed", "reason": "scope not admitted"}, (scope, got)
    fx = Fixture(binary, "scope-invalid")
    code, out, err = fx.emit("--scope", "nope")
    assert code == 2 and out == b"" and b"invalid scope" in err, (code, out, err)
    assert not fx.log.exists()


def channel_fixtures(binary):
    # Increasing generations are accepted and end of input does not stop the listener.
    fx = Fixture(binary, "channel-eof")
    server = Server(fx, "--runtime-environment-channel", "stdin", stdin=subprocess.PIPE)
    try:
        server.process.stdin.write(b'{"generation":1,"values":{"A":"1"}}\n{"generation":2,"values":{"A":null}}\n')
        server.process.stdin.close()
        server.process.stdin = None
        for _ in range(3):
            assert server.request("GET", "/healthz") == (200, {"ok": True})
        assert server.process.poll() is None
        server.process.send_signal(signal.SIGTERM)
        server.finish()
    finally:
        server.close()


def regression_probes(binary):
    fx = Fixture(binary, "regression")
    code, out, _ = fx.command("events", "--help")
    assert code == 0 and b"Usage: noko events <command>" in out, out
    code, out, _ = fx.command("events", "validate", "--help")
    assert code == 0 and out.startswith(b"Usage: noko events validate"), out
    code, out, err = fx.command("events", "receive", "--event", "emit")
    assert code == 2 and b"noko: error: usage" in err, (code, out, err)
    assert not fx.log.exists()
    for tail, usage in ((("schedules", "--help"), b"Usage: noko events schedules"),
                        (("list", "--help"), b"Usage: noko events {list|replies}")):
        code, out, err = fx.command("events", *tail)
        assert code == 0 and out.startswith(usage), (tail, code, out, err)


# ---------------------------------------------------------------------------
# Gate stages
# ---------------------------------------------------------------------------

# 1. Package ownership and boundaries.
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    text = source.read_text()
    for imp in IMPORT.findall(text):
        require(imp.startswith(("core:", "base:")), f"pure package {source.name} imports {imp}")
        require(not imp.startswith(("core:os", "core:net", "core:sys", "core:time")), f"{source.name} imports {imp}")
    require(re.search(r"^\s*foreign\b", text, re.M) is None, f"{source.name} has a foreign declaration")
FORBIDDEN = ["odin/eventstore", "odin/cmd", "odin/operator", "odin/runhost", "odin/runstore", "odin/catalog",
             "vendor/soko", "vendor/miko", "vendor/odin-graphql"]
run("deps-pure", ["python", "-B", DEPS, "odin/eventsserve",
                  *[item for name in FORBIDDEN for item in ("--forbid", name)]])
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/eventsserve", "--require",
                     "odin/eventstore", "--require", "odin/hookintake"])

# 2. Lean with an axiom audit and a failure control.
proof = PKG / "proofs" / "EventsServe.lean"
ok, out = run("lean", [".raven/raven", "lean", "prove", proof.relative_to(ROOT)])
require("warning:" not in out.lower() and "sorryAx" not in out, "the Lean log has warnings or sorryAx")
for used in re.findall(r"depends on axioms: \[([^\]]*)\]", out):
    extra = {a.strip() for a in used.split(",")} - {"propext", "Classical.choice", "Quot.sound"}
    require(not extra, f"unexpected axioms {sorted(extra)}")
text = proof.read_text()
for banned in ("sorry", "axiom", "native_decide", "admit"):
    require(re.search(rf"^\s*{banned}\b", text, re.M) is None, f"EventsServe.lean uses {banned}")
for theorem in ("duplicate_emit_idempotent", "emit_repeat_preserves_log", "limit_step_decrements_both",
                "limit_exact_termination", "invalid_event_no_effect"):
    require(re.search(rf"^theorem {theorem}\b", text, re.M) is not None, f"the {theorem} theorem is missing")
    require(f"#print axioms {theorem}" in text, f"the {theorem} theorem has no axiom audit")
kept = "then ⟨log, true⟩"
require(text.count(kept) == 1, "the proof failure control lost its target")
broken = RUN / "Broken.lean"
broken.write_text(text.replace(kept, "then ⟨log ++ [k], true⟩"))
ok, out = run("lean-failure-control", [".raven/raven", "lean", "prove", broken], expect=(1,))
require(not ok or "error" in out, "the failure control failed for another reason")

# 3. Native tests in both builds with exact counts.
TESTS = re.compile(r"^@\(test\)\n(\w+) :: proc", re.M)


def declared(path):
    return TESTS.findall(path.read_text())


pure_names = [name for path in sorted(PKG.glob("*_test.odin")) for name in declared(path)]
host_names = (declared(ROOT / "odin/cmd/noko/events_darwin_test.odin")
              + declared(ROOT / "odin/cmd/noko/events_emit_serve_darwin_test.odin")
              + declared(ROOT / "odin/cmd/noko/events_status_darwin_test.odin"))
for mode in check_modes.select(("none", "speed")):
    for label, package, names, flags in (
            ("decisions", "odin/eventsserve", pure_names, []),
            ("host", "odin/cmd/noko", host_names,
             ["-define:ODIN_TEST_NAMES=" + ",".join(f"main.{n}" for n in host_names)])):
        ok, out = run(f"unit-{label}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}", ATTR,
                                               "-define:ODIN_TEST_THREADS=1",
                                               "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", *flags,
                                               f"-out:{RUN}/unit-{label}-{mode}"])
        require(bool(names) and re.search(rf"Finished {len(names)} tests?\b", out) is not None,
                f"unit-{label}-{mode} did not finish exactly {len(names)} tests")

# 4. Model.
spec = "odin/eventsserve/model.qnt"
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=2000", "--max-steps=20",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, out = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "20", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, out)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 5. Production replay and targeted mutants.
NAMED = ["emit", "duplicate", "mismatch", "malformed", "limit", "readonly", "emit_readonly", "cancel"]
MUTANTS = ["skipped_duplicate_check", "uncounted_suppressed", "late_stop", "admitted_mismatch"]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/eventsserve/replay", *check_modes.plain(), "-vet", ATTR, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    if require(all(p.is_file() for p in named), "a named trace is missing"):
        run("replay-named", [exe, *named])
        for mutant in MUTANTS:
            bad = RUN / f"replay-{mutant}"
            ok, _ = run(f"mutant-build-{mutant}", ["odin", "build", "odin/eventsserve/replay", *check_modes.plain(), "-vet", ATTR,
                                                   f"-define:EVENTSSERVE_MUTANT={mutant}", f"-out:{bad}"])
            if ok:
                run(f"mutant-rejected-{mutant}", [bad, *named], expect=(1,))
        run("replay-restored", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

# 6. Real executables.
for mode in check_modes.select(("none", "speed")):
    (RUN / mode).mkdir()
    out_path = RUN / mode / "noko"
    ok, _ = run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", f"-o:{mode}", ATTR, f"-out:{out_path}"])
    if not ok:
        continue
    for name, fixtures in (("emit", emit_fixtures), ("binding", binding_fixtures), ("scope", scope_fixtures),
                           ("serve", serve_fixtures), ("channel", channel_fixtures),
                           ("regression", regression_probes)):
        try:
            fixtures(str(out_path))
            print(f"ok   {name}-{mode}", flush=True)
        except (AssertionError, OSError, ValueError, KeyError, subprocess.TimeoutExpired,
                http.client.HTTPException) as exc:
            require(False, f"{name}-{mode}: {type(exc).__name__}: {exc}")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("events emit serve gate ok")
