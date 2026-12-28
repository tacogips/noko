"""Real CLI checks of `noko node run` and `noko rrun`.

Usage: python check.py ABSOLUTE_NOKO_BINARY ABSOLUTE_NEW_SCRATCH_DIR

Every process runs with a cleared environment, a private cwd, temp directory
and state root. Saved sessions are read back by fresh processes. Standard
library only.
"""
import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_NOKO_BINARY ABSOLUTE_NEW_SCRATCH_DIR")
BIN = sys.argv[1]
os.umask(0o077)
Path(sys.argv[2]).mkdir(mode=0o700)
BASE = Path(os.path.realpath(sys.argv[2]))
STATE, CWD, TMP = BASE / "state", BASE / "cwd", BASE / "tmp"
for d in (STATE, CWD, TMP):
    d.mkdir(mode=0o700)
(CWD / "sentinel").write_bytes(b"keep")
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(CWD), "TMPDIR": str(TMP), "NOKO_STATE_DIR": str(STATE)}
SPELLINGS = (["node", "run"], ["rrun"])
FAILS = []
CHECKED = 0

NODE_HELP = (b"Usage: noko node run [arguments]\nOptions: --variables --mock-scenario --config --env --sandbox "
             b"--sandbox-options --sandbox-allow-plugin-bin --sandbox-deny-plugin-bin --sandbox-plugin-max-tier --output\n")
RRUN_HELP = (b"Usage: noko rrun <node-id> [options]\nOptions: --variables JSON|@FILE --mock-scenario FILE --config JSON "
             b"--env JSON --sandbox MODE --sandbox-options JSON --sandbox-allow-plugin-bin EXE "
             b"--sandbox-deny-plugin-bin EXE --sandbox-plugin-max-tier read|write|admin --output json|text\n")


def check(cond, what):
    global CHECKED
    CHECKED += 1
    if not cond:
        FAILS.append(what)
        print(f"FAIL: {what}", flush=True)


def run(args, env=ENV, stdout=subprocess.PIPE):
    r = subprocess.run([BIN, *args], stdout=stdout, stderr=subprocess.PIPE, env=env, cwd=CWD, timeout=60)
    check(list(TMP.iterdir()) == [], f"scratch left behind after {args[:3]}")
    return r


def runs():
    return sorted(p.name for p in STATE.iterdir() if p.name.startswith("h-"))


def both(tail, code, err, what):
    """A refusal: same bytes under both spellings, no output and no session."""
    before = runs()
    for spelling in SPELLINGS:
        r = run(spelling + tail)
        check(r.returncode == code and r.stdout == b"" and r.stderr == err,
              f"{what} {spelling[0]}: exit {r.returncode} stderr {r.stderr!r}")
    check(runs() == before, f"{what}: created a session")


# Help precedence.
for flag in ("-h", "--help"):
    r = run(["node", "run", "x", "--bad", flag])
    check((r.returncode, r.stdout, r.stderr) == (0, NODE_HELP, b""), f"node help {flag}")
    r = run(["rrun", flag])
    check((r.returncode, r.stdout, r.stderr) == (0, RRUN_HELP, b""), f"rrun help {flag}")
both([], 2, RRUN_HELP, "missing id")
r = run(["rrun", "pass", "--help"])
check((r.returncode, r.stderr) == (2, b"missing value for --help\n"), "rrun has no embedded help")

# Neighboring words do not reach this command.
for args in (["node"], ["node", "runx"], ["rruns"], ["node", "install"]):
    r = run(args)
    check(b"node run" not in r.stderr and r.stdout not in (NODE_HELP, RRUN_HELP), f"neighbor {args}")

# Syntax.
ARGS = b"invalid node run arguments\n"
for tail in (["pass", "extra"], ["pass", "-v"], ["pass", "--"], ["pass", "--config="]):
    both(tail, 2, ARGS, f"syntax {tail}")
both(["pass", "--config"], 2, b"missing value for --config\n", "missing value")
both(["pass", "--unknown", "x"], 2, b"invalid option --unknown\n", "unknown option")
both(["pass", "--output", "table"], 2, b"invalid option --output\n", "table")
both(["pass", "--sandbox", "vm"], 2, b"invalid option --sandbox\n", "sandbox enum")
both(["pass", "--sandbox-plugin-max-tier", "root"], 2, b"invalid option --sandbox-plugin-max-tier\n", "tier enum")
both(["pass"] + ["--sandbox-allow-plugin-bin=x"] * 256, 2, ARGS, "token bound")
SINGLE = {"variables": "{}", "mock-scenario": "f", "config": "{}", "env": "{}", "sandbox": "auto",
          "sandbox-options": "{}", "sandbox-plugin-max-tier": "read", "output": "json"}
for name, value in SINGLE.items():
    both(["pass", f"--{name}", value, f"--{name}={value}"], 2, f"duplicate --{name}\n".encode(), f"duplicate {name}")

