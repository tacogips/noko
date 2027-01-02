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
import fcntl
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import sqlite3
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
import fault_controls  # noqa: E402
sys.path.append(str(ROOT / "tests"))
import owned  # noqa: E402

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


PROBE = len(sys.argv) == 4 and sys.argv[1] == "--redispatch-probe"
RUN = run_dir(ROOT) / (f"redispatch-{Path(sys.argv[2]).name}-{sys.argv[3]}" if PROBE else "events-emit-serve-check")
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
        if PROBE:
            print(f"{args!r} -> {done.returncode} {done.stdout!r} {done.stderr!r}", flush=True)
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
        owned.reap_at_exit(self.process)

        def ready(process):
            info = json.loads(owned.read_line(process.stderr, 60))
            assert info["ready"] is True and info["host"] == "127.0.0.1", info
            assert re.fullmatch("[0-9a-f]{64}", info["probe_token"]), info
            self.port, self.token = info["port"], info["probe_token"]

        owned.started(self.process, ready)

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

    def stop(self):
        self.process.send_signal(signal.SIGTERM)
        return self.finish()

    def close(self):
        owned.reap([self.process], grace=0.0)


def source_grant(fx, sources, grants, rules=None):
    configuration = compact({"sources": sources, "rules": rules or [Fixture.rule("r1", "local-demo")]})
    put(fx.events / "events.json", configuration)
    digest = hashlib.sha256(configuration).hexdigest()
    put(fx.events / "source-grants.json", compact({
        "version": 1, "grants": [dict(row, config_sha256=digest) for row in grants]}))


def source_fixtures(binary):
    fx = Fixture(binary, "source-file")
    assert fx.command("events", "serve", "--source-grants", "--help")[0] == 0
    assert fx.command("events", "emit", "hook", "--source-grants", "--help")[0] == 2
    source_grant(fx, [{"id": "hook", "kind": "file-change", "path": "Recordings"}],
                 [{"source_id": "hook", "adapter": "file-change", "path": "Recordings"}])
    mkdir(fx.events / "Recordings")
    code, _, error = fx.command("events", "serve", "--source-grants")
    assert code == 1 and b"offline source admission refused" in error
    watched = mkdir(fx.events / "watched")
    sample = watched / "sample"
    removed = watched / "a-removed"
    put(sample, b"original")
    put(removed, b"remove later")
    source_grant(fx, [{"id": "hook", "kind": "file-change", "path": "watched"}],
                 [{"source_id": "hook", "adapter": "file-change", "path": "watched"}])
    manual = Server(fx, "--limit", "1")
    try:
        assert manual.event("manual-control")[1]["receipts"][0]["outcome"]["kind"] == "dispatched"
        manual.finish()
    finally:
        manual.close()
    server = Server(fx, "--source-grants", "--limit", "1")
    try:
        source_wait(server, "silent file baseline",
                    lambda: source_state(fx, "hook").get("position", {}).get("generation") == 1)
        old = sample.stat()
        replacement = watched / "replacement"
        put(replacement, b"replaced")
        os.utime(replacement, ns=(old.st_atime_ns, old.st_mtime_ns))
        os.replace(replacement, sample)
        server.finish()
    finally:
        server.close()
    control, change = map(json.loads, fx.log.read_bytes().splitlines())
    assert control["event_id"] == "manual-control"
    assert change["envelope"]["payload"] == {"path": "sample"}, change
    assert change["rule_id"] == "r1" and change["outcome"]["kind"] == "dispatched", change

    # The unchanged replacement shares a scan with two real changes.
    same = watched / "temporary"
    put(same, sample.read_bytes())
    os.replace(same, sample)
    removed.unlink()
    put(watched / "z-added", b"new")
    server = Server(fx, "--source-grants", "--limit", "2")
    try:
        server.finish()
    finally:
        server.close()
    rows = list(map(json.loads, fx.log.read_bytes().splitlines()))
    assert [row["envelope"]["payload"]["path"] for row in rows[2:]] == ["a-removed", "z-added"]
    position = source_state(fx, "hook")["position"]
    assert position["generation"] == 3
    assert [entry[0] for entry in json.loads(position["inventory"])] == ["sample", "z-added"]

    server = Server(fx, "--source-grants")
    previous = fx.base / "previous-events"
    try:
        os.rename(fx.events, previous)
        fx.events.symlink_to(previous)
        put(previous / "watched" / "stray", b"outside the admitted root")
        assert owned.read_line(server.process.stderr, 12) == b"noko: events serve: offline source authority changed\n"
        assert server.event("manual-after-swap")[0] == 200
        server.stop()
    finally:
        server.close()
        if fx.events.is_symlink():
            fx.events.unlink()
            os.rename(previous, fx.events)
    assert source_state(fx, "hook")["position"] == position
    assert len(fx.log.read_bytes().splitlines()) == 5
    os.rename(watched, fx.events / "previous-watch")
    watched.symlink_to(fx.events / "previous-watch")
    code, _, error = fx.command("events", "serve", "--source-grants")
    assert code == 1 and b"offline source admission refused" in error


def source_state_path(fx, ident):
    name = hashlib.sha256(len(ident.encode()).to_bytes(8, "big") + ident.encode()).hexdigest()
    return fx.events / "sources.v1" / name


def source_state(fx, ident):
    path = source_state_path(fx, ident)
    if not path.exists():
        return {}
    digest, body = path.read_bytes().split(b"\n", 1)
    assert hashlib.sha256(body).hexdigest().encode() == digest
    return json.loads(body)


def source_wait(server, what, probe):
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        value = probe()
        if value:
            return value
        assert server.process.poll() is None, (what, server.process.returncode)
        time.sleep(0.04)
    raise AssertionError(what)


def poll_source(ident, adapter="slack", channel="room"):
    value = {"id": ident, "kind": adapter, "base_url": "https://recorded.invalid",
             "token_env": f"SYNTHETIC_{ident.upper()}", "cursor_path": ident + ".cursor"}
    if adapter in ("slack", "discord"):
        value["channel"] = channel
    return value


def poll_grant(ident, adapter):
    return {"source_id": ident, "adapter": adapter, "account": ident + "-account", "recording": ident + ".jsonl"}


def chat_page(ident, since, next_, ids, channel="room", adapter="slack", account=None):
    return compact({"source_id": ident, "adapter": adapter, "account": account or ident + "-account",
                    "channel": channel, "since": since, "next": next_,
                    "messages": [{"platform": adapter, "channel": channel, "message_id": item,
                                  "author_id": "person", "author_is_bot": False, "text": item,
                                  "mentions": []} for item in ids]}) + b"\n"


