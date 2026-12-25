#!/usr/bin/env python3
"""Gate for the deletion of `noko gc`.

Run through `.raven/raven builds run -- python -B odin/gcsweep/remove/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command.
Its exit status and complete log path are printed. All stores are synthetic.
"""
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
import check_modes  # noqa: E402

os.chdir(ROOT)
RUN = run_dir(ROOT) / "gcdelete-check"
RUN.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/gcsweep/remove"
SPEC = f"{PACKAGE}/model.qnt"
PROOF = f"{PACKAGE}/proofs/GcDelete.lean"
NAMED = ["report", "delete", "late_claim", "busy", "crash_before_commit", "crash_after_commit",
         "resume", "resurrect"]
CONTROLS = [("RECHECK", "liveKept"), ("FENCE", "retiredStays")]
PURE_TESTS, NATIVE_TESTS = 13, 12
# The tables a statement of this package may change.
TABLES = {
    "workflow_nested_invocation_refs", "workflow_nested_invocations", "workflow_runtime_executions",
    "work_cancellations", "work_attempts", "workflow_runtime_snapshots", "workflow_session_claims",
    "workflow_claim_protocol", "workflow_attempt_proofs", "workflow_execution_routes",
    "workflow_execution_admissions", "workflow_execution_owners", "workflow_review_receipts",
    "workflow_review_stages", "workflow_message_payload_index", "workflow_messages",
    "workflow_runtime_payloads", "workflow_runtime_payload_refs", "session_retention_tombstones",
    "session_message_retention_tombstones",
}
SEED = "12345"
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


# 1. Boundaries. Only this package deletes, and nothing below it may reach it.
forbidden = [part for name in ("odin/cmd", "odin/runhost", "odin/memory", "odin/adapter", "vendor/miko")
             for part in ("--forbid", name)]
run("deps-remove", ["python", "-B", DEPS, PACKAGE, "--require", "odin/gcsweep",
                    "--require", "odin/gcsweep/local", *forbidden])
run("deps-pure", ["python", "-B", DEPS, "odin/gcsweep", "--forbid", PACKAGE])
run("deps-reader", ["python", "-B", DEPS, "odin/gcsweep/local", "--forbid", PACKAGE])
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", PACKAGE])

# 2. The statements that change rows name a closed set of tables.
STATEMENT = re.compile(r"\b(?:DELETE FROM|INSERT INTO|UPDATE)\s+([A-Za-z_]+)")
found = 0
for source in sorted((ROOT / PACKAGE).glob("*.odin")):
    if source.name.endswith("_test.odin"):
        continue
    for number, line in enumerate(source.read_text().splitlines(), 1):
        if line.lstrip().startswith("//") or "CREATE TRIGGER" in line:
            continue
        for table in STATEMENT.findall(line):
            found += 1
            if table not in TABLES:
                sys.exit(f"{source.name}:{number} changes {table}")
if found < len(TABLES):
    sys.exit(f"the statement rule saw only {found} statements")

# 3. The proof. `admit` also names the function under proof, so only its use as a
# tactic is refused.
code = re.sub(r"/-.*?-/|--[^\n]*", "", (ROOT / PROOF).read_text(), flags=re.S)
if re.search(r"\bsorry\b|^\s*axiom\b|(?:^\s*|\bby\s+|;\s*)admit\s*$", code, re.M):
    sys.exit("the proof uses sorry, axiom or admit")
run("lean", [".raven/raven", "lean", "prove", PROOF])

# 4. Model, exact witnesses, invariant and both negative controls.
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-witnesses", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                        "--out-itf", f"{traces}/{{test}}.itf.json"])
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if not all(p.is_file() for p in named) or len(list(traces.glob("*_run.itf.json"))) != len(NAMED):
    sys.exit("the witness set is not exact")
simulate = ["--max-samples=5000", "--max-steps=20", f"--seed={SEED}", "--backend", "rust", "--verbosity=1"]
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", *simulate])
text = (ROOT / SPEC).read_text()
for switch, invariant in CONTROLS:
    line = f"pure val {switch} = true"
    if text.count(line) != 1:
        sys.exit(f"the model has no single switch {switch}")
    control = RUN / f"control-{switch.lower()}"
    control.mkdir()
    (control / "model.qnt").write_text(text.replace(line, f"pure val {switch} = false"))
    run(f"quint-control-{switch.lower()}", ["quint", "run", control / "model.qnt", f"--invariant={invariant}",
                                           *simulate], expect=1, contains=["violation"])


# 5 and 6. Native tests with fault hooks, then the mutants. A mutant must build,
# run exactly the named test and fail in it.
def fixture(label):
    path = RUN / f"fixture-{label}"
    (path / ".raven").mkdir(parents=True, mode=0o700)
    return path


def suite(label, package, mode, count, expect=0, defines=(), names=()):
    select = [f"-define:ODIN_TEST_NAMES={','.join(names)}"] if names else []
    out = run(label, ["odin", "test", ROOT / package, "-vet", f"-o:{mode}",
                      "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                      *defines, *select, f"-out:{RUN}/{label}"], expect=expect, cwd=fixture(label),
              contains=names)
    if not re.search(rf"Finished {count} tests?\b", out):
        sys.exit(f"{label} did not run exactly {count} tests")


FAULTS = ["-define:GCDELETE_FAULTS=true"]
for mode in check_modes.select(("none", "speed")):
    suite(f"unit-pure-{mode}", "odin/gcsweep", mode, PURE_TESTS)
    suite(f"unit-native-{mode}", PACKAGE, mode, NATIVE_TESTS, defines=FAULTS)

once = check_modes.tool().removeprefix("-o:")
suite("mutant-recheck", PACKAGE, once, 1, expect=1,
      defines=[*FAULTS, "-define:GCSWEEP_MUTANT_RECHECK=true"],
      names=["gcsweep_remove.a_change_after_planning_is_refused"])
suite("mutant-member-pure", "odin/gcsweep", once, 1, expect=1,
      defines=["-define:GCSWEEP_MUTANT_MEMBER=true"],
      names=["gcsweep.families_protect_as_a_whole"])
suite("mutant-member-native", PACKAGE, once, 1, expect=1,
      defines=[*FAULTS, "-define:GCSWEEP_MUTANT_MEMBER=true"],
      names=["gcsweep_remove.every_protection_keeps_all_rows"])

# 7. Real executables.
binaries = []
for mode, extra in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
    binary = RUN / f"noko-{mode}"
    run(f"cli-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,gcsweep,gcsweep_local,gcsweep_remove", *extra,
                              f"-out:{binary}"])
    binaries.append(binary)
run("cli", ["python", "-B", "tests/gcsweep/check.py", RUN / "cli", *binaries])
mutant = RUN / "noko-default-apply"
run("cli-build-default-apply", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main",
                                *check_modes.plain(), "-define:GC_MUTANT_DEFAULT_APPLY=true",
                                f"-out:{mutant}"])
run("mutant-default-apply", ["python", "-B", "tests/gcsweep/check.py", RUN / "cli-mutant", mutant],
    expect=1, contains=["C1 report changed the tree"])
print(f"\ngcsweep delete gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
