#!/usr/bin/env python3
"""Gate for odin/runtimesession, the one-read wrapper over flowapi.Session.

Run through `.raven/raven builds run -- python -B odin/runtimesession/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit; its command line, exit status and complete log path are printed. The
stages: package boundary and import scan, Raven Lean proof, checked and speed
unit tests (which include the exhaustive reachability and the off-by-one
mutant), Quint typecheck, named runs, the invariant, simulation, ITF replay
through the production rs_* procedures, replay negative controls, and the
off-by-one controls on the model and on the replay runner. Standard library
only; no network, no account, no desktop.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "runtimesession"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "runtimesession-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
GUARD = 'authenticated and admitted and dispatches == 0 and readState == "Idle")'
faults = fault_controls.wanted("verify:graphql-runtime", [
    ("model dispatch guard", PKG / "runtimesession.qnt", GUARD),
    ("second dispatch", PKG / "replay/main.odin", "#config(RS_MUTANT,"),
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


# 1. Boundary: the exact gate of the design, plus a scan of the package's own imports.
run("deps", ["python", "-B", DEPS, "odin/runtimesession", "--require", "odin/flowapi",
             "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/operator", "--forbid", "odin/cmd",
             "--forbid", "vendor/miko", "--forbid", "vendor/hako", "--forbid", "vendor/neko", "--forbid", "vendor/raven",
             "--forbid", "vendor/odin-pdf", "--forbid", "vendor/odin-http-client"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        allowed = imp == "../flowapi" or (source.name.endswith("_test.odin") and imp in ("core:testing", "core:mem"))
        require(allowed, f"{source.name} imports {imp}")
# flowapi itself is unchanged in its dispatch: still a plain counter.
require("s.dispatches += 1" in (ROOT / "odin/flowapi/session.odin").read_text(), "flowapi session_dispatch changed")
# The replay drives the wrapper only; flowapi appears solely in the mutant control.
replay_main = (PKG / "replay/main.odin").read_text()
require("flowapi.session_" not in replay_main and "mutant_dispatch" in replay_main, "replay main bypasses the wrapper")

# 2. Lean.
run("lean", [".raven/raven", "lean", "prove", "odin/runtimesession/proofs/Runtime.lean"])

# 3. Native tests in both optimization modes, with bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    run(f"unit-{mode}", ["odin", "test", "odin/runtimesession", "-vet", f"-o:{mode}", ATTR,
                         "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                         f"-out:{RUN}/unit-{mode}"])

# 4. Model: typecheck, named runs, invariant and simulation.
spec = "odin/runtimesession/runtimesession.qnt"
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
built, _ = run("replay-build", ["odin", "build", "odin/runtimesession/replay", *check_modes.plain(), "-vet", "-vet-packages:main,runtimesession",
                                ATTR, f"-out:{exe}"])
NAMED = ["success", "unavailable", "denied", "second_dispatch", "disconnect", "timeout", "stop_busy", "stop_ready",
         "hard_exit", "failed_mount", "failed_prepare"]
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
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-RUNTIME-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")

    big = lambda n: {"#bigint": str(n)}
    reject(mutate("success_run.itf.json", "m-read.json", lambda s: s[-1].__setitem__("readState", "Granted")),
           "STATE_MISMATCH", "readState")
    reject(mutate("success_run.itf.json", "m-dispatches.json", lambda s: s[-1].__setitem__("dispatches", big(2))),
           "STATE_MISMATCH", "dispatches")
    reject(mutate("second_dispatch_run.itf.json", "m-accepted.json",
                  lambda s: s[7].__setitem__("accepted", not s[7]["accepted"])), "STATE_MISMATCH")
    reject(mutate("success_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-RUNTIME-MARKER")), "DECODE")
    reject(mutate("success_run.itf.json", "m-read-marker.json",
                  lambda s: s[2].__setitem__("readState", "SYNTHETIC-RUNTIME-MARKER")), "DECODE")
    run("replay-restored", [exe, traces / "success_run.itf.json"])

    # 6a. Off-by-one control on the replay: the mutated wrapper (dispatches < 2) must diverge.
    if faults:
        mutant_exe = RUN / "replay-mutant"
        mb, _ = run("replay-mutant-build", ["odin", "build", "odin/runtimesession/replay", *check_modes.plain(), "-vet", "-vet-packages:main,runtimesession",
                                            ATTR, "-define:RS_MUTANT=true", f"-out:{mutant_exe}"])
        if mb:
            ok, out = run("replay-mutant-diverges", [mutant_exe, traces / "second_dispatch_run.itf.json"], expect=(1,))
            require("STATE_MISMATCH" in out, "the off-by-one replay did not report a state mismatch")

# 6b. Off-by-one control on the model: dispatches < 2 must break `safe`.
if faults:
    text = (PKG / "runtimesession.qnt").read_text()
    # Only the dispatch action guard is mutated. Its tail also requires an Idle read,
    # which alone forbids a second dispatch, so the seeded guard drops both terms.
    if require(text.count(GUARD) == 1, "the dispatch action guard is not unique in the model"):
        mutant_dir = RUN / "mutant-model"
        mutant_dir.mkdir()
        mutant = text.replace(GUARD, "authenticated and admitted and dispatches < 2)")
        # Random walks seldom reach the seven-step prefix before a dispatch, so the
        # mutant copy (never the production model) starts after the first dispatch;
        # the search must then find the second one itself.
        seed_init = ("\n  action mutantInit: bool = init.then(prepare(true)).then(bind(true)).then(begin)"
                     ".then(identify(true)).then(check(true)).then(dispatch)\n}")
        head, sep, _ = mutant.rpartition("}")
        require(bool(sep), "the model module has no closing brace")
        (mutant_dir / "runtimesession.qnt").write_text(head + seed_init + "\n")
        ok, out = run("quint-mutant-violates", ["quint", "run", mutant_dir / "runtimesession.qnt", "--init=mutantInit",
                                                "--invariant=safe",
                                                "--max-samples=2000", "--max-steps=40", "--seed=12345", "--backend", "rust"],
                      expect=(1,))
        require("violated" in out.lower() or "invariant" in out.lower(), "the mutant model run did not report a violation")
        # A real safe-invariant counterexample reaches a second dispatch; syntax
        # errors or timeouts carry no such state.
        require(re.search(r"dispatches\W+2\b", out) is not None,
                "the mutant counterexample does not contain a second dispatch")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("runtimesession gate ok")
