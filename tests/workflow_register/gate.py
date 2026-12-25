#!/usr/bin/env python3
"""Gate for `noko workflow register|self-improve` (`mise run verify:workflow-register`).

Runs inside `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
TMPDIR is a private root whose ancestors others cannot write. Every stage is a
foreground command run to exit with its complete log kept.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
if not os.environ.get("RAVEN_RUN_DIR") or not os.environ.get("TMPDIR"):
    sys.exit("run through mise run verify:workflow-register")
os.chdir(ROOT)
RUN = Path(tempfile.mkdtemp(prefix="workflow-register.", dir=os.environ["RAVEN_RUN_DIR"])).resolve()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/workflowregister"
SPEC = f"{PACKAGE}/model.qnt"
PROOF = f"{PACKAGE}/proofs/WorkflowRegister.lean"
REPLAY = "tests/workflow_register/replay"
FLAGS = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
WITNESSES = ["overwrite", "duplicate", "ownership", "deleted", "proposal", "missing_session",
             "digest_mismatch", "apply_replay", "conflict"]
MUTANTS = (("allow_duplicate_without_overwrite", "duplicate"), ("mutate_on_dry_run", "proposal"),
           ("skip_digest_pin_check", "digest_mismatch"), ("skip_session_evidence_check", "missing_session"))
HOST_TESTS = ["main." + name for name in (
    "lifecycle_dispatch_takes_register_and_self_improve_exactly",
    "workflow_register_limits_match_production",
    "workflow_register_candidate_renames_only_the_root_id",
    "workflow_register_facts_tell_deleted_from_absent")]
COUNTER = [0]


def require(cond, what):
    if not cond:
        raise SystemExit(f"FAIL {what} (logs in {RUN})")


def run(label, cmd, expect=(0,)):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    p = subprocess.run(cmd, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       timeout=1800)
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + p.stdout + f"\n[exit {p.returncode}]\n".encode())
    out = p.stdout.decode("utf-8", "replace")
    print(f"{label}: exit {p.returncode} log {log}", flush=True)
    if p.returncode not in expect:
        print(out[-8000:])
        require(False, label)
    return out


# Package boundaries.
run("deps-policy", ["python", "-B", DEPS, PACKAGE, "--forbid", "odin/catalog", "--forbid", "odin/runhost",
                    "--forbid", "odin/cmd", "--forbid", "vendor"])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", PACKAGE, "--require", "odin/catalog",
                  "--require", "odin/runhost", "--require", "odin/workflowcopy"])
run("deps-replay", ["python", "-B", DEPS, REPLAY, "--require", PACKAGE, "--require", "vendor/raven/quint-odin",
                    "--forbid", "odin/catalog", "--forbid", "odin/runhost", "--forbid", "odin/cmd"])

# Lean with an axiom audit.
proof = (ROOT / PROOF).read_text()
body = proof.split("namespace WorkflowRegister", 1)[1]
require(re.search(r"\b(sorry|admit|axiom|native_decide|unsafe)\b", body) is None, "unchecked proof construct")
run("lean", [".raven/raven", "lean", "prove", PROOF])
theorems = re.findall(r"^theorem (\w+)", proof, re.M)
require(theorems == ["dry_run_immutable", "overwrite_gating", "digest_pinned_apply"], f"theorems {theorems}")
audit = RUN / "Axioms.lean"
audit.write_text(proof + "".join(f"#print axioms WorkflowRegister.{t}\n" for t in theorems))
where = run("lean-where", ["mise", "where", "github:leanprover/lean4"]).strip().splitlines()
install = Path(where[-1] if where else "")
require(install.is_absolute() and install.is_dir(), "missing pinned lean install")
lean = next((p for p in (install / ".mise-bins" / "lean", install / "bin" / "lean") if p.is_file()), None)
require(lean is not None, "missing pinned lean executable")
out = run("lean-axioms", [lean, audit])
found = set()
for group in re.findall(r"depends on axioms: \[([^\]]*)\]", out):
    found |= {a.strip() for a in group.split(",") if a.strip()}
require(found <= {"propext", "Classical.choice", "Quot.sound"}, f"unexpected axioms {found}")
require(all(f"WorkflowRegister.{t}" in out for t in theorems), "a theorem has no axiom report")

# Model, witnesses, production replay and failure controls.
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-witnesses", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", "--seed=12345",
                        "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=8",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
named = [traces / f"{w}_run.itf.json" for w in WITNESSES]
require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
        "the witness traces are not exactly the named set")
replay = RUN / "replay"
run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", "-vet-packages:main,workflowregister", f"-out:{replay}"])
run("replay", [replay, *named])
for mutant, witness in MUTANTS:
    exe = RUN / f"replay-{mutant}"
    run(f"build-{mutant}", ["odin", "build", REPLAY, *check_modes.plain(), f"-define:REGISTER_MUTANT={mutant}", f"-out:{exe}"])
    out = run(f"mutant-{mutant}", [exe, traces / f"{witness}_run.itf.json"], expect=(1,))
    require("step 2 action" in out and "STATE_MISMATCH" in out, f"mutant {mutant} did not diverge at step 2")

# Checked native tests with exact counts, then the real executables.
binaries = []
for mode in check_modes.select(("none", "speed")):
    out = run(f"unit-{mode}", ["odin", "test", PACKAGE, "-vet", f"-o:{mode}", *FLAGS, f"-out:{RUN}/unit-{mode}"])
    require("Finished 6 tests" in out, f"unit-{mode} did not finish exactly 6 tests")
    out = run(f"host-{mode}", ["odin", "test", "odin/cmd/noko", "-vet", "-vet-packages:main,workflowregister",
                               f"-o:{mode}", *FLAGS, f"-define:ODIN_TEST_NAMES={','.join(HOST_TESTS)}",
                               f"-out:{RUN}/host-{mode}"])
    require(f"Finished {len(HOST_TESTS)} tests" in out, f"host-{mode} did not finish every selected test")
    noko = RUN / f"noko-{mode}"
    run(f"noko-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,workflowregister",
                               f"-o:{mode}", f"-out:{noko}"])
    binaries.append(noko)
run("cli", ["python", "-B", "tests/workflow_register/check.py", *binaries])
print(f"workflow register gate ok, logs in {RUN}")
