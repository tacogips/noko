#!/usr/bin/env python3
"""Gate of the local task commands: boundaries, Lean with a negative control,
unit tests, model replay with a compiled mutant and the real binary in both modes.

Runs under `raven builds run` (RAVEN_RUN_DIR) from the repository root.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
MODEL = "tests/task_command/TaskCommand.qnt"
PROOF = "odin/taskcommand/proofs/TaskCommand.lean"
SEEDS = (12345, 5162887)
OBSERVED = ("state", "version", "expected", "fence", "superseded", "busy", "reserved", "evidence", "cancel",
            "handover", "schema", "writes", "reason")
DECIDE = "odin/taskcommand/decide.odin"
GUARD = "case f.superseded_by_fence != f.fence: r = .Superseded_Attempt"
# The witness and state index at which ignoring the fence must first show.
PREDICTED = ("wrong_fence_run", 2)
UNIT = ["taskcommand.every_guard_of_a_decision_refuses",
        "taskcommand.arguments_follow_the_historical_grammar",
        "taskcommand.json_and_schema_are_strict",
        "taskcommand.answer_schemas_follow_the_historical_subset",
        "taskcommand.every_guard_of_an_answer_refuses",
        "taskcommand.typed_records_keep_only_known_fields",
        "taskcommand.acceptance_requires_every_recorded_fact",
        "taskcommand.continuations_require_the_admitted_suffix",
        "taskcommand.compact_gates_and_history_guards_bind_the_latest_record",
        "taskcommand.run_admission_and_settlement_refuse_without_effect",
        "taskcommand.run_definitions_and_projection_are_strict",
        "taskcommand.run_rerun_close_and_recovery_are_guarded",
        "taskcommand.run_stored_version_and_lease_policy_are_strict"]
RUN_MODEL = "tests/task_command/TaskRun.qnt"
RUN_PROOF = "odin/taskcommand/proofs/TaskRun.lean"
RUN_OBSERVED = ("state", "version", "expected", "fence", "preflight", "fenceOk", "secretOk", "live", "status",
                "prior", "authorized", "cancel", "unexpired", "reserved", "reconciled", "superseded", "orphan", "exit",
                "writes", "reason")
RUN_DECIDE = "odin/taskcommand/run_decide.odin"
RUN_GUARD = "f.fence_matches && "
RUN_PREDICTED = ("fence_run", 4)
STORE_UNIT = ["reconcilestore.run_store_refuses_duplicate_start_and_stale_settlement",
              "reconcilestore.run_store_closes_cancellation_and_recovers_fenced_owners"]


def need(cond, message):
    if not cond:
        raise SystemExit(f"task command check failed: {message}")


def main():
    os.chdir(ROOT)
    need(bool(os.environ.get("RAVEN_RUN_DIR")), "run through .raven/raven builds run")
    work = Path(os.environ["RAVEN_RUN_DIR"]).resolve() / "task-command"
    work.mkdir(mode=0o700)
    print(f"Logs: {work}", flush=True)
    scratch = work / "tmp"
    scratch.mkdir(mode=0o700)
    env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))

    def run(name, argv, expect_fail=False):
        done = subprocess.run([str(a) for a in argv], cwd=ROOT, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, errors="backslashreplace", timeout=1800)
        log = work / f"{name}.log"
        log.write_text(done.stdout + f"\nexit status: {done.returncode}\n", encoding="utf-8")
        passed = done.returncode != 0 if expect_fail else done.returncode == 0
        need(passed, f"{name} exited {done.returncode}, log {log}\n{done.stdout[-3000:]}")
        return done.stdout

    deps = [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/deps.py"]
    run("deps-pure", [*deps, "odin/taskcommand", "--forbid", "odin/cmd", "--forbid", "odin/runstore",
                      "--forbid", "odin/taskreconcile", "--forbid", "vendor"])
    run("deps-local", [*deps, "odin/taskreconcile/local", "--require", "odin/taskcommand", "--forbid", "odin/cmd"])
    run("deps-host", [*deps, "odin/cmd/noko", "--require", "odin/taskcommand", "--require", "odin/taskreconcile/local"])
    run("deps-replay", [*deps, "tests/task_command/replay", "--require", "odin/taskcommand",
                        "--forbid", "odin/taskreconcile", "--forbid", "odin/cmd"])

    text = (ROOT / PROOF).read_text()
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        need(re.search(r"\b" + banned + r"\b", text) is None, "proof uses " + banned)
    run("lean", [".raven/raven", "lean", "prove", PROOF])
    step = "version := s.version + 1 }"
    need(text.count(step) == 1, "the version step of the proof moved")
    weak = work / "Weak.lean"
    weak.write_text(text.replace(step, "version := s.version + 2 }"))
    run("lean-weakened", [".raven/raven", "lean", "prove", weak], expect_fail=True)

    for mode in check_modes.select(("none", "speed")):
        label = f"unit-taskcommand-{mode}"
        out = run(label, ["odin", "test", "odin/taskcommand", "-vet", f"-o:{mode}",
                          "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                          f"-define:ODIN_TEST_NAMES={','.join(UNIT)}", f"-out:{work / label}"])
        need(re.search(rf"Finished {len(UNIT)} tests?\b", out), f"{label} did not run {len(UNIT)} tests")

    for mode in check_modes.select(("none", "speed")):
        label = f"unit-run-store-{mode}"
        out = run(label, ["odin", "test", "odin/taskreconcile/local", "-vet", "-vet-packages:reconcilestore",
                          f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                          f"-define:ODIN_TEST_NAMES={','.join(STORE_UNIT)}", f"-out:{work / label}"])
        need(re.search(rf"Finished {len(STORE_UNIT)} tests?\b", out), f"{label} did not run {len(STORE_UNIT)} tests")

    run("quint-check", [".raven/raven", "quint", "check", MODEL])

    def traces(label, args):
        out = work / label
        out.mkdir()
        name = "{test}-{seq}.itf.json" if args[0] == "test" else "{seq}.itf.json"
        run(f"quint-{label}", ["quint", *args, "--out-itf", out / name])
        found = sorted(out.glob("*.itf.json"))
        need(bool(found), f"{label} produced no traces")
        return found

    directed = traces("directed", ["test", MODEL, "--backend", "rust", "--match", "_run$", "--seed", str(SEEDS[0])])
    named = set(re.findall(r"(?m)^\s*run\s+(\w+_run)\s*=", (ROOT / MODEL).read_text()))
    need(named <= {p.name.rsplit("-", 1)[0] for p in directed}, "a witness has no trace")
    seeded = []
    for seed in SEEDS:
        seeded += traces(f"seed-{seed}", ["run", MODEL, "--backend", "rust", "--invariant", "safe", "--max-samples",
                                          "50", "--max-steps", "30", "--seed", str(seed), "--n-traces", "50"])

    def shown(v):
        if isinstance(v, bool):
            return "1" if v else "0"
        return v["#bigint"] if isinstance(v, dict) else str(v)

    def diverges(binary, path, observed=OBSERVED):
        """The first differing state index and a description, or None."""
        states = json.loads(path.read_text())["states"]
        lines = "".join(f"{s['inp']['op']}\n" for s in states)
        done = subprocess.run([str(binary)], input=lines, capture_output=True, text=True, timeout=300)
        got = done.stdout.splitlines()
        need(done.returncode == 0 and len(got) == len(states), f"{path.name}: replay exit {done.returncode}")
        for index, (state, line) in enumerate(zip(states, got)):
            want = " ".join(shown(state["w"][k]) for k in observed)
            if line != want:
                return index, f"{path.name} step {index}: {line} != {want}"
        return None

    for mode in check_modes.select(("none", "speed")):
        replay = work / f"replay-{mode}"
        run(f"replay-build-{mode}", ["odin", "build", "tests/task_command/replay", "-vet", f"-o:{mode}",
                                     f"-out:{replay}"])
        for path in directed + seeded:
            bad = diverges(replay, path)
            need(bad is None, bad and bad[1])

    tree = work / "mutant"
    shutil.copytree(ROOT / "odin/taskcommand", tree / "odin/taskcommand",
                    ignore=shutil.ignore_patterns("proofs", "*_test.odin"))
    shutil.copytree(ROOT / "tests/task_command/replay", tree / "tests/task_command/replay")
    source = tree / DECIDE
    body = source.read_text()
    need(body.count(GUARD) == 1, "the fence mutant no longer matches the source")
    source.write_text(body.replace(GUARD, ""))
    binary = tree / "replay-bin"
    run("mutant-build", ["odin", "build", tree / "tests/task_command/replay", *check_modes.plain(), f"-out:{binary}"])
    witness = [p for p in directed if p.name.startswith(PREDICTED[0])]
    need(bool(witness), "the predicted witness is missing")
    bad = diverges(binary, witness[0])
    need(bad is not None and bad[0] == PREDICTED[1], f"the fence mutant did not fail as predicted: {bad}")

    run("deps-run-replay", [*deps, "tests/task_command/run_replay", "--require", "odin/taskcommand",
                            "--forbid", "odin/taskreconcile", "--forbid", "odin/cmd"])
    proof = (ROOT / RUN_PROOF).read_text()
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        need(re.search(r"\b" + banned + r"\b", proof) is None, "run proof uses " + banned)
    run("lean-run", [".raven/raven", "lean", "prove", RUN_PROOF])
    advance = "fence := s.fence + 1, leaseHeld := true }"
    need(proof.count(advance) == 1, "the start step of the run proof moved")
    weak = work / "WeakRun.lean"
    weak.write_text(proof.replace(advance, "fence := s.fence + 2, leaseHeld := true }"))
    run("lean-run-weakened", [".raven/raven", "lean", "prove", weak], expect_fail=True)

    run("quint-run-check", [".raven/raven", "quint", "check", RUN_MODEL])
    run_directed = traces("run-directed", ["test", RUN_MODEL, "--backend", "rust", "--match", "_run$",
                                           "--seed", str(SEEDS[0])])
    named = set(re.findall(r"(?m)^\s*run\s+(\w+_run)\s*=", (ROOT / RUN_MODEL).read_text()))
    need(named <= {p.name.rsplit("-", 1)[0] for p in run_directed}, "a run witness has no trace")
    run_seeded = []
    for seed in SEEDS:
        run_seeded += traces(f"run-seed-{seed}", ["run", RUN_MODEL, "--backend", "rust", "--invariant", "safe",
                                                  "--max-samples", "50", "--max-steps", "30", "--seed", str(seed),
                                                  "--n-traces", "50"])
    for mode in check_modes.select(("none", "speed")):
        replay = work / f"run-replay-{mode}"
        run(f"run-replay-build-{mode}", ["odin", "build", "tests/task_command/run_replay", "-vet", f"-o:{mode}",
                                         f"-out:{replay}"])
        for path in run_directed + run_seeded:
            bad = diverges(replay, path, RUN_OBSERVED)
            need(bad is None, bad and bad[1])

    tree = work / "run-mutant"
    shutil.copytree(ROOT / "odin/taskcommand", tree / "odin/taskcommand",
                    ignore=shutil.ignore_patterns("proofs", "*_test.odin"))
    shutil.copytree(ROOT / "tests/task_command/run_replay", tree / "tests/task_command/run_replay")
    source = tree / RUN_DECIDE
    body = source.read_text()
    need(body.count(RUN_GUARD) == 1, "the lease mutant no longer matches the source")
    source.write_text(body.replace(RUN_GUARD, ""))
    binary = tree / "replay-bin"
    run("run-mutant-build", ["odin", "build", tree / "tests/task_command/run_replay", *check_modes.plain(), f"-out:{binary}"])
    witness = [p for p in run_directed if p.name.startswith(RUN_PREDICTED[0])]
    need(bool(witness), "the predicted run witness is missing")
    bad = diverges(binary, witness[0], RUN_OBSERVED)
    need(bad is not None and bad[0] == RUN_PREDICTED[1], f"the lease mutant did not fail as predicted: {bad}")

    binaries = []
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"noko-{mode}"
        run(f"build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,taskcommand,reconcilestore", f"-o:{mode}", f"-out:{binary}"])
        binaries.append(binary)
    print(run("process", [sys.executable, "-B", "tests/task_command/process.py", work / "process", *binaries]))
    print(f"task command passed: {len(directed) + len(run_directed)} directed and "
          f"{len(seeded) + len(run_seeded)} seeded traces, 2 mutants")


if __name__ == "__main__":
    main()
