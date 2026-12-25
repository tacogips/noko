#!/usr/bin/env python3
"""Replay the Quint witnesses through the production decisions.

    replay_check.py SCRATCH

SCRATCH must be an existing private directory. The baseline consumer must accept
every witness. Each mutant build must diverge on at least one of them. The Lean
proof must also break when its fence check is removed.
"""
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
MODEL = ROOT / "odin/taskhandover/task_handover.qnt"
PROOF = ROOT / "odin/taskhandover/proofs/TaskHandover.lean"
CONSUMER = ROOT / "tests/task_handover_packets/replay"
FIELDS = ["opName", "priorPhase", "current", "rootSame", "receiptSame", "attemptSame", "liveOk", "requestSame",
          "decision", "packetCount", "flag", "atA", "idA", "atB", "idB", "presence", "confirmed", "submitted",
          "identified", "mutating", "profileName", "fieldName", "hasCurrent", "sameAttempt", "priorTerminal",
          "runUsed", "generationNow", "expectedGeneration", "visibleTasks", "terminalB", "supplied", "screenTrait"]
WITNESSES = ["sealOnceTest", "scopeTest", "receiptTest", "attemptTest", "ownerLostTest", "tieTest", "answerTest",
             "grantTest", "bindTest", "selectTest"]
MUTANTS = ["scope", "receipt", "attempt", "grant", "consume", "tie", "unconfirmed"]


def run(args, **kw):
    return subprocess.run([str(a) for a in args], cwd=ROOT, capture_output=True, text=True, timeout=600, **kw)


def must(args):
    r = run(args)
    if r.returncode != 0:
        sys.exit(f"FAIL {args}: exit {r.returncode}\n{r.stdout}\n{r.stderr}")
    return r


def text(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, dict):
        return value["#bigint"]
    return str(value)


def lines(path):
    states = json.loads(path.read_text())["states"]
    return [",".join(text(s["last"][f]) for f in FIELDS) for s in states]


def main():
    scratch = Path(sys.argv[1]).resolve(strict=True)
    must(["quint", "test", MODEL, "--backend", "rust", "--match", "Test$", "--seed=12345",
          "--out-itf", f"{scratch}/{{test}}.itf.json"])
    traces = {}
    for name in WITNESSES:
        found = sorted(scratch.glob(f"{name}*.itf.json"))
        if len(found) != 1:
            sys.exit(f"FAIL expected one witness for {name}, found {len(found)}")
        traces[name] = lines(found[0])
        if len(traces[name]) < 2:
            sys.exit(f"FAIL witness {name} records no step")

    for mutant in [""] + MUTANTS:
        binary = scratch / f"replay-{mutant or 'baseline'}"
        define = [f"-define:TASKHANDOVER_MUTANT={mutant}"] if mutant else []
        must(["odin", "build", CONSUMER, "-vet", "-vet-packages:main,taskhandover", *check_modes.plain(), *define, f"-out:{binary}"])
        codes = {name: run([binary, *steps]).returncode for name, steps in traces.items()}
        if not mutant and any(codes.values()):
            sys.exit(f"FAIL baseline replay: {codes}")
        if mutant and (1 not in codes.values() or any(c not in (0, 1) for c in codes.values())):
            sys.exit(f"FAIL mutant {mutant} did not diverge cleanly: {codes}")
    baseline = scratch / "replay-baseline"
    for name, steps in traces.items():
        if run([baseline, *steps]).returncode != 0:
            sys.exit(f"FAIL restored baseline diverged on {name}")

    source = PROOF.read_text()
    guard = " ∧ s.fence = live"
    if source.count(guard) < 1:
        sys.exit("FAIL proof control found no fence check")
    broken = scratch / "Broken.lean"
    broken.write_text(source.replace("requestMatches = true" + guard + " ∧ liveOk = true then",
                                     "requestMatches = true ∧ liveOk = true then"))
    if broken.read_text() == source:
        sys.exit("FAIL proof control changed nothing")
    if run([ROOT / ".raven/raven", "lean", "prove", broken]).returncode == 0:
        sys.exit("FAIL the proof still holds without the fence check")
    print(f"replay ok: {len(traces)} witnesses, {len(MUTANTS)} mutants, proof control")


if __name__ == "__main__":
    main()
