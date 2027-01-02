#!/usr/bin/env python3
"""Gate for odin/managerpolicy, the pure decisions of local manager messages.

Run through `.raven/raven builds run -- python -B odin/managerpolicy/check.py`
so RAVEN_RUN_DIR names private scratch. Stages: package boundaries, external
consumer, Lean proof, checked and speed unit tests, Quint named runs, invariant
and simulation, ITF replay through the production procedures and targeted
mutants that must each report a state mismatch. Standard library only.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "managerpolicy"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

faults = fault_controls.wanted("verify:manager-control", fault_controls.defines(
    "MANAGER_MUTANT", (row[0] for row in (('owner', 'first_race'), ('content', 'duplicate'), ('link', 'broken_link'), ('terminal', 'terminal'), ('reissue', 'duplicate'), ('order', 'duplicate'), ('history', 'duplicate'), ('spend', 'failure_chain'))), "odin/managerpolicy/replay"))


if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "managerpolicy-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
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
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# Boundaries. The policy has no host, store, CLI or vendor dependency.
FORBID = ["odin/runhost", "odin/runstore", "odin/runstate", "odin/managerjournal", "odin/cmd", "vendor/hako",
          "vendor/raven", "vendor/odin-graphql", "vendor/miko"]
run("deps-policy", ["python", "-B", DEPS, "odin/managerpolicy", *[a for d in FORBID for a in ("--forbid", d)]])
run("deps-journal", ["python", "-B", DEPS, "odin/managerjournal", "--require", "odin/managerpolicy",
                     "--forbid", "odin/runhost", "--forbid", "odin/cmd", "--forbid", "odin/eventstore",
                     "--forbid", "vendor/odin-graphql"])
run("deps-host", ["python", "-B", DEPS, "odin/runhost", "--forbid", "odin/managerjournal",
                  "--forbid", "odin/managerpolicy", "--forbid", "vendor/odin-graphql"])
for source in sorted((ROOT / "odin" / "managerjournal").glob("*.odin")):
    text = source.read_text()
    require('system:sqlite' not in text and 'turso' not in text.lower(), f"{source.name} links another database")

consumer = RUN / "consumer"
consumer.mkdir()
rel = os.path.relpath(PKG, consumer)
(consumer / "main.odin").write_text(
    f'package main\nimport mp "{rel}"\n'
    'main :: proc() {\n\td := mp.decide({}, {})\n\tif d.fresh || mp.due(.Failed, 1, 1, false, false) { panic("policy") }\n}\n')
run("consumer", ["odin", "run", consumer, *check_modes.plain(), "-vet", f"-out:{RUN}/consumer-bin"])
private = RUN / "private-consumer"
private.mkdir()
(private / "main.odin").write_text(
    f'package main\nimport mp "{os.path.relpath(PKG, private)}"\nmain :: proc() {{\n\tw: mp.Writer\n\t_ = w\n}}\n')
ok, out = run("private-type-refused", ["odin", "check", private], expect=(1,))
require("Writer" in out, "the private writer refusal did not name the type")

run("lean", [".raven/raven", "lean", "prove", "odin/managerpolicy/proofs/Ledger.lean"])

for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/managerpolicy", "-vet", f"-o:{mode}", ATTR,
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require("Finished 7 tests" in out, f"unit-{mode} did not run exactly 7 tests")

spec = "odin/managerpolicy/model.qnt"
traces = RUN / "traces"
traces.mkdir()
NAMED = ["first_race", "second_race", "duplicate", "terminal", "failure_chain", "stale", "recovery",
         "stale_pending", "broken_link"]
run("quint-version", ["quint", "--version"])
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
build = ["odin", "build", "odin/managerpolicy/replay", *check_modes.plain(), "-vet", "-vet-packages:main,managerpolicy", ATTR]
built, _ = run("replay-build", [*build, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named trace is missing")
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    # An undecodable input is an error, never a pass and never echoed.
    data = json.loads((traces / "duplicate_run.itf.json").read_text())
    data["states"][1]["op"] = "SYNTHETIC-MANAGER-MARKER"
    bad = RUN / "bad-op.json"
    bad.write_text(json.dumps(data))
    ok, out = run("replay-rejects-unknown-op", [exe, bad], expect=(1,))
    require("DECODE" in out and "SYNTHETIC-MANAGER-MARKER" not in out, "unknown op was not a redacted decode error")

    if faults:
        for name, trace in (("owner", "first_race"), ("content", "duplicate"), ("link", "broken_link"),
                            ("terminal", "terminal"), ("reissue", "duplicate"), ("order", "duplicate"),
                            ("history", "duplicate"), ("spend", "failure_chain")):
            mutant = RUN / f"replay-mutant-{name}"
            mb, _ = run(f"replay-mutant-build-{name}", [*build, f"-define:MANAGER_MUTANT={name}", f"-out:{mutant}"])
            if mb:
                ok, out = run(f"replay-mutant-diverges-{name}", [mutant, traces / f"{trace}_run.itf.json"], expect=(1,))
                require("STATE_MISMATCH" in out, f"the {name} mutant did not report a state mismatch")
    run("replay-restored", [exe, *named])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("managerpolicy gate ok")
