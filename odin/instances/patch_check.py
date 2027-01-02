#!/usr/bin/env python3
"""Gate for partial instance updates.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch,
with TMPDIR set to a private run directory. Stages: package boundary, Lean,
Quint witnesses and simulation, production replay, mutation controls and the
two-instance journey over debug and speed executables.
"""
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "instance-console-check"
RUN.mkdir()
TRACES = RUN / "traces"
TRACES.mkdir()

NAMED = ["merge", "label", "rebind", "stale"]
# Each mutant and the witness that must expose it.
MUTANTS = {"replace": "merge", "label": "label", "rebind": "rebind", "stale": "stale"}

faults = fault_controls.wanted("verify:instance-console", fault_controls.defines(
    "PATCH_MUTANT", MUTANTS, "odin/instances/patchreplay"))



def run(label, cmd, expect=0):
    """Run to exit, keep the complete log and stop on an unexpected status."""
    log = RUN / f"{label}.log"
    cmd = [str(c) for c in cmd]
    p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       stdin=subprocess.DEVNULL, timeout=600)
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + p.stdout + f"\n[exit {p.returncode}]\n".encode())
    text = p.stdout.decode("utf-8", "replace")
    print(f"{label}: exit {p.returncode} log: {log}", flush=True)
    if p.returncode != expect:
        print(text[-6000:], flush=True)
        sys.exit(f"{label}: expected exit {expect}, log {log}")
    return text


run("deps-decision", ["python", "-B", ".agents/skills/odin-package-design/scripts/deps.py", "odin/instances/decision",
                      "--forbid", "odin/flowplan", "--forbid", "odin/cmd", "--forbid", "vendor"])
run("lean", [".raven/raven", "lean", "prove", "odin/instances/proofs/Patch.lean"])

spec = "odin/instances/patch.qnt"
run("quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust",
                         "--seed=12345", "--out-itf", f"{TRACES}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000",
                        "--max-steps=20", "--seed=12345", "--backend", "rust", "--verbosity=1"])
simulated = simulation_dir(ROOT, run("quint-simulate", [".raven/raven", "quint", "simulate", spec, "safe",
                                                        "100", "20", "12345"]))


def build(label, *defines):
    exe = RUN / label
    run(f"build-{label}", ["odin", "build", "odin/instances/patchreplay", "-vet",
                           "-vet-packages:main,instancedecision",
                           "-custom-attribute:raven_checked,raven_wrap", *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe


exe = build("replay")
named = [TRACES / f"{n}_run.itf.json" for n in NAMED]
if sorted(TRACES.glob("*_run.itf.json")) != sorted(named):
    sys.exit("the witness traces are not exactly the named set")
run("replay-named", [exe, *named])
files = sorted(simulated.glob("*.itf.json"))
if len(files) != 100:
    sys.exit(f"expected 100 simulated traces, found {len(files)}")
run("replay-simulated", [exe, *files])
if faults:
    for mutant, witness in MUTANTS.items():
        mutated = build(f"mutant-{mutant}", f"-define:PATCH_MUTANT={mutant}")
        out = run(f"mutant-{mutant}-run", [mutated, TRACES / f"{witness}_run.itf.json"], expect=1)
        if "STATE_MISMATCH" not in out:
            sys.exit(f"mutant {mutant} was not rejected at {witness}")

binaries = []
for mode in check_modes.select(("none", "speed")):
    binary = RUN / f"noko-{mode}"
    run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                               "-vet-packages:main,instances,instancedecision", f"-o:{mode}", f"-out:{binary}"])
    binaries.append(binary)
run("journey", ["python", "-B", "tests/instance_console/check.py", *binaries])
print(f"instance console gate ok, logs in {RUN}", flush=True)
