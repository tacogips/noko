#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mise exec -- lake build noko-oracle
mise exec -- lake env lean Oracle/CodecTest.lean
python3 - <<'PY'
import json, queue, subprocess, threading

subprocess.run([".lake/build/bin/noko-oracle", "--examples"], check=True, timeout=120)
registry = subprocess.run([".lake/build/bin/noko-oracle", "--registry"], check=True, capture_output=True, text=True, timeout=120).stdout.splitlines()
assert registry and len(registry) == len(set(registry)), "empty or duplicate registry"
assert "Foundation.Retry/satAdd" in registry
examples = subprocess.run(["mise", "exec", "--", "lake", "env", "lean", "scripts/oracle-examples.lean"], check=True, capture_output=True, text=True, timeout=120).stdout.splitlines()
assert examples, "no registered examples"
registry_json = subprocess.run([".lake/build/bin/noko-oracle", "--registry-json"], check=True, capture_output=True, text=True, timeout=120).stdout.splitlines()
with open("../testdata/formal/registry.json", encoding="utf-8") as snapshot_file:
    snapshot_count = len(json.load(snapshot_file)["entries"])
assert len(registry_json) == len(registry) == snapshot_count, (len(registry_json), len(registry), snapshot_count)
entries = [json.loads(line) for line in registry_json]
assert [entry["module"] + "/" + entry["fn"] for entry in entries] == registry
assert all(entry["examples"] >= 1 for entry in entries)
assert all(entry["args"] == sorted(entry["args"]) for entry in entries)
exported_examples = subprocess.run([".lake/build/bin/noko-oracle", "--examples-jsonl"], check=True, capture_output=True, text=True, timeout=120).stdout.splitlines()
assert exported_examples == examples, "example export differs from oracle-examples.lean"
p = subprocess.Popen([".lake/build/bin/noko-oracle"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
replies = queue.Queue()
def read_replies():
    for line in p.stdout:
        replies.put(line)
    replies.put(None)
reader = threading.Thread(target=read_replies)
reader.start()
def exchange(line):
    p.stdin.write(line + "\n")
    p.stdin.flush()
    try:
        reply = replies.get(timeout=120)
    except queue.Empty:
        p.kill()
        p.wait()
        raise AssertionError("oracle did not flush a reply within 120 seconds")
    assert reply is not None, "oracle exited before replying"
    assert reply.endswith("\n"), "missing reply"
    return json.loads(reply)
for index, line in enumerate(examples):
    example = json.loads(line)
    expected = example.pop("expected")
    example["id"] = index
    reply = exchange(json.dumps(example))
    assert reply == {"id": index, "ok": True, "result": expected}, (example, reply)
def valid(i):
    return json.dumps({"id": i, "module": "Foundation.Retry", "fn": "satAdd", "args": {"a": "5", "b": "6"}})
def good(i):
    r = exchange(valid(i))
    assert r == {"id": i, "ok": True, "result": "11"}, r
bad = [
    '{garbage', '',
    json.dumps({"id": 1, "module": "missing", "fn": "satAdd", "args": {}}),
    json.dumps({"id": 2, "module": "Foundation.Retry", "fn": "missing", "args": {"a": "1", "b": "2"}}),
    json.dumps({"id": 3, "module": "Foundation.Retry", "args": {}}),
    json.dumps({"id": 4, "module": "Foundation.Retry", "fn": 2, "args": {}}),
    json.dumps({"id": 5, "module": "Foundation.Retry", "fn": "satAdd"}),
    json.dumps({"id": 6, "module": "Foundation.Retry", "fn": "satAdd", "args": []}),
    json.dumps({"id": 7, "module": "Foundation.Retry", "fn": "satAdd", "args": {"a": "01", "b": "2"}}),
    json.dumps({"id": 8, "module": "Foundation.Retry", "fn": "satAdd", "args": {"a": "18446744073709551616", "b": "2"}}),
]
for invalid_id in [-1, 1.5, "1", 18446744073709551616, None]:
    r = exchange(json.dumps({"id": invalid_id, "module": "Foundation.Retry", "fn": "satAdd", "args": {}}))
    assert r["id"] is None and r["ok"] is False, r
r = exchange(json.dumps({"id": 99, "module": "Foundation.Retry", "fn": "missing", "args": []}))
assert r == {"id": 99, "ok": False, "error": "unknown function"}, r
r = exchange(json.dumps({"id": 98, "module": "Foundation.Retry", "fn": "missing"}))
assert r["error"] == "unknown function", r
for module, fn, args, expected in [
    ("Foundation.Cron", "normalizeDow", {"d":"8"}, "1"),
    ("Core.SpecialistStore", "clampBackoff", {"secs":"0"}, "1"),
    ("Core.LoopConvergence", "terminalReserve", {"corridorLen":"2"}, "3"),
    ("Core.DistributedLeaseFence", "canClaim", {"activeCount":"1", "capacity":"2"}, True),
]:
    r = exchange(json.dumps({"id": 97, "module": module, "fn": fn, "args": args}))
    assert r == {"id": 97, "ok": True, "result": expected}, r
policy = {"maxAttempts":"3", "baseMs":"100", "maxDelayMs":None, "maxElapsedMs":None, "maxExponent":"5"}
for fn, args, expected in [
    ("attempts", {"p": policy}, "3"),
    ("retryAfterDelay", {"p": policy, "ra":"10"}, "10"),
    ("backoff", {"p": policy, "j":{"kind":"deterministic", "fractionBps":"1000"}, "attempt":"0"}, "105"),
]:
    r = exchange(json.dumps({"id": 96, "module":"Foundation.Retry", "fn":fn, "args":args}))
    assert r == {"id":96, "ok":True, "result":expected}, r
r = exchange(json.dumps({"id":94, "module":"Foundation.Retry", "fn":"backoff", "args":{"p":{**policy, "maxExponent":"0"}, "j":{"kind":"none"}, "attempt":"18446744073709551615"}}))
assert r == {"id":94, "ok":True, "result":"4611686018427387904"}, r
for bad_policy, j in [({**policy, "extra":True}, {"kind":"none"}), (policy, {"kind":"none", "extra":True}), (policy, {"kind":"uniform", "factorBps":"01"})]:
    r = exchange(json.dumps({"id":95, "module":"Foundation.Retry", "fn":"backoff", "args":{"p":bad_policy, "j":j, "attempt":"0"}}))
    assert r["ok"] is False, r
good(100)
for index, line in enumerate(bad):
    r = exchange(line)
    expected_id = None if index < 2 else index - 1
    assert set(r) == {"id", "ok", "error"} and r["id"] == expected_id and r["ok"] is False and isinstance(r["error"], str) and r["error"], r
    good(101 + index)
p.stdin.close()
assert p.wait(timeout=120) == 0
reader.join(timeout=120)
assert not reader.is_alive(), "reply reader did not finish"
assert replies.get_nowait() is None, "unexpected extra output"
print("oracle smoke passed")
PY
