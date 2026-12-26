#!/usr/bin/env python3
"""Differential CLI checks for the single planhost admission decision.

Usage: python odin/planhost/tests/check.py

Builds the real `noko` binary in debug and optimized modes and runs the
same captured bytes across validate, inspect (strict and plain), run
(strict and plain) and serve (strict and plain, startup rejection plus
loopback where the sandbox permits bind). Expected digests are computed
independently here (SHA-256 with the flowplan instance framing), and
expected diagnostic offsets are byte positions in the fixtures. A
synthetic Claude fixture records every launch; invalid candidates must
produce zero launches. No network beyond 127.0.0.1, no provider, no
credential. All scratch lives under .raven/noko-planhost and the
checkout-hashed build root. Every command runs in the foreground to a
terminal exit with a complete log under the run directory.
"""
import hashlib
import json
import os
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
# A loaded machine needs longer than one CLI probe to optimize the whole CLI.
BUILD_TIMEOUT = 3000
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

BASE = ROOT / ".raven" / "noko-planhost"
BASE.mkdir(parents=True, exist_ok=True)
RUN = Path(tempfile.mkdtemp(prefix="check.", dir=BASE))
BUILD = build_dir(ROOT)
try:
    PRIVATE = Path(tempfile.mkdtemp(prefix="run.", dir=BUILD)).resolve()
except OSError:
    PRIVATE = Path(tempfile.mkdtemp(prefix="run.", dir=RUN)).resolve()
ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
FX = RUN / "fx"
FX.mkdir()
WORK = RUN / "work"
WORK.mkdir()
CLAUDE_HOME = WORK / "home"
CLAUDE_HOME.mkdir()
(WORK / "wd").mkdir()
CLAUDE = WORK / "claude"
CLAUDE.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
CLAUDE.chmod(0o755)
(CLAUDE_HOME / "script.json").write_text(json.dumps(
    {"rules": [{"prompt": "hi", "action": "reply", "text": "green"},
               {"prompt": "\u732b\U0001f642seed", "action": "reply", "text": "green"}]},
    ensure_ascii=False), encoding="utf-8")

failures = []
checked = [0]
counter = [0]
lines = []
bind_blocked = [False]


def say(text):
    print(text, flush=True)
    lines.append(text)


def record(label, ok, detail=""):
    checked[0] += 1
    if not ok:
        failures.append(f"{label}: {detail}")
        say(f"  FAIL {label}: {detail}")
    else:
        say(f"  ok   {label}")


def run_logged(label, cmd, *, env=None, stdin_data=b"", timeout=120):
    counter[0] += 1
    log = RUN / f"{counter[0]:02d}-{label}.log"
    try:
        p = subprocess.run([str(c) for c in cmd], cwd=ROOT, env=env or ENV,
                           input=stdin_data, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=timeout)
        code, out, err = p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        code, out, err = -9, e.stdout or b"", (e.stderr or b"") + b"\nTIMEOUT\n"
    except OSError as exc:
        code, out, err = 127, b"", f"launch failed: {exc}\n".encode()
    log.write_bytes(b"$ " + " ".join(str(c) for c in cmd).encode() + b"\n--stdout--\n" + out +
                    b"\n--stderr--\n" + err + f"\n[exit {code}]\n".encode())
    say(f"  {'ok  ' if code == 0 else 'FAIL'} {label}: exit {code} log: {log}")
    return code, out, err


def cli(binpath, label, args, code, out, err, stdin_data=b""):
    c, o, e = run_logged(label, [binpath, *args], stdin_data=stdin_data)
    record(label, (c, o, e) == (code, out, err),
           f"expected {(code, out, err)!r}, got {(c, o, e)!r}")


def write(name, data):
    p = FX / name
    p.write_bytes(data if isinstance(data, bytes) else data.encode())
    return str(p)


def instance_digest(rev):
    return hashlib.sha256(b"noko-instance-1" + rev + struct.pack(">I", 0)).digest()


def launches():
    log = CLAUDE_HOME / "launches.log"
    return log.read_text().count("\n") if log.exists() else 0


