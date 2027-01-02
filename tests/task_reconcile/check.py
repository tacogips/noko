#!/usr/bin/env python3
"""Gate of local task reconciliation: boundaries, Lean with a negative control,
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
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from test_completion import problem  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
MODEL = "tests/task_reconcile/TaskReconcile.qnt"
PROOF = "odin/taskreconcile/proofs/TaskReconcile.lean"
SEEDS = (12345, 5162887)
OBSERVED = ("reason", "active", "expires", "now", "pending", "taskFence", "leaseFence", "version", "writes", "selected")
DECIDE = "odin/taskreconcile/decide.odin"
GUARD = "case f.pending_cancel || f.pending_handover: r = .Cancellation_Pending"
# The witness and state index at which ignoring cancellation must first show.
PREDICTED = ("cancellation_run", 3)
UNIT = {
    "odin/taskreconcile": ["taskreconcile.fence_exceeds_both_and_version_advances_once",
                           "taskreconcile.every_missing_guard_refuses",
                           "taskreconcile.instants_compare_offsets_and_format",
                           "taskreconcile.output_and_config_text"],
    "odin/taskreconcile/local": ["reconcilestore.renewal_between_scan_and_apply_refuses_without_writing",
                                 "reconcilestore.the_resolved_database_is_exact_owned_memory"],
    "odin/cmd/noko": ["main.task_reconcile_arguments_are_a_set"],
}
# Only the packages of this change and their hosts are vetted.
VET = {
    "odin/taskreconcile": "taskreconcile",
    "odin/taskreconcile/local": "reconcilestore,taskreconcile",
    "odin/cmd/noko": "main",
}


def need(cond, message):
    if not cond:
        raise SystemExit(f"task reconcile check failed: {message}")


def run_units(run, work):
    for mode in check_modes.select(("none", "speed")):
        for package, names in UNIT.items():
            label = f"unit-{package.replace('/', '-')}-{mode}"
            binary = work / label
            run(f"{label}-build", ["odin", "build", package, "-build-mode:test", "-vet",
                                   f"-vet-packages:{VET[package]}", f"-o:{mode}",
                                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   "-define:ODIN_TEST_THREADS=1", f"-out:{binary}"])
            run(label, [str(binary), "-tests:" + ",".join(names)], unit_count=len(names))


def run_logged(logs, env, name, argv, expect_fail=False, *, unit_count=None):
    log = logs / f"{name}.log"
    with log.open("wb") as output:
        status = subprocess.run([str(a) for a in argv], cwd=ROOT, env=env, stdout=output,
                                stderr=subprocess.STDOUT, timeout=1800).returncode
    text = log.read_bytes().decode("utf-8", "replace")
    with log.open("a", encoding="utf-8") as output:
        output.write(f"\nexit status: {status}\n")
    ok = status != 0 if expect_fail else status == 0
    need(ok, f"{name} exited {status}, log {log}\n{text[-3000:]}")
    if unit_count is not None:
        found = problem(text, unit_count, status)
        need(found is None, f"{name}: {found}, log {log}")
    return text


LEAN_EXPIRY = "decide (s.expires < now)"


def main():
    faults = fault_controls.wanted("verify:task-reconcile", [
        ("Lean expiry", PROOF, LEAN_EXPIRY),
        ("cancellation", DECIDE, GUARD),
    ])
    os.chdir(ROOT)
    need(bool(os.environ.get("RAVEN_RUN_DIR")), "run through .raven/raven builds run")
    work = Path(os.environ["RAVEN_RUN_DIR"]).resolve() / "task-reconcile"
    work.mkdir(mode=0o700)
    logs = Path(tempfile.mkdtemp(prefix="task-reconcile.", dir=ROOT / ".raven"))
    print(f"Logs: {logs}", flush=True)
    scratch = work / "tmp"
    scratch.mkdir(mode=0o700)
    env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))

    def run(name, argv, expect_fail=False, *, unit_count=None):
        return run_logged(logs, env, name, argv, expect_fail, unit_count=unit_count)

    deps = [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/deps.py"]
    run("deps-pure", [*deps, "odin/taskreconcile", "--forbid", "odin/cmd", "--forbid", "odin/runstore",
                      "--forbid", "odin/workcli", "--forbid", "odin/flowapi", "--forbid", "vendor"])
    run("deps-local", [*deps, "odin/taskreconcile/local", "--require", "odin/taskreconcile",
                       "--require", "odin/runstore", "--forbid", "odin/cmd"])
    run("deps-host", [*deps, "odin/cmd/noko", "--require", "odin/taskreconcile/local", "--require", "odin/workcli"])
    run("deps-replay", [*deps, "tests/task_reconcile/replay", "--require", "odin/taskreconcile",
                        "--forbid", "odin/taskreconcile/local", "--forbid", "odin/cmd"])

    text = (ROOT / PROOF).read_text()
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        need(re.search(r"\b" + banned + r"\b", text) is None, "proof uses " + banned)
    run("lean", [".raven/raven", "lean", "prove", PROOF])
    if faults:
        guard = LEAN_EXPIRY
        need(text.count(guard) == 1, "the expiry guard of the proof moved")
        weak = work / "Weak.lean"
        weak.write_text(text.replace(guard, "decide (s.expires ≤ now)"))
        run("lean-weakened", [".raven/raven", "lean", "prove", weak], expect_fail=True)

    run_units(run, work)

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

    def diverges(binary, path):
        """The first differing state index and a description, or None."""
        states = json.loads(path.read_text())["states"]
        lines = "".join(f"{s['inp']['op']} {shown(s['inp']['dt'])}\n" for s in states)
        done = subprocess.run([str(binary)], input=lines, capture_output=True, text=True, timeout=300)
        got = done.stdout.splitlines()
        need(done.returncode == 0 and len(got) == len(states), f"{path.name}: replay exit {done.returncode}")
        for index, (state, line) in enumerate(zip(states, got)):
            want = " ".join(shown(state["s"][k]) for k in OBSERVED)
            if line != want:
                return index, f"{path.name} step {index}: {line} != {want}"
        return None

    for mode in check_modes.select(("none", "speed")):
        replay = work / f"replay-{mode}"
        run(f"replay-build-{mode}", ["odin", "build", "tests/task_reconcile/replay", "-vet", f"-o:{mode}",
                                     f"-out:{replay}"])
        for path in directed + seeded:
            bad = diverges(replay, path)
            need(bad is None, bad and bad[1])

    if faults:
        tree = work / "mutant"
        shutil.copytree(ROOT / "odin/taskreconcile", tree / "odin/taskreconcile",
                        ignore=shutil.ignore_patterns("proofs", "local", "*_test.odin"))
        shutil.copytree(ROOT / "tests/task_reconcile/replay", tree / "tests/task_reconcile/replay")
        source = tree / DECIDE
        body = source.read_text()
        need(body.count(GUARD) == 1, "the cancellation mutant no longer matches the source")
        source.write_text(body.replace(GUARD, ""))
        binary = tree / "replay-bin"
        run("mutant-build", ["odin", "build", tree / "tests/task_reconcile/replay", *check_modes.plain(), f"-out:{binary}"])
        witness = [p for p in directed if p.name.startswith(PREDICTED[0])]
        need(bool(witness), "the predicted witness is missing")
        bad = diverges(binary, witness[0])
        need(bad is not None and bad[0] == PREDICTED[1], f"the cancellation mutant did not fail as predicted: {bad}")

    binaries = []
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"noko-{mode}"
        run(f"build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,taskreconcile,reconcilestore,workcli", f"-o:{mode}", f"-out:{binary}"])
        binaries.append(binary)
    print(run("process", [sys.executable, "-B", "tests/task_reconcile/process.py", work / "process", *binaries]))
    if faults:
        print(f"task reconcile passed: {len(directed)} directed and {len(seeded)} seeded traces, 1 mutant")
    else:
        print(f"task reconcile passed: {len(directed)} directed and {len(seeded)} seeded traces")


if __name__ == "__main__":
    main()
