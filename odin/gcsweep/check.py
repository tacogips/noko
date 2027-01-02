#!/usr/bin/env python3
"""Gate for `noko gc`.

Run through `.raven/raven builds run -- python -B odin/gcsweep/check.py` so
RAVEN_RUN_DIR names private scratch. Every stage is a foreground command. Its
exit status and complete log path are printed.
"""
import json
import os
from pathlib import Path
import re
import shutil
import sys

from sweep_tests import Rejected, discover, verdict

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import noko_children  # noqa: E402

os.chdir(ROOT)
RUN = run_dir(ROOT) / "gcsweep-check"
RUN.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SPEC = "odin/gcsweep/model.qnt"
PROOF = "odin/gcsweep/proofs/GcSweep.lean"
NAMED = ["boundary", "stale", "busy", "pinned", "grace", "preview", "retry", "unverified", "cap",
         "limit", "survey"]
SEED = "12345"
faults = fault_controls.wanted("verify:gc-sweep", [
    ("identity", "odin/gcsweep/decide.odin", "#config(GCSWEEP_MUTANT_IDENTITY,"),
])
COUNTER = [0]
PURE_DEFINES = ()
READER_DEFINES = ("-define:GCSWEEP_FAULTS=true",)
RESERVED_DEFINES = ()

try:
    names_pure = discover(ROOT, "pure", PURE_DEFINES)
    names_reader = discover(ROOT, "reader", READER_DEFINES)
    names_reserved = discover(ROOT, "reserved", RESERVED_DEFINES)
except Rejected as error:
    sys.exit(f"sweep test inventories: {error}")


def run(label, cmd, expect=0, cwd=ROOT, contains=(), limit=noko_children.CHILD_LIMIT, env=None):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    status, out, problem = noko_children.supervise(cmd, log, cwd=cwd, env=env, limit=limit)
    ok = not problem and status == expect and all(needle in out for needle in contains)
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {status} log: {log}", flush=True)
    if not ok:
        print(out[-6000:])
        sys.exit(f"{label} failed, complete log {log}")
    return out


def suite(label, cmd, names, *, cwd=ROOT):
    out = run(label, cmd, cwd=cwd)
    try:
        verdict(0, out, names)
    except Rejected as error:
        sys.exit(f"{label}: {error}. Complete log: {RUN / f'{COUNTER[0]:02d}-{label}.log'}")


# The controls of the supervision, once per gate: one of them starts a child in
# its own session, which only an unsupervised owner can always stop.
CONTROLS_RUN = RUN / "supervision"
CONTROLS_RUN.mkdir()
noko_children.check(CONTROLS_RUN)


# Boundaries. The pure package never reaches storage, the command or a provider.
forbid = ["odin/cmd", "odin/runhost", "odin/runstore", "odin/memory", "odin/doctorstorage", "odin/adapter",
          "vendor"]
flags = [part for name in forbid for part in ("--forbid", name)]
run("deps-pure", ["python", "-B", DEPS, "odin/gcsweep", "--forbid", "odin/gcsweep/local", *flags])
run("deps-reader", ["python", "-B", DEPS, "odin/gcsweep/local", "--require", "odin/gcsweep", *flags])
run("deps-consumer", ["python", "-B", DEPS, "tests/gcsweep/consumer", "--require", "odin/gcsweep",
                      "--require", "odin/gcsweep/local", *flags])
run("deps-replay", ["python", "-B", DEPS, "odin/gcsweep/replay", "--require", "odin/gcsweep",
                    "--forbid", "odin/gcsweep/local", "--forbid", "odin/cmd", "--forbid", "vendor/miko"])
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/gcsweep/local"])
for source in sorted((ROOT / "odin/gcsweep").glob("*.odin")):
    for name in re.findall(r'^import\s+(?:\w+\s+)?"([^"]+)"', source.read_text(), re.M):
        allowed = {"core:slice", "core:mem", "core:encoding/json", "core:strings"}
        if source.name.endswith("_test.odin"):
            allowed.add("core:testing")
        if name not in allowed:
            sys.exit(f"{source.name} imports {name}")
for source in sorted((ROOT / "odin/gcsweep/local").glob("*.odin")):
    text = source.read_text()
    writes = r"posix\.(write|mkdir|mkdtemp|unlink|rmdir|rename|chmod|symlink|fork|exec|posix_spawn)"
    if not source.name.endswith("_test.odin") and re.search(writes + r"|\.CREAT|\.WRONLY|\.RDWR|sqlite|core:os", text):
        sys.exit(f"{source.name} is not read-only")

