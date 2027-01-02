#!/usr/bin/env python3
"""Gate for the historical manager GraphQL schema.

Run through `.raven/raven builds run -- python -B tests/graphql_manager/check.py`.
Stages: package boundaries, composed consumer, Lean proof, checked and speed
native tests, Quint witnesses with invariant and simulation, ITF replay through
the production procedures with mutants that must each report a state mismatch,
then real debug, speed and driver executables. Standard library only.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import noko_artifact  # noqa: E402
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

faults = fault_controls.wanted("verify:graphql-manager", fault_controls.defines(
    "MANAGER_LEGACY_MUTANT", (row[0] for row in (('spend', 'failure'), ('pending', 'recovery'), ('adopt', 'identity'))), "odin/managerpolicy/legacy_replay"))


if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "graphql-manager-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
VET = "-vet-packages:main,managerpolicy,managerjournal,managergraphql"
FAILURES = []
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
    text = out.decode("utf-8", "replace")
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        print(text[-4000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, text


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)


def deps(label, package, require_dirs, forbid_dirs):
    args = [a for d in require_dirs for a in ("--require", d)] + [a for d in forbid_dirs for a in ("--forbid", d)]
    run(label, ["python", "-B", DEPS, package, *args])


deps("deps-adapter", "odin/managergraphql", ["odin/managerpolicy", "vendor/odin-graphql/graphql"],
     ["odin/managerjournal", "odin/runhost", "odin/runstore", "odin/cmd", "vendor/hako", "vendor/miko",
      "vendor/odin-graphql/graphql/transport"])
deps("deps-replay", "odin/managerpolicy/legacy_replay", ["odin/managerpolicy", "vendor/raven/quint-odin"],
     ["odin/managerjournal", "odin/runhost", "odin/cmd", "odin/managergraphql"])
deps("deps-command", "odin/cmd/noko", ["odin/managergraphql", "odin/managerjournal", "odin/managerpolicy"], [])

run("lean", [".raven/raven", "lean", "prove", "odin/managerpolicy/proofs/Legacy.lean"])

TESTS = {
    "odin/managerpolicy": ["managerpolicy.test_wire_presence_is_recorded_and_recovered",
                           "managerpolicy.test_claim_resolution_and_wire_outcome"],
    "odin/managerjournal": ["managerjournal.test_pending_work_is_not_delivered_after_the_head_advances"],
    "odin/cmd/noko": ["main.manager_legacy_send_projects_the_historical_payload",
                      "main.manager_legacy_requeues_report_queued",
                      "main.manager_legacy_refuses_unsupported_json_without_an_owner_call",
                      "main.manager_legacy_launch_forms_are_exact",
                      "main.manager_legacy_typed_projection_refuses_a_null_body"],
}
BINARIES = {}
for mode in check_modes.select(("none", "speed")):
    for package, names in TESTS.items():
        name = Path(package).name
        ok, out = run(f"unit-{name}-{mode}", [
            "odin", "test", package, "-vet", VET, f"-o:{mode}", ATTR, "-define:ODIN_TEST_THREADS=1",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={','.join(names)}",
            f"-out:{RUN}/unit-{name}-{mode}"])
        # The runner writes the singular for one test.
        require(re.search(rf"Finished {len(names)} tests? in ", out),
                f"unit-{name}-{mode} did not run exactly {len(names)} tests")
    run(f"consumer-{mode}", ["odin", "run", "tests/graphql_manager/consumer", "-vet", VET, f"-o:{mode}",
                             f"-out:{RUN}/consumer-{mode}"])
    for kind, extra in (("noko", []), ("driver", ["-define:MANAGER_DRIVER=true"])):
        (RUN / f"{kind}-{mode}").mkdir()
        out_path = RUN / f"{kind}-{mode}" / "noko"
        run(f"build-{kind}-{mode}", noko_artifact.command(["odin", "build", "odin/cmd/noko", "-vet", VET, f"-o:{mode}",
                                                           *extra, f"-out:{out_path}"]))
        BINARIES[(kind, mode)] = out_path

spec = "odin/managerpolicy/legacy.qnt"
traces = RUN / "traces"
traces.mkdir()
NAMED = ["first_race", "second_race", "identity", "duplicate", "stale", "failure", "recovery", "stale_pending", "terminal"]
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=2000", "--max-steps=30",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "30", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

exe = RUN / "replay"
build = ["odin", "build", "odin/managerpolicy/legacy_replay", *check_modes.plain(), "-vet", "-vet-packages:main,managerpolicy", ATTR]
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
        for name, trace in (("spend", "failure"), ("pending", "recovery"), ("adopt", "identity")):
            mutant = RUN / f"replay-mutant-{name}"
            mb, _ = run(f"replay-mutant-build-{name}", [*build, f"-define:MANAGER_LEGACY_MUTANT={name}", f"-out:{mutant}"])
            if mb:
                ok, out = run(f"replay-mutant-diverges-{name}", [mutant, traces / f"{trace}_run.itf.json"], expect=(1,))
                require("STATE_MISMATCH" in out, f"the {name} mutant did not report a state mismatch")

if all(path.is_file() for path in BINARIES.values()):
    run("acceptance", ["python", "-B", "tests/graphql_manager/e2e.py", BINARIES[("noko", "none")],
                       check_modes.path(BINARIES, ("noko", "speed")), BINARIES[("driver", "none")],
                       check_modes.path(BINARIES, ("driver", "speed"))])
else:
    require(False, "an executable is missing")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("graphql manager gate ok")