def append_record(file, data):
    with file.open("ab", buffering=0) as stream:
        assert stream.write(data) == len(data)
        os.fsync(stream.fileno())


def source_recordings(binary):
    fx = Fixture(binary, "source-records")
    folder = mkdir(fx.events / "recordings")
    first, second = folder / "hook.jsonl", folder / "other.jsonl"
    one = chat_page("hook", None, "A", ["same"])
    two = chat_page("other", None, "B", ["same"], channel="other-room")
    put(first, one)
    put(second, two)
    sources = [poll_source("hook"), poll_source("other", channel="other-room")]
    grants = [poll_grant("hook", "slack"), poll_grant("other", "slack")]
    rules = [Fixture.rule("r1", "local-demo"), Fixture.rule("r2", "local-demo"),
             dict(Fixture.rule("r3", "local-demo"), source="other")]
    source_grant(fx, sources, grants, rules)
    put(fx.log, b"")
    # A real competing receipt writer keeps both pages pending. The source
    # checkpoint exposes the observation barrier independently of the log.
    with fx.log.open("r+b") as locked:
        fcntl.flock(locked, fcntl.LOCK_EX)
        server = Server(fx, "--source-grants")
        try:
            for ident in ("hook", "other"):
                pending = source_wait(server, f"{ident} pending", lambda: source_state(fx, ident).get("batch"))
                assert pending and source_state(fx, ident)["position"]["offset"] == 0
            assert fx.log.read_bytes() == b""
            exit_, _, error = fx.command("events", "serve", "--source-grants")
            assert exit_ == 1 and b"offline source admission refused" in error
            server.stop()
        finally:
            server.close()
    server = Server(fx, "--source-grants", "--limit", "2")
    try:
        server.finish()
    finally:
        server.close()
    rows = list(map(json.loads, fx.log.read_bytes().splitlines()))
    assert sorted((r["event_id"], r["rule_id"]) for r in rows) == [
        ("hook:same", "r1"), ("hook:same", "r2"), ("other:same", "r3")]
    assert all(r["outcome"]["kind"] == "dispatched" for r in rows)
    assert source_state(fx, "hook")["position"]["offset"] == len(one)
    assert source_state(fx, "other")["position"]["offset"] == len(two)

    overlap = chat_page("hook", "A", "C", ["same", "fresh"])
    append_record(first, overlap)
    append_record(second, chat_page("other", "B", "D", ["bad"], channel="other-room", account="wrong"))
    server = Server(fx, "--source-grants", "--limit", "1")
    try:
        server.finish()
    finally:
        server.close()
    rows = list(map(json.loads, fx.log.read_bytes().splitlines()))
    assert [(r["event_id"], r["rule_id"]) for r in rows[3:]] == [("hook:fresh", "r1"), ("hook:fresh", "r2")]
    assert source_state(fx, "hook")["position"]["prefix"] == hashlib.sha256(one + overlap).hexdigest()
    assert source_state(fx, "other")["position"]["token"] == "B"

    server = Server(fx, "--source-grants")
    try:
        assert server.request("GET", "/healthz") == (200, {"ok": True})
        server.stop()
    finally:
        server.close()
    assert len(fx.log.read_bytes().splitlines()) == 5


def source_relay_and_matrix(binary):
    fx = Fixture(binary, "source-relay-matrix")
    folder = mkdir(fx.events / "recordings")
    relay, matrix = folder / "hook.jsonl", folder / "matrix.jsonl"
    discarded = b'{"t":1,"fetched":true,"payload":{}}\n'
    put(relay, discarded)
    def sync(since, next_, rooms):
        return compact({"source_id": "matrix", "adapter": "matrix", "account": "matrix-account",
                        "since": since, "next": next_, "payload": {"rooms": {"join": rooms}}}) + b"\n"
    def room(*events):
        return {"timeline": {"events": list(events)}}
    historic = sync(None, "old", {"a": room({"event_id": "historic"})})
    put(matrix, historic)
    source_grant(fx, [{"id": "hook", "kind": "webhooky", "fetchUuid": "relay-test", "network": True},
                      poll_source("matrix", "matrix")],
                 [poll_grant("hook", "webhooky"), poll_grant("matrix", "matrix")],
                 [Fixture.rule("r1", "local-demo"), dict(Fixture.rule("r2", "local-demo"), source="matrix")])
    server = Server(fx, "--source-grants", "--limit", "2")
    try:
        source_wait(server, "first sync", lambda: source_state(fx, "matrix").get("position", {}).get("token") == "old")
        source_wait(server, "filtered relay",
                    lambda: source_state(fx, "hook").get("position", {}).get("offset") == len(discarded))
        assert not fx.log.exists()
        raw = '{"t":-3,"payload":{"text":"雪","n":1}}\r\n'.encode()
        cut = raw.index("雪".encode()) + 1
        append_record(relay, raw[:cut])
        assert server.request("GET", "/healthz") == (200, {"ok": True})
        assert not fx.log.exists()
        append_record(relay, raw[cut:])
        source_wait(server, "relay receipt", lambda: fx.log.exists() and fx.log.stat().st_size)
        duplicate = '{"payload":{"n":1,"text":"雪"},"t":-3}\n'.encode()
        append_record(relay, duplicate)
        source_wait(server, "duplicate settles without taking the remaining limit",
                    lambda: source_state(fx, "hook").get("position", {}).get("offset")
                    == len(discarded + raw + duplicate))
        append_record(matrix, sync("old", "new", {"z": room({"body": "last"}),
                                                  "a": room({"event_id": "$first"})}))
        server.finish()
    finally:
        server.close()
    pending = source_state(fx, "matrix")
    assert pending["head"] == 1 and pending["position"]["token"] == "old"
    server = Server(fx, "--source-grants", "--limit", "1")
    try:
        server.finish()
    finally:
        server.close()
    assert source_state(fx, "matrix")["position"]["token"] == "new"
    rows = list(map(json.loads, fx.log.read_bytes().splitlines()))
    key = hashlib.sha256('{"n":1,"text":"雪"}.-3'.encode()).hexdigest()
    assert [item["envelope"]["source_id"] for item in rows] == ["hook", "matrix", "matrix"]
    assert rows[0]["event_id"] == "hook:" + key and rows[0]["envelope"]["occurred_at"] == -3
    assert rows[1]["event_id"] == "matrix:$first" and rows[2]["event_id"].startswith("matrix:missing:")
    assert [row["envelope"]["payload"]["room_id"] for row in rows[1:]] == ["a", "z"]

    for flag in ("--read-only", "--dry-run"):
        check = Fixture(binary, "source-isolation")
        rec = mkdir(check.events / "recordings") / "hook.jsonl"
        put(rec, chat_page("hook", None, "a", ["only"]))
        source_grant(check, [poll_source("hook")], [poll_grant("hook", "slack")])
        before = tree(check.home, check.store, check.config, check.tmp)
        server = Server(check, "--source-grants", flag, "--limit", "1")
        try:
            server.finish()
        finally:
            server.close()
        assert tree(check.home, check.store, check.config, check.tmp) == before


