"""Exercise the shipped review-run verb with a real, offline NRW1 controller.

The fixture records the requests outside the work tree. It intentionally emits
an "approved" payload on rejection so text routing would fail this test.
"""
import fcntl
import json
import os
from pathlib import Path
import shlex
import signal
import struct
import subprocess
import sys
import tempfile
import time

HEADER = struct.Struct("<3sBBBBBQIIIIQQQI")
ROLES = ("verify", "review", "repair", "accept")
IDS = ("check", "judge", "edit", "finish")


def controller():
    home = Path(os.environ["HOME"])
    mode = (home / "mode").read_text()
    request = sys.stdin.buffer.read()
    assert HEADER.size == 60 and len(request) >= HEADER.size
    fields = list(HEADER.unpack_from(request))
    magic, version, tag, role, verdict, reserved, run, serial, step, wave, item, dev, ino, revision, size = fields
    assert (magic, version, tag, verdict, reserved, wave, item) == (b"NRW", 1, 1, 0, 0, 0, 0) and run > 0
    st = Path.cwd().stat()
    assert (dev, ino) == (st.st_dev, st.st_ino)
    message = request[HEADER.size:]
    assert size == len(message)
    with (home / "effects").open("a") as log:
        print(json.dumps([role, serial, step, revision, message.decode(), os.getpid(), run]), file=log)
    reject = mode == "reject" or (mode == "once" and revision == 0)
    fields[2] = 2
    fields[4] = [1, 2 if reject else 1, 3, 4][role]
    payload = [b"checked", b"approved" if reject else b"declined", b"fixed", b"accepted"][role]
    fields[-1] = len(payload)
    if role == 1:
        if mode == "exit-only":
            return
        if mode == "text-only":
            print("approved")
            return
        if mode in ("timeout", "cancel"):
            time.sleep(30)
        if mode == "change-mode":
            os.chmod(".", 0o755)
        for name, index in {"old-run": 6, "wrong-ticket": 7, "wrong-step": 8,
                            "wrong-device": 11, "wrong-inode": 12, "stale": 13}.items():
            if mode == name:
                fields[index] += 1
        if mode == "bad-verdict":
            fields[4] = 4
        if mode == "wrong-role":
            fields[3] = 0
    if role == 3 and mode == "invalid-accept":
        fields[4] = 1
    reply = HEADER.pack(*fields) + payload
    if role == 1 and mode == "extra":
        reply += b"!"
    if role == 1 and mode == "capture":
        (home / "prior").write_bytes(reply)
    if role == 1 and mode == "replay":
        reply = (home / "prior").read_bytes()
    sys.stdout.buffer.write(reply)
    sys.stdout.buffer.flush()
    if role == 1 and mode == "failed-exit":
        sys.exit(1)


def plan(limit):
    def edge(a, b, **cond):
        return {"fromStepId": a, "target": {"kind": "local", "toStepId": b, **cond}}

    return {
        "format": "noko-plan-1", "id": "gate", "entryStepId": "seed", "maxIssues": limit,
        "nodes": [{"id": "origin", "kind": "literal", "text": "seed"}]
                 + [{"id": "n" + n, "kind": "agent"} for n in IDS],
        "steps": [{"id": "seed", "nodeId": "origin"}]
                 + [{"id": n, "nodeId": "n" + n, "input": {"kind": "prefix", "value": n + ":"}} for n in IDS],
        "transitions": [edge("seed", "check"), edge("check", "judge"),
                        edge("judge", "finish", equals="approved"),
                        edge("judge", "edit", otherwise=True), edge("edit", "check")],
    }


