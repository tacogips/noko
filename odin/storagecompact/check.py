#!/usr/bin/env python3
"""Gate for `noko storage compact`.

Run through `.raven/raven builds run -- python -B odin/storagecompact/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command.
Its exit status and complete log path are printed.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.insert(0, str(ROOT / "tests"))
from private_scratch import private_scratch  # noqa: E402
from storage_compact.check import Fixture, make_store, snapshot  # noqa: E402

os.chdir(ROOT)
RUN = run_dir(ROOT) / "storagecompact-check"
RUN.mkdir()
FIXTURES = private_scratch(RUN)
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SPEC = "odin/storagecompact/model.qnt"
NAMED = ["overlap", "zero_free", "bad_counts", "overflow", "plan_live", "busy_default", "live_success",
         "live_busy", "swap", "partial"]
MUTANTS = {"apply": "plan_live", "lock": "busy_default", "drift": "swap", "overlap": "overlap"}

faults = fault_controls.wanted("verify:storage-compact", fault_controls.defines(
    "SC_MUTANT", MUTANTS, "odin/storagecompact/replay"))

PURE_IMPORTS = {"core:slice", "core:strings"}
NATIVE_TESTS = 5
COUNTER = [0]


def run(label, cmd, expect=0, cwd=ROOT, contains=(), env=None, timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    p = subprocess.run(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       stdin=subprocess.DEVNULL, timeout=timeout)
    out = p.stdout.decode("utf-8", "replace")
    log.write_text("$ " + " ".join(cmd) + "\n" + out + f"\n[exit {p.returncode}]\n")
    ok = p.returncode == expect and all(needle in out for needle in contains)
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {p.returncode} log: {log}", flush=True)
    if not ok:
        print(out[-6000:])
        sys.exit(f"{label} failed, complete log {log}")
    return out


# Boundaries. The pure package has no I/O, database or host import.
forbid = ["odin/cmd", "odin/storage", "odin/runhost", "odin/runstore", "odin/adapter", "vendor"]
flags = [part for name in forbid for part in ("--forbid", name)]
run("deps-pure", ["python", "-B", DEPS, "odin/storagecompact", "--require", "odin/doctorstorage",
                  "--forbid", "odin/storagecompact/local", *flags])
run("deps-adapter", ["python", "-B", DEPS, "odin/storagecompact/local", "--require", "odin/storagecompact", *flags])
run("deps-consumer", ["python", "-B", DEPS, "tests/storage_compact/native", "--require",
                      "odin/storagecompact/local", "--forbid", "odin/cmd"])
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/storagecompact/local"])
for source in sorted((ROOT / "odin/storagecompact").glob("*.odin")):
    for name in re.findall(r'^import\s+(?:\w+\s+)?"([^"]+)"', source.read_text(), re.M):
        if name not in PURE_IMPORTS | {"../doctorstorage"}:
            sys.exit(f"{source.name} imports {name}")
proof = (ROOT / "odin/storagecompact/proofs/StorageCompact.lean").read_text()
if re.search(r"\b(sorry|axiom|admit)\b", proof):
    sys.exit("the proof uses sorry, axiom or admit")
run("lean", [".raven/raven", "lean", "prove", "odin/storagecompact/proofs/StorageCompact.lean"])

# Native tests, checked memory and exact counts. Each mode has a fresh fixture.
for mode in check_modes.select(("none", "speed")):
    fixture = FIXTURES / f"fixture-{mode}"
    fixture.mkdir(mode=0o700)
    (fixture / ".raven").mkdir(mode=0o700)
    out = run(f"unit-{mode}", ["odin", "test", ROOT / "tests/storage_compact/native", "-vet", f"-o:{mode}",
                               "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                               f"-out:{RUN}/native-{mode}"], cwd=fixture)
    if not re.search(rf"Finished {NATIVE_TESTS} tests", out):
        sys.exit(f"the native suite did not run exactly {NATIVE_TESTS} tests")
run("private-probe", ["odin", "check", "tests/storage_compact/private_probe"], expect=1, contains=["vacuum"])

# Model, witnesses, production replay and mutants.
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-witnesses", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", "--seed=12345",
                        "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=30",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if not all(p.is_file() for p in named) or len(list(traces.glob("*_run.itf.json"))) != len(NAMED):
    sys.exit("the witness set is not exact")


def build(label, *defines):
    exe = RUN / label
    run(f"build-{label}", ["odin", "build", "odin/storagecompact/replay", "-vet",
                           "-vet-packages:main,storagecompact", *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe


replay = build("replay")
run("replay-named", [replay, *named])
regressions = sorted((ROOT / "tests/storage_compact").glob("*.itf.json"))
if regressions:
    run("replay-regressions", [replay, *regressions])
corrupt = json.loads((traces / "live_success_run.itf.json").read_text())
corrupt["states"][-1]["s"]["completed"] = {"#bigint": "7"}
(RUN / "wrong-completed.itf.json").write_text(json.dumps(corrupt))
run("replay-negative", [replay, RUN / "wrong-completed.itf.json"], expect=1,
    contains=["STATE_MISMATCH", "completed"])
if faults:
    for mutant, witness in MUTANTS.items():
        exe = build(f"mutant-{mutant}", f"-define:SC_MUTANT={mutant}")
        run(f"mutant-{mutant}-diverges", [exe, traces / f"{witness}_run.itf.json"], expect=1,
            contains=["STATE_MISMATCH"])
run("replay-restored", [replay, *named])

# Real executables: checked, optimized and the test-only drift build.
binaries = {}
for label, extra in check_modes.select((("checked", ["-debug"]), ("speed", ["-o:speed"]),
                     ("pause", ["-debug", "-define:STORAGECOMPACT_PAUSE=true"]))):
    binary = RUN / f"noko-{label}"
    run(f"cli-build-{label}", ["odin", "build", "odin/cmd/noko", "-vet",
                               "-vet-packages:main,storagecli,storagecompact,storagecompact_local", *extra,
                               f"-out:{binary}"])
    binaries[label] = binary
run("linkage", ["nm", RUN / f"noko-{check_modes.last('checked')}"], contains=["sqlite3_db_readonly", "sqlite3_file_control"])
run("cli", ["python", "-B", "tests/storage_compact/check.py", FIXTURES / "cli", binaries["checked"],
            check_modes.path(binaries, "speed"), binaries["pause"]])

ancestor = FIXTURES / "unsafe-ancestor"
ancestor.mkdir(mode=0o700)
control = Fixture(ancestor / "control", binaries["checked"])
database = control.app / "memory" / "existing.sqlite"
make_store(database)
before = snapshot(ancestor)
ancestor.chmod(0o770)
try:
    run("cli-unsafe-ancestor", control.command("--apply"), expect=1, cwd=control.home,
        contains=["noko: error: storage compact: ", "unsafe"], env=control.env(), timeout=60)
finally:
    ancestor.chmod(0o700)
if snapshot(ancestor) != before:
    sys.exit("compaction changed the fixture below an unsafe ancestor")
print(f"\nstoragecompact gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
