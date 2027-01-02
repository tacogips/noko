#!/usr/bin/env python3
"""Gate for odin/launchgate, the decision gate of an authenticated workflow launch.

Run through `.raven/raven builds run -- python -B odin/launchgate/check.py` so
RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit; its command line, exit status and complete log path are printed. Stages:
import isolation, Raven Lean proof, checked and speed unit tests (with the
exhaustive reachability), Quint typecheck, named runs, invariant and simulation,
ITF replay through the production lg_* procedures, replay negative controls,
replay mutants and model mutants. Standard library only; no network.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "launchgate"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "launchgate-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COUNTER = [0]
MARKER = "SYNTHETIC-LAUNCH-MARKER"


MUTANTS = [(1, "stale_grant"), (2, "owner_lost"), (3, "stale_grant"), (4, "success"), (5, "catalog_inactive")]
FACT_GUARD = "fa % 2 == 1 and (fa / 2) % 2 == 1 and (fa / 4) % 2 == 1 and (fa / 8) % 2 == 1"
STATE_GUARD = 'if (phase == "Published" and rights == 1 and borrow and authenticated and admitted)\n      if (not(stop)'
CREATE_KEEP = "commit(\"commit\", false, fa, true, \"Committed\", 0,"
MODEL_MUTANTS = [
    ("ignored-drift", FACT_GUARD, "(fa / 2) % 2 == 1 and (fa / 4) % 2 == 1 and (fa / 8) % 2 == 1", "mutantInit"),
    ("bypassed-owner", FACT_GUARD, "fa % 2 == 1 and (fa / 4) % 2 == 1 and (fa / 8) % 2 == 1", "mutantInit"),
    ("commit-after-invalidation", STATE_GUARD,
     'if ((phase == "Published" or phase == "Invalidated") and borrow and authenticated and admitted)\n      if (not(stop)',  # drops the live right
     "mutantInvalidated"),
    ("reused-right", CREATE_KEEP, "commit(\"commit\", false, fa, true, \"Committed\", 1,", "mutantInit"),
]
faults = fault_controls.wanted("verify:graphql-launch", [
    *((f"replay {kind}", (PKG / "replay/main.odin", PKG / "replay/mutant.odin"),
       ("#config(LG_MUTANT,", f"case {kind}:" if kind != 5 else "when MUTANT == 5"))
      for kind, _ in MUTANTS),
    *((f"model {name}", PKG / "launchgate.qnt", old) for name, old, *_ in MODEL_MUTANTS),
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


# 1. Boundary: the gate imports nothing. The replay imports only the gate and the pinned Quint reader.
run("deps", ["python", "-B", DEPS, "odin/launchgate",
             "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/flowapi", "--forbid", "odin/operator",
             "--forbid", "odin/cmd", "--forbid", "vendor/miko", "--forbid", "vendor/hako", "--forbid", "vendor/neko",
             "--forbid", "vendor/odin-graphql", "--forbid", "vendor/odin-http-client"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"{source.name} imports {imp}")
for source in sorted((PKG / "replay").glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(imp in ("..", "core:mem", "core:os", "core:reflect", "../../../vendor/raven/quint-odin"),
                f"replay/{source.name} imports {imp}")
replay_main = (PKG / "replay/main.odin").read_text()
require("lg.lg_commit(" in replay_main and "mutant_commit" in replay_main, "replay does not call the production commit")
require(re.search(r"lg\.Facts\{[^}]*(accepted|expected)", replay_main) is None, "replay seeds facts from expectations")

# 2. Lean.
run("lean", [".raven/raven", "lean", "prove", "odin/launchgate/proofs/Launch.lean"])
lean = (PKG / "proofs/Launch.lean").read_text()
require(re.search(r"\b(sorry|admit|axiom)\b", re.sub(r"--.*", "", lean)) is None, "Lean proof uses sorry, admit or axiom")

# 3. Native tests in both optimization modes, with bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/launchgate", "-vet", f"-o:{mode}", ATTR,
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(re.search(r"Finished 7 tests", out) is not None, f"unit-{mode}: expected exactly 7 tests")

# 4. Model: typecheck, named runs, invariant and simulation.
spec = "odin/launchgate/launchgate.qnt"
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

# 5. Replay through production.
exe = RUN / "replay"
VET = ["-vet", "-vet-packages:main,launchgate", ATTR]
built, _ = run("replay-build", ["odin", "build", "odin/launchgate/replay", *check_modes.plain(), *VET, f"-out:{exe}"])
NAMED = ["success", "denied", "stale_grant", "owner_lost", "id_taken", "expired", "stop_before", "stop_after",
         "two_contenders", "contender_first", "failed_claim", "crash_before_create", "crash_after_create",
         "release_borrowed", "expiry", "failed_publish", "failed_prepare",
         "catalog_success", "catalog_read", "catalog_source", "catalog_launch", "catalog_foreign_owner",
         "catalog_replaced_key", "catalog_inactive", "catalog_changed_source", "catalog_changed_inputs",
         "catalog_changed_request", "catalog_stop", "catalog_rival"]
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named trace is missing")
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
        good = p.returncode == 1 and all(n in out for n in needles) and MARKER not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")

    big = lambda n: {"#bigint": str(n)}
    reject(mutate("success_run.itf.json", "m-starts.json", lambda s: s[-1].__setitem__("starts", big(2))),
           "STATE_MISMATCH", "starts")
    reject(mutate("success_run.itf.json", "m-phase.json", lambda s: s[3].__setitem__("phase", "Committed")),
           "STATE_MISMATCH", "phase")
    reject(mutate("success_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", MARKER)), "DECODE")
    reject(mutate("success_run.itf.json", "m-phase-marker.json", lambda s: s[2].__setitem__("phase", MARKER)), "DECODE")
    reject(mutate("success_run.itf.json", "m-facts.json", lambda s: s[2].__setitem__("inFacts", big(99))), "DECODE")
    reject(mutate("catalog_success_run.itf.json", "m-catalog-facts.json",
                  lambda s: s[6].__setitem__("inCatalog", big(512))), "DECODE")
    reject(mutate("success_run.itf.json", "m-unexpected-catalog-facts.json",
                  lambda s: s[2].__setitem__("inCatalog", big(1))), "DECODE")
    run("replay-restored", [exe, traces / "success_run.itf.json"])

    # 6a. Replay mutants: each seeded defect of the production decision must diverge on its own trace.
    for kind, trace in MUTANTS if faults else ():
        mutant_exe = RUN / f"replay-mutant-{kind}"
        mb, _ = run(f"replay-mutant-{kind}-build", ["odin", "build", "odin/launchgate/replay", *check_modes.plain(), *VET,
                                                   f"-define:LG_MUTANT={kind}", f"-out:{mutant_exe}"])
        if mb:
            ok, out = run(f"replay-mutant-{kind}-diverges", [mutant_exe, traces / f"{trace}_run.itf.json"], expect=(1,))
            require("STATE_MISMATCH" in out, f"replay mutant {kind} did not report a state mismatch")

            if kind == 5:
                first = next((line for line in out.splitlines() if "STATE_MISMATCH" in line), "")
                require("catalogCommit" in first, "the first catalog replay divergence must be the inactive commit")
                run("replay-inactive-restored", [exe, traces / "catalog_inactive_run.itf.json"])

# 6b. Model mutants: each exact guard text is replaced and must break `safe`.
text = (PKG / "launchgate.qnt").read_text()

for name, old, new, seed in MODEL_MUTANTS if faults else ():
    if not require(text.count(old) == 1, f"model mutant {name}: guard text is not unique"):
        continue
    mutant_dir = RUN / f"mutant-{name}"
    mutant_dir.mkdir()
    (mutant_dir / "launchgate.qnt").write_text(text.replace(old, new))
    ok, out = run(f"quint-mutant-{name}-violates",
                  ["quint", "run", mutant_dir / "launchgate.qnt", f"--init={seed}", "--step=step", "--invariant=safe",
                   "--max-samples=3000", "--max-steps=40", "--seed=12345", "--backend", "rust"], expect=(1,))
    require("violated" in out.lower() or "invariant" in out.lower(), f"model mutant {name} did not report a violation")
    run(f"quint-mutant-{name}-clean", ["quint", "run", spec, f"--init={seed}", "--step=step", "--invariant=safe",
                                       "--max-samples=300", "--max-steps=40", "--seed=12345", "--backend", "rust"])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("launchgate gate ok")