def source_collision_and_filters(binary):
    fx = Fixture(binary, "source-collision")
    folder = mkdir(fx.events / "recordings")
    put(folder / "hook.jsonl", chat_page("hook", None, "cursor", ["duplicate"]))
    sources = [poll_source("hook")]
    grants = [poll_grant("hook", "slack")]
    only_existing = [Fixture.rule("r1", "local-demo")]
    source_grant(fx, sources, grants, only_existing)
    ordinary = Server(fx, "--limit", "1")
    try:
        assert ordinary.event("hook:duplicate")[0] == 200
        ordinary.finish()
    finally:
        ordinary.close()
    manual_log = fx.log.read_bytes()
    source_grant(fx, sources, grants, [Fixture.rule("r0", "local-demo"), *only_existing])
    server = Server(fx, "--source-grants")
    try:
        assert owned.read_line(server.process.stderr, 12) == b"noko: events serve: offline source suspended\n"
        server.stop()
    finally:
        server.close()
    assert fx.log.read_bytes() == manual_log, "collision with the second rule allowed the first to launch"
    assert source_state(fx, "hook")["position"]["offset"] == 0

    fx = Fixture(binary, "source-provider-filters")
    folder = mkdir(fx.events / "recordings")
    discord = json.loads(chat_page("hook", None, "D", ["bot", "self", "ignored", "ok"], adapter="discord"))
    for message in discord["messages"]:
        ident = message["message_id"]
        message["author_is_bot"] = ident == "bot"
        message["author_id"] = "app" if ident == "self" else "person"
        message["mentions"] = [] if ident == "ignored" else ["app"]
    put(folder / "hook.jsonl", compact(discord) + b"\n")
    tele = json.loads(chat_page("tele", None, "T", ["telegram"], adapter="telegram"))
    del tele["channel"]
    put(folder / "tele.jsonl", compact(tele) + b"\n")
    discord_source = dict(poll_source("hook", "discord"), ignore_bots=True, ignore_self=True,
                          require_mention=True, bot_application_id="app")
    source_grant(fx, [discord_source, poll_source("tele", "telegram")],
                 [poll_grant("hook", "discord"), poll_grant("tele", "telegram")],
                 [Fixture.rule("r1", "local-demo"), dict(Fixture.rule("r2", "local-demo"), source="tele")])
    server = Server(fx, "--source-grants", "--limit", "2")
    try:
        server.finish()
    finally:
        server.close()
    assert sorted(json.loads(line)["event_id"] for line in fx.log.read_bytes().splitlines()) == ["hook:ok", "tele:telegram"]