def verify(binary, root):
    work, home = root / "private work", root / "control"
    home.mkdir()
    work.mkdir(0o700)
    driver = root / "test controller"
    driver.write_text("#!/bin/sh\nexec " + shlex.join(
        [sys.executable, "-IB", str(Path(__file__).resolve()), "--fixture"]) + "\n")
    driver.chmod(0o700)
    graph, log = root / "plan.json", home / "effects"
    prefix = [binary, "workflow", "review-run"]
    args = [x for role, step in zip(ROLES, IDS, strict=True) for x in ("--" + role, step)] + [
        "--authorize-launch", "--review-driver", driver, "--workdir", work, "--home", home]
    count = 0

    def invoke(mode, cap=6, *, limit=12, deadline=15000, arguments=None, invalid_plan=None):
        nonlocal count
        count += 1
        (home / "mode").write_text(mode)
        graph.write_text(json.dumps(plan(limit) if invalid_plan is None else invalid_plan))
        log.write_text("")
        argv = prefix + (args if arguments is None else arguments) + [
            "--max-steps", str(cap), "--deadline-ms", str(deadline), graph]
        with subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                if mode == "cancel":
                    end = time.monotonic() + 10
                    while log.read_text().count("\n") != 2 and proc.poll() is None:
                        assert time.monotonic() < end, "review did not start"
                        time.sleep(0.01)
                    proc.send_signal(signal.SIGINT)
                out, err = proc.communicate(timeout=20)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                work.chmod(0o700)
        effects = [json.loads(line) for line in log.read_text().splitlines()]
        detail = (mode, cap, proc.returncode, out, err, effects)
        if arguments is not None or invalid_plan is not None or mode == "locked":
            assert not effects and not out and proc.returncode in (1, 2), detail
            return
        assert out and proc.returncode in (0, 1), detail
        assert out.startswith(b"{"), detail
        report = json.loads(out)
        assert report["used"] == report["charges"] == len(effects) and report["runId"] > 0, detail
        assert report["accepted"] is (proc.returncode == 0) and len(effects) <= min(cap, limit), detail
        assert "payload" not in report and "approved" not in str(report), detail
        prior = "seed"
        steps = {}
        for i, (role, serial, step, revision, prompt, pid, attempt) in enumerate(effects):
            assert report["runId"] == attempt, detail
            assert serial == i + 1 and revision == i // 3, detail
            assert prompt == IDS[role] + ":" + prior, detail
            steps.setdefault(role, step)
            assert steps[role] == step and len(set(steps.values())) == len(steps), detail
            prior = ["checked", "approved" if mode == "reject" or (mode == "once" and revision == 0)
                     else "declined", "fixed", "accepted"][role]
            if mode in ("cancel", "timeout"):
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    pass
                else:
                    raise AssertionError(("live controller after return", detail))
        return report, [e[0] for e in effects]

    for budget in (1, 2, 3, 4, 5, 6, 7, 10, 12, 13):
        report, roles = invoke("reject", budget)
        n = min(budget, 12)
        assert roles == [i % 3 for i in range(n)], (budget, roles)
        assert report == {"accepted": False, "cause": "step_limit", "used": n, "charges": n,
                          "revision": n // 3, "runId": report["runId"], "pending": ROLES[n % 3]}, report

    for mode, route in (("once", [0, 1, 2, 0, 1, 3]), ("pass", [0, 1, 3])):
        for cap in (len(route) - 1, len(route), len(route) + 1):
            report, roles = invoke(mode, cap)
            assert roles == route[:cap], (report, roles)
            assert report["revision"] == int(mode == "once")
            if cap < len(route):
                assert not report["accepted"] and report["cause"] == "step_limit" and report["pending"] == "accept"
            else:
                assert report["accepted"] and report["cause"] == "succeeded" and report["pending"] is None
    report, roles = invoke("once", 30, limit=5)
    assert roles == [0, 1, 2, 0, 1] and report["cause"] == "step_limit" and report["pending"] == "accept"

    original, route = invoke("capture")
    assert original["accepted"] and route == [0, 1, 3]
    replay, route = invoke("replay")
    assert replay["runId"] != original["runId"] and route == [0, 1] and replay["cause"] == "failed"
    for mode in ("exit-only", "text-only", "old-run", "wrong-ticket", "wrong-step", "wrong-role",
                 "wrong-device", "wrong-inode", "stale", "bad-verdict", "extra", "failed-exit",
                 "invalid-accept", "change-mode", "cancel", "timeout"):
        report, roles = invoke(mode, deadline=2500 if mode == "timeout" else 15000)
        assert roles == ([0, 1, 3] if mode == "invalid-accept" else [0, 1]), (mode, report, roles)
        assert not report["accepted"] and report["pending"] is None, (mode, report)
        assert report["cause"] == {"cancel": "cancelled", "timeout": "timeout",
                                    "change-mode": "denied"}.get(mode, "failed"), (mode, report)

    for invalid in (args[2:], args + args[:2], args + ["--skip"], args + ["--claude", driver],
                    args + ["--model", "x"], args[:3] + [IDS[0]] + args[4:],
                    args[:3] + ["missing"] + args[4:], args[:8] + args[9:],
                    # Inputs this plan does not declare or require never reach a launch.
                    args + ["--param", "q=1"], args + ["--param", "no equals"],
                    args + ["--allow-dependency", "unused"], args + ["--allow-dependency", ""]):
        invoke("bad-option", arguments=invalid)
    for tail in (["--max-steps", *args[:2], "6", *args[2:], graph],
                 [*args[2:], graph, *args[:2]],
                 [*args, "--accept", "finish", graph],
                 [*args, "--max-steps", "5", "--max-steps", "6", graph]):
        invalid = subprocess.run(prefix + tail, capture_output=True, timeout=10)
        assert invalid.returncode == 2 and not invalid.stdout and not log.read_text(), invalid
        count += 1
    with open(os.devnull, "rb") as readonly:
        unwritable = subprocess.run(prefix, stderr=readonly, stdout=subprocess.PIPE, timeout=10)
        assert unwritable.returncode == 1 and not unwritable.stdout
        count += 1
    bad = plan(10)
    bad["transitions"][1]["target"]["toStepId"] = "finish"
    invoke("bypass", invalid_plan=bad)
    bad = plan(10)
    del bad["maxIssues"]
    invoke("implicit", invalid_plan=bad)
    fd = os.open(work, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        invoke("locked")
    finally:
        os.close(fd)
    print(f"review-run: {count} CLI cases covering real dispatch, authorization, budget, lease and cancellation")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions are required")
    if len(sys.argv) == 2 and sys.argv[1] == "--fixture":
        controller()
    else:
        with tempfile.TemporaryDirectory(dir=Path(".raven").resolve(), prefix="review-cli.") as td:
            verify(Path(sys.argv[1]).resolve(strict=True), Path(td))