def serve_once(binpath, label, serve_args, path, query=None, auth=True):
    """Start serve, feed the secret, optionally query once, expect exit."""
    token = secrets.token_hex(32)
    p = subprocess.Popen([str(binpath), "workflow", "serve", *serve_args, path],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, cwd=ROOT, env=ENV)
    try:
        p.stdin.write((token + "\n").encode())
        p.stdin.close()
    except BrokenPipeError:
        pass
    line = p.stdout.readline().decode("latin-1").strip()
    body = b""
    status = None
    if line and query is not None:
        headers = {"Content-Type": "application/json"}
        if auth:
            headers["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(line, data=json.dumps({"query": query}).encode(),
                                     headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                status, body = r.status, r.read()
        except urllib.error.HTTPError as e:
            status, body = e.code, e.read()
        except Exception as e:  # bind may be sandbox-blocked
            if isinstance(e, urllib.error.URLError) and "Permission" in str(e):
                bind_blocked[0] = True
            status, body = None, str(e).encode()
    try:
        rc = p.wait(timeout=30)
    except subprocess.TimeoutExpired:
        p.kill()
        rc = p.wait(timeout=10)
    err = p.stderr.read().decode("latin-1")
    # A valid --once serve that announced its URL exits 0 after its
    # one request; a startup rejection exits 1 with no URL. Accepting
    # either for either case hid real failures.
    want_rc = 0 if line else 1
    record(label + " exit", rc == want_rc, f"rc={rc} want={want_rc} line={line!r} err={err!r}")
    return rc, line, err, status, body


def serve_multi(binpath, label, serve_args, path, queries):
    """One non---once serve instance: announce, run every query against
    the same frozen snapshot, then terminate the owned process.
    queries: list of (qlabel, query, auth). Returns {qlabel: (status, body)}."""
    token = secrets.token_hex(32)
    proc = subprocess.Popen([str(binpath), "workflow", "serve", *serve_args, path],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, cwd=ROOT, env=ENV)
    try:
        proc.stdin.write((token + "\n").encode())
        proc.stdin.close()
    except BrokenPipeError:
        pass
    line = proc.stdout.readline().decode("latin-1").strip()
    results = {}
    if not line:
        try:
            rc = proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            rc = proc.wait(timeout=10)
        err = proc.stderr.read().decode("latin-1")
        record(label + " announce", False, f"no URL rc={rc} err={err!r}")
        return results
    for qlabel, query, auth in queries:
        if qlabel == "__replace__":
            Path(path).write_bytes(query.encode() if isinstance(query, str) else query)
            results[qlabel] = (None, b"")
            continue
        headers = {"Content-Type": "application/json"}
        if auth:
            headers["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(line, data=json.dumps({"query": query}).encode(),
                                     headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                results[qlabel] = (r.status, r.read())
        except urllib.error.HTTPError as e:
            results[qlabel] = (e.code, e.read())
        except Exception as e:
            results[qlabel] = (None, str(e).encode())
    proc.terminate()
    try:
        rc = proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()
        rc = proc.wait(timeout=10)
    err = proc.stderr.read().decode("latin-1")
    # SIGTERM handler _exit(143); -15 if terminated before install.
    record(label + " terminate", rc in (-15, 0, 1, 143) and err == "", f"rc={rc} err={err!r}")
    return results


def main():
    try:
        return differential()
    finally:
        shutil.rmtree(PRIVATE, ignore_errors=True)


def differential():
    say(f"planhost checks: run directory {RUN}")
    say(f"temporary directory {PRIVATE}")
    binaries = {}
    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        b = RUN / f"noko-{mode}"
        # Optimizing the full CLI can take longer than a single CLI probe.
        code, _, err = run_logged(
            f"build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", *flags, "-out:" + str(b)],
            timeout=BUILD_TIMEOUT,
        )
        ready = code == 0 and b.is_file() and os.access(b, os.X_OK)
        if err.endswith(b"\nTIMEOUT\n"):
            reason = f"timeout after {BUILD_TIMEOUT}s"
        elif code == 127 and err.startswith(b"launch failed:"):
            reason = err.decode(errors="replace").strip()
        else:
            reason = f"exit {code}" if code else "missing executable"
        record(f"build-{mode}", ready, reason)
        if not ready:
            return summary()
        binaries[mode] = b
    binp = binaries[check_modes.last("debug")]

    fanout_path = ROOT / "examples/workflows/fanout.json"
    fanout = fanout_path.read_bytes()
    rev = hashlib.sha256(fanout).digest()
    inst = instance_digest(rev)
    validate_line = (b'{"revision":"' + rev.hex().encode() + b'","instance":"' + inst.hex().encode() +
                     b'","maxIssues":256}\n')
    inspect_line = (b'{"revision":"' + rev.hex().encode() + b'","instance":"' + inst.hex().encode() +
                    b'","maxIssues":256,"entryStep":0,"nodeCount":2,"stepCount":3,"dependencyCount":2,"diagnosticCount":0}\n')
    fan = str(fanout_path)

    # F1: identical bytes, identical digests on every surface.
    cli(binp, "validate-strict", ["workflow", "validate", "--file", fan], 0, validate_line, b"")
    cli(binp, "inspect-strict", ["workflow", "inspect", "--file", fan], 0, inspect_line, b"")
    cli(binp, "inspect-plain-versioned", ["workflow", "inspect", fan], 0, inspect_line, b"")
    cli(binp, "run-plain", ["workflow", "run", fan], 0, b'["left","right"]\n', b"")
    cli(binp, "run-strict", ["workflow", "run", "--file", fan], 0, b'["left","right"]\n', b"")
    cli(binp, "run-strict-budget4", ["workflow", "run", "--file", fan, "--max-steps", "4"], 0, b'["left","right"]\n', b"")
    cli(binp, "run-plain-budget3", ["workflow", "run", "--max-steps", "3", fan], 1, b"", b"noko: workflow run: step_limit\n")
    cli(binp, "validate-bare-usage", ["workflow", "validate", fan], 2, b"", b"noko: workflow: usage\n")
    cli(binp, "run-bare-usage", ["workflow", "run"], 2, b"", b"noko: workflow run: usage\n")
    cli(binp, "validate-help", ["workflow", "validate", "--help"], 0,
        b"usage: noko workflow validate [--check-agent] --file FILE\nValidate one versioned local workflow file at FILE. On success prints one compact line with revision, instance and maxIssues. Admission is the same decision used by inspect, run and serve.\n", b"")
    # Expected text: odin/flowgraph/tests/workflow_help.golden.
    cli(binp, "workflow-help-preserved", ["workflow", "--help"], 0,
        (ROOT / "odin/flowgraph/tests/workflow_help.golden").read_bytes(), b"")
    # The debug binary agrees on the headline surfaces.
    if len(binaries) > 1:
        cli(binaries["debug"], "validate-debug", ["workflow", "validate", "--file", fan], 0, validate_line, b"")
        cli(binaries["debug"], "run-debug", ["workflow", "run", fan], 0, b'["left","right"]\n', b"")


    # F2: concurrency 3. Offset is the byte position of the value 3.
    f2_text = fanout.decode().replace('"concurrency": 2', '"concurrency": 3')
    f2_off = f2_text.index('"concurrency": 3') + len('"concurrency": ')
    f2 = write("f2.json", f2_text)
    f2_diag = f"noko: workflow: Schema Invalid_Value None $.transitions[0].target.fanoutDecl.concurrency@{f2_off}\n".encode()
    cli(binp, "f2-validate", ["workflow", "validate", "--file", f2], 1, b"", f2_diag)
    cli(binp, "f2-inspect-strict", ["workflow", "inspect", "--file", f2], 1, b"", f2_diag)
    cli(binp, "f2-inspect-plain", ["workflow", "inspect", f2], 1, b"", b"noko: workflow: invalid_plan\n")
    cli(binp, "f2-run-plain", ["workflow", "run", f2], 1, b"", b"noko: workflow run: invalid_plan\n")
    cli(binp, "f2-run-strict", ["workflow", "run", "--file", f2], 1, b"", f2_diag)
    rc, line, err, _, _ = serve_once(binp, "f2-serve-strict", ["--once", "--file"], f2)
    record("f2-serve-strict diag", rc == 1 and line == "" and err.encode() == f2_diag, f"rc={rc} line={line!r} err={err!r}")
    rc, line, err, _, _ = serve_once(binp, "f2-serve-plain", ["--once"], f2)
    record("f2-serve-plain compact", rc == 1 and line == "" and err == "noko: workflow serve: invalid_plan\n", f"rc={rc} err={err!r}")

    # Agent admission: like profiles across all four surfaces.
    agent = {"format": "noko-local-v1", "id": "t", "entryStepId": "s",
             "nodes": [{"id": "seed", "kind": "literal", "text": "hi"}, {"id": "a", "kind": "agent"}],
             "steps": [{"id": "s", "nodeId": "seed"}, {"id": "x", "nodeId": "a"}],
             "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "x"}}]}
    agent_path = write("agent.json", json.dumps(agent))
    agent_off = json.dumps(agent).index('"id": "x"') + len('"id": ')
    agent_diag = f"noko: workflow: Admission Denied Agent $.steps[1].id@{agent_off}\n".encode()
    cli(binp, "agent-validate-nocheck", ["workflow", "validate", "--file", agent_path], 1, b"", agent_diag)
    c, o, e = run_logged("agent-validate-check", [binp, "workflow", "validate", "--check-agent", "--file", agent_path])
    record("agent-validate-check", c == 0 and o.startswith(b'{"revision":"') and e == b"", f"{c} {o!r} {e!r}")
    cli(binp, "agent-inspect-plain", ["workflow", "inspect", agent_path], 1, b"", b"noko: workflow: denied\n")
    cli(binp, "agent-run-nogrant", ["workflow", "run", agent_path], 1, b"", b"noko: workflow run: denied\n")
    cli(binp, "agent-run-strict-nogrant", ["workflow", "run", "--file", agent_path], 1, b"", agent_diag)
    record("agent-no-launch-yet", launches() == 0, f"launches={launches()}")

    # Synthetic launcher: valid launches exactly once per run; invalid
    # candidates with a complete grant launch zero times.
    grant = ["--authorize-launch", "--claude", str(CLAUDE), "--workdir", str(WORK / "wd"), "--home", str(CLAUDE_HOME)]
    cli(binp, "agent-run-synthetic", ["workflow", "run", *grant, agent_path], 0, b"green\n", b"")
    record("agent-launched-once", launches() == 1, f"launches={launches()}")
    cli(binp, "agent-run-synthetic-strict", ["workflow", "run", "--file", agent_path, *grant], 0, b"green\n", b"")
    record("agent-launched-twice", launches() == 2, f"launches={launches()}")
    cli(binp, "f2-run-with-grant", ["workflow", "run", "--file", f2, *grant], 1, b"", f2_diag)
    record("f2-zero-launch", launches() == 2, f"launches={launches()}")
    bogus = dict(agent)
    bogus["bogus"] = 1
    bogus_path = write("agent-bogus.json", json.dumps(bogus))
    c, o, e = run_logged("agent-bogus-with-grant", [binp, "workflow", "run", "--file", bogus_path, *grant])
    record("agent-bogus-zero-launch", c == 1 and o == b"" and e.startswith(b"noko: workflow: Schema Unsupported") and launches() == 2,
           f"{c} {o!r} {e!r} launches={launches()}")

    # F2 Role_Conflict: joinStepId collides with the worker step.
    # The diagnostic must carry the join reference as the primary
    # location and the worker declaration as the related location,
    # byte offsets computed from the fixture text here.
    role_text = fanout.decode().replace('"joinStepId": "end"', '"joinStepId": "each"')
    role_path = write("f2-role.json", role_text)
    join_off = role_text.index('"each"', role_text.index('"joinStepId"'))
    worker_off = role_text.rfind("{", 0, role_text.index('"id": "each"'))
    role_diag = (f"noko: workflow: Graph Role_Conflict None "
                 f"$.transitions[0].target.joinStepId@{join_off} related=$.steps[1]@{worker_off}\n").encode()
    cli(binp, "f2-role-validate", ["workflow", "validate", "--file", role_path], 1, b"", role_diag)
    cli(binp, "f2-role-inspect-plain", ["workflow", "inspect", role_path], 1, b"", b"noko: workflow: invalid_plan\n")
    cli(binp, "f2-role-run-grant", ["workflow", "run", "--file", role_path, *grant], 1, b"", role_diag)
    record("f2-role-zero-launch", launches() == 2, f"launches={launches()}")

    # F2 after a valid early agent step: the whole plan is rejected at
    # compile time, so even a complete grant launches zero times.
    early = {"format": "noko-local-v1", "id": "demo", "entryStepId": "pre",
             "nodes": [{"id": "seed", "kind": "literal", "text": "go"},
                       {"id": "copy", "kind": "pass"}, {"id": "a", "kind": "agent"}],
             "steps": [{"id": "pre", "nodeId": "a"}, {"id": "start", "nodeId": "seed"},
                       {"id": "each", "nodeId": "copy"}, {"id": "end", "nodeId": "copy"}],
             "transitions": [{"fromStepId": "pre", "target": {"kind": "local", "toStepId": "start"}},
                             {"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each",
                              "joinStepId": "end", "fanoutDecl": {"items": ["left", "right"], "concurrency": 3}}}]}
    early_text = json.dumps(early)
    early_path = write("f2-early-agent.json", early_text)
    early_off = early_text.index('"concurrency": 3') + len('"concurrency": ')
    early_diag = f"noko: workflow: Schema Invalid_Value None $.transitions[1].target.fanoutDecl.concurrency@{early_off}\n".encode()
    cli(binp, "f2-early-validate-check", ["workflow", "validate", "--check-agent", "--file", early_path], 1, b"", early_diag)
    cli(binp, "f2-early-run-grant", ["workflow", "run", "--file", early_path, *grant], 1, b"", early_diag)
    cli(binp, "f2-early-run-plain-grant", ["workflow", "run", *grant, early_path], 1, b"", b"noko: workflow run: invalid_plan\n")
    record("f2-early-zero-launch", launches() == 2, f"launches={launches()}")

    # --check-agent is a read-surface profile; run must reject it as
    # usage before any snapshot or launch.
    cli(binp, "run-check-agent-plain-reject", ["workflow", "run", "--check-agent", agent_path], 2, b"", b"noko: workflow run: usage\n")
    cli(binp, "run-check-agent-strict-reject", ["workflow", "run", "--file", agent_path, "--check-agent"], 2, b"", b"noko: workflow run: usage\n")
    record("check-agent-run-zero-launch", launches() == 2, f"launches={launches()}")

    # Strict serve without --check-agent rejects the agent fixture at
    # startup with the full diagnostic (never an HTTP response).
    rc, line, err, _, _ = serve_once(binp, "agent-serve-strict-nocheck", ["--once", "--file"], agent_path)
    record("agent-serve-strict-nocheck diag", rc == 1 and line == "" and err.encode() == agent_diag,
           f"rc={rc} line={line!r} err={err!r}")

    # F3: inherited noko-plan-1, multibyte parameter default used as a
    # prefix, reversed branch declaration order (otherwise first).
    f3 = {"format": "noko-plan-1", "id": "r", "entryStepId": "s",
          "parameters": [{"name": "p", "type": "text", "default": "\u732b\U0001f642"}],
          "nodes": [{"id": "n", "kind": "literal", "text": "seed"}, {"id": "a", "kind": "agent"},
                    {"id": "b", "kind": "literal", "text": "matched"},
                    {"id": "c", "kind": "literal", "text": "fallback"}],
          "steps": [{"id": "s", "nodeId": "n"},
                    {"id": "work", "nodeId": "a", "input": {"kind": "prefix", "value": {"param": "p"}}},
                    {"id": "greenStep", "nodeId": "b"}, {"id": "redStep", "nodeId": "c"}],
          "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "work"}},
                          {"fromStepId": "work", "target": {"kind": "local", "toStepId": "redStep", "otherwise": True}},
                          {"fromStepId": "work", "target": {"kind": "local", "toStepId": "greenStep", "equals": "green"}}]}
    f3_text = json.dumps(f3, ensure_ascii=False)
    f3_path = write("f3.json", f3_text.encode("utf-8"))
    f3_rev = hashlib.sha256(f3_text.encode("utf-8")).digest()
    # Instance framing with one parameter row (bindings.odin
    # plan_hashes): "noko-instance-1" || revision || be32(count)
    # then per row be32(len(name))||name || be32(len(value))||value.
    def _be(n):
        return struct.pack(">I", n)
    _h = hashlib.sha256()
    _h.update(b"noko-instance-1")
    _h.update(f3_rev)
    _h.update(_be(1))
    for _part in ("p", "\u732b\U0001f642"):
        _b = _part.encode("utf-8")
        _h.update(_be(len(_b)))
        _h.update(_b)
    f3_inst = _h.digest()
    cli(binp, "f3-validate-check", ["workflow", "validate", "--check-agent", "--file", f3_path], 0,
        b'{"revision":"' + f3_rev.hex().encode() + b'","instance":"' + f3_inst.hex().encode() + b'","maxIssues":256,'
        b'"agentAccess":[{"node":"a","agentSandbox":"danger-full-access","source":"default"}]}\n', b"")
    cli(binp, "f3-inspect-check", ["workflow", "inspect", "--check-agent", "--file", f3_path], 0,
        b'{"revision":"' + f3_rev.hex().encode() + b'","instance":"' + f3_inst.hex().encode() +
        b'","maxIssues":256,"entryStep":0,"nodeCount":4,"stepCount":4,"dependencyCount":3,"diagnosticCount":0}\n', b"")
    cli(binp, "f3-inspect-plain-denied", ["workflow", "inspect", f3_path], 1, b"", b"noko: workflow: denied\n")
    c, o, e = run_logged("f3-run-synthetic", [binp, "workflow", "run", *grant, f3_path])
    record("f3-run-synthetic green via equality branch", c == 0 and o == b"matched\n" and e == b"" and launches() == 3,
           f"{c} {o!r} {e!r} launches={launches()}")

    # Thirteen remaining strict run tokens (six option/value pairs and
    # the authorization flag) succeed; the plain equivalent agrees.
    full_opts = [*grant, "--model", "claude-test-1", "--max-steps", "4", "--deadline-ms", "300000"]
    c, o, e = run_logged("run-strict-13-tokens", [binp, "workflow", "run", "--file", agent_path, *full_opts])
    record("run-strict-13-tokens", c == 0 and o == b"green\n" and e == b"" and launches() == 4,
           f"{c} {o!r} {e!r} launches={launches()}")
    c, o, e = run_logged("run-plain-13-tokens", [binp, "workflow", "run", *full_opts, agent_path])
    record("run-plain-13-tokens", c == 0 and o == b"green\n" and e == b"" and launches() == 5,
           f"{c} {o!r} {e!r} launches={launches()}")

    # Canary scan: source-carried secrets never reach diagnostics,
    # summaries or errors on any surface.
    canary = dict(agent)
    canary["bogus"] = "CANARY-SECRET-9173"
    canary_path = write("canary.json", json.dumps(canary))
    for label, args in (("canary-validate", ["workflow", "validate", "--file", canary_path]),
                        ("canary-inspect-plain", ["workflow", "inspect", canary_path]),
                        ("canary-run-strict", ["workflow", "run", "--file", canary_path])):
        c, o, e = run_logged(label, [binp, *args])
        record(label + " no-canary", c == 1 and o == b"" and b"CANARY-SECRET-9173" not in e and b"CANARY" not in o,
               f"{c} {o!r} {e!r}")
    record("canary-zero-launch", launches() == 5, f"launches={launches()}")

    # Strict argv shapes fail before IO (no snapshot, no launch).
    before = launches()
    cli(binp, "run-strict-help-tail", ["workflow", "run", "--file", fan, "--help"], 2, b"", b"noko: workflow run: usage\n")
    cli(binp, "run-strict-dup-file", ["workflow", "run", "--file", fan, "--file", fan], 2, b"", b"noko: workflow run: usage\n")
    cli(binp, "run-plain-file-after-opts", ["workflow", "run", "--max-steps", "4", "--file", fan], 2, b"", b"noko: workflow run: usage\n")
    many = ["workflow", "run", "--file", fan] + ["--max-steps", "1"] * 7
    cli(binp, "run-strict-14-tokens", many, 2, b"", b"noko: workflow run: usage\n")
    record("argv-zero-launch", launches() == before, f"launches={launches()}")

    # Symlink matrix (design F6): plain file commands follow the final
    # symlink; strict forms and both serve modes refuse it with io.
    link = FX / "fanlink.json"
    if link.exists() or link.is_symlink():
        link.unlink()
    link.symlink_to(fanout_path)
    cli(binp, "symlink-inspect-plain", ["workflow", "inspect", str(link)], 0, inspect_line, b"")
    cli(binp, "symlink-run-plain", ["workflow", "run", str(link)], 0, b'["left","right"]\n', b"")
    cli(binp, "symlink-inspect-strict", ["workflow", "inspect", "--file", str(link)], 1, b"", b"noko: workflow: io\n")
    cli(binp, "symlink-validate-strict", ["workflow", "validate", "--file", str(link)], 1, b"", b"noko: workflow: io\n")
    cli(binp, "symlink-run-strict", ["workflow", "run", "--file", str(link)], 1, b"", b"noko: workflow run: io\n")
    rc, line, err, _, _ = serve_once(binp, "symlink-serve-strict", ["--once", "--file"], str(link))
    record("symlink-serve-strict io", rc == 1 and line == "" and err == "noko: workflow serve: io\n", f"rc={rc} err={err!r}")
    rc, line, err, _, _ = serve_once(binp, "symlink-serve-plain", ["--once"], str(link))
    record("symlink-serve-plain io", rc == 1 and line == "" and err == "noko: workflow serve: io\n", f"rc={rc} err={err!r}")

    # Unversioned preview vs strict rejection; oversize synthesized limit.
    unv = write("unv.json", '{"id":"w","nodes":[{"id":"A"}]}')
    cli(binp, "unv-inspect-plain", ["workflow", "inspect", unv], 0,
        b'{"entry":"A","steps":1,"transitions":0,"unreachable":[],"cyclic":[]}\n', b"")
    c, o, e = run_logged("unv-inspect-strict", [binp, "workflow", "inspect", "--file", unv])
    record("unv-inspect-strict rejects", c == 1 and o == b"" and e.startswith(b"noko: workflow: Schema Missing_Field None $.format@"), f"{c} {o!r} {e!r}")
    big = write("big.json", b'{"format":"noko-local-v1","pad":"' + b"x" * (1 << 20) + b'"}')
    cli(binp, "big-validate-limit", ["workflow", "validate", "--file", big], 1, b"", b"noko: workflow: Syntax Limit None $@0\n")
    cli(binp, "big-inspect-plain-limit", ["workflow", "inspect", big], 1, b"", b"noko: workflow: limit\n")

    # Bounded cycle: admitted, ceiling from the document, run hits budget.
    cycle = {"format": "noko-plan-1", "id": "c", "entryStepId": "s0", "maxIssues": 4,
             "nodes": [{"id": "lit", "kind": "literal", "text": "x"}, {"id": "cp", "kind": "pass"}],
             "steps": [{"id": "s0", "nodeId": "lit"}, {"id": "s1", "nodeId": "cp"}],
             "transitions": [{"fromStepId": "s0", "target": {"kind": "local", "toStepId": "s1"}},
                             {"fromStepId": "s1", "target": {"kind": "local", "toStepId": "s0"}}]}
    cycle_path = write("cycle.json", json.dumps(cycle))
    c, o, e = run_logged("cycle-validate", [binp, "workflow", "validate", "--file", cycle_path])
    record("cycle-validate ceiling", c == 0 and b'"maxIssues":4' in o and e == b"", f"{c} {o!r} {e!r}")
    c, o, e = run_logged("cycle-inspect", [binp, "workflow", "inspect", cycle_path])
    record("cycle-inspect diagnostics", c == 0 and b'"diagnosticCount":2' in o, f"{c} {o!r} {e!r}")
    cli(binp, "cycle-run-budget", ["workflow", "run", cycle_path], 1, b"", b"noko: workflow run: step_limit\n")

    # Loopback GraphQL: metadata must equal the CLI digests. When the
    # sandbox forbids bind(2), this is recorded as blocked, never passed:
    # startup-rejection cases above still ran, and the same resolver path
    # is covered in-memory by odin/flowapi tests.
    probe = socket.socket()
    try:
        probe.bind(("127.0.0.1", 0))
        probe.close()
        can_bind = True
    except OSError:
        can_bind = False
        bind_blocked[0] = True
    if can_bind:
        q = "{ metadata { nodeCount stepCount dependencyCount diagnosticCount entryStep revision instance maxIssues } }"
        rc, line, err, status, body = serve_once(binp, "serve-strict-fanout", ["--once", "--file"], fan, q)
        data = json.loads(body)["data"]["metadata"] if body else {}
        record("serve-strict metadata digests",
               status == 200 and data.get("revision") == rev.hex() and data.get("instance") == inst.hex()
               and data.get("maxIssues") == 256 and data.get("dependencyCount") == 2,
               f"status={status} body={body!r} err={err!r}")
        rc, line, err, status, body = serve_once(binp, "serve-plain-fanout", ["--once"], fan, q)
        data = json.loads(body)["data"]["metadata"] if body else {}
        record("serve-plain metadata equals strict",
               status == 200 and data.get("revision") == rev.hex() and data.get("instance") == inst.hex(),
               f"status={status} body={body!r} err={err!r}")
        rc, line, err, status, body = serve_once(binp, "serve-plain-unv", ["--once"], unv, q)
        data = json.loads(body)["data"]["metadata"] if body else {}
        record("serve-plain preview digests empty",
               status == 200 and data.get("revision") == "" and data.get("instance") == "" and data.get("maxIssues") == 0,
               f"status={status} body={body!r} err={err!r}")
        rc, line, err, status, body = serve_once(binp, "serve-strict-unauth", ["--once", "--file"], fan, q, auth=False)
        record("serve-strict unauthenticated", status == 401, f"status={status} body={body!r} err={err!r}")
        # --check-agent on strict serve admits the agent fixture with
        # digests computed independently from its captured bytes.
        agent_bytes = Path(agent_path).read_bytes()
        agent_rev = hashlib.sha256(agent_bytes).digest()
        rc, line, err, status, body = serve_once(
            binp, "serve-strict-check-agent", ["--once", "--check-agent", "--file"], agent_path, q)
        data = json.loads(body)["data"]["metadata"] if body else {}
        record("serve-strict-check-agent metadata",
               status == 200 and data.get("revision") == agent_rev.hex()
               and data.get("instance") == instance_digest(agent_rev).hex() and data.get("nodeCount") == 2,
               f"status={status} body={body!r} err={err!r}")

        # Full page surface on one frozen instance, including the
        # post-capture file replacement (F6): after the snapshot is
        # announced the file is overwritten with a rejected document;
        # metadata and pages must stay pinned to the captured bytes.
        frozen = write("frozen.json", fanout)
        results = serve_multi(binp, "serve-pages", ["--file"], frozen, [
            ("meta1", q, True),
            ("nodes1", "{ nodes(offset:0,limit:1){index stepCount} }", True),
            ("nodes2", "{ nodes(offset:1,limit:1){index stepCount} }", True),
            ("steps", "{ steps(offset:0,limit:32){index nodeIndex} }", True),
            ("deps", "{ dependencies(offset:0,limit:32){fromStep toStep} }", True),
            ("diags", "{ diagnostics(offset:0,limit:32){code stepIndex} }", True),
            ("alias", "{ a: metadata{nodeCount} b: metadata{stepCount} }", True),
            ("mutation", "mutation { metadata { nodeCount } }", True),
            ("badpage", "{ nodes(offset:99,limit:1){index} }", True),
            ("dupalias", "{ x: metadata{nodeCount} x: nodes{index} }", True),
            ("__replace__", f2_text, False),
            ("meta2", q, True),
            ("steps2", "{ steps(offset:0,limit:32){index nodeIndex} }", True),
        ])
        def jdata(key):
            st, bd = results.get(key, (None, b""))
            try:
                return st, json.loads(bd)
            except Exception:
                return st, {}
        st, d = jdata("meta1")
        record("pages metadata", st == 200 and d["data"]["metadata"]["revision"] == rev.hex()
               and d["data"]["metadata"]["nodeCount"] == 2 and d["data"]["metadata"]["stepCount"] == 3,
               f"{st} {d!r}")
        st, d1 = jdata("nodes1")
        _, d2 = jdata("nodes2")
        record("pages nodes paginated", st == 200
               and d1["data"]["nodes"] == [{"index": 0, "stepCount": 1}]
               and d2["data"]["nodes"] == [{"index": 1, "stepCount": 2}],
               f"{d1!r} {d2!r}")
        st, d = jdata("steps")
        record("pages steps nodeIndex", st == 200 and d["data"]["steps"] == [
            {"index": 0, "nodeIndex": 0}, {"index": 1, "nodeIndex": 1}, {"index": 2, "nodeIndex": 1}],
               f"{st} {d!r}")
        st, d = jdata("deps")
        record("pages dependencies", st == 200 and d["data"]["dependencies"] == [
            {"fromStep": 0, "toStep": 1}, {"fromStep": 1, "toStep": 2}], f"{st} {d!r}")
        st, d = jdata("diags")
        record("pages diagnostics empty", st == 200 and d["data"]["diagnostics"] == [], f"{st} {d!r}")
        st, d = jdata("alias")
        record("pages aliases expand", st == 200 and d["data"] == {"a": {"nodeCount": 2}, "b": {"stepCount": 3}},
               f"{st} {d!r}")
        st, d = jdata("mutation")
        record("pages mutation refused", "errors" in d and "data" not in d, f"{st} {d!r}")
        st, d = jdata("badpage")
        record("pages bad page refused", "errors" in d, f"{st} {d!r}")
        st, d = jdata("dupalias")
        record("pages duplicate alias refused", "errors" in d, f"{st} {d!r}")
        st, d = jdata("meta2")
        record("pages frozen after file replacement",
               st == 200 and d["data"]["metadata"]["revision"] == rev.hex(), f"{st} {d!r}")
        st, d = jdata("steps2")
        record("pages steps frozen after replacement", st == 200 and d["data"]["steps"] == [
            {"index": 0, "nodeIndex": 0}, {"index": 1, "nodeIndex": 1}, {"index": 2, "nodeIndex": 1}],
               f"{st} {d!r}")
        all_bodies = b"".join(bd for _, bd in results.values())
        record("pages no canary or source leak", b"CANARY" not in all_bodies
               and b"fanoutDecl" not in all_bodies and b"left" not in all_bodies, f"{all_bodies[:200]!r}")
        # A fresh invocation observes the replaced bytes.
        cli(binp, "frozen-fresh-invocation", ["workflow", "inspect", frozen], 1, b"", b"noko: workflow: invalid_plan\n")
    else:
        say("  SKIP loopback GraphQL: bind(127.0.0.1) is not permitted in this sandbox")

    return summary()


def summary():
    say("summary:")
    say(f"  checks run: {checked[0]}, failures: {len(failures)}")
    for f in failures:
        say(f"  FAIL {f}")
    code = 1 if failures else (3 if bind_blocked[0] else 0)
    say("result: " + ("all differential cases passed" if code == 0 else
                      "INCOMPLETE (loopback bind blocked by sandbox)" if code == 3 else "FAILED"))
    (RUN / "summary.log").write_text("\n".join(lines) + "\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