# Decoding order and admission.
both(["pass", "--sandbox-options", "{", "--variables", "[1]"], 1, b"variables must be an object\n", "order")
both(["pass", "--env", "[1]", "--config", "{"], 1, b"invalid input JSON\n", "config before env")
both(["pass", "--variables", "{"], 1, b"invalid input JSON\n", "bad json")
both(["pass", "--variables", '{"a":1,"a":2}'], 1, b"invalid input JSON\n", "duplicate key")
both(["pass", "--variables", "@missing"], 1, b"cannot read input JSON\n", "missing file")
both(["pass", "--variables", "@."], 1, b"cannot read input JSON\n", "directory")
(CWD / "bad.json").write_bytes(b'{"a":"\xff"}')
both(["pass", "--variables", "@bad.json"], 1, b"invalid input JSON\n", "bad utf8")
(CWD / "over.json").write_bytes(b"{}" + b" " * ((1 << 20) - 1))
both(["pass", "--variables", "@over.json"], 1, b"cannot read input JSON\n", "one byte over")
(CWD / "locked.json").write_bytes(b"{}")
(CWD / "locked.json").chmod(0)
both(["pass", "--variables", "@locked.json"], 1, b"cannot read input JSON\n", "unreadable file")
(CWD / "nested.json").write_bytes(b"@bad.json")
both(["pass", "--variables", "@nested.json"], 1, b"invalid input JSON\n", "no second expansion")
both(["pass", "--env", '{"A":1}'], 2, b"INVALID_EXECUTION: env must be an object of strings\n", "env shape")
both(["pass", "--sandbox-options", '{"timeoutMs":0}'], 2, b"INVALID_EXECUTION: invalid sandbox options\n", "timeout zero")
both(["pass", "--sandbox-options", "@missing"], 2, b"INVALID_EXECUTION: invalid sandbox options\n", "sandbox file")
UNSUPPORTED = b"INVALID_EXECUTION: unsupported execution request\n"
CONFIG = b"INVALID_EXECUTION: invalid config\n"
(CWD / "tool").write_bytes(b"#!/bin/sh\necho ran > marker\n")
(CWD / "tool").chmod(0o700)
for tail in (["agent"], ["./tool"], [str(CWD / "tool")], ["cursor-plugin"],
             ["pass", "--mock-scenario", "missing"], ["pass", "--env", json.dumps({"NOKO_STATE_DIR": str(CWD)})],
             ["pass", "--sandbox", "seatbelt"], ["pass", "--sandbox", "bubblewrap"],
             ["pass", "--sandbox-options", '{"timeoutMs":5}'], ["fail", "--variables", '{"a":1}'],
             # {"a":"..."} has eight frame bytes, so this is one over the pass input bound.
             ["pass", "--variables", json.dumps({"a": "x" * 4089})]):
    both(tail, 2, UNSUPPORTED, f"unsupported {tail}")
for tail in (["literal"], ["literal", "--config", '{"text":""}'], ["pass", "--config", '{"x":1}'],
             ["literal", "--config", json.dumps({"text": "a" * 4097})]):
    both(tail, 2, CONFIG, f"config {tail[:1]}")
check(not (CWD / "marker").exists(), "an executable ran")
check(list(STATE.iterdir()) == [], "a refusal wrote to the state root")

# Storage refusals.
loose = BASE / "loose"
loose.mkdir()
loose.chmod(0o755)
for bad in ({k: v for k, v in ENV.items() if k != "NOKO_STATE_DIR"}, {**ENV, "NOKO_STATE_DIR": "state"},
            {**ENV, "NOKO_STATE_DIR": str(BASE / "absent")}, {**ENV, "NOKO_STATE_DIR": str(loose)}):
    for spelling in SPELLINGS:
        r = run(spelling + ["pass"], env=bad)
        check((r.returncode, r.stdout, r.stderr) == (1, b"", b"node storage unavailable\n"),
              f"storage {bad.get('NOKO_STATE_DIR')}: {r.returncode} {r.stderr!r}")
check(not (BASE / "absent").exists(), "state root was provisioned")


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def saved(identifier):
    status = subprocess.run([BIN, "workflow", "status", "--store", str(STATE), "--run-id", str(identifier)],
                            capture_output=True, env=ENV, cwd=CWD, timeout=60)
    result = subprocess.run([BIN, "session", "result", str(identifier), "--store", str(STATE)],
                            capture_output=True, env=ENV, cwd=CWD, timeout=60)
    return json.loads(status.stdout), result


def execute(spelling, tail, what):
    before = set(runs())
    r = run(spelling + tail + ["--output", "json"])
    created = sorted(set(runs()) - before)
    check(len(created) == 1, f"{what}: {len(created)} sessions")
    doc = json.loads(r.stdout) if r.stdout else {}
    check(created == [f"h-{int(doc.get('sessionId', '0')):016x}"], f"{what}: session id")
    check(r.stdout == canonical(doc) + b"\n", f"{what}: not canonical")
    return r, doc


