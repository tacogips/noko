#!/usr/bin/env python3
"""Gate for `noko doctor storage`.

Run through `.raven/raven builds run -- python -B odin/doctorstorage/check.py`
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

os.chdir(ROOT)
RUN = run_dir(ROOT) / "doctorstorage-check"
RUN.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SPEC = "odin/doctorstorage/model.qnt"
NAMED = ["wrong_scope", "link", "missing_stat", "interrupted", "depth_boundary", "exhaustion", "tie",
         "duplicate", "overflow", "refusal", "completion", "zero_top"]
MUTANTS = {"ties": "tie", "charge": "depth_boundary", "drop": "completion", "wrap": "overflow",
           "visible": "completion"}

faults = fault_controls.wanted("verify:doctor-storage", fault_controls.defines(
    "DS_MUTANT", MUTANTS, "odin/doctorstorage/replay"))

COUNTER = [0]


def run(label, cmd, expect=0, cwd=ROOT, contains=()):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    p = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       stdin=subprocess.DEVNULL, timeout=1800)
    out = p.stdout.decode("utf-8", "replace")
    log.write_text("$ " + " ".join(cmd) + "\n" + out + f"\n[exit {p.returncode}]\n")
    ok = p.returncode == expect and all(needle in out for needle in contains)
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {p.returncode} log: {log}", flush=True)
    if not ok:
        print(out[-6000:])
        sys.exit(f"{label} failed, complete log {log}")
    return out


# Boundaries. The pure package imports only the sort and test libraries.
forbid = ["odin/cmd", "odin/localconfig", "odin/runhost", "odin/runstore", "odin/operator", "odin/flowapi",
          "odin/adapter", "vendor"]
flags = [part for name in forbid for part in ("--forbid", name)]
run("deps-pure", ["python", "-B", DEPS, "odin/doctorstorage", "--forbid", "odin/doctorstorage/local", *flags])
run("deps-reader", ["python", "-B", DEPS, "odin/doctorstorage/local", "--require", "odin/doctorstorage", *flags])
run("deps-consumer", ["python", "-B", DEPS, "tests/doctorstorage/consumer", "--require", "odin/doctorstorage",
                      "--require", "odin/doctorstorage/local", *flags])
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/doctorstorage/local"])
for source in sorted((ROOT / "odin/doctorstorage").glob("*.odin")):
    for name in re.findall(r'^import\s+(?:\w+\s+)?"([^"]+)"', source.read_text(), re.M):
        allowed = {"core:slice"} | ({"core:testing"} if source.name.endswith("_test.odin") else set())
        if name not in allowed:
            sys.exit(f"{source.name} imports {name}")
for source in sorted((ROOT / "odin/doctorstorage/local").glob("*.odin")):
    text = source.read_text()
    if not source.name.endswith("_test.odin") and re.search(r"posix\.(write|mkdir|unlink|rename|fork|exec|posix_spawn)|\.CREAT|sqlite|core:os", text):
        sys.exit(f"{source.name} is not read-only")

proof = (ROOT / "odin/doctorstorage/proofs/DoctorStorage.lean").read_text()
if re.search(r"\b(sorry|axiom|admit)\b", proof):
    sys.exit("the proof uses sorry, axiom or admit")
run("lean", [".raven/raven", "lean", "prove", "odin/doctorstorage/proofs/DoctorStorage.lean"])

# Native tests, checked memory and exact counts. Each mode has a fresh fixture.
for mode in check_modes.select(("none", "speed")):
    common = ["-vet", f"-o:{mode}", "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
    out = run(f"unit-pure-{mode}", ["odin", "test", ROOT / "odin/doctorstorage", *common,
                                    f"-out:{RUN}/pure-{mode}"])
    if not re.search(r"Finished 7 tests", out):
        sys.exit("the pure suite did not run exactly 7 tests")
    fixture = RUN / f"fixture-{mode}"
    (fixture / ".raven").mkdir(parents=True, mode=0o700)
    out = run(f"unit-reader-{mode}", ["odin", "test", ROOT / "odin/doctorstorage/local", *common,
                                      "-define:DOCTORSTORAGE_FAULTS=true", f"-out:{RUN}/reader-{mode}"],
              cwd=fixture)
    if not re.search(r"Finished 6 tests", out):
        sys.exit("the reader suite did not run exactly 6 tests")
    run(f"consumer-build-{mode}", ["odin", "build", "tests/doctorstorage/consumer", "-vet", "-vet-packages:main",
                                   f"-o:{mode}", f"-out:{RUN}/consumer-{mode}"])
    run(f"consumer-run-{mode}", [RUN / f"consumer-{mode}"], contains=["doctorstorage consumer ok"])
run("private-probe", ["odin", "check", "tests/doctorstorage/private_probe"], expect=1, contains=["observe_into"])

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
    run(f"build-{label}", ["odin", "build", "odin/doctorstorage/replay", "-vet",
                           "-vet-packages:main,doctorstorage", *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe


replay = build("replay")
run("replay-named", [replay, *named])
regressions = sorted((ROOT / "tests/doctorstorage").glob("*.itf.json"))
if regressions:
    run("replay-regressions", [replay, *regressions])
corrupt = json.loads((traces / "completion_run.itf.json").read_text())
corrupt["states"][-1]["s"]["total"] = {"#bigint": "20"}
(RUN / "wrong-total.itf.json").write_text(json.dumps(corrupt))
run("replay-negative", [replay, RUN / "wrong-total.itf.json"], expect=1, contains=["STATE_MISMATCH", "total"])
if faults:
    for mutant, witness in MUTANTS.items():
        exe = build(f"mutant-{mutant}", f"-define:DS_MUTANT={mutant}")
        run(f"mutant-{mutant}-diverges", [exe, traces / f"{witness}_run.itf.json"], expect=1,
            contains=["STATE_MISMATCH"])
run("replay-restored", [replay, *named])

# Real executables: checked and optimized.
binaries = []
for mode, extra in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
    binary = RUN / f"noko-{mode}"
    run(f"cli-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,doctorstorage,doctorstorage_local", *extra, f"-out:{binary}"])
    binaries.append(binary)
run("cli", ["python", "-B", "tests/doctorstorage/check.py", RUN / "cli", *binaries])
print(f"\ndoctorstorage gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
