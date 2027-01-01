#!/usr/bin/env python3
"""Gate for odin/controlsession, the pure write authority of `workflow serve --control`.

Run through `.raven/raven builds run -- python -B odin/controlsession/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit; its command line, exit status and complete log path are printed. The
stages: package boundary and import scan, Raven Lean proof, checked and speed
unit tests, Quint typecheck, named runs, the invariant, simulation, ITF replay
through the production cs_* procedures, replay negative controls and the four
targeted controls, each on the replay runner and on the model: a bypassed
revision, ignored retirement, a duplicate dispatch and a second reservation.
Standard library only; no network, no account, no desktop.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "controlsession"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "controlsession-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
ADMIT = 'g == 7 and p == "Resume" and r == 12 and ok and not(retired) and dispatches == 1 and admissions == 0'
DISPATCH = "g == 7 and not(retired) and reserved == 1 and dispatches == 0"
RESERVE = "g == 7 and not(retired) and reserved == 0"
mutants = {
    "revision": (ADMIT, ADMIT.replace("r == 12 and ", "")),
    "retire": (ADMIT, ADMIT.replace("not(retired) and ", "")),
    "dispatch": (DISPATCH, "g == 7 and not(retired) and reserved == 1 and dispatches < 2"),
    "rearm": (RESERVE, "g == 7 and reserved < 2"),
}
REPLAY_CASES = (("revision", "stale_revision"), ("retire", "retired_before_admit"),
                        ("dispatch", "duplicate_dispatch"), ("rearm", "duplicate_dispatch"))
faults = fault_controls.wanted("verify:graphql-control", [
    *((f"model {name}", PKG / "controlsession.qnt", case[0]) for name, case in mutants.items()),
    *fault_controls.defines("CS_MUTANT", (row[0] for row in REPLAY_CASES), "odin/controlsession/replay"),
])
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
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundary: no host, store, cmd or vendor dependency, and an import scan of the package itself.
run("deps", ["python", "-B", DEPS, "odin/controlsession", "--forbid", "odin/runhost", "--forbid", "odin/runstore",
             "--forbid", "odin/flowapi", "--forbid", "odin/operator", "--forbid", "odin/cmd", "--forbid", "vendor/miko",
             "--forbid", "vendor/hako", "--forbid", "vendor/neko", "--forbid", "vendor/raven",
             "--forbid", "vendor/odin-pdf", "--forbid", "vendor/odin-http-client", "--forbid", "vendor/odin-graphql"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"{source.name} imports {imp}")
# GraphQL stays out of the owner and the store, and hosts stay out of flowapi.
for pkg, banned in (("runhost", "odin-graphql"), ("runstore", "odin-graphql"), ("flowapi", "runhost")):
    for source in sorted((ROOT / "odin" / pkg).glob("*.odin")):
        text = source.read_text()
        require(not re.search(rf'^\s*import\s+(?:\w+\s+)?"[^"]*{banned}[^"]*"', text, re.M), f"{pkg}/{source.name} imports {banned}")
# An external consumer compiles against the public procedures only.
consumer = RUN / "consumer"
consumer.mkdir()
rel = os.path.relpath(PKG, consumer)
(consumer / "main.odin").write_text(
    f'package main\nimport cs "{rel}"\n'
    'main :: proc() {\n\tc: cs.Control\n\tif !cs.cs_init(&c, .Cancel, 1, 1) || !cs.cs_reserve(&c, 1) { panic("control") }\n}\n')
run("consumer", ["odin", "check", consumer, "-vet"])

# 2. Lean.
run("lean", [".raven/raven", "lean", "prove", "odin/controlsession/proofs/Control.lean"])

# 3. Native tests in both optimization modes, with bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    run(f"unit-{mode}", ["odin", "test", "odin/controlsession", "-vet", f"-o:{mode}", ATTR,
                         "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                         f"-out:{RUN}/unit-{mode}"])

# 4. Model: typecheck, named runs, invariant and simulation.
spec = "odin/controlsession/controlsession.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=40",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "40", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 5. Replay through production.
NAMED = ["success", "wrong_scope", "stale_revision", "competing_write", "wrong_generation", "duplicate_dispatch",
         "retired_before_admit", "late_success", "lost_delivery_no_rearm"]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/controlsession/replay", *check_modes.plain(), "-vet", "-vet-packages:main,controlsession",
                                ATTR, f"-out:{exe}"])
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
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-CONTROL-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")

    big = lambda n: {"#bigint": str(n)}
    reject(mutate("success_run.itf.json", "m-replies.json", lambda s: s[-1].__setitem__("replies", big(0))),
           "STATE_MISMATCH", "replies")
    reject(mutate("success_run.itf.json", "m-reserved.json", lambda s: s[-1].__setitem__("reserved", big(2))),
           "STATE_MISMATCH", "reserved")
    reject(mutate("stale_revision_run.itf.json", "m-accepted.json",
                  lambda s: s[3].__setitem__("accepted", not s[3]["accepted"])), "STATE_MISMATCH")
    reject(mutate("success_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-CONTROL-MARKER")), "DECODE")
    reject(mutate("success_run.itf.json", "m-scope.json", lambda s: s[3].__setitem__("inOp", "SYNTHETIC-CONTROL-MARKER")), "DECODE")
    run("replay-restored", [exe, traces / "success_run.itf.json"])

    # 6a. Targeted controls on the replay runner. Each mutant must diverge on its trace.
    for name, trace in REPLAY_CASES if faults else ():
        mutant_exe = RUN / f"replay-mutant-{name}"
        mb, _ = run(f"replay-mutant-build-{name}", ["odin", "build", "odin/controlsession/replay", *check_modes.plain(), "-vet",
                                                    "-vet-packages:main,controlsession", ATTR,
                                                    f"-define:CS_MUTANT={name}", f"-out:{mutant_exe}"])
        if mb:
            ok, out = run(f"replay-mutant-diverges-{name}", [mutant_exe, traces / f"{trace}_run.itf.json"], expect=(1,))
            require("STATE_MISMATCH" in out, f"the {name} replay mutant did not report a state mismatch")
    if faults:
        run("replay-restored-again", [exe, traces / "stale_revision_run.itf.json", traces / "duplicate_dispatch_run.itf.json",
                                      traces / "retired_before_admit_run.itf.json"])

# 6b. Targeted controls on the model: the named runs must fail for each mutated guard.
text = (PKG / "controlsession.qnt").read_text()
for name, (old, new) in mutants.items() if faults else ():
    if not require(text.count(old) == 1, f"the {name} guard is not unique in the model"):
        continue
    mutant_dir = RUN / f"mutant-{name}"
    mutant_dir.mkdir()
    (mutant_dir / "controlsession.qnt").write_text(text.replace(old, new))
    ok, out = run(f"quint-mutant-fails-{name}", ["quint", "test", mutant_dir / "controlsession.qnt", "--match", "_run$",
                                                 "--backend", "rust", "--seed=12345"], expect=(1,))
    require("fail" in out.lower(), f"the {name} model mutant did not fail a named run")
if faults:
    run("quint-restored", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345"])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("controlsession gate ok")
