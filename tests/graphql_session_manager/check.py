#!/usr/bin/env python3
"""Gate for the manager commands of `noko graphql` and `noko gql`.

Run through `.raven/raven builds run -- python -B tests/graphql_session_manager/check.py`.
Stages: package boundaries, Lean proof, checked and speed native tests, Quint
witnesses with invariant and simulation, ITF replay through the production
decision with a stale-fence mutant, then real debug, speed and driver
executables. Standard library only.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

faults = fault_controls.wanted("verify:graphql-session-manager-cli", fault_controls.defines(
        "GRAPHMANAGERCLI_MUTANT", ("stale_fence",), "odin/graphmanagercli/replay"))

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "graphql-session-manager-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
VET = "-vet-packages:main,graphmanagercli,managergraphql,managerpolicy,managerjournal"
FAILURES = []
COUNTER = [0]


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)


def run(label, cmd, expect=(0,), timeout=1800, env=None):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout, env=env)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    text = out.decode("utf-8", "replace")
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        print(text[-4000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, text


def deps(label, package, require_dirs, forbid_dirs):
    args = [a for d in require_dirs for a in ("--require", d)] + [a for d in forbid_dirs for a in ("--forbid", d)]
    run(label, ["python", "-B", DEPS, package, *args])


HOST_ONLY = ["odin/managerjournal", "odin/runhost", "odin/runstore", "odin/cmd", "vendor/hako", "vendor/miko",
             "vendor/odin-graphql/graphql/transport"]
deps("deps-policy", "odin/graphmanagercli", ["odin/managergraphql"], HOST_ONLY)
deps("deps-replay", "odin/graphmanagercli/replay", ["odin/graphmanagercli", "vendor/raven/quint-odin"], HOST_ONLY)
deps("deps-command", "odin/cmd/noko", ["odin/graphmanagercli", "odin/managergraphql", "odin/taskreconcile/local"], [])

proof = "odin/graphmanagercli/proofs/GraphManagerCli.lean"
require(not re.search(r"\b(sorry|admit|native_decide)\b\s*$", (ROOT / proof).read_text(), re.M),
        "the proof uses an unsound construct")
ok, text = run("lean", [".raven/raven", "lean", "prove", proof])

TESTS = {
    "odin/graphmanagercli": None,
    "odin/cmd/noko": ["main.graphql_manager_guard_admits_one_confirmed_owner_call",
                      "main.graphql_manager_words_leave_document_grammar_unchanged"],
}
COUNTS = {"odin/graphmanagercli": 6, "odin/cmd/noko": 2}
BINARIES = {}
for mode in check_modes.select(("none", "speed")):
    for package, names in TESTS.items():
        name = Path(package).name
        selected = [f"-define:ODIN_TEST_NAMES={','.join(names)}"] if names else []
        ok, out = run(f"unit-{name}-{mode}", [
            "odin", "test", package, "-vet", VET, f"-o:{mode}", ATTR, "-define:ODIN_TEST_THREADS=1",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", *selected, f"-out:{RUN}/unit-{name}-{mode}"])
        require(re.search(rf"Finished {COUNTS[package]} tests\b", out) is not None,
                f"unit-{name}-{mode} did not run exactly {COUNTS[package]} tests")
    for kind, extra in (("noko", []), ("driver", ["-define:MANAGER_DRIVER=true"])):
        (RUN / f"{kind}-{mode}").mkdir()
        out_path = RUN / f"{kind}-{mode}" / "noko"
        run(f"build-{kind}-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", VET, f"-o:{mode}", *extra,
                                     f"-out:{out_path}"])
        BINARIES[(kind, mode)] = out_path

spec = "odin/graphmanagercli/graphmanagercli.qnt"
traces = RUN / "traces"
traces.mkdir()
NAMED = ["sessionSuccess", "sendSuccess", "replaySuccess", "retrySuccess", "deliveryRetrySuccess",
         "conflictingSources", "mismatchedCall", "absentBinding", "wrongExecution", "staleFence", "repeatedDispatch"]
run("quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=2000", "--max-steps=12",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("quint-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "12", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

exe = RUN / "replay"
build = ["odin", "build", "odin/graphmanagercli/replay", *check_modes.plain(), "-vet", "-vet-packages:main,graphmanagercli", ATTR]
built, _ = run("replay-build", [*build, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named trace is missing")
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])
    if faults:
        mutant = RUN / "replay-mutant"
        mutant_built, _ = run("mutant-build", [*build, "-define:GRAPHMANAGERCLI_MUTANT=stale_fence", f"-out:{mutant}"])
        if mutant_built:
            _, out = run("mutant-diverges", [mutant, traces / "staleFence_run.itf.json"], expect=(1,))
            require("STATE_MISMATCH" in out and "field outcome" in out, "the stale-fence mutant did not diverge")

seed = RUN / "research-seed"
seed_built, _ = run("research-seed", ["odin", "build", "tests/research/seed", *check_modes.plain(), "-vet",
                                     f"-out:{seed}"])
if seed_built and all(path.is_file() for path in BINARIES.values()):
    run("acceptance", ["python", "-B", "tests/graphql_session_manager/e2e.py", BINARIES[("noko", "none")],
                       check_modes.path(BINARIES, ("noko", "speed")), BINARIES[("driver", "none")],
                       check_modes.path(BINARIES, ("driver", "speed"))],
        env=dict(os.environ, NOKO_MANAGER_RESEARCH_SEED=str(seed)))
else:
    require(False, "an executable is missing")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("graphql session manager gate ok")
