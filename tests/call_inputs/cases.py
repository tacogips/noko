"""Call inputs through both shipped command parsers and receipt paths."""
import json
import os
from pathlib import Path
import secrets
import shlex
import shutil
import signal
import sqlite3
import subprocess
import sys
import time


def encode(obj):
    return json.dumps(obj, separators=(",", ":")).encode()


def plan(name, nodes, steps, arcs):
    return encode({"format": "noko-plan-1", "id": name, "entryStepId": steps[0]["id"], "nodes": nodes, "steps": steps,
                   "transitions": [{"fromStepId": src, "target": {"kind": "local", "toStepId": dst}}
                                   for src, dst in arcs]})


def verify(fx):
    project = fx.job / "project"
    record = fx.job / "record"
    database = fx.job / "receipts" / "callstep-v1.sqlite"
    secret = secrets.token_hex(24)
    secret_file = record / "call-input-secret"
    secret_file.write_text(secret)
    secret_file.chmod(0o600)
    mode = record / "call-input-mode"
    mode.write_text("ordinary")
    launcher = fx.job / "call-input-child"
    cmd = [sys.executable, "-IB", str(Path(__file__).with_name("child.py")), str(record)]
    launcher.write_text("#!/bin/sh\nexec " + shlex.join(cmd) + ' "$@"\n')
    launcher.chmod(0o700)
    grant = fx.grant()
    grant[grant.index("--claude") + 1] = str(launcher)

    caller, target = "callinput-caller", "callinput-target"
    fx.publish(caller, plan(caller, [{"id": "caller", "kind": "literal", "text": "caller-only"}],
                            [{"id": "caller", "nodeId": "caller"}], []))
    authored = plan(target, [{"id": "seed", "kind": "literal", "text": "seed-marker"},
                             {"id": "ask", "kind": "agent", "promptVariants": {"short": {"prompt": "selected-marker"}}},
                             {"id": "end", "kind": "agent"}],
                    [{"id": "seed", "nodeId": "seed"},
                     {"id": "chosen", "nodeId": "ask", "input": {"kind": "constant", "value": "base-marker"}},
                     {"id": "alias", "nodeId": "ask", "input": {"kind": "constant", "value": "alias-marker"}},
                     {"id": "end", "nodeId": "end"}],
                    [("seed", "chosen"), ("chosen", "alias"), ("alias", "end")])
    fx.publish(target, authored)
    version = fx.catalog("versions", target)
    exported = fx.catalog("export", target)

    def args(command, *extra, store=None, timeout="20000", launch=True):
        if command == "call-step":
            pin = [target, "chosen", "--expected", fx.heads[target]]
        else:
            pin = [caller, target, "--caller-expected", fx.heads[caller], "--target-expected", fx.heads[target]]
        run = fx.next_run()
        return [command, *pin, "--store", str(store or database.parent), "--run-id", run,
                "--timeout-ms", timeout, "--max-steps", "8", *(grant if launch else []), *extra]

    def run_id(argv):
        return argv[argv.index("--run-id") + 1]

    def reported(argv, status, output, code=0, saved=False):
        done = fx.process(argv)
        assert secret.encode() not in done.stdout + done.stderr, "published private continuation"
        report = json.loads(done.stdout)
        expected = {"output": output, "sessionId": run_id(argv), "status": status}
        if saved:
            expected["executionId"] = f"call-{run_id(argv)}-1-1"
        assert done.returncode == code and report == expected, (done.returncode, report)
        row = [r for r in fx.rows() if r[0] == int(run_id(argv))]
        assert len(row) == 1 and row[0][1] == 3 and row[0][-1] == (output.encode() if output is not None else None)

    def denied(argv, category, code=2):
        before = (fx.rows(), fx.starts())
        result = fx.process(argv)
        assert result.returncode == code and not result.stdout and category in result.stderr, (result.returncode, result.stderr)
        assert secret.encode() not in result.stderr
        assert (fx.rows(), fx.starts()) == before, "denial changed a receipt or started a child"

    def expect_launch(before, prompt, mode_name):
        started = fx.starts()[before:]
        assert len(started) == 1 and started[0]["matched"], "wrong launch count or argument vector"
        assert started[0]["mode"] == mode_name and started[0]["prompt"] == prompt, "wrong projection"
        assert started[0]["resumeCount"] == int(mode_name in ("resume", "wrong"))

    start = len(fx.starts())
    reported(args("call-step", "--prompt-variant", "short", "--message-json", '"message"'), "completed", "answer")
    expect_launch(start, "selected-marker", "ordinary")
    start = len(fx.starts())
    reported(args("call-step"), "completed", "answer")
    expect_launch(start, "base-marker", "ordinary")
    durable = fx.job / "call-input-durable"
    durable.mkdir(mode=0o700)
    model_file = fx.job / "home/.noko/nokoapp/models.conf"
    model = next(line.removeprefix("user=") for line in model_file.read_text().splitlines() if line.startswith("user="))
    mode.write_text("ordinary-run")
    start = len(fx.starts())
    ordinary = fx.process(["run", target, "--catalog-snapshot", fx.heads[target], "--store", str(durable),
                           "--run-id", fx.next_run(), "--timeout-ms", "20000", "--max-steps", "8",
                           *grant, "--model", model])
    assert ordinary.returncode == 0, (ordinary.returncode, ordinary.stderr)
    started = fx.starts()[start:]
    assert all(s["matched"] for s in started) and [s["prompt"] for s in started] == ["base-marker", "alias-marker", "answer"]
    mode.write_text("ordinary")
    denied(args("call-step", "--prompt-variant", "unknown"), b"unknown prompt variant")
    denied(args("call-step", "--prompt-variant", "short", launch=False), b"denied", 1)

    good = {"mode": "strict", "nodes": {"ask": [{"output": {"unused": 0}}, {"output": {"second": 2}}],
                                       "end": [{"output": {"z": 1, "answer": "scripted"}}]}}
    (project / "call-input.json").write_bytes(encode(good))
    start = len(fx.starts())
    reported(args("call-step", "--mock-scenario", "call-input.json", "--prompt-variant", "short"),
             "completed", '{"unused":0}')
    reported(args("workflow-call", "--mock-scenario", "call-input.json"), "completed", '{"answer":"scripted","z":1}')
    assert len(fx.starts()) == start, "scenario fell back to a child"
    for command in ("call-step", "workflow-call"):
        for selector in ("--resume-step-exec", "--continue-session"):
            denied(args(command, "--variables", "@unreadable", "--mock-scenario", "unreadable", selector, "x"),
                   b"conflicting options")
        for document in (b"{}", b'{"mode":"strict","nodes":{"ask":[]}}',
                         br'{"mode":"strict","nodes":{"ask":[{"output":{}}],"\u0061sk":[]}}',
                         b'{"mode":"strict","nodes":{"ask":[{"error":"x","output":{}}]}}',
                         b"x" * ((1 << 20) + 1)):
            (project / "call-bad.json").write_bytes(document)
            denied(args(command, "--mock-scenario", "call-bad.json"), b"invalid input")
        (project / "call-link.json").symlink_to("call-input.json")
        try:
            for path in ("call-link.json", "../call-input.json"):
                denied(args(command, "--mock-scenario", path), b"invalid input")
        finally:
            (project / "call-link.json").unlink()
    (project / "call-missing.json").write_bytes(encode({"mode": "strict", "nodes": {"ask": [{"output": {}}]}}))
    denied(args("workflow-call", "--mock-scenario", "call-missing.json"), b"does not cover")
    (project / "call-over-output.json").write_bytes(encode({"mode": "strict", "nodes": {
        "ask": [{"output": {"text": "x" * 4096}}]}}))
    denied(args("call-step", "--mock-scenario", "call-over-output.json"), b"invalid scenario")
    (project / "call-exhausted.json").write_bytes(encode({"mode": "strict", "nodes": {
        "ask": [{"output": {}}], "end": [{"output": {}}]}}))
    reported(args("workflow-call", "--mock-scenario", "call-exhausted.json"), "failed", None, 1)
    (project / "call-error.json").write_bytes(encode({"mode": "strict", "nodes": {"ask": [{"error": "private"}]}}))
    reported(args("call-step", "--mock-scenario", "call-error.json"), "failed", None, 1)
    (project / "call-delay.json").write_bytes(encode({"mode": "strict", "nodes": {
        "ask": [{"delayMs": 600000, "output": {}}], "end": [{"output": {}}]}}))
    reported(args("workflow-call", "--mock-scenario", "call-delay.json", timeout="500"), "timed_out", None, 124)
    # Observe the issue receipt before signalling so cancellation exercises
    # the waiting driver. Always reap the owned CLI process before returning.
    delayed = args("workflow-call", "--mock-scenario", "call-delay.json")
    child = subprocess.Popen([fx.binary, *delayed], cwd=fx.job / "cwd", env=fx.env, pass_fds=fx.fds,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 15
        while not any(row[0] == int(run_id(delayed)) and row[1] == 2 for row in fx.rows()):
            assert child.poll() is None and time.monotonic() < deadline, "no issued scenario receipt"
            time.sleep(0.02)
        child.send_signal(signal.SIGINT)
        out, err = child.communicate(timeout=15)
        assert child.returncode == 130 and json.loads(out)["status"] == "cancelled", (out, err)
    finally:
        if child.poll() is None:
            child.kill()
        child.communicate(timeout=15)
    assert len(fx.starts()) == start, "failed scenario fell back to a child"

    mode.write_text("create")
    start = len(fx.starts())
    source = args("call-step", "--save-conversation")
    reported(source, "completed", "answer", saved=True)
    expect_launch(start, "base-marker", "create")
    session = run_id(source)
    execution = f"call-{session}-1-1"
    by_execution, by_session = ["--resume-step-exec", execution], ["--continue-session", session]
    mode.write_text("resume")
    for selector in (by_execution, by_session, by_execution + by_session):
        start = len(fx.starts())
        reported(args("call-step", *selector), "completed", "answer", saved=True)
        expect_launch(start, "base-marker", "resume")
    denied(args("call-step", *by_execution, "--continue-session", "1"), b"denied", 1)
    denied(args("call-step", "--resume-step-exec", secret), b"denied", 1)
    denied(args("call-step", "--continue-session", "900000"), b"denied", 1)
    profile = fx.job / "changed-call-home"
    profile.mkdir(mode=0o700)
    changed = args("call-step", *by_session)
    changed[changed.index("--home") + 1] = str(profile)
    denied(changed, b"denied", 1)

    copied = fx.job / "copied-call-store"
    copied.mkdir(mode=0o700)
    shutil.copyfile(database, copied / database.name)
    (copied / database.name).chmod(0o600)
    denied(args("call-step", *by_session, store=copied), b"denied", 1)

    mode.write_text("wrong")
    reported(args("call-step", *by_execution), "failed", None, 1)
    for failure in ("missing", "reflect"):
        mode.write_text(failure)
        reported(args("call-step", "--save-conversation"), "failed", None, 1)
    assert fx.catalog("versions", target) == version and fx.catalog("export", target) == exported
    with sqlite3.connect(database) as conn:
        rows = conn.execute("SELECT run_id,confirmed,length(vendor) FROM conversations ORDER BY run_id").fetchall()
        assert len(rows) == 4 and all(r[1:] == (1, len(secret)) for r in rows), "unexpected stored conversation"
    for field, replacement in (("seal", "zeroblob(32)"), ("kind", "0"), ("confirmed", "0"),
                               ("scope", "X'010203'"), ("vendor", "X'2d'")):
        with sqlite3.connect(database) as conn:
            original = conn.execute(f"SELECT {field} FROM conversations WHERE run_id=?", (int(session),)).fetchone()[0]
            conn.execute(f"UPDATE conversations SET {field}={replacement} WHERE run_id=?", (int(session),))
        denied(args("call-step", *by_session), b"denied", 1)
        with sqlite3.connect(database) as conn:
            conn.execute(f"UPDATE conversations SET {field}=? WHERE run_id=?", (original, int(session)))
    with sqlite3.connect(database) as conn:
        conn.execute("INSERT INTO conversations SELECT 900000,execution,ordinal,serial,kind,vendor,scope,seal,confirmed"
                     " FROM conversations WHERE run_id=?", (int(session),))
    denied(args("call-step", *by_execution), b"denied", 1)
    with sqlite3.connect(database) as conn:
        conn.execute("DELETE FROM conversations WHERE run_id=900000")


    # Controls deliberately remove the selector from a real invocation. Each
    # resulting effect would violate the corresponding acceptance assertion.
    def must_detect(check):
        try:
            check()
        except AssertionError:
            return
        raise AssertionError("selector control survived")

    mode.write_text("ordinary")
    start = len(fx.starts())
    reported(args("call-step"), "completed", "answer")
    must_detect(lambda: expect_launch(start, "selected-marker", "ordinary"))
    start = len(fx.starts())
    reported(args("workflow-call"), "completed", "answer")
    def no_fallback():
        assert len(fx.starts()) == start, "scenario started a child"
    must_detect(no_fallback)
    mode.write_text("resume")
    # Omitting the conflicting session would consume the execution. The denial
    # check must detect this from the receipt and launch count.
    accepted = args("call-step", *by_execution)
    must_detect(lambda: denied(accepted, b"denied", 1))
    assert any(row[0] == int(run_id(accepted)) for row in fx.rows())

    old = fx.heads[target]
    (project / "call-input-changed.json").write_bytes(authored.replace(b"base-marker", b"new-marker"))
    changed = json.loads(fx.catalog("update", target, "call-input-changed.json", "--expected", old,
                                   "--request", secrets.token_hex(16), "--reason", "changed-call-pin"))["snapshots"][0]
    restored = json.loads(fx.catalog("restore", target, old, "--expected", changed,
                                    "--request", secrets.token_hex(16), "--reason", "restored-call-pin"))["snapshots"][0]
    assert restored != old and fx.catalog("export", target) == exported
    denied(args("call-step", "--prompt-variant", "short"), b"invalid selection")
    denied(args("workflow-call", "--mock-scenario", "call-input.json"), b"invalid selection")
    fx.heads[target] = restored
    denied(args("call-step", *by_session), b"denied", 1)