def source_marker_recovery(binary):
    fx = Fixture(binary, "source-uncertain-local")
    folder = mkdir(fx.events / "recordings")
    page = chat_page("hook", None, "A", ["uncertain"])
    put(folder / "hook.jsonl", page)
    source_grant(fx, [poll_source("hook")], [poll_grant("hook", "slack")])
    put(fx.log, b"")
    with fx.log.open("r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        server = Server(fx, "--source-grants")
        try:
            source_wait(server, "observation before a launch", lambda: source_state(fx, "hook").get("batch"))
            server.stop()
        finally:
            server.close()
    state = source_state(fx, "hook")
    # This is the durable state at the cut between writing the local marker
    # and learning whether the run started. No producer bypasses serve.
    state["marker"] = receipt_id("hook", "hook:uncertain", "r1")
    body = compact(state)
    put(source_state_path(fx, "hook"), hashlib.sha256(body).hexdigest().encode() + b"\n" + body)
    server = Server(fx, "--source-grants")
    try:
        assert owned.read_line(server.process.stderr, 12) == b"noko: events serve: offline source suspended\n"
        server.stop()
    finally:
        server.close()
    assert fx.log.read_bytes() == b"" and source_state(fx, "hook")["position"]["offset"] == 0
    assert source_state(fx, "hook")["marker"] == state["marker"]

    # In this fixture the manual request supplies the single known run.
    # Recovery can then verify a matching receipt under the receipt lock.
    payload = json.loads(page)["messages"][0]
    server = Server(fx, "--limit", "1")
    try:
        code, reply = server.request("POST", "/events/emit",
                                     compact({"source_id": "hook", "event_id": "hook:uncertain", "payload": payload}))
        assert code == 200 and reply["receipts"][0]["outcome"]["kind"] == "dispatched", reply
        server.finish()
    finally:
        server.close()
    durable = fx.log.read_bytes()
    server = Server(fx, "--source-grants")
    try:
        source_wait(server, "matching receipt completes the recovered head",
                    lambda: source_state(fx, "hook")["position"]["offset"] == len(page))
        server.stop()
    finally:
        server.close()
    assert fx.log.read_bytes() == durable
    assert source_state(fx, "hook")["marker"] == ""

    paused = Fixture(binary, "source-paused")
    source_grant(paused, [{"id": "hook", "kind": "file-change", "path": "absent", "paused": True}],
                 [{"source_id": "hook", "adapter": "file-change", "path": "absent"}])
    server = Server(paused, "--source-grants", "--limit", "1")
    try:
        assert server.event("manual-while-paused")[0] == 200
        server.finish()
    finally:
        server.close()
    assert not (paused.events / "sources.v1").exists()


def source_revocation(binary):
    fx = Fixture(binary, "source-revocation")
    folder = mkdir(fx.events / "recordings")
    row = chat_page("hook", None, "A", ["held"])
    put(folder / "hook.jsonl", row)
    source_grant(fx, [poll_source("hook")], [poll_grant("hook", "slack")])
    put(fx.log, b"")
    with fx.log.open("r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        server = Server(fx, "--source-grants", "--runtime-environment-channel", "stdin", stdin=subprocess.PIPE)
        try:
            source_wait(server, "head pending before revocation", lambda: source_state(fx, "hook").get("batch"))
            server.process.stdin.write(b'{"generation":1,"values":{"UNRELATED":"recorded"}}\n')
            server.process.stdin.flush()
            assert server.request("GET", "/healthz") == (200, {"ok": True})
            server.process.stdin.write(b'{"generation":2,"values":{"SYNTHETIC_HOOK":null}}\n')
            server.process.stdin.flush()
            assert server.request("GET", "/healthz") == (200, {"ok": True})
            fcntl.flock(lock, fcntl.LOCK_UN)
            assert server.event("manual")[0] == 200
            assert b"offline source suspended" in server.stop()
        finally:
            server.close()
    assert [json.loads(line)["event_id"] for line in fx.log.read_bytes().splitlines()] == ["manual"]
    assert source_state(fx, "hook")["position"]["offset"] == 0

    server = Server(fx, "--source-grants", "--limit", "1")
    try:
        server.finish()
    finally:
        server.close()
    assert [json.loads(line)["event_id"] for line in fx.log.read_bytes().splitlines()] == ["manual", "hook:held"]
    assert source_state(fx, "hook")["position"]["offset"] == len(row)

    # A full rewrite at the same path cannot stand in for the consumed prefix.
    log = fx.log.read_bytes()
    recording = folder / "hook.jsonl"
    with recording.open("r+b", buffering=0) as stream:
        changed = row.replace(b'"held"', b'"fake"')
        assert len(changed) == len(row)
        assert stream.write(changed) == len(changed)
    append_record(recording, chat_page("hook", "A", "B", ["next"]))
    server = Server(fx, "--source-grants")
    try:
        assert owned.read_line(server.process.stderr, 12) == b"noko: events serve: offline source suspended\n"
        server.stop()
    finally:
        server.close()
    assert fx.log.read_bytes() == log
    assert source_state(fx, "hook")["position"]["offset"] == len(row)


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


def redispatch_box(binary, label):
    fx = Fixture(binary, label, [Fixture.rule("r1", "local-demo"), Fixture.rule("r2", "local-demo")])
    event = fx.payload("retained.json", {"eventId": "e1", "n": 1, "reply": {"persona": "ignored"}})
    ordinary = ("--scope", "project", "--event-file", event)
    code, out, err = fx.emit(*ordinary)
    assert code == 0 and not err, (code, out, err)
    originals = json.loads(out)
    assert [row["rule_id"] for row in originals] == ["r1", "r2"], originals
    request = ("--scope", "project", "--redispatch", originals[0]["receipt_id"])
    return fx, ordinary, originals, request


def redispatch_discriminator(binary, *, probe=False):
    fx, ordinary, originals, request = redispatch_box(binary, "redispatch-reopen")
    before = fx.log.read_bytes()
    replies = mkdir(fx.base / "sessions") / "runtime-message-log.sqlite"
    with sqlite3.connect(replies) as db:
        db.execute("CREATE TABLE workflow_inbound_receipt_state (origin TEXT NOT NULL, workflow TEXT NOT NULL,"
                   " receipt TEXT NOT NULL, session_id TEXT, created_at INTEGER NOT NULL, delivered_at INTEGER,"
                   " outcome TEXT NOT NULL DEFAULT 'uncertain', terminal_at INTEGER,"
                   " PRIMARY KEY (origin, workflow, receipt))")
    db.close()
    replies.chmod(0o600)
    message_state = tree(fx.base / "sessions")
    code, out, err = fx.emit(*request, "--retry-key", "first")
    assert code == 0 and not err, ("redispatch discriminator", code, out, err)
    child, = json.loads(out)
    assert child["rule_id"] == "r1" and child["duplicate"] is False, child
    assert child["agent_access"] == "none" and child["outcome"]["kind"] == "dispatched", child
    assert child["original_receipt_id"] == originals[0]["receipt_id"], child
    assert child["receipt_id"].startswith("rdy-") and child["receipt_id"] != originals[0]["receipt_id"], child
    assert child["envelope"] == originals[0]["envelope"], child
    after = fx.log.read_bytes()
    assert after.startswith(before) and len(after.splitlines()) == 3, after
    assert json.loads(after.splitlines()[-1])["request_digest"] == child["request_digest"], child
    if probe:
        assert (fx.events / "redispatch.starts").read_text() == "r1\n", "duplicate-count at execution boundary"
    code, out, err = fx.emit(*request, "--retry-key", "first", "--output=jsonl")
    assert code == 0 and not err and json.loads(out) == dict(child, duplicate=True), (code, out, err)
    assert fx.log.read_bytes() == after, "retry wrote a receipt"
    code, out, err = fx.emit(*ordinary)
    assert code == 0 and not err and json.loads(out) == [dict(row, duplicate=True) for row in originals], (code, out, err)
    assert fx.log.read_bytes() == after, "ordinary emit wrote duplicate receipts"
    for row in (*originals, child):
        code, out, err = fx.command("events", "list", "--local-root", str(fx.base), "--receipt-id", row["receipt_id"], "--output", "json")
        assert code == 0 and not err, (code, out, err)
        found, = json.loads(out)["events"]
        assert found["replayed"] is False and found["envelope"] == row["envelope"], found
        assert found["receipt_id"] == row["receipt_id"] and found["outcome"] == row["outcome"], found
    code, out, _ = fx.emit(*request, "--retry-key", "second")
    assert code == 0 and json.loads(out)[0]["receipt_id"] != child["receipt_id"], (code, out)
    keep = fx.log.read_bytes()
    for bad in (
            request + ("--retry-key", "second", "--file", ordinary[-1]),
            ("--dry-run",) + request + ("--retry-key", "second"),
            request + ("--retry-key", "second", "--read-only"),
            request + ("--retry-key", "bad/key"),
            request + ("--retry-key", "second", "--retry-key=second"),
            request + ("--retry-key", "new", "--claude", "/missing")):
        code, out, err = fx.emit(*bad)
        assert code == 2 and not out and err, (bad, code, out, err)
    for rid, key in ((originals[1]["receipt_id"], "first"), (child["receipt_id"], "child")):
        code, out, err = fx.emit("--scope", "project", "--redispatch", rid, "--retry-key", key)
        assert code == 1 and not out and err, (code, out, err)
    assert fx.log.read_bytes() == keep
    code, out, err = fx.command("events", "replies", "--local-root", str(fx.base), "--output", "json")
    assert code == 0 and not err and json.loads(out)["replies"] == [], (code, out, err)
    assert tree(fx.base / "sessions") == message_state
    runs = fx.base / "runs"
    assert not runs.exists() or not list(runs.iterdir()), list(fx.base.iterdir())


def redispatch_denied_scope(binary):
    fx, _, originals, _ = redispatch_box(binary, "redispatch-denied")
    code, out, err = fx.emit("--scope", "user", "--redispatch", originals[0]["receipt_id"], "--retry-key", "wrong")
    starts = fx.events / "redispatch.starts"
    assert code == 1 and not out and err and not starts.exists(), (
        "denied-start at execution boundary", code, out, err, starts.read_text() if starts.exists() else "")


def redispatch_contention(binary):
    import fcntl

    fx, _, _, request = redispatch_box(binary, "redispatch-contention")
    args = ("events", "emit", "hook", *request, "--retry-key", "contended")
    with fx.log.open("rb") as barrier:
        fcntl.flock(barrier, fcntl.LOCK_EX)
        with subprocess.Popen([binary, *args], cwd=fx.project, env=fx.env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as first:
            with subprocess.Popen([binary, *args], cwd=fx.project, env=fx.env, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as second:
                fcntl.flock(barrier, fcntl.LOCK_UN)
                first_out, first_err = first.communicate(timeout=120)
                second_out, second_err = second.communicate(timeout=120)
                assert first.returncode == second.returncode == 0, (first_err, second_err)
    one, = json.loads(first_out)
    two, = json.loads(second_out)
    assert one["receipt_id"] == two["receipt_id"] and one["duplicate"] != two["duplicate"], (one, two)
    assert (fx.events / "redispatch.starts").read_text() == "r1\n"
    code, out, err = fx.command(*args)
    assert code == 0 and not err and json.loads(out) == [dict(one, duplicate=True)], (code, out, err)


def redispatch_cuts(binary):
    cuts = (
        ("before-bound", 0, True, False),
        ("bound-written", 0, False, False),
        ("bound", 0, False, False),
        ("issued-written", 0, False, False),
        ("before-start", 0, False, False),
        ("after-start", 1, False, False),
        ("confirmed-written", 1, True, True),
        ("confirmed", 1, True, True),
        ("receipt-synced", 1, True, True),
        ("published-written", 1, True, True),
        ("published", 1, True, True),
    )
    for point, starts, recovers, duplicate in cuts:
        fx, _, _, request = redispatch_box(binary, point)
        request += ("--retry-key", "interrupted")
        fx.env["NOKO_REDISPATCH_TEST_CUT"] = point
        code, out, err = fx.emit(*request)
        assert code == 86 and not out and not err, (point, code, out, err)
        marker = fx.events / "redispatch.starts"
        assert (marker.read_bytes() if marker.exists() else b"") == b"r1\n" * starts, point
        del fx.env["NOKO_REDISPATCH_TEST_CUT"]
        code, out, err = fx.emit(*request)
        if recovers:
            assert code == 0 and not err and json.loads(out)[0]["duplicate"] is duplicate, (point, code, out, err)
            assert len(fx.log.read_bytes().splitlines()) == 3, point
        else:
            assert code == 1 and not out and b"uncertain" in err, (point, code, out, err)
            assert len(fx.log.read_bytes().splitlines()) == 2, point
        assert (marker.read_bytes() if marker.exists() else b"") == b"r1\n" * (1 if recovers else starts), point


def redispatch_append_and_output(binary):
    for fault in ("sync", "short", "torn"):
        fx, _, _, request = redispatch_box(binary, f"redispatch-{fault}")
        prior = fx.log.read_bytes()
        request += ("--retry-key", "recover")
        fx.env["NOKO_REDISPATCH_TEST_APPEND"] = fault
        code, out, err = fx.emit(*request)
        assert code == 1 and not out and b"result confirmed" in err, (fault, code, out, err)
        state = fx.log.read_bytes()
        assert state.startswith(prior) and (fault != "short" or state == prior), (fault, state)
        del fx.env["NOKO_REDISPATCH_TEST_APPEND"]
        code, out, err = fx.emit(*request)
        if fault == "torn":
            assert code == 1 and not out and err and fx.log.read_bytes() == state, (fault, code, out, err)
        else:
            assert code == 0 and not err and json.loads(out)[0]["duplicate"], (fault, code, out, err)
            assert len(fx.log.read_bytes().splitlines()) == 3
            if fault == "sync":
                assert fx.log.read_bytes() == state
        assert (fx.events / "redispatch.starts").read_bytes() == b"r1\n"

    fx, _, _, request = redispatch_box(binary, "redispatch-broken-output")
    request += ("--retry-key", "output")
    read_fd, write_fd = os.pipe()
    os.close(read_fd)
    try:
        done = subprocess.run([binary, "events", "emit", "hook", *request], cwd=fx.project, env=fx.env,
                              stdin=subprocess.DEVNULL, stdout=write_fd, stderr=subprocess.PIPE, timeout=120)
    finally:
        os.close(write_fd)
    assert done.returncode == 1 and b"result committed" in done.stderr, (done.returncode, done.stderr)
    code, out, err = fx.emit(*request)
    assert code == 0 and not err and json.loads(out)[0]["duplicate"], (code, out, err)
    assert len(fx.log.read_bytes().splitlines()) == 3
    assert (fx.events / "redispatch.starts").read_bytes() == b"r1\n"


def redispatch_changed_definition(binary):
    fx, ordinary, originals, request = redispatch_box(binary, "redispatch-change")
    request += ("--retry-key", "bound")
    code, out, err = fx.emit(*request)
    assert code == 0 and not err, (code, out, err)
    later = fx.payload("after-lineage.json", {"eventId": "later"})
    code, out, err = fx.emit("--scope", "project", "--event-file", later)
    assert code == 0 and not err, (code, out, err)
    later_rows = json.loads(out)
    code, out, err = fx.emit("--scope", "project", "--event-file", later)
    assert code == 0 and not err and json.loads(out) == [dict(row, duplicate=True) for row in later_rows], (code, out, err)
    code, out, err = fx.emit(*ordinary)
    assert code == 0 and not err and json.loads(out) == [dict(row, duplicate=True) for row in originals], (code, out, err)
    before = fx.log.read_bytes()
    config = fx.events / "events.json"
    altered = json.loads(config.read_bytes())
    altered["rules"][0]["input_template"] = {"optional": "changed"}
    put(config, compact(altered))
    code, out, err = fx.emit(*request)
    assert code == 1 and not out and err and fx.log.read_bytes() == before, (code, out, err)
    assert (fx.events / "redispatch.starts").read_bytes() == b"r1\n"


def redispatch_node_bound(binary):
    fx = Fixture(binary, "redispatch-node-bound")
    for count, expected in ((65_534, 1), (65_533, 0)):
        payload = "[" + ",".join("0" for _ in range(count)) + "]"
        file = fx.payload(f"node-bound-{count}.json", payload)
        # Store large fixture output on the pipe and inspect it without logging
        # the whole envelope for each attempt.
        original = subprocess.run([binary, "events", "emit", "hook", "--scope", "project",
                                   "--read-only", "--event-file", file], cwd=fx.project, env=fx.env,
                                  capture_output=True, stdin=subprocess.DEVNULL, timeout=120)
        assert original.returncode == 0 and not original.stderr, (count, original.returncode, original.stderr)
        parent, = json.loads(original.stdout)
        prior = fx.log.read_bytes()
        done = subprocess.run([binary, "events", "emit", "hook", "--scope", "project", "--redispatch",
                               parent["receipt_id"], "--retry-key", f"nodes-{count}"],
                              cwd=fx.project, env=fx.env, capture_output=True, stdin=subprocess.DEVNULL, timeout=120)
        assert done.returncode == expected, (count, done.returncode, done.stderr)
        if expected:
            assert not done.stdout and fx.log.read_bytes() == prior and not (fx.events / "redispatch.v1").exists()
        else:
            child, = json.loads(done.stdout)
            assert child["envelope"] == parent["envelope"] and fx.log.read_bytes().startswith(prior)
    assert (fx.events / "redispatch.starts").read_bytes() == b"r1\n"


def redispatch_agent(binary):
    import services_agent

    fx = Fixture(binary, "redispatch-agent", [
        Fixture.rule("r1", "triage", {"text": "{{ event.payload.text }}", "meta": "fixed"}),
        Fixture.rule("r2", "local-demo"),
    ])
    workflow = {
        "format": "noko-plan-1", "id": "triage", "entryStepId": "s",
        "parameters": [{"name": "text", "type": "text"}, {"name": "meta", "type": "text"}],
        "nodes": [{"id": "n", "kind": "literal", "text": "context"},
                  {"id": "a", "kind": "agent", "agentSandbox": "read-only"}],
        "steps": [{"id": "s", "nodeId": "n"},
                  {"id": "a", "nodeId": "a", "input": {"kind": "prefix", "value": {"param": "text"}}}],
        "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "a"}}],
    }
    put(fx.project / "triage.json", compact(workflow))
    fx.catalog("import", "triage", "triage.json", "--request", secrets.token_hex(16), "--reason",
               "fixture", "--param", "text=seed", "--param", "meta=fixed")
    put(fx.base / "models.conf", services_agent.settings())
    record = mkdir(fx.job / "record")
    agent = services_agent.install(fx.job, record)
    grant = ("--authorize-launch", "--claude", str(agent), "--workdir", str(mkdir(fx.job / "work")),
             "--home", str(mkdir(fx.job / "agent-home")), "--max-agent-sandbox", "read-only")
    file = fx.payload("agent-event.json", {"eventId": "agent-event", "text": "private synthetic input"})
    try:
        # The retained row comes from ordinary read-only emit, so it supplies no
        # launch grant. The independently counted fake provider sees one start.
        code, out, err = fx.emit("--scope", "project", "--event-file", file, "--read-only")
        assert code == 0 and not err, (code, out, err)
        original = json.loads(out)[0]
        request = ("--scope", "project", "--redispatch", original["receipt_id"], "--retry-key", "agent")
        code, out, err = fx.emit(*request)
        assert code == 1 and not out and err and not (record / "ledger").exists(), (code, out, err)
        code, out, err = fx.emit(*request, *grant)
        assert code == 0, (code, out, err)
        row, = json.loads(out)
        assert row["agent_access"] == "read-only" and row["outcome"]["kind"] == "dispatched", row
        ledger = record / "ledger"
        calls = ledger.read_bytes().splitlines()
        assert len(calls) == 1 and b"private synthetic input" in calls[0], calls
        args = json.loads(calls[0])["argv"]
        assert args[args.index("--model") + 1] == services_agent.MODEL, args
        config_file = fx.events / "events.json"
        config = json.loads(config_file.read_bytes())
        template = config["rules"][0]["input_template"]
        config["rules"][0]["input_template"] = dict(reversed(list(template.items())))
        put(config_file, json.dumps(config, indent=2))
        code, out, err = fx.emit(*request, *grant)
        assert code == 0 and json.loads(out) == [dict(row, duplicate=True)], (code, out, err)
        assert ledger.read_bytes().splitlines() == calls
        code, out, err = fx.emit(*request)
        assert code == 1 and not out and err, (code, out, err)
        os.chmod(agent, 0o777)
        code, out, err = fx.emit(*request, *grant)
        assert code == 1 and not out and err and ledger.read_bytes().splitlines() == calls, (code, out, err)
    finally:
        services_agent.close(record)


def redispatch_corruption(binary):
    fx, _, _, request = redispatch_box(binary, "redispatch-corrupt")
    original = fx.log.read_bytes()
    put(fx.log, original + b'{"event_id":"unreadable suffix"}')
    code, out, err = fx.emit(*request, "--retry-key", "test")
    assert code == 1 and not out and err and not (fx.events / "redispatch.v1").exists(), (code, out, err)
    put(fx.log, original)
    code, out, err = fx.emit(*request, "--retry-key", "test")
    assert code == 0 and not err, (code, out, err)
    journal = fx.events / "redispatch.v1"
    old_log = fx.events / "original-inode"
    fx.log.rename(old_log)
    put(fx.log, old_log.read_bytes())
    code, out, err = fx.emit(*request, "--retry-key", "other")
    assert code == 1 and not out and err, (code, out, err)
    old_log.replace(fx.log)
    with journal.open("ab") as handle:
        handle.write(b"torn")
    code, out, err = fx.emit(*request, "--retry-key", "other")
    assert code == 1 and not out and err, (code, out, err)
    journal.rename(fx.job / "lost-journal")
    code, out, err = fx.emit(*request, "--retry-key", "test")
    assert code == 1 and not out and err and not journal.exists(), (code, out, err)
    assert (fx.events / "redispatch.starts").read_bytes() == b"r1\n"


if PROBE:
    binary, case = sys.argv[2:]
    if case == "discriminator":
        redispatch_discriminator(binary)
    elif case == "count":
        redispatch_discriminator(binary, probe=True)
    elif case == "scope":
        redispatch_denied_scope(binary)
    elif case == "cuts":
        redispatch_cuts(binary)
        redispatch_contention(binary)
        redispatch_corruption(binary)
        redispatch_append_and_output(binary)
        redispatch_changed_definition(binary)
        redispatch_node_bound(binary)
        redispatch_agent(binary)
    else:
        raise ValueError(case)
    sys.exit(0)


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

MUTANTS = ["skipped_duplicate_check", "uncounted_suppressed", "late_stop", "admitted_mismatch"]
REDISPATCH_MUTANTS = (
    ("skip_authorization", 0, "starts[0]"),
    ("reissue", 1, "starts[0]"),
)
SOURCE_MUTANTS = (
    ("early_commit", "prefix", "cursor[0]"),
    ("shared_cursor", "isolation", "cursor[1]"),
    ("skip_grant", "revoke", "launches[0]"),
    ("after_stop", "prefix", "launches[0]"),
)
HOST_MUTANTS = (
    ("skip_scope", "scope", "denied-start at execution boundary"),
    ("double_start", "count", "duplicate-count at execution boundary"),
)

LEAN_EMIT = "then ⟨log, true⟩"
LEAN_REDISPATCH = "starts := s.starts + 1"
LEAN_SOURCES = "if mayCommit head then"
faults = fault_controls.wanted("verify:events-emit-serve", [
    ("Lean duplicate emit", PKG / "proofs/EventsServe.lean", LEAN_EMIT),
    ("Lean redispatch start", PKG / "proofs/EventsServe.lean", LEAN_REDISPATCH),
    ("Lean source commit", PKG / "proofs/EventSources.lean", LEAN_SOURCES),
    *fault_controls.defines("EVENTSSERVE_MUTANT", MUTANTS, PKG / "replay"),
    *fault_controls.defines("EVENTSSERVE_REDISPATCH_MUTANT", (row[0] for row in REDISPATCH_MUTANTS), PKG),
    *fault_controls.defines("EVENTSSERVE_SOURCE_MUTANT", (row[0] for row in SOURCE_MUTANTS), PKG),
    *fault_controls.defines("NOKO_REDISPATCH_HOST_MUTANT", (row[0] for row in HOST_MUTANTS), "odin/cmd/noko"),
])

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
if faults:
    kept = LEAN_EMIT
    require(text.count(kept) == 1, "the proof failure control lost its target")
    broken = RUN / "Broken.lean"
    broken.write_text(text.replace(kept, "then ⟨log ++ [k], true⟩"))
    ok, out = run("lean-failure-control", [".raven/raven", "lean", "prove", broken], expect=(1,))
    require(not ok or "error" in out, "the failure control failed for another reason")

    target = LEAN_REDISPATCH
    require(text.count(target) == 1, "redispatch proof failure control lost its target")
    rd_broken = RUN / "RedispatchBroken.lean"
    rd_broken.write_text(text.replace(target, "starts := s.starts + 2"))
    broken_ok, broken_out = run("redispatch-lean-failure-control", [".raven/raven", "lean", "prove", rd_broken],
                                expect=(1,))
    require(broken_ok and "case start" in broken_out, "redispatch proof failure control missed its start invariant")

# 3. Native tests in both builds with exact counts.
TESTS = re.compile(r"^@\(test\)\n(\w+) :: proc", re.M)


def declared(path):
    return TESTS.findall(path.read_text())


pure_names = [name for path in sorted(PKG.glob("*_test.odin")) for name in declared(path)]
host_names = (declared(ROOT / "odin/cmd/noko/events_darwin_test.odin")
              + declared(ROOT / "odin/cmd/noko/events_emit_serve_darwin_test.odin")
              + declared(ROOT / "odin/cmd/noko/events_status_darwin_test.odin")
              + declared(ROOT / "odin/cmd/noko/events_sources_darwin_test.odin"))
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
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/eventsserve/replay", *check_modes.plain(), "-vet", ATTR, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    if require(all(p.is_file() for p in named), "a named trace is missing"):
        run("replay-named", [exe, *named])
        for mutant in MUTANTS if faults else ():
            bad = RUN / f"replay-{mutant}"
            ok, _ = run(f"mutant-build-{mutant}", ["odin", "build", "odin/eventsserve/replay", *check_modes.plain(), "-vet", ATTR,
                                                   f"-define:EVENTSSERVE_MUTANT={mutant}", f"-out:{bad}"])
            if ok:
                run(f"mutant-rejected-{mutant}", [bad, *named], expect=(1,))
        if faults:
            run("replay-restored", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

# Redispatch decisions are modeled separately from the ordinary emit tracker.
rd_spec = "odin/eventsserve/redispatch.qnt"
rd_traces = mkdir(RUN / "redispatch-traces")
rd_sources = [PKG / "redispatch.odin", PKG / "redispatch.qnt", PKG / "redispatch_replay/main.odin",
              ROOT / "odin/cmd/noko/events_dispatch_darwin.odin",
              ROOT / "odin/cmd/noko/events_redispatch_darwin.odin"]
rd_hashes = [hashlib.sha256(path.read_bytes()).digest() for path in rd_sources]
run("redispatch-quint-check", [".raven/raven", "quint", "check", rd_spec])
run("redispatch-quint-named", ["quint", "test", rd_spec, "--match", "_run$", "--backend", "rust",
                              "--seed=12345", "--out-itf", f"{rd_traces}/{{test}}.itf.json"])
run("redispatch-quint-invariant", ["quint", "run", rd_spec, "--invariant=safe", "--max-samples=2000",
                                  "--max-steps=20", "--seed=12345", "--backend", "rust", "--verbosity=1"])
rd_sim_ok, rd_sim_log = run("redispatch-simulate", [".raven/raven", "quint", "simulate", rd_spec, "safe",
                                                 "100", "20", "12345"])
rd_named = [rd_traces / f"{name}_run.itf.json" for name in ("denied", "issued", "cuts", "recovery", "correction")]
rd_replay = RUN / "redispatch-replay"
rd_build = ["odin", "build", "odin/eventsserve/redispatch_replay", *check_modes.plain(), "-vet", ATTR]
rd_built, _ = run("redispatch-replay-build", [*rd_build, f"-out:{rd_replay}"])
if rd_built and require(all(path.is_file() for path in rd_named), "redispatch named witness missing"):
    run("redispatch-replay-named", [rd_replay, *rd_named])
    for mutant, index, field in REDISPATCH_MUTANTS if faults else ():
        path = rd_named[index]
        bad = RUN / f"redispatch-replay-{mutant}"
        built, _ = run(f"redispatch-mutant-build-{mutant}", [*rd_build,
                       f"-define:EVENTSSERVE_REDISPATCH_MUTANT={mutant}", f"-out:{bad}"])
        if built:
            killed, log = run(f"redispatch-mutant-rejected-{mutant}", [bad, path], expect=(1,))
            require(killed and field in log, f"redispatch mutant {mutant} missed its count failure")
    if faults:
        run("redispatch-replay-restored", [rd_replay, *rd_named])
    if rd_sim_ok:
        try:
            rd_simulated = simulation_dir(ROOT, rd_sim_log)
        except (ValueError, OSError) as exc:
            require(False, f"redispatch simulation validation: {exc}")
        else:
            run("redispatch-replay-simulated", [rd_replay, *sorted(rd_simulated.glob("*.itf.json"))])

rd_agent_proof = PKG / "proofs" / "EventsAgents.lean"
_, rd_proof_out = run("redispatch-agent-lean", [".raven/raven", "lean", "prove", rd_agent_proof.relative_to(ROOT)])
require("warning:" not in rd_proof_out.lower() and "sorryAx" not in rd_proof_out, "redispatch agent Lean audit")
for axioms in re.findall(r"depends on axioms: \[([^\]]*)\]", rd_proof_out):
    require(not ({a.strip() for a in axioms.split(",")} - {"propext", "Classical.choice", "Quot.sound"}),
            f"unexpected redispatch proof axioms {axioms}")
for banned in ("sorry", "axiom", "native_decide", "admit"):
    require(re.search(rf"^\s*{banned}\b", rd_agent_proof.read_text(), re.M) is None, f"EventsAgents.lean uses {banned}")

# Source settlement has its own model, witness replays, and proof.
source_proof = PKG / "proofs" / "EventSources.lean"
ok, source_proof_log = run("sources-lean", [".raven/raven", "lean", "prove", source_proof.relative_to(ROOT)])
require(ok and "warning:" not in source_proof_log.lower() and "sorryAx" not in source_proof_log, "source proof audit")
for used in re.findall(r"depends on axioms: \[([^\]]*)\]", source_proof_log):
    require(not (set(used.split(", ")) - {"propext", "Classical.choice", "Quot.sound"}), "source proof axioms")
source_proof_text = source_proof.read_text()
if faults:
    source_target = LEAN_SOURCES
    require(source_proof_text.count(source_target) == 1, "source proof control target")
    broken_source_proof = RUN / "EventSourcesBroken.lean"
    broken_source_proof.write_text(source_proof_text.replace(source_target, "if true then"))
    killed, source_failure = run("sources-lean-control", [".raven/raven", "lean", "prove", broken_source_proof], expect=(1,))
    require(killed and "unsolved goals" in source_failure, "source proof control missed the cursor assertion")

source_spec = "odin/eventsserve/sources.qnt"
source_traces = mkdir(RUN / "source-traces")
run("sources-quint-check", [".raven/raven", "quint", "check", source_spec])
run("sources-quint-named", ["quint", "test", source_spec, "--match", "_run$", "--backend", "rust",
                           "--seed=12345", "--out-itf", f"{source_traces}/{{test}}.itf.json"])
source_sim_ok, source_sim_log = run("sources-simulate", [".raven/raven", "quint", "simulate", source_spec,
                                                      "safe", "100", "32", "12345"])
named_sources = {name: source_traces / f"{name}_run.itf.json" for name in ("prefix", "isolation", "revoke")}
sources_build = ["odin", "build", "odin/eventsserve/sources_replay", *check_modes.plain(), "-vet", ATTR]
sources_replay = RUN / "sources-replay"
built, _ = run("sources-replay-build", [*sources_build, f"-out:{sources_replay}"])
if built and require(all(path.is_file() for path in named_sources.values()), "source witness missing"):
    run("sources-replay-named", [sources_replay, *named_sources.values()])
    for mutant, case, field in SOURCE_MUTANTS if faults else ():
        bad = RUN / f"sources-replay-{mutant}"
        built_mutant, _ = run(f"sources-mutant-build-{mutant}",
                              [*sources_build, f"-define:EVENTSSERVE_SOURCE_MUTANT={mutant}", f"-out:{bad}"])
        if built_mutant:
            killed, log = run(f"sources-mutant-rejected-{mutant}", [bad, named_sources[case]], expect=(1,))
            require(killed and field in log, f"source mutant {mutant} missed {field}")
    if faults:
        run("sources-replay-restored", [sources_replay, *named_sources.values()])
    if source_sim_ok:
        try:
            source_sim_dir = simulation_dir(ROOT, source_sim_log)
        except (ValueError, OSError) as exc:
            require(False, f"source simulation validation: {exc}")
        else:
            files = sorted(source_sim_dir.glob("*.itf.json"))
            if require(len(files) == 100, f"source simulation produced {len(files)} traces"):
                run("sources-replay-simulated", [sources_replay, *files])

# 6. Real executables.
for mode in check_modes.select(("none", "speed")):
    (RUN / mode).mkdir()
    out_path = RUN / mode / "noko"
    ok, _ = run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", f"-o:{mode}", ATTR, f"-out:{out_path}"])
    if not ok:
        continue
    for name, fixtures in (("emit", emit_fixtures), ("binding", binding_fixtures), ("scope", scope_fixtures),
                           ("serve", serve_fixtures), ("sources", source_fixtures), ("source-recordings", source_recordings),
                           ("source-relay-matrix", source_relay_and_matrix), ("source-collisions", source_collision_and_filters),
                           ("source-revocation", source_revocation), ("source-marker", source_marker_recovery),
                           ("channel", channel_fixtures),
                           ("regression", regression_probes), ("redispatch", redispatch_discriminator)):
        try:
            fixtures(str(out_path))
            print(f"ok   {name}-{mode}", flush=True)
        except (AssertionError, OSError, ValueError, KeyError, subprocess.TimeoutExpired,
                http.client.HTTPException, owned.RaceFailed) as exc:
            require(False, f"{name}-{mode}: {type(exc).__name__}: {exc}")

# 7. Owned redispatch interruption fixtures and host failure controls.
for variant, case, failure in (("probe", "", ""), *(HOST_MUTANTS if faults else ())):
    binary = RUN / f"redispatch-{variant}"
    flags = ["-define:NOKO_REDISPATCH_PROBE=true"]
    if faults and variant != "probe":
        flags.append(f"-define:NOKO_REDISPATCH_HOST_MUTANT={variant}")
    ok, _ = run(f"redispatch-build-{variant}", ["odin", "build", "odin/cmd/noko", *check_modes.plain(),
                                               "-vet", ATTR, *flags, f"-out:{binary}"])
    if not ok:
        continue
    cases = (("scope", 0), ("count", 0), ("cuts", 0)) if not case else ((case, 1),)
    for selected, code in cases:
        cmd = ["python", "-B", __file__, "--redispatch-probe", binary, selected]
        ok, log = run(f"redispatch-{variant}-{selected}", cmd, expect=(code,))
        if failure:
            require(ok and any(line.startswith("AssertionError:") and failure in line for line in log.splitlines()),
                    f"{variant} did not fail its control")


require(rd_hashes == [hashlib.sha256(path.read_bytes()).digest() for path in rd_sources],
        "redispatch verification changed production or model sources")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("events emit serve gate ok")
