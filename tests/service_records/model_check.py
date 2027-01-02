"""Model, proof and replay checks for the private workflow records transition.

usage: model_check.py WORK_DIR

WORK_DIR is a unique run directory under .raven (RAVEN_RUN_DIR). Binaries,
ITF traces and complete logs are written there. Tool scratch files go to a
private run.XXXXXXXX directory under the scripts/odin_paths.py root, removed
on exit; nothing is written anywhere else. The script never touches the
network and uses only pinned tools found on PATH (`quint`, `odin`).

Checks, in order. Every step fails closed with the complete log path.

1. The Lean proof has no sorry, admit or axiom. The coordinator runs the proof.
2. `quint typecheck` and the `inv` invariant under a fixed seed.
3. Every deterministic witness (`*Test`) of odin/records/service_records.qnt
   passes and writes an ITF trace. Seeded random runs write more traces.
4. The clean replay (odin/records/replay) accepts every trace by driving the
   production decisions, and compares every head, pending slot and outcome
   after each step.
5. One production build per targeted fault must be rejected by the trace and
   on the field named in MUTANTS.
6. A trace whose expected value is edited must be rejected by the clean replay.

Standard library only.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PACKAGE = ROOT / "odin" / "records"
MODEL = PACKAGE / "service_records.qnt"
PROOF = PACKAGE / "proofs" / "ServiceRecords.lean"
REPLAY = PACKAGE / "replay"
MAIN = "service_records"
SEED = 12345
SAMPLE_SEEDS = (12345, 1, 2, 3, 4)
SAMPLE_STEPS = 16
TIMEOUT = 600

# Every deterministic witness the specification requires. Each must exist.
WITNESSES = (
    "raceWriteWriteTest",
    "raceWriteWriteReverseTest",
    "raceWriteDeleteTest",
    "raceDeleteWriteTest",
    "staleUpdateTest",
    "staleZeroRecreationTest",
    "staleLowRecreationTest",
    "exactFenceRecreationTest",
    "deniedReservedTest",
    "deniedBlankTest",
    "deleteMissingNoopTest",
    "deleteMissingStaleTest",
    "scopeIsolationTest",
    "misdirectedCommitTest",
    "crashPrecommitTest",
    "crashPostcommitTest",
    "maxExhaustionSetTest",
    "maxExhaustionDeleteTest",
)

# production fault (-define:MEMORY_MUTANT), witness trace, field that must differ
MUTANTS = (
    ("stale_accept", "staleUpdateTest", "outcome"),
    ("tombstone_reset", "exactFenceRecreationTest", "p1.rev"),
    ("scope_leak", "misdirectedCommitTest", "outcome"),
    ("select_early", "raceWriteWriteTest", "outcome"),
    ("reopen_promote", "crashPrecommitTest", "p1.active"),
)

# trace, field that the edit changes, state index from the end
EDITS = (
    ("exactFenceRecreationTest", "ha", "rev", -1),
    ("crashPostcommitTest", "ha", "live", -1),
    ("raceWriteWriteTest", "out", None, -1),
)

FORBIDDEN_PROOF = re.compile(r"\b(sorry|admit|axiom|native_decide|implemented_by|extern)\b")


def fail(message):
    sys.exit(f"service records model check failed: {message}")


def resolve_root():
    result = subprocess.run(
        [sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")],
        text=True, capture_output=True, cwd=ROOT, timeout=60,
    )
    if result.returncode != 0 or not result.stdout.strip():
        fail("cannot resolve the build root")
    return Path(result.stdout.strip()).resolve()


def private_work_dir(argument):
    """The retained evidence directory: a unique run directory under .raven."""
    work = Path(argument).resolve()
    raven = (ROOT / ".raven").resolve()
    if work == raven or raven not in work.parents:
        fail("the work directory is not a unique run directory under .raven")
    declared = os.environ.get("RAVEN_RUN_DIR")
    if declared and Path(declared).resolve() != work:
        fail("the work directory differs from RAVEN_RUN_DIR")
    if not work.is_dir():
        fail("the work directory does not exist")
    return work


def private_scratch_dir():
    """A private scratch run directory under the general odin_paths.py root."""
    root = resolve_root()
    if not root.is_dir():
        fail("the build root does not exist")
    scratch = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    if root not in scratch.parents:
        fail("the scratch directory is outside the resolved build root")
    return scratch


def remove_scratch(scratch, root):
    """Delete only the run directory this process created."""
    if scratch.name.startswith("run.") and root in scratch.parents and not scratch.is_symlink():
        shutil.rmtree(scratch, ignore_errors=True)


def run(work, name, argv):
    """Run one pinned tool, keep the complete log, fail closed on any error."""
    log = work / f"{name}.log"
    scratch = str(SCRATCH)
    env = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch)
    try:
        result = subprocess.run(
            argv, cwd=ROOT, env=env, text=True, timeout=TIMEOUT,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
    except subprocess.TimeoutExpired as error:
        log.write_text((error.stdout or "") if isinstance(error.stdout, str) else "")
        fail(f"{name} timed out, complete log {log}")
    log.write_text(result.stdout)
    return result.returncode, result.stdout, log


def must_pass(work, name, argv):
    code, output, log = run(work, name, argv)
    if code != 0:
        sys.stdout.write(output)
        fail(f"{name} exited {code}, complete log {log}")
    print(f"ok: {name}, complete log {log}")
    return output


def strip_lean_comments(text):
    text = re.sub(r"/-.*?-/", "", text, flags=re.S)
    return re.sub(r"--.*", "", text)


def check_proof_text():
    if not PROOF.is_file():
        fail(f"missing proof {PROOF.relative_to(ROOT)}")
    text = strip_lean_comments(PROOF.read_text(encoding="utf-8"))
    hit = FORBIDDEN_PROOF.search(text)
    if hit:
        fail(f"the proof uses {hit.group(0)}")
    if len(re.findall(r"\binduction\b", text)) < 3:
        fail("the proof must contain its inductions")
    print("ok: proof text has no sorry, admit or axiom")


def trace_path(work, name):
    path = work / f"{name}.itf.json"
    if not path.is_file() or path.stat().st_size == 0:
        fail(f"missing trace {path.name}")
    return path


def replay(work, binary, trace):
    result = subprocess.run(
        [str(work / binary), str(trace)], cwd=ROOT, text=True, timeout=120,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    return result.returncode, result.stdout


def edited_copy(work, name, var, field, index):
    """Copy a trace with one expected value changed."""
    document = json.loads(trace_path(work, name).read_text(encoding="utf-8"))
    state = document["states"][index]
    holder = state[var] if field is None else state[var][field]
    if isinstance(holder, bool):
        changed = not holder
    elif isinstance(holder, str):
        changed = holder + "X"
    elif isinstance(holder, dict) and "#bigint" in holder:
        changed = {"#bigint": str(int(holder["#bigint"]) + 1)}
    elif isinstance(holder, int):
        changed = holder + 1
    else:
        fail(f"cannot edit {name} {var}")
    if field is None:
        state[var] = changed
    else:
        state[var][field] = changed
    path = work / f"edited-{name}-{var}-{field}.itf.json"
    path.write_text(json.dumps(document), encoding="utf-8")
    return path


SCRATCH = None


def main():
    global SCRATCH
    if len(sys.argv) != 2:
        fail("usage: model_check.py WORK_DIR")
    work = private_work_dir(sys.argv[1])
    root = resolve_root()
    SCRATCH = private_scratch_dir()
    try:
        check(work)
    finally:
        remove_scratch(SCRATCH, root)


def check(work):
    faults = fault_controls.wanted("verify:service-records", fault_controls.defines(
        "MEMORY_MUTANT", (name for name, *_ in MUTANTS), "odin/memory"))
    for tool in ("quint", "odin"):
        if shutil.which(tool) is None:
            fail(f"missing pinned tool {tool}")
    for path in (MODEL, REPLAY / "main.odin"):
        if not path.is_file():
            fail(f"missing {path.relative_to(ROOT)}")

    check_proof_text()

    quint = ["quint"]
    model = str(MODEL)
    must_pass(work, "quint-typecheck", quint + ["typecheck", model])
    must_pass(work, "quint-invariant", quint + [
        "run", model, f"--main={MAIN}", "--invariant=inv", "--max-samples=1000",
        "--max-steps=12", f"--seed={SEED}", "--backend", "rust", "--verbosity=1",
    ])

    # The witnesses must pass and each must produce a trace.
    must_pass(work, "quint-witnesses", quint + [
        "test", model, f"--main={MAIN}", "--match=Test$", "--backend", "rust",
        f"--seed={SEED}", "--out-itf", str(work / "{test}.itf.json"),
    ])
    for name in WITNESSES:
        trace_path(work, name)

    # Seeded random runs through the same model add traces the witnesses miss.
    seeded = []
    for seed in SAMPLE_SEEDS:
        out = work / f"seeded-{seed}.itf.json"
        must_pass(work, f"quint-seeded-{seed}", quint + [
            "run", model, f"--main={MAIN}", "--max-samples=1", f"--max-steps={SAMPLE_STEPS}",
            f"--seed={seed}", "--backend", "rust", f"--out-itf={out}",
        ])
        if not out.is_file() or out.stat().st_size == 0:
            fail(f"missing seeded trace {out.name}")
        seeded.append(out)

    # Production builds: one clean and one per targeted fault.
    build = ["odin", "build", str(REPLAY), *check_modes.plain(), "-vet", "-vet-packages:main,records"]
    must_pass(work, "replay-build", build + [f"-out:{work / 'records-replay'}"])
    for mutant, _, _ in MUTANTS if faults else ():
        must_pass(work, f"replay-build-{mutant}", build + [
            f"-define:MEMORY_MUTANT={mutant}", f"-out:{work / ('records-replay-' + mutant)}",
        ])

    # The clean replay accepts every witness and every seeded trace.
    for trace in [trace_path(work, name) for name in WITNESSES] + seeded:
        code, output = replay(work, "records-replay", trace)
        if code != 0:
            fail(f"the clean replay must accept {trace.name} (exit {code})\n{output}")
    print(f"ok: clean replay accepted {len(WITNESSES) + len(seeded)} traces")

    # Each seeded fault must be rejected at its intended divergence.
    for mutant, name, field in MUTANTS if faults else ():
        code, output = replay(work, f"records-replay-{mutant}", trace_path(work, name))
        if code != 1 or "STATE_MISMATCH" not in output or field not in output:
            fail(f"the {mutant} mutant must be rejected on {field} by {name} (exit {code})\n{output}")
        print(f"ok: mutant {mutant} rejected on {field} by {name}")

    # An expected value is never the actual answer.
    for name, var, field, index in EDITS:
        path = edited_copy(work, name, var, field, index)
        code, output = replay(work, "records-replay", path)
        if code != 1 or "STATE_MISMATCH" not in output:
            fail(f"the clean replay must reject an edited {name} {var} (exit {code})\n{output}")
        print(f"ok: edited {name} {var} rejected")

    print("service records model check ok")


if __name__ == "__main__":
    main()