if re.search(r"\b(sorry|axiom|admit)\b", (ROOT / PROOF).read_text()):
    sys.exit("the proof uses sorry, axiom or admit")
run("lean", [".raven/raven", "lean", "prove", PROOF])

# Native tests, checked memory and exact counts. Each run has a fresh directory.
test_flags = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
              "-define:ODIN_TEST_LOG_STATE_CHANGES=true"]
for mode in check_modes.select(("none", "speed")):
    common = ["-vet", f"-o:{mode}", *test_flags]
    suite(f"unit-pure-{mode}", ["odin", "test", ROOT / "odin/gcsweep", *common,
                              *PURE_DEFINES, f"-out:{RUN}/pure-{mode}"], names_pure)
    fixture = RUN / f"fixture-{mode}"
    (fixture / ".raven").mkdir(parents=True, mode=0o700)
    suite(f"unit-reader-{mode}", ["odin", "test", ROOT / "odin/gcsweep/local", *common,
                                *READER_DEFINES, f"-out:{RUN}/reader-{mode}"], names_reader, cwd=fixture)
    run(f"consumer-build-{mode}", ["odin", "build", "tests/gcsweep/consumer", "-vet", "-vet-packages:main",
                                   f"-o:{mode}", f"-out:{RUN}/consumer-{mode}"])
    run(f"consumer-run-{mode}", [RUN / f"consumer-{mode}"], contains=["gcsweep consumer ok"])

# Service discovery keeps `gc` reserved, so no plugin can shadow the command.
# Keep compiler and linker diagnostics in a separate build log.
reserved = ",".join(names_reserved)
run("unit-reserved-word-build", ["odin", "build", ROOT / "odin/cmd/noko", "-build-mode:test",
                                *check_modes.plain(), "-vet", "-vet-packages:main", *test_flags,
                                *RESERVED_DEFINES, f"-define:ODIN_TEST_NAMES={reserved}", f"-out:{RUN}/reserved"])
suite("unit-reserved-word", [RUN / "reserved"], names_reserved)

# Model, witnesses, production replay and the identity mutant.
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-witnesses", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                        "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=30",
                        f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if not all(p.is_file() for p in named) or len(list(traces.glob("*_run.itf.json"))) != len(NAMED):
    sys.exit("the witness set is not exact")


def build(label, *defines):
    exe = RUN / label
    run(f"build-{label}", ["odin", "build", "odin/gcsweep/replay", "-vet", "-vet-packages:main,gcsweep",
                           *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe


replay = build("replay")
run("replay-named", [replay, *named])
regressions = sorted((ROOT / "tests/gcsweep").glob("*.itf.json"))
if regressions:
    run("replay-regressions", [replay, *regressions])
corrupt = json.loads((traces / "stale_run.itf.json").read_text())
corrupt["states"][-1]["s"]["verdict"] = "committed"
(RUN / "wrong-verdict.itf.json").write_text(json.dumps(corrupt))
run("replay-negative", [replay, RUN / "wrong-verdict.itf.json"], expect=1,
    contains=["STATE_MISMATCH", "verdict"])
if faults:
    mutant = build("mutant-identity", "-define:GCSWEEP_MUTANT_IDENTITY=true")
    run("mutant-identity-diverges", [mutant, traces / "stale_run.itf.json"], expect=1,
        contains=["STATE_MISMATCH", "verdict"])
    kept = RUN / f"mutant-identity-seed-{SEED}.itf.json"
    shutil.copyfile(traces / "stale_run.itf.json", kept)
    print(f"mutant trace retained: {kept}", flush=True)
    run("replay-restored", [replay, *named])

# Real executables, checked and optimized.
binaries = []
for mode, extra in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
    binary = RUN / f"noko-{mode}"
    run(f"cli-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,gcsweep,gcsweep_local", *extra, f"-out:{binary}"])
    binaries.append(binary)
run("cli", ["python", "-B", "tests/gcsweep/check.py", RUN / "cli", *binaries],
    limit=noko_children.CLI_PARENT_LIMIT,
    env={**os.environ, noko_children.BUDGET_VARIABLE: str(noko_children.CLI_BUDGET)})
print(f"\ngcsweep gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
