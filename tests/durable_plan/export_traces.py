"""Export seeded ITF witnesses for the durable plan Quint model.

Usage: python -I -B tests/durable_plan/export_traces.py QUINT OUT_DIR [SEED]

QUINT is the Quint binary pinned in mise.toml. OUT_DIR must be a new or empty
private directory under the checkout .raven or a run directory. The script
typechecks odin/runhost/durable_plan.qnt, runs every directed `_run` with a
fixed seed, writes one `NAME.itf.json` per witness, then checks the
invariant `safe` on bounded random traces. It fails on a missing tool,
a missing witness, a missing ITF field or a nonzero exit. Nothing is
written outside OUT_DIR.
"""

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = ROOT / "odin" / "runhost" / "durable_plan.qnt"
SEED = "12345"

WITNESSES = (
    "happy_run",
    "create_denied_run",
    "reopen_mismatch_run",
    "reopen_denied_run",
    "pin_change_run",
    "file_replaced_run",
    "replace_before_create_run",
    "projection_denied_run",
    "stale_authority_run",
    "deadline_run",
    "budget_run",
    "uncertain_recover_run",
    "confirmed_recover_run",
    "reserved_recover_run",
)

VARS = ("inp", "st", "prev", "acc", "reason", "hist")
INP_FIELDS = (
    "op", "adm", "why", "target", "rev", "inst", "projOk", "raw", "proj",
    "fresh", "ownerOk", "now", "outcome",
)
OPS = ("init", "create", "reopen", "replace", "restore", "reserve", "dispatch", "recover")


def run(cmd, log):
    with open(log, "w") as out:
        r = subprocess.run([str(c) for c in cmd], stdout=out, stderr=subprocess.STDOUT,
                           cwd=ROOT, check=False)
    print(f"{' '.join(str(c) for c in cmd)} -> {r.returncode} log {log}")
    return r.returncode


def check_trace(path):
    doc = json.loads(path.read_text())
    states = doc.get("states", [])
    if len(states) < 2:
        return f"{path.name}: fewer than two states"
    if doc.get("vars") != list(VARS) and sorted(doc.get("vars", [])) != sorted(VARS):
        return f"{path.name}: unexpected vars {doc.get('vars')}"
    first = states[0]
    if first["inp"]["op"] != "init":
        return f"{path.name}: first state is not init"
    for index, state in enumerate(states):
        missing = [v for v in VARS if v not in state]
        if missing:
            return f"{path.name}: state {index} lacks {missing}"
        lost = [f for f in INP_FIELDS if f not in state["inp"]]
        if lost:
            return f"{path.name}: state {index} inp lacks {lost}"
        if state["inp"]["op"] not in OPS:
            return f"{path.name}: state {index} has op {state['inp']['op']!r}"
    return None


def main():
    if len(sys.argv) not in (3, 4):
        print(__doc__)
        return 2
    quint = Path(sys.argv[1])
    out = Path(sys.argv[2])
    seed = sys.argv[3] if len(sys.argv) == 4 else SEED
    if not quint.is_file():
        print(f"missing quint binary {quint}")
        return 1
    out.mkdir(parents=True, exist_ok=True)
    if any(out.iterdir()):
        print(f"{out} is not empty")
        return 1
    if run([quint, "typecheck", SPEC], out / "typecheck.log") != 0:
        return 1
    code = run([quint, "test", SPEC, "--match", "_run$", "--backend", "rust",
                f"--seed={seed}", "--out-itf", f"{out}/{{test}}.itf.json"], out / "test.log")
    if code != 0:
        return 1
    names = sorted(p.name[: -len(".itf.json")] for p in out.glob("*_run.itf.json"))
    if names != sorted(WITNESSES):
        print(f"witness set differs: {names}")
        return 1
    bad = [m for m in (check_trace(out / f"{n}.itf.json") for n in WITNESSES) if m]
    if bad:
        print("\n".join(bad))
        return 1
    code = run([quint, "run", SPEC, "--invariant=safe", "--max-samples=200",
                "--max-steps=14", f"--seed={seed}"], out / "random.log")
    if code != 0:
        return 1
    print(f"ok {len(WITNESSES)} witnesses in {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
