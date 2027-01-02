#!/usr/bin/env python3
"""Acceptance for the workflowSession query and its six command spellings.

    .raven/raven builds run -- python -B tests/graphql_session_snapshot/check.py BINARY [BINARY ...]

The gate passes a checked and an optimized build. Everything runs against the
real executables over real private stores in RAVEN_RUN_DIR and real ephemeral
loopback sockets, with a synthetic local provider process and no external
service, account, secret, user workspace or desktop. Expected output bytes are
written here independently of the source.

Source call counts and the foreign owner case are asserted by the Odin tests in
odin/cmd/noko. Stdlib only.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import secrets
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(ROOT / "tests"))
import one_shot  # noqa: E402
import owned  # noqa: E402

PROMPT_SENTINEL = "CANARY-SNAPSHOT-PROMPT-51c2"
CLI_USAGE = "usage: noko graphql|gql session|inspect-session|workflow-session N --store ROOT [--output json|jsonl|text]\n"
SERVE_USAGE = "usage: noko workflow serve --session-snapshot N --store ROOT --once --allow snapshot\n"
QUERY = "query($id: String!) { workflowSession(sessionId: $id) }"
SPELLINGS = [(p, a) for p in ("graphql", "gql") for a in ("session", "inspect-session", "workflow-session")]
MODES = [[], ["--output", "json"], ["--output", "jsonl"], ["--output", "text"]]
MAX_ID = 18446744073709551615


def envelope(code):
    return ('{"data":null,"errors":[{"message":"workflowSession failed","extensions":{"code":"%s"}}]}\n' % code)


NOT_FOUND = envelope("SESSION_NOT_FOUND")
STORE_ERROR = envelope("SESSION_STORE_ERROR")


def workflow(name, kind):
    nodes = [{"id": "seed", "kind": "literal", "text": PROMPT_SENTINEL}, {"id": "last", "kind": kind}]
    return {"format": "noko-local-v1", "id": name, "entryStepId": "start", "nodes": nodes,
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "end", "nodeId": "last"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "end"}}]}


PROVIDER = (ROOT / "tests" / "run_progress" / "provider.py").read_text()

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(os.path.realpath(tempfile.mkdtemp(prefix="graphql-session-snapshot.", dir=run_dir(ROOT))))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
CHANNELS = []
SECRETS = []
CHILDREN = []


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def cli(binary, args, timeout=60):
    p = subprocess.run([str(binary), *map(str, args)], stdin=subprocess.DEVNULL, capture_output=True, env=ENV,
                       cwd=RUN, timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def spawn(binary, args, stdin=subprocess.DEVNULL):
    p = subprocess.Popen([str(binary), *map(str, args)], stdin=stdin, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, env=ENV, cwd=RUN)
    CHILDREN.append(p)
    return p


def reap(p, timeout=60):
    """Collects one child under one deadline and drops it from CHILDREN. Returns
    (exit status or None for one that did not end in time, stdout, stderr)."""
    ended = owned.settle(p, timeout)
    if owned.collected(p) is not None and p in CHILDREN:
        CHILDREN.remove(p)
    check(not ended.errors, f"cleanup failed: {ended.errors}")
    code = None if ended.timed_out else ended.code
    return code, ended.out.decode("utf-8", "replace"), ended.err.decode("utf-8", "replace")


def tree(root):
    top = os.lstat(root)
    seen = {".": ("dir", top.st_mode & 0o7777, top.st_ino, top.st_mtime_ns)}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", st.st_mode & 0o7777, st.st_ino, st.st_mtime_ns)
            else:
                seen[rel] = ("file", st.st_mode & 0o7777, st.st_ino, st.st_mtime_ns,
                             hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


def expected_object(run_id, status):
    return ('{"parentSessionId":null,"rootSessionId":"%d","sessionId":"%d","status":%s}'
            % (run_id, run_id, json.dumps(status)))


def expected_bytes(run_id, status, mode):
    if mode[-1:] != ["text"]:
        return expected_object(run_id, status) + "\n"
    return ('parentSessionId: null\nrootSessionId: "%d"\nsessionId: "%d"\nstatus: %s\n'
            % (run_id, run_id, json.dumps(status)))


def snapshot(binary, store, run_id, mode=(), spelling=("graphql", "session")):
    got = cli(binary, [*spelling, run_id, "--store", store, *mode])
    CHANNELS.append(got[1] + got[2])
    return got


def fixture_text(body):
    interpreter = sys.executable
    if len(interpreter) < 100 and not any(ch.isspace() for ch in interpreter):
        return f"#!{interpreter}\n{body}"
    if any(ch in interpreter for ch in '"\\$`\n'):
        raise SystemExit("interpreter path cannot be quoted safely for the fixture header")
    return f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"\n{body}'


class Fixtures:
    def __init__(self, binary):
        self.binary = binary
        self.dir = Path(tempfile.mkdtemp(prefix=f"suite-{binary.parent.name}.", dir=RUN))

    def store(self, name):
        path = self.dir / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def document(self, name, value):
        path = self.dir / f"{name}.json"
        path.write_text(json.dumps(value))
        return path

    def literal(self, name, run_id, kind="pass"):
        store = self.store(name)
        wf = self.document(name, workflow("t", kind))
        code, _, err = cli(self.binary, ["workflow", "run", "--store", store, "--run-id", run_id, wf])
        check((code == 0) == (kind == "pass"), f"{name} run: {code} {err!r}")
        return store

    def family(self, name="family"):
        store = self.store(name)
        parent = workflow("parent", "pass")
        parent["steps"].append({"id": "after", "nodeId": "last"})
        parent["transitions"].append({"fromStepId": "end", "target": {"kind": "local", "toStepId": "after"}})
        # A child starts at a pass; its second step may be a literal.
        child = workflow("child", "pass")
        child["entryStepId"] = "end"
        child["transitions"] = [{"fromStepId": "end", "target": {"kind": "local", "toStepId": "start"}}]
        code, _, err = cli(self.binary, ["workflow", "run-child", "--store", store, "--run-id", 8, "--max-steps", 6,
                                         self.document("parent", parent), self.document("child", child)])
        check(code == 0, f"family run: {code} {err!r}")
        return store

    def agent(self, name, run_id, plan):
        """Start a real run over the synthetic provider and wait for its barrier."""
        store = self.store(name)
        dirs = {n: self.dir / f"{name}-{n}" for n in ("record", "wd", "home", "bin")}
        for d in dirs.values():
            d.mkdir(mode=0o700)
        exe = dirs["bin"] / "claude"
        exe.write_text(fixture_text(PROVIDER.replace("__RECORD__", str(dirs["record"]))))
        exe.chmod(0o755)
        (dirs["record"] / "plan-default").write_text("".join(line + "\n" for line in plan))
        wf = self.document(name, {
            "format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": PROMPT_SENTINEL}, {"id": "ag", "kind": "agent"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}}]})
        model_config = dirs["home"] / "model.conf"
        model_config.write_text(secrets.token_hex(8))
        model_config.chmod(0o600)
        p = spawn(self.binary, ["workflow", "run", "--store", store, "--run-id", run_id, "--max-steps", 5,
                                "--deadline-ms", 60000, "--authorize-launch", "--claude", exe, "--workdir", dirs["wd"],
                                "--home", dirs["home"], "--model", model_config.read_text(), "--stall-seconds", 30,
                                "--max-replacements", 1, wf])
        mark = dirs["record"] / "mark-1-started"
        end = time.monotonic() + 30
        while not mark.exists() and p.poll() is None and time.monotonic() < end:
            time.sleep(0.02)
        check(mark.exists(), f"{name}: the provider never reached its barrier")
        return store, p, dirs["record"]


class Host(one_shot.Host):
    """One snapshot host, owned from its launch."""

    def __init__(self, binary, store, run_id):
        super().__init__([str(binary), "workflow", "serve", "--session-snapshot", str(run_id), "--store", str(store),
                          "--once", "--allow", "snapshot"], ENV, RUN)
        SECRETS.append(self.token)

    def post(self, document=QUERY, run_id=None, token=None, body=None):
        if body is None:
            payload = {"query": document}
            if run_id is not None:
                payload["variables"] = {"id": str(run_id)}
            body = json.dumps(payload).encode()
        lines = [b"POST /graphql HTTP/1.1", b"Host: 127.0.0.1:%d" % self.port, b"Content-Type: application/json",
                 b"Content-Length: %d" % len(body), f"Authorization: Bearer {token or self.token}".encode()]
        reply, failure = self.request(b"\r\n".join(lines) + b"\r\n\r\n" + body, seconds=15.0)
        check(failure is None, f"the exchange failed: {failure}")
        head, _, text = reply.partition(b"\r\n\r\n")
        m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
        CHANNELS.append(text.decode("utf-8", "replace"))
        return (int(m.group(1)) if m else None), text.decode("utf-8", "replace")

    def finish(self, timeout=30):
        code, rest, err = super().finish(timeout)
        # Also a host that got no request: its output is withheld, so the scan
        # of CHANNELS cannot see the bearer that it wrote.
        check(not self.echoed, one_shot.ECHOED)
        CHANNELS.append(self.line + rest + err)
        return code

    def closed(self):
        try:
            socket.create_connection(("127.0.0.1", self.port), timeout=2).close()
        except OSError:
            return True
        return False


def served(binary, store, host_id, **send):
    """One request to a fresh real host of host_id. The store never changes."""
    before = tree(store)
    host = Host(binary, store, host_id)
    if not check(host.port is not None, f"{store.name}: no announced URL {host.line!r} {host.failure}"):
        host.finish(5)
        return None, ""
    status, body = host.post(**send)
    code = host.finish()
    check(code in (0, 1), f"{store.name}: host exit {code}")
    check(host.closed(), f"{store.name}: the listener stayed open")
    check(tree(store) == before, f"{store.name}: the host changed the store")
    return status, body


def parity(binary, store, run_id, status, full=True):
    before = tree(store)
    for spelling in SPELLINGS if full else SPELLINGS[:1]:
        for mode in MODES:
            got = snapshot(binary, store, run_id, mode, spelling)
            check(got == (0, expected_bytes(run_id, status, mode), ""), f"{store.name} {spelling} {mode}: {got}")
    check(tree(store) == before, f"{store.name}: a command changed the store")
    http, body = served(binary, store, run_id, run_id=run_id)
    want = '{"data":{"workflowSession":%s}}' % expected_object(run_id, status)
    check(http == 200 and body == want, f"{store.name}: host differs from the CLI: {http} {body}")


def refused(binary, store, run_id, want, what):
    absent = not store.is_dir()
    tracked = store.parent if absent else store
    before = tree(tracked)
    for spelling in SPELLINGS:
        for mode in MODES:
            label = f"{what} {' '.join(spelling)} {mode[-1] if mode else 'default'}"
            if absent:
                check(not os.path.lexists(store), f"{label}: the missing root already exists")
            got = snapshot(binary, store, run_id, mode, spelling)
            check(got == (1, want, ""), f"{label}: {got}")
            if absent:
                check(not os.path.lexists(store), f"{label}: a refused read created the root")
            check(tracked.is_dir() and tree(tracked) == before, f"{label}: a refused read changed {tracked.name}")


def discovery(binary, fx):
    for prefix, action in SPELLINGS:
        for flag in ("-h", "--help"):
            code, out, err = cli(binary, [prefix, action, flag])
            check(code == 0 and out.startswith(CLI_USAGE) and err == "", f"{prefix} {action} {flag}: {code} {err!r}")
    for flag in ("-h", "--help"):
        code, out, err = cli(binary, ["workflow", "serve", "--session-snapshot", flag])
        check(code == 0 and out.startswith(SERVE_USAGE) and err == "", f"serve help {flag}: {code} {err!r}")
    root = fx.dir / "never-created"
    bad = [[], ["7"], ["--store", root], ["0", "--store", root], ["07", "--store", root], ["-7", "--store", root],
           [str(MAX_ID + 1), "--store", root], ["../7", "--store", root], ["run.7", "--store", root],
           ["7", "--store", "relative"], ["7", "--store", root, "--output", "yaml"], ["7", "7", "--store", root],
           ["7", "--store", root, "--store", root], ["7", "--store", root, "extra"],
           ["7", "--session-store", root], ["7", "--store", root, "--include-children"]]
    for tail in bad:
        got = cli(binary, ["gql", "inspect-session", *tail])
        check(got == (2, "", CLI_USAGE), f"bad operands {tail}: {got}")
    for tail in (["7"], ["7", "--store", root, "--once"], ["7", "--store", root, "--once", "--allow", "family"],
                 ["07", "--store", root, "--once", "--allow", "snapshot"]):
        # stdin stays open: a usage failure must not wait for the secret.
        p = spawn(binary, ["workflow", "serve", "--session-snapshot", *tail], stdin=subprocess.PIPE)
        code = None
        try:
            code = p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
        _, out, err = reap(p)
        check((code, out, err) == (2, "", SERVE_USAGE), f"bad serve form {tail}: {code} {out!r} {err!r}")
    check(not root.exists(), "a usage failure created a store")
    for other in (["graphql", "sessions", "--help"], ["gql", "workflow-sessions", "--help"]):
        _, out, err = cli(binary, other)
        check(CLI_USAGE not in out + err, f"{other}: claimed an unrelated command")


def operand_order(binary, store, run_id):
    orders = [
        (["--store", store, run_id], []),
        ([run_id, "--output", "jsonl", "--store", store], []),
        (["--store", store, "--output", "json", run_id], []),
        (["--output", "text", run_id, "--store", store], ["--output", "text"]),
    ]
    for tail, mode in orders:
        got = cli(binary, ["gql", "session", *tail])
        CHANNELS.append(got[1] + got[2])
        check(got == (0, expected_bytes(run_id, "completed", mode), ""), f"operand order {tail}: {got}")


def broken_output(binary, store, run_id):
    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        p = subprocess.run([str(binary), "graphql", "session", str(run_id), "--store", str(store)],
                           stdin=subprocess.DEVNULL, stdout=write_end, stderr=subprocess.PIPE, env=ENV, cwd=RUN,
                           timeout=60)
    finally:
        os.close(write_end)
    check(p.returncode == 1 and p.stderr == b"snapshot unavailable\n", f"closed stdout: {p.returncode} {p.stderr!r}")


def damaged(binary, fx, singleton):
    def host(store, run_id):
        return store / ("h-%016x" % run_id)

    def sound(store, run_id):
        """The control. The same store reads before the damage."""
        got = snapshot(binary, store, run_id)
        check(got == (0, expected_bytes(run_id, "completed", []), ""), f"{store.name} before damage: {got}")

    def flip(path):
        data = bytearray(path.read_bytes())
        data[len(data) // 2] ^= 1
        path.write_bytes(bytes(data))

    def link(path):
        real = path.with_name(path.name + ".real")
        path.rename(real)
        os.symlink(real, path)

    def short(path):
        os.truncate(path, path.stat().st_size - 1)

    other = fx.literal("other-binding", 7, "fail")
    cases = [
        ("receipt-absent", lambda s: (host(s, 7) / "receipt").unlink()),
        ("receipt-flipped", lambda s: flip(host(s, 7) / "receipt")),
        ("receipt-short", lambda s: short(host(s, 7) / "receipt")),
        ("receipt-link", lambda s: link(host(s, 7) / "receipt")),
        ("receipt-stale", lambda s: shutil.copyfile(host(other, 7) / "receipt", host(s, 7) / "receipt")),
        ("binding-swapped", lambda s: shutil.copyfile(host(other, 7) / "binding", host(s, 7) / "binding")),
        ("journal-torn", lambda s: short(s / ("%016x" % 7) / "journal")),
        ("journal-flipped", lambda s: flip(s / ("%016x" % 7) / "journal")),
        ("journal-link", lambda s: link(s / ("%016x" % 7) / "journal")),
        ("journal-absent", lambda s: (s / ("%016x" % 7)).rename(s / "away")),
        ("host-absent", lambda s: host(s, 7).rename(s / "away")),
        ("host-link", lambda s: link(host(s, 7))),
        ("unsafe-root", lambda s: os.chmod(s, 0o755)),
    ]
    for name, damage in cases:
        store = fx.literal(name, 7)
        sound(store, 7)
        damage(store)
        refused(binary, store, 7, STORE_ERROR, name)
    for file in ("fbind", "frcpt"):
        for name, damage in (("absent", lambda p: p.unlink()), ("link", link), ("short", short)):
            store = fx.family(f"family-{file}-{name}")
            sound(store, 8)
            damage(host(store, 8) / file)
            refused(binary, store, 8, STORE_ERROR, f"family {file} {name}")
    refused(binary, singleton, 99, NOT_FOUND, "missing run")
    refused(binary, fx.dir / "no-such-root", 7, STORE_ERROR, "missing root")
    status, body = served(binary, singleton, 99, run_id=99)
    reply = json.loads(body) if body else {}
    check(status == 200 and reply.get("data") is None and
          [e.get("extensions", {}).get("code") for e in reply.get("errors", [])] == ["RESOLVER"],
          f"missing run over HTTP: {status} {body}")


def isolation(binary, singleton, other_run):
    cases = {
        "cross session variable": {"run_id": other_run},
        "cross session literal": {"document": '{ workflowSession(sessionId: "%d") }' % other_run},
        "leading zero": {"run_id": "07"},
        "other field": {"document": "{ sessionStatus { sessionId } }"},
        "list field": {"document": "{ workflowSessions }"},
        "mutation": {"document": 'mutation { workflowSession(sessionId: "7") }'},
        "two roots": {"document": '{ a: workflowSession(sessionId: "7") b: workflowSession(sessionId: "7") }'},
        "subselection": {"document": '{ workflowSession(sessionId: "7") { status } }'},
        "malformed document": {"document": "{ workflowSession("},
        "malformed json": {"body": b"{not json"},
        "oversized body": {"body": b"x" * 40000},
        "oversized document": {"document": QUERY + " " * 9000, "run_id": 7},
    }
    for name, send in cases.items():
        status, body = served(binary, singleton, 7, **send)
        check("rootSessionId" not in body, f"{name}: data in a rejected response: {body[:200]}")
        check(status != 200 or "errors" in body, f"{name}: HTTP 200 without errors: {body[:200]}")
    status, body = served(binary, singleton, 7, run_id=7, token="0" * 64)
    check(status == 401 and "rootSessionId" not in body, f"wrong bearer: {status} {body}")
    host = Host(binary, singleton, 7)
    if check(host.port is not None, "disconnect: no host"):
        socket.create_connection(("127.0.0.1", host.port), timeout=5).close()
        check(host.finish() in (0, 1), "disconnect: the host did not end")
        check(host.closed(), "disconnect: a second connection was accepted")


def lifecycle(binary, fx):
    store, p, record = fx.agent("pending-success", 9, ["mark started", "wait go", "result ok"])
    # The writer is parked on the provider barrier. A read that overlaps its
    # last append fails closed, so wait a bounded time for a quiet head.
    for _ in range(50):
        if snapshot(binary, store, 9)[0] == 0:
            break
        time.sleep(0.1)
    parity(binary, store, 9, None)
    (record / "go-1-go").write_text("")
    code, _, err = reap(p)
    check(code == 0, f"pending run did not succeed: {code} {err!r}")
    parity(binary, store, 9, "completed", full=False)

    store, p, _ = fx.agent("cancel", 10, ["term receipt", "mark started", "think", "hang 30"])
    p.send_signal(signal.SIGINT)
    code, _, err = reap(p)
    check(code == 130, f"interrupted run: {code} {err!r}")
    parity(binary, store, 10, "cancelled")


def suite(binary):
    print(f"== {binary.parent.name}/{binary.name}", flush=True)
    fx = Fixtures(binary)
    discovery(binary, fx)
    singleton = fx.literal("singleton", 7)
    # A host that receives no request expires at its own deadline.
    idle = Host(binary, singleton, 7)
    parity(binary, singleton, 7, "completed")
    parity(binary, fx.literal("failure", 11, "fail"), 11, "failed")
    parity(binary, fx.literal("lowest", 1), 1, "completed", full=False)
    parity(binary, fx.literal("highest", MAX_ID), MAX_ID, "completed", full=False)
    family = fx.family()
    parity(binary, family, 8, "completed")
    operand_order(binary, singleton, 7)
    broken_output(binary, singleton, 7)
    damaged(binary, fx, singleton)
    # Both runs exist in one store, so a cross session denial hides a real run.
    pair = fx.literal("pair", 7)
    code, _, err = cli(binary, ["workflow", "run", "--store", pair, "--run-id", 8, fx.dir / "pair.json"])
    check(code == 0, f"second run of the pair store: {code} {err!r}")
    parity(binary, pair, 8, "completed", full=False)
    isolation(binary, pair, 8)
    lifecycle(binary, fx)
    check(idle.finish(75) == 124, "an idle host did not expire with 124")
    check(idle.port is None or idle.closed(), "the expired listener stayed open")


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    try:
        for binary in binaries:
            suite(Path(binary).resolve())
        for text in CHANNELS:
            check(PROMPT_SENTINEL not in text and str(RUN) not in text and not any(s in text for s in SECRETS),
                  "a secret, prompt sentinel or private path reached an output")
    finally:
        one_shot.close_all()
        owned.reap(CHILDREN, grace=0.0)
        CHILDREN.clear()
        print(f"checked={CHECKED[0]} failures={len(FAILURES)} scratch={RUN}", flush=True)
    if FAILURES:
        print("FAILED:", *FAILURES, sep="\n  ")
        return 1
    print("graphql session snapshot acceptance ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
