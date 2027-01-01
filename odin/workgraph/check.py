#!/usr/bin/env python3
"""Gate for odin/workgraph, the pure grant and prefix decisions of `noko work serve`.

Run through `.raven/raven builds run -- python -B odin/workgraph/check.py` so
RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit. Its command line, exit status and complete log path are printed. Stages:
package boundary and import scan, the Lean proof with two negative controls,
checked and speed unit tests with exact counts, Quint typecheck, the named
witnesses with an exact count, the invariant, simulation, ITF replay through the
production predicates and the rs_* transitions, trace negative controls and the
isolated production mutants. Standard library only, no network, no desktop.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "workgraph"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "workgraph-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COUNTER = [0]

NAMED = ["success", "exact_six", "empty", "foreign_principal", "wrong_root", "mutation_kind", "invalid_scope",
         "before_identity", "second_read", "unavailable", "disconnect", "timeout", "hard_exit"]
# Each isolated mutant and the witness that must expose it.
MUTANTS = {"foreign": "foreign_principal", "root": "wrong_root", "second_read": "second_read", "seven": "success"}


faults = fault_controls.wanted("verify:graphql-work", [
    *((f"Lean {name}", PKG / "proofs/Work.lean", "end WorkGraph\n")
      for name in ('Identity', 'Ordered')),
    *fault_controls.defines("WG_MUTANT", MUTANTS, PKG / "replay"),
])

def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundary. The package is pure and imports nothing but the standard test library.
run("deps", ["python", "-B", DEPS, "odin/workgraph", "--forbid", "odin/cmd", "--forbid", "odin/workcli",
             "--forbid", "odin/workboard", "--forbid", "odin/operator", "--forbid", "odin/runhost",
             "--forbid", "odin/flowapi", "--forbid", "odin/runtimesession", "--forbid", "vendor"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"{source.name} imports {imp}")
proof = (PKG / "proofs/Work.lean").read_text()
require(re.search(r"\b(sorry|axiom|admit)\b", proof) is None, "the proof uses sorry, axiom or admit")

# 2. Lean, with two negative controls that must fail for the intended theorem.
run("lean", [".raven/raven", "lean", "prove", "odin/workgraph/proofs/Work.lean"])
if faults:
    controls = RUN / "lean-controls"
    controls.mkdir()
    base = proof.replace("end WorkGraph\n", "")
    (controls / "Identity.lean").write_text(
        base + "theorem control_identity (i s q a b : Bool) (d : Nat) (h : grantNoIdentity s q a b d = true) :\n"
        "    i = true := by\n  simpa [grantNoIdentity] using h\nend WorkGraph\n")
    (controls / "Bound.lean").write_text(
        base + "theorem control_bound (rows : List Nat) : (emit true rows).length ≤ 5 := by\n"
        "  simp [emit, limit]\nend WorkGraph\n")
    for name, theorem in (("Identity", "control_identity"), ("Bound", "control_bound")):
        ok, out = run(f"lean-control-{name.lower()}", [".raven/raven", "lean", "prove", controls / f"{name}.lean"],
                      expect=(1, 2))
        text = (controls / f"{name}.lean").read_text()
        line = text[:text.index(f"theorem {theorem}")].count("\n") + 1
        hit = theorem in out or any(int(n) >= line for n in re.findall(rf"{name}\.lean:(\d+)", out))
        require(ok and hit, f"the {name} control did not fail on {theorem}")

# 3. Native tests in both optimization modes with an exact count.
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/workgraph", "-vet", f"-o:{mode}", ATTR,
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(ok and re.search(r"Finished 3 tests", out) is not None, f"unit-{mode} did not run exactly 3 tests")

# 4. Model: typecheck, witnesses, invariant and simulation.
spec = "odin/workgraph/workgraph.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=60",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "60", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 5. Replay through production, then the mutation controls.
def build(label, *defines):
    exe = RUN / label
    built, _ = run(f"build-{label}", ["odin", "build", "odin/workgraph/replay", "-vet", "-vet-packages:main,workgraph",
                                      ATTR, *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe if built else None


exe = build("replay")
if exe:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named witness trace is missing")
    require(len(list(traces.glob("*_run.itf.json"))) == len(NAMED), "the witness count is not exactly 13")
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    def mutate(src, name, edit):
        data = json.loads((traces / src).read_text())
        edit(data["states"])
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    def reject(path, *needles):
        COUNTER[0] += 1
        p = subprocess.run([str(exe), str(path)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-reject-{Path(path).name}.log").write_text(out)
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-WORK-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")

    big = lambda n: {"#bigint": str(n)}
    reject(mutate("success_run.itf.json", "m-shown.json",
                  lambda s: [st.__setitem__("shown", big(7)) for st in s if st["op"] == "read"]),
           "STATE_MISMATCH", "shown")
    reject(mutate("success_run.itf.json", "m-reads.json",
                  lambda s: [st.__setitem__("reads", big(2)) for st in s if st["op"] == "read"]), "STATE_MISMATCH", "reads")
    reject(mutate("foreign_principal_run.itf.json", "m-admitted.json",
                  lambda s: [st.__setitem__("accepted", True) for st in s if st["op"] == "authorize"]),
           "STATE_MISMATCH")
    reject(mutate("success_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-WORK-MARKER")), "DECODE")
    reject(mutate("success_run.itf.json", "m-total.json",
                  lambda s: [st.__setitem__("inTotal", big(10 ** 9)) for st in s if st["op"] == "read"]), "DECODE")
    run("replay-restored", [exe, traces / "success_run.itf.json"])

    # Isolated production mutants. Each must diverge at its named witness.
    for mutant, witness in MUTANTS.items() if faults else ():
        mexe = build(f"mutant-{mutant}", f"-define:WG_MUTANT={mutant}")
        if not mexe:
            continue
        trace = traces / f"{witness}_run.itf.json"
        COUNTER[0] += 1
        p = subprocess.run([str(mexe), str(trace)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-mutant-{mutant}.log").write_text(out)
        good = p.returncode == 1 and "STATE_MISMATCH" in out
        print(f"{'ok  ' if good else 'FAIL'} mutant {mutant} diverges at {witness}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"mutant {mutant} was not rejected at {witness}")

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\nworkgraph gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
