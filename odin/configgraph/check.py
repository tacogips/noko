#!/usr/bin/env python3
"""Gate for the decisions of `noko workflow serve --configuration`.

Run through `.raven/raven builds run -- python -B odin/configgraph/check.py` so
RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit. Its command line, exit status and complete log path are printed. Stages:
package boundaries and import scan, external consumer and private access probe,
the Lean proof with negative controls, checked and speed unit tests with exact
counts, Quint typecheck, named witnesses, invariant and simulation, ITF replay
through the public configgraph and localconfig procedures, trace negative
controls and the targeted production mutants. Standard library only, no network
and no desktop.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "configgraph"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "configgraph-check"
RUN.mkdir()
(RUN / ".raven").mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SEED = "12345"
FAILURES = []
COUNTER = [0]

NAMED = ["read", "denial", "name", "syntax", "write", "compete", "busy", "corrupt", "missing", "exhausted",
         "uncertain"]
# Each targeted mutant, its define and the witness that must expose it.
MUTANTS = {
    "read_writes": ("CONFIGGRAPH_MUTANT", "denial"),
    "name": ("LOCALCONFIG_MUTANT", "name"),
    "revision": ("LOCALCONFIG_MUTANT", "compete"),
    "color": ("LOCALCONFIG_MUTANT", "write"),
    "twice": ("LOCALCONFIG_MUTANT", "write"),
}

proof_path = ROOT / "odin/localconfig/proofs/Appearance.lean"
LEAN_CONTROLS = (("Grant", "decide (g = Grant.write) &&"), ("Revision", "decide (r.expected = d.rev) &&"),
                    ("Name", "decide (r.name = bound) &&"))
faults = fault_controls.wanted("verify:graphql-configuration", [
    *((name, proof_path, guard) for name, guard in LEAN_CONTROLS),
    *(row for name, (switch, _) in MUTANTS.items()
      for row in fault_controls.defines(switch, (name,), "odin/configgraph", "odin/localconfig")),
])


def run(label, cmd, expect=(0,), timeout=1800, cwd=ROOT):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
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


# 1. Boundaries. Each owner imports nothing outward and the host requires both.
run("deps-configgraph", ["python", "-B", DEPS, "odin/configgraph", "--forbid", "odin/localconfig", "--forbid",
                         "odin/cmd", "--forbid", "odin/flowapi", "--forbid", "odin/runtimesession", "--forbid", "vendor"])
run("deps-localconfig", ["python", "-B", DEPS, "odin/localconfig", "--forbid", "odin/configgraph", "--forbid",
                         "odin/cmd", "--forbid", "odin/flowapi", "--forbid", "vendor"])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/configgraph", "--require",
                  "odin/localconfig", "--require", "odin/flowapi", "--require", "odin/runtimesession"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"{source.name} imports {imp}")

# 2. Public consumer and the negative private access probe.
for mode in check_modes.select(("none", "speed")):
    built, _ = run(f"consumer-{mode}", ["odin", "build", "tests/graphql_configuration/consumer", "-vet",
                                        "-vet-packages:main", f"-o:{mode}", f"-out:{RUN}/consumer-{mode}"])
    if built:
        ok, out = run(f"consumer-run-{mode}", [RUN / f"consumer-{mode}"])
        require(ok and "configuration consumer ok" in out, f"consumer-{mode} did not report success")
ok, out = run("private-probe", ["odin", "check", "tests/graphql_configuration/consumer/private_probe"], expect=(1,))
require(ok and "not exported" in out and "live" in out and "publish" in out,
        "the private probe did not fail with the visibility diagnostic for both names")

# 3. Lean, with negative controls that drop one guard of the decision.
proof = proof_path.read_text()
require(re.search(r"\b(sorry|axiom)\b", proof) is None, "the proof uses sorry or axiom")
run("lean", [".raven/raven", "lean", "prove", proof_path])
controls = RUN / "lean-controls"
controls.mkdir()
# An unchanged copy in the same place must pass, so a control failure is the guard.
(controls / "Unchanged.lean").write_text(proof)
run("lean-control-unchanged", [".raven/raven", "lean", "prove", controls / "Unchanged.lean"])
for name, guard in LEAN_CONTROLS if faults else ():
    if not require(proof.count(guard) == 1, f"the {name} guard is not unique in the proof"):
        continue
    path = controls / f"Without{name}.lean"
    path.write_text(proof.replace(guard, "true &&"))
    ok, out = run(f"lean-control-{name.lower()}", [".raven/raven", "lean", "prove", path], expect=(1, 2))
    require(ok and "error" in out.lower(), f"the {name} control did not fail with a proof error")

# 4. Native tests in both optimization modes with an exact count.
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/configgraph", "-vet", f"-o:{mode}",
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(ok and re.search(r"Finished 3 tests", out) is not None, f"unit-{mode} did not run exactly 3 tests")

# 5. Model: typecheck, witnesses, invariant and simulation.
spec = PKG / "configuration.qnt"
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", "odin/configgraph/configuration.qnt"])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=40",
                        f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", "odin/configgraph/configuration.qnt", "safe",
                                  "100", "20", SEED])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")


# 6. Replay through production, then the mutation controls.
def build(label, *defines):
    exe = RUN / label
    built, _ = run(f"build-{label}", ["odin", "build", "odin/configgraph/replay", "-vet",
                                      "-define:LOCALCONFIG_FAULTS=true", *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe if built else None


exe = build("replay")
if exe:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named witness trace is missing")
    require(len(list(traces.glob("*_run.itf.json"))) == len(NAMED), f"the witness count is not exactly {len(NAMED)}")
    run("replay-named", [exe, *named], cwd=RUN)
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        ok, _ = run("replay-simulated", [exe, *files], cwd=RUN)
        require(ok, f"simulated divergence with seed {SEED}, traces kept in {simulated}")

    def reject(label, source, edit, *needles):
        data = json.loads((traces / f"{source}_run.itf.json").read_text())
        edit(data["states"])
        path = RUN / f"control-{label}.itf.json"
        path.write_text(json.dumps(data))
        ok, out = run(f"reject-{label}", [exe, path], expect=(1,), cwd=RUN)
        require(ok and all(n in out for n in needles), f"negative control {label} was not rejected as expected")

    big = lambda n: {"#bigint": str(n)}
    reject("replies", "write", lambda s: s[-1]["s"].__setitem__("replies", big(0)), "STATE_MISMATCH", "replies")
    reject("revision", "write", lambda s: s[-1]["s"].__setitem__("rev", big(9)), "STATE_MISMATCH", "rev")
    reject("color", "write", lambda s: s[-1]["s"].__setitem__("color", big(1)), "STATE_MISMATCH", "color")
    reject("leaf", "write", lambda s: s[-1]["s"].__setitem__("rs", big(0)), "STATE_MISMATCH", "rs")
    reject("operation", "write", lambda s: s[1]["inp"].__setitem__("op", "frobnicate"))
    reject("surplus", "write", lambda s: s[1]["inp"].__setitem__("surplus", True))
    run("replay-restored", [exe, traces / "write_run.itf.json"], cwd=RUN)

    for mutant, (define, witness) in MUTANTS.items() if faults else ():
        mutant_exe = build(f"mutant-{mutant}", f"-define:{define}={mutant}")
        if not mutant_exe:
            continue
        trace = traces / f"{witness}_run.itf.json"
        ok, out = run(f"mutant-{mutant}-diverges", [mutant_exe, trace], expect=(1,), cwd=RUN)
        require(ok and "STATE_MISMATCH" in out, f"mutant {mutant} was not rejected at {trace} with seed {SEED}")

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\nconfiguration decision gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
