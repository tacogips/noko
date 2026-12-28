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
from check import Server, TOKEN, reply  # noqa: E402

with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"], prefix="http-consumer-") as home:
    env = {key: home for key in ("HOME", "TMPDIR", "TMP", "TEMP")}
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
request = {"model": model, "state": "consumer", "questions": {"answer": {"type": "noul", "instructions": "classify"}}}
response = {"model": model, "answers": {"answer": {"type": "noul", "noul": 0.7}},
            "usage": {"input_tokens": 3, "output_tokens": 1}}
for mode in ("success", "cleanup", "cancel", "expire"):
    listener = Server(lambda h, _: reply(h, 200, json.dumps(response).encode(), "application/json"))
    try:
        with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"], prefix="typed-consumer-") as home:
            env = {key: home for key in ("HOME", "TMPDIR", "TMP", "TEMP")}
            command = [sys.argv[1], model, f"http://127.0.0.1:{listener.port}/api", json.dumps(request), mode]
            child = subprocess.run(command, cwd=home, env=env, capture_output=True, text=True, timeout=10)
    finally:
        listener.close()
    assert child.returncode == 0 and not child.stderr, (mode, child.returncode, child.stderr.replace(TOKEN, "<redacted>"))
    assert child.stdout.count("\n") == 1
    if mode == "success":
        assert json.loads(child.stdout) == response
    else:
        assert child.stdout == mode + "\n"
    assert listener.connections == 1 and len(listener.requests) == 1, listener.connections
    target, headers, body = listener.requests[0]
    assert target == "/api/alpha/decisions" and headers["authorization"] == "Bearer " + TOKEN
    assert json.loads(body) == request
print("typed decision consumer checked one receipt per grant, cleanup failure, post-return cancellation and expiry")
