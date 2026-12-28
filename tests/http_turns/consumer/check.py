#!/usr/bin/env python3
"""usage: check.py CONSUMER_BINARY. Denied turns reach no clock, poll or dial."""
import json
import os
import secrets
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from check import Server, TOKEN  # noqa: E402

def private_env(home):
    env = dict.fromkeys(("HOME", "TMPDIR", "TMP", "TEMP"), home)
    env.update({key: os.environ[key] for key in ("PATH", "ASAN_OPTIONS", "TSAN_OPTIONS") if key in os.environ})
    return env


with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"], prefix="http-consumer-") as home:
    env = private_env(home)
    result = subprocess.run([sys.argv[1]], capture_output=True, text=True, timeout=30, cwd=home, env=env)
lines = result.stdout.splitlines()
bad = []
if result.returncode or result.stderr or len(lines) != 25:
    bad.append(f"exit {result.returncode} lines {len(lines)} {result.stderr[:200]}")
for line in lines:
    if line.split()[-2:] != ["0", "0"]:
        bad.append(f"effect before denial: {line}")
    if " public " in line:
        if "Capability_Blocked" not in line:
            bad.append(f"public turn not blocked: {line}")
    elif "Authorization_Mismatch" not in line and "Invalid_Driver" not in line:
        bad.append(f"unexpected reason: {line}")
if bad:
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
print("http turns consumer ok")

model = secrets.token_hex(10)
decision_request = {"model": model, "state": "consumer",
                    "questions": {"answer": {"type": "noul", "instructions": "classify"}}}
extraction_request = {"model": model, "state": "a東京😀!abcdef",
                      "fields": {"answer": {"type": "text", "instructions": 'locate "place"'},
                                 "items": {"type": "list", "items": "text"}}}
usage = {"input_tokens": 3, "output_tokens": 1, "cost": 0, "is_byok": False}
decision_response = {"model": model, "answers": {"answer": {"type": "noul", "noul": 0.7}}, "usage": usage}
extraction_response = {"model": model, "answers": {"answer": {"type": "text", "value": "東京", "span": [1, 3]},
                       "items": {"type": "list", "value": ["😀", "elsewhere"], "spans": [[3, 4], None]}}, "usage": usage}


def run_consumer(home, route, port, path, proposal, mode, fail_at=0):
    env = private_env(home)
    command = [sys.argv[1], model, f"http://127.0.0.1:{port}{path}", json.dumps(proposal, ensure_ascii=False),
               mode, route, str(fail_at)]
    child = subprocess.run(command, cwd=home, env=env, capture_output=True, text=True, timeout=10)
    assert child.returncode == 0 and not child.stderr, (
        route, mode, fail_at, child.returncode, child.stderr.replace(TOKEN, "<redacted>"))
    assert child.stdout.count("\n") == 1 and TOKEN not in child.stdout
    return child.stdout


for route, base, suffix, proposal, response in (
    ("decisions", "/api", "/alpha/decisions", decision_request, decision_response),
    ("systemone", "/v1", "/systemone", decision_request, decision_response),
    ("extractions", "/api", "/alpha/extractions", extraction_request, extraction_response),
):
    modes = ("success", "cleanup", "cancel", "expire", "backwards", "revoke", "refused", "truncated", "status")
    if route != "decisions":
        modes += ("transient-clock", "transient-revoke", "send-expiry")
    for mode in modes:
        refused = {**response, "answers": {**response["answers"], "answer": {"type": "refusal"}}}
        payload = json.dumps(refused if mode == "refused" else response, ensure_ascii=False).encode()

        def deliver(h, _):
            status = b"201 Created" if mode == "status" else b"200 OK"
            head = (b"HTTP/1.1 " + status + b"\r\nContent-Type: application/json\r\nConnection: close"
                    + b"\r\nContent-Length: " + str(len(payload)).encode() + b"\r\n\r\n")
            h.connection.sendall(head + (payload[:30] if mode == "truncated" else payload))
            h.close_connection = True

        listener = Server(deliver)
        try:
            with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"], prefix="typed-consumer-") as home:
                stdout = run_consumer(home, route, listener.port, base, proposal, mode)
                posts = int(mode not in ("transient-clock", "transient-revoke", "send-expiry"))
                assert listener.connections == posts and len(listener.requests) == posts
                if mode == "success":
                    assert json.loads(stdout) == response
                else:
                    label, count = stdout.split()
                    assert label == mode and int(count) > 0

                if route != "decisions" and mode in ("success", "refused", "cancel"):
                    if mode == "success":
                        count = run_consumer(home, route, listener.port, base, proposal, "measure-success").strip()
                        assert listener.connections == 2 and len(listener.requests) == 2
                    for step in range(1, int(count) + 1):
                        dials_before = listener.connections
                        sends_before = len(listener.requests)
                        observed = run_consumer(home, route, listener.port, base, proposal, mode, step)
                        _, sends, dials = map(int, observed.split())
                        assert listener.connections - dials_before == dials <= 1
                        assert len(listener.requests) - sends_before <= sends <= 1
        finally:
            listener.close()
        for target, headers, body in listener.requests:
            assert target == base + suffix and headers["authorization"] == "Bearer " + TOKEN
            assert "typesafe-danger-zone-images" not in headers
            expected_wire = {**proposal, "assets": {}} if route == "systemone" else proposal
            assert json.loads(body) == expected_wire
print("typed decision consumer checked all three routes, single receipts, denial, refusal, truncation, cleanup, stops and allocation failures")