# Pass: two nontrivial inputs, inline and from a file that changes.
FIRST = '{"z":[3,false,null],"a":{"q":"\u96ea"}}'
SECOND = '{"a":{"q":"line\\\\n2"},"z":[-7,true,{}]}'
definitions = set()
for spelling in SPELLINGS:
    for source, tail in ((FIRST, ["pass", "--variables", FIRST]), (SECOND, ["--variables", "@vars.json", "pass"])):
        (CWD / "vars.json").write_text(source, encoding="utf-8")
        want = json.loads(source)
        r, doc = execute(spelling, tail, "pass")
        check((r.returncode, r.stderr) == (0, b""), f"pass exit {r.returncode} {r.stderr!r}")
        check(doc.get("output") == want and doc.get("status") == "completed", "pass output")
        status, result = saved(doc.get("sessionId", "0"))
        check(status.get("used") == "2", f"pass issued {status.get('used')}")
        check(result.returncode == 0 and result.stdout == canonical(want), "pass reopened result")
        definitions.add(result.stdout)
        text = run(spelling + tail)
        check((text.returncode, text.stdout, text.stderr) == (0, canonical(want) + b"\n", b""), "pass text mode")
check(len(definitions) == 2, "distinct saved results")

# Exact bounds are admitted: a full size input file and a full size pass input.
(CWD / "exact.json").write_bytes(b"{}" + b" " * ((1 << 20) - 2))
FULL = {"a": "x" * 4088}
for spelling in SPELLINGS:
    for tail, want in ((["pass", "--variables", "@exact.json"], {}),
                       (["pass", "--variables", json.dumps(FULL)], FULL)):
        r, doc = execute(spelling, tail, "exact bound")
        check((r.returncode, r.stderr) == (0, b""), f"exact bound exit {r.returncode} {r.stderr!r}")
        check(doc.get("output") == want, "exact bound output")

# Literal: the exact text, always a JSON string. Both config forms.
for spelling in SPELLINGS:
    for value in ('say "hi"\nbye', '{"x":[1]}', "a" * 4096):
        (CWD / "config.json").write_text(json.dumps({"text": value}))
        for config in (json.dumps({"text": value}), "@config.json"):
            r, doc = execute(spelling, ["literal", "--config", config], "literal")
            check(r.returncode == 0 and doc.get("output") == value, "literal output")
        status, result = saved(doc.get("sessionId", "0"))
        check(status.get("used") == "1" and result.stdout == value.encode(), "literal sink")
    # Accepted assertions that constrain nothing native.
    r, doc = execute(spelling, ["pass", "--sandbox", "auto", "--sandbox-options", "{}", "--env", "{}",
                                "--sandbox-allow-plugin-bin", "a", "--sandbox-deny-plugin-bin", "a",
                                "--sandbox-allow-plugin-bin", "a", "--sandbox-deny-plugin-bin=b",
                                "--sandbox-plugin-max-tier", "read"], "narrow policy")
    check(r.returncode == 0 and doc.get("output") == {}, "narrow policy output")

# Fail: a confirmed failed receipt, null and a nonzero exit.
for spelling in SPELLINGS:
    r, doc = execute(spelling, ["fail"], "fail")
    check((r.returncode, r.stderr) == (1, b"node execution failed\n"), f"fail exit {r.returncode}")
    check(doc.get("output") is None and doc.get("status") == "failed", "fail output")
    status, result = saved(doc.get("sessionId", "0"))
    check(status.get("terminal", {}).get("cause") == "failed" and result.returncode != 0, "fail receipt")
    text = run(spelling + ["fail"])
    check((text.returncode, text.stdout) == (1, b"null\n"), "fail text")

# A broken stdout is one reported failure and never a second execution.
for spelling in SPELLINGS:
    before = set(runs())
    read_end, write_end = os.pipe()
    os.close(read_end)
    r = run(spelling + ["pass"], stdout=write_end)
    os.close(write_end)
    check((r.returncode, r.stderr) == (1, b"writing the result failed\n"), f"broken pipe {r.returncode}")
    check(len(set(runs()) - before) == 1, "broken pipe session count")

check((CWD / "sentinel").read_bytes() == b"keep", "unrelated file changed")
policy_path = Path(__file__).resolve().parents[1] / "node_policy/check.py"
policy_spec = importlib.util.spec_from_file_location("node_policy", policy_path)
policy = importlib.util.module_from_spec(policy_spec)
policy_spec.loader.exec_module(policy)
policy.cases(BIN, BASE / "node-policy")
barriers_spec = importlib.util.spec_from_file_location("node_policy_barriers", policy_path.with_name("barriers.py"))
barriers = importlib.util.module_from_spec(barriers_spec)
barriers_spec.loader.exec_module(barriers)
barriers.build_and_check(BIN, BASE / "node-policy-verification")

if FAILS:
    sys.exit(f"{len(FAILS)} of {CHECKED} checks failed")
print(f"single node execution CLI: {CHECKED} checks passed")
