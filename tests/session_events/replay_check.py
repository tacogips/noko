"""Quint replay and mutation controls for noko session events (verify:session-events).

Usage: python -B replay_check.py WORK_DIR

WORK_DIR is a private run directory owned by the caller. The script writes
named witness traces and seeded traces from odin/runhost/session_events.qnt,
builds the external consumer in tests/session_events/replay against the real
runhost package, and replays every trace from its init state through every
step. The clean consumer must accept every trace and reject trace edits. Each
mutant is built from a private copy of the odin tree with one production
decision changed. It must be rejected at the named observable. A build failure
never counts as a rejection.
"""

import json
import shutil
import subprocess
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
MODEL = ROOT / "odin/runhost/session_events.qnt"
CONSUMER = ROOT / "tests/session_events/replay"
PRODUCTION = "odin/runhost/session_events.odin"
SEEDS = range(1, 9)
MIN_WITNESSES = 12
VARIABLES = {"inp", "started", "failed", "published", "ready", "last", "count", "after", "limit", "nextAfter", "hasMore", "rows"}

# name, text in session_events.odin, replacement, observable that must differ
MUTANTS = [
    ("inclusive-cursor", "if revision > base && u64(acc.count) < acc.limit {", "if revision >= base && u64(acc.count) < acc.limit {", "count"),
    ("early-publish", "head > rs.MAX_REVISION || acc.last != head {", "head > rs.MAX_REVISION {", "ready"),
    ("ignored-chain", "!confirmed || acc.failed || !acc.started", "!confirmed || !acc.started", "ready"),
    ("ignored-binding", "!confirmed || acc.failed || !acc.started", "acc.failed || !acc.started", "ready"),
    ("collapsed-attempts", "row.attempt = record.event.key.attempt", "row.attempt = 1", "rowAttempt"),
    ("wrong-has-more", "page.has_more = base + u64(acc.count) < head", "page.has_more = base + u64(acc.count) <= head", "hasMore"),
    ("unlatched-gap", "revision != acc.last + 1 || ", "", "failed"),
]


def fail(message):
    sys.exit(f"session events replay: {message}")


def run(args, cwd, timeout=600):
    result = subprocess.run([str(a) for a in args], cwd=cwd, text=True, capture_output=True, timeout=timeout)
    return result.returncode, result.stdout + result.stderr


def need(code, output, what):
    if code != 0:
        fail(f"{what} failed with exit {code}\n{output}")


def build(source, out, cwd):
    code, output = run(["odin", "build", source, "-vet", "-vet-packages:main", check_modes.tool(), f"-out:{out}"], cwd)
    need(code, output, f"building {out.name}")


def main():
    faults = fault_controls.wanted("verify:session-events", [
        (name, PRODUCTION, old) for name, old, _, _ in MUTANTS
    ])
    if len(sys.argv) != 2:
        fail("usage: replay_check.py WORK_DIR")
    work = Path(sys.argv[1]).resolve()
    if not work.is_dir():
        fail("the work directory must exist")
    evidence = work / "events-traces"
    evidence.mkdir()

    code, output = run(["quint", "test", MODEL, "--main=session_events", "--match=Test$", "--backend", "rust", "--seed=12345",
                        "--out-itf", evidence / "{test}.itf.json"], work)
    need(code, output, "quint test")
    witnesses = sorted(evidence.glob("*Test*.itf.json"))
    if len(witnesses) < MIN_WITNESSES:
        fail(f"expected a trace per witness, found {len(witnesses)}")
    for seed in SEEDS:
        target = evidence / f"seed-{seed}.itf.json"
        code, output = run(["quint", "run", MODEL, "--main=session_events", "--backend", "rust", "--invariant", "inv",
                            "--max-steps", "16", "--max-samples", "1", "--seed", str(seed), "--out-itf", target], work)
        need(code, output, f"quint run seed {seed}")
    seeded = sorted(evidence.glob("seed-*.itf.json"))
    if len(seeded) != len(SEEDS):
        fail("a seeded trace is missing")
    traces = witnesses + seeded
    for trace in traces:
        document = json.loads(trace.read_text())
        states = document["states"]
        if trace.name.endswith("DeniedTest.itf.json"):
            # A denied action leaves a final state with unset variables. The
            # denial is the evidence. The replay covers the states before it.
            if VARIABLES <= states[-1].keys():
                fail(f"{trace.name} must end in a denied action with unset fields")
            states = states[:-1]
            document["states"] = states
            trace.write_text(json.dumps(document))
        if len(states) < 2 or states[0]["inp"]["op"] != "init":
            fail(f"{trace.name} must start from init and take a step")
        for index, state in enumerate(states):
            missing = sorted(VARIABLES - state.keys())
            if missing:
                fail(f"{trace.name} state {index} has unset fields {missing}")

    clean = work / "events-replay-clean"
    build(CONSUMER, clean, work)
    code, output = run([clean, *traces], work)
    need(code, output, "the clean replay")
    print("Clean replay accepted", len(traces), "traces")

    # Trace edits must diverge. An expected value is never the actual answer.
    base = json.loads((evidence / "exactFinalPageTest.itf.json").read_text())
    edits = {}
    edited = json.loads(json.dumps(base))
    edited["states"][-1]["nextAfter"] = {"#bigint": "4"}
    edits["next-after"] = (edited, "nextAfter")
    edited = json.loads(json.dumps(base))
    begin = next(s for s in edited["states"] if s["inp"]["op"] == "begin")
    begin["inp"]["after"] = {"#bigint": "2"}
    edits["begin-input"] = (edited, "after")
    edited = json.loads(json.dumps(base))
    edited["states"][-1]["rows"][1]["attempt"] = {"#bigint": "2"}
    edits["row-attempt"] = (edited, "rowAttempt")
    for name, (trace, field) in edits.items():
        path = work / f"edit-{name}.itf.json"
        path.write_text(json.dumps(trace))
        code, output = run([clean, path], work)
        if code != 1 or "STATE_MISMATCH" not in output or field not in output:
            fail(f"the edit {name} must diverge at {field} (exit {code})\n{output}")
    headless = json.loads(json.dumps(base))
    headless["states"] = headless["states"][1:]
    path = work / "edit-no-init.itf.json"
    path.write_text(json.dumps(headless))
    code, output = run([clean, path], work)
    if code != 1 or "ACTION_REJECTED" not in output:
        fail(f"a trace without init must be rejected (exit {code})\n{output}")
    print("Trace edits rejected")

    # Targeted mutants of the production decisions.
    for name, old, new, field in MUTANTS if faults else ():
        tree = work / f"mutant-{name}"
        tree.mkdir()
        shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True, ignore=shutil.ignore_patterns(".raven", "*.bin"))
        (tree / "vendor").symlink_to(ROOT / "vendor")
        (tree / "examples").symlink_to(ROOT / "examples")
        shutil.copytree(CONSUMER, tree / "tests/session_events/replay")
        source = tree / PRODUCTION
        text = source.read_text()
        if text.count(old) != 1:
            fail(f"mutant {name} must match exactly one place")
        source.write_text(text.replace(old, new))
        binary = work / f"events-replay-{name}"
        build(tree / "tests/session_events/replay", binary, tree)
        code, output = run([binary, *traces], work)
        if code != 1 or "STATE_MISMATCH" not in output or field not in output:
            fail(f"mutant {name} must diverge at {field} (exit {code})\n{output}")
        print(f"Mutant {name} rejected at {field}")


main()
