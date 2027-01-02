#!/usr/bin/env python3
"""Gate for odin/consoleview and odin/consolehost.

Run through `.raven/raven builds run -- python -B odin/consoleview/check.py`
so RAVEN_RUN_DIR names private scratch. Stages: package boundaries and import
scan, external consumer probes, Lean proof, checked and speed unit tests, Quint
typecheck, named witnesses, invariant and simulation, replay through the public
production procedures and seven built mutants that must each diverge. A build
error never counts as a rejected mutant.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "consoleview"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "consoleview-check"
RUN.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SEED = "12345"
TESTS = {"consoleview": 11, "consolehost": 5}
FAILURES = []
MUTANTS = {
    "equal_revision": "publish",
    "aliased_binding": "aliased",
    "bypassed_grant": "denied_grant",
    "invented_counts": "observe",
    "stale_completion": "stale_completion",
    "old_retire": "old_retire",
    "empty_inventory": "missing_inventory",
}

faults = fault_controls.wanted("verify:console-observation", fault_controls.defines(
    "CV_MUTANT", MUTANTS, "odin/consoleview/replay"))
COUNTER = [0]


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
        print(out.decode("utf-8", "replace")[-6000:], flush=True)
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundaries. The domain reaches no host, IO or vendor package.
cmd = ["python", "-B", DEPS, "odin/consoleview"]
for item in ("odin/consolehost", "odin/servingadmission", "odin/runhost", "odin/runstore", "odin/flowapi", "odin/operator",
             "odin/cmd", "odin/pdfcli", "vendor/odin-graphql", "vendor/miko", "vendor/hako", "vendor/neko"):
    cmd += ["--forbid", item]
run("deps-domain", cmd)
cmd = ["python", "-B", DEPS, "odin/consolehost", "--require", "odin/consoleview", "--require", "odin/servingadmission"]
for item in ("odin/runhost", "odin/runstore", "odin/flowapi", "odin/cmd", "vendor/odin-graphql"):
    cmd += ["--forbid", item]
run("deps-adapter", cmd)
run("deps-replay", ["python", "-B", DEPS, "odin/consoleview/replay", "--require", "odin/consoleview",
                    "--forbid", "odin/cmd", "--forbid", "odin/runhost", "--forbid", "odin/flowapi"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    if source.name.endswith("_test.odin"):
        continue
    for imp in IMPORT.findall(source.read_text()):
        require(imp == "core:unicode/utf8", f"{source.name} imports {imp}")

# 2. A consumer outside the packages compiles against the public surface only.
PROBE = RUN / "probes"
PROBE.mkdir()
POSITIVE = '''package main
import cv "noko:consoleview"
import ch "noko:consolehost"
main :: proc() {
	pub: cv.Publication
	_ = cv.publish(&pub, cv.Candidate{profile = "p"}, "p")
	_, _ = cv.find(&pub, "a")
	owner: cv.Controller
	_ = cv.attach(&owner, 1)
	_ = cv.detach(&owner, 1)
	_, _ = cv.observe(cv.Sample{})
	_ = cv.overview_source(.Absent)
	launch: ch.Launch
	_ = ch.launch_decode("", &launch)
	projection: ch.Projection
	_ = ch.inventory_decode("", &projection)
}
'''
NEGATIVE = {
    "private-names": ("consoleview", "_ = cv.names_ok"),
    "private-cursor": ("consolehost", "_ = ch.take"),
}
(PROBE / "positive").mkdir()
(PROBE / "positive" / "main.odin").write_text(POSITIVE)
run("api-positive", ["odin", "check", PROBE / "positive", "-vet", f"-collection:noko={ROOT / 'odin'}"])
for name, (package, line) in NEGATIVE.items():
    d = PROBE / name
    d.mkdir()
    alias = "cv" if package == "consoleview" else "ch"
    (d / "main.odin").write_text(f'package main\nimport {alias} "noko:{package}"\nmain :: proc() {{\n\t{line}\n}}\n')
    ok, text = run(f"api-negative-{name}", ["odin", "check", d, f"-collection:noko={ROOT / 'odin'}"], expect=(1,))
    require(ok and re.search(r"not exported|undeclared|private", text, re.I) is not None,
            f"probe {name} did not fail on a private name")

# 3. Lean, and no proof hole.
lean = PKG / "proofs" / "ConsoleView.lean"
run("lean", [".raven/raven", "lean", "prove", lean])
source = lean.read_text()
for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
    require(not re.search(rf"\b{hole}\b", re.sub(r"--[^\n]*", "", source)), f"proof mentions {hole}")

# 4. Unit tests in both modes with exact counts.
for package, count in TESTS.items():
    for mode in check_modes.select(("none", "speed")):
        ok, text = run(f"unit-{package}-{mode}", ["odin", "test", f"odin/{package}", "-vet", f"-o:{mode}",
                                                  "-define:ODIN_TEST_THREADS=1",
                                                  "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                                  f"-out:{RUN}/unit-{package}-{mode}"])
        require(ok and re.search(rf"Finished {count} tests", text), f"unit-{package}-{mode}: expected exactly {count} tests")

# 5. Model.
spec = "odin/consoleview/consoleview.qnt"
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
NAMED = ["publish", "aliased", "denied_grant", "observe", "close", "expiry", "stale_completion", "old_retire",
         "late_finish", "missing_inventory"]
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=60",
                        f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "60", SEED])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")


# 6. Replay through production from a separate package.
def build_replay(label, mutant=None):
    exe = RUN / f"replay-{label}"
    cmd = ["odin", "build", "odin/consoleview/replay", *check_modes.plain(), "-vet",
           "-vet-packages:main,consoleview,consolehost,servingadmission", f"-out:{exe}"]
    if mutant:
        cmd.append(f"-define:CV_MUTANT={mutant}")
    built, _ = run(f"replay-build-{label}", cmd)
    return exe if built else None


exe = build_replay("production")
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if exe and require(all(p.is_file() for p in named), "a named trace is missing"):
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    def reject(runner, path, *needles):
        COUNTER[0] += 1
        p = subprocess.run([str(runner), str(path)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-reject-{Path(path).name}.log").write_text(out)
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-CONSOLE-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")
        return out

    # A vacuous or corrupted trace must not pass.
    data = json.loads((traces / "observe_run.itf.json").read_text())
    data["states"][1]["op"] = "SYNTHETIC-CONSOLE-MARKER"
    (RUN / "m-op.json").write_text(json.dumps(data))
    reject(exe, RUN / "m-op.json", "DECODE")
    data = json.loads((traces / "observe_run.itf.json").read_text())
    data["states"][-1]["st"]["reads"] = {"#bigint": "5"}
    (RUN / "m-reads.json").write_text(json.dumps(data))
    reject(exe, RUN / "m-reads.json", "STATE_MISMATCH", "reads")

    kept = RUN / "divergences"
    kept.mkdir()
    for mutant, witness in MUTANTS.items() if faults else ():
        mutant_exe = build_replay(mutant, mutant)
        if not mutant_exe:
            continue
        trace = traces / f"{witness}_run.itf.json"
        out = reject(mutant_exe, trace, "STATE_MISMATCH")
        shutil.copy(trace, kept / f"{mutant}.{witness}.seed{SEED}.itf.json")
        (kept / f"{mutant}.diff.txt").write_text(out)
        run(f"replay-correct-{mutant}", [exe, trace])

print(f"checked {COUNTER[0]} stages", flush=True)
if FAILURES:
    print("FAILURES:", flush=True)
    for f in FAILURES:
        print(" -", f, flush=True)
    sys.exit(1)
print("consoleview gate ok", flush=True)
