#!/usr/bin/env python3
"""Gate for the local worker settings, run by `verify:worker-settings`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch,
with TMPDIR set to a private run directory. Stages: package boundaries, private
access probe, Lean, counted native tests and public consumer in debug and speed,
Quint witnesses and invariant, production replay of directed and seeded traces
with negative controls and mutants, and real HTTP acceptance. Every stage is a
foreground command with a complete log.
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

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/webworkers"
MODEL = f"{PACKAGE}/model.qnt"
PROOF = f"{PACKAGE}/proofs/Bound.lean"
REPLAY = "tests/worker_settings/replay"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
SEED = 12345
SEEDED_TRACES = 50
TESTS = [
    "reservation_admits_only_below_a_valid_target", "request_bodies_are_exact",
    "worker_authority_needs_every_check", "real_workers_compute_the_check_for_every_count",
    "stop_in_flight_drains_the_claim_before_join", "failed_second_spawn_rolls_back_and_recovers",
    "unexpected_exit_retires_the_claim", "readiness_timeout_tolerates_late_readiness",
    "destroy_joins_in_every_phase", "allocation_failure_leaves_no_owned_worker",
    "callers_cannot_report_progress_or_replay_old_runs",
]
RUNS = ["capacity", "denial", "duplicate", "busyEdit", "interrupted", "partial", "timeout", "crash", "drain",
        "restart"]
# name -> (production text in transition.odin, mutated text, witness that must diverge)
MUTANTS = {
    "grant_ignored": ("if event.op != .Read && !event.grant {",
                      "if event.op == .Shutdown && !event.grant {", "denial"),
    "generation_unchecked": ("event.generation != current.generation || ", "", "restart"),
    "early_running": ("if all_slots(state, .Ready) {", "if state.slots[slot] == .Ready {", "capacity"),
    "busy_edit": ("if current.phase != .Stopped || !all_slots(current, .Free) {",
                  "if current.phase == .Stopping {", "busyEdit"),
    "claim_kept": ("if current.claim == event.slot + 1 {state.claim = 0}",
                   "if current.claim == 0 {state.claim = 0}", "crash"),
    "stopped_early": ("if state.phase == .Stopping && all_slots(state, .Free) {",
                      "if state.phase == .Stopping {", "interrupted"),
    "result_unchecked": ("if event.result != self_check(current.count) {",
                         "if event.result == 0 {", "duplicate"),
}


def main():
    faults = fault_controls.wanted("verify:worker-settings", [
        (name, "odin/webworkers/transition.odin", old) for name, (old, *_) in MUTANTS.items()
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="workers.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="worker-settings-logs.", dir=ROOT / ".raven"))
    traces = work / "traces"
    print("logs", logs, "seed", SEED, flush=True)
    counter = [0]

    def run(label, command, fails=False, timeout=1800):
        counter[0] += 1
        log = logs / f"{counter[0]:02d}-{label}.log"
        with log.open("x") as output:
            result = subprocess.run([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL, timeout=timeout, cwd=ROOT)
        text = log.read_text(errors="replace")
        good = (result.returncode != 0) if fails else (result.returncode == 0)
        print(f"{'ok  ' if good else 'FAIL'} {label}: exit {result.returncode} log {log}", flush=True)
        if not good:
            # Traces live in scratch, so keep them beside the logs for a failure.
            if traces.is_dir():
                shutil.copytree(traces, logs / "traces")
            print(text[-6000:])
            sys.exit(1)
        return text

    def deps(label, entry, require=(), forbid=()):
        command = ["python", "-B", DEPS, entry]
        for path in require:
            command += ["--require", path]
        for path in forbid:
            command += ["--forbid", path]
        run("deps-" + label, command)

    outer = ["odin/webhost", "odin/webcli", "odin/cmd", "vendor"]
    deps("webworkers", PACKAGE, forbid=[*outer, "odin/localweb"])
    deps("webhost", "odin/webhost", require=[PACKAGE, "odin/localweb"], forbid=["odin/webcli", "odin/cmd"])
    deps("consumer", "tests/worker_settings/consumer", require=[PACKAGE], forbid=outer)
    deps("replay", REPLAY, require=[PACKAGE], forbid=outer)

    refused = run("private-probe", ["odin", "check", "tests/worker_settings/probe_private", "-vet",
                                    "-max-error-count:20"], fails=True)
    for name in ("apply", "spawn_all", "worker_main", "Pool_State", "Worker"):
        if f"'{name}' is not exported by 'webworkers'" not in refused:
            sys.exit(f"private probe failed for another reason: {name}")

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"--[^\n]*", "", (ROOT / PROOF).read_text())
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    sources = "".join(p.read_text() for p in (ROOT / "tests/worker_settings").glob("*_test.odin"))
    declared = re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)
    if sorted(declared) != sorted(TESTS):
        sys.exit("test list differs from its sources")
    qualified = ",".join(f"worker_settings_test.{name}" for name in TESTS)
    for mode, option in MODES.items():
        text = run(f"test-{mode}",
                   ["odin", "test", "tests/worker_settings", "-vet", option, "-define:ODIN_TEST_THREADS=1",
                    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                    f"-out:{work}/test-{mode}"])
        if not re.search(rf"Finished {len(TESTS)} tests\b", text):
            sys.exit(f"{mode} did not finish {len(TESTS)} tests")
        run(f"consumer-build-{mode}", ["odin", "build", "tests/worker_settings/consumer", "-vet", option,
                                       f"-out:{work}/consumer-{mode}"])
        run(f"consumer-{mode}", [f"{work}/consumer-{mode}"])

    traces.mkdir()
    (traces / "seeded").mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=workers", "--match=_run$", "--backend", "rust",
                       f"--seed={SEED}", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=workers", "--invariant=safe",
                            "--max-samples", str(SEEDED_TRACES), "--n-traces", str(SEEDED_TRACES),
                            "--max-steps=40", f"--seed={SEED}", "--backend", "rust", "--verbosity=1",
                            "--out-itf", f"{traces}/seeded/{{seq}}.itf.json"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")
    seeded = sorted((traces / "seeded").glob("*.itf.json"))
    if not seeded:
        sys.exit("seeded traces are missing")

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay-guard", [replay, "guard"])
    run("replay-directed", [replay, *witnesses])
    run("replay-seeded", [replay, *seeded])

    # Negative controls on a copy of one witness: a corrupted expectation and an
    # altered input must each diverge at exactly that row and field.
    original = json.loads((traces / "capacity_run.itf.json").read_text())
    states = original["states"]
    completion = next(i for i, state in enumerate(states) if state["inp"]["op"] == "complete")
    write = next(i for i, state in enumerate(states) if state["inp"]["op"] == "write")
    for label, row, record, field, value, reported in (
            ("corrupt-result", completion, "s", "result", 11, "result"),
            ("altered-input", write, "inp", "width", 3, "width")):
        changed = json.loads(json.dumps(original))
        changed["states"][row][record][field] = {"#bigint": str(value)}
        path = work / f"{label}.itf.json"
        path.write_text(json.dumps(changed))
        output = run(label, [replay, path], fails=True)
        if f"row {row} field {reported}\n" not in output:
            sys.exit(f"{label} diverged somewhere else")

    for name, (old, new, witness) in MUTANTS.items() if faults else ():
        base = work / f"mutant-{name}"
        package = base / PACKAGE
        package.mkdir(parents=True)
        (base / REPLAY).mkdir(parents=True)
        for path in (ROOT / PACKAGE).glob("*.odin"):
            shutil.copyfile(path, package / path.name)
        shutil.copyfile(ROOT / REPLAY / "main.odin", base / REPLAY / "main.odin")
        text = (package / "transition.odin").read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        (package / "transition.odin").write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", base / REPLAY, *check_modes.plain(), f"-out:{exe}"])
        output = run(f"mutant-{name}", [exe, traces / f"{witness}_run.itf.json"], fails=True)
        if "MISMATCH" not in output:
            sys.exit(f"mutant {name} failed without a divergence")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,webworkers", option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "http"
    fixtures.mkdir()
    print(run("http", ["python", "-B", "tests/local_web/workers.py", fixtures, *binaries]), end="")
    print("worker-settings gate ok; logs", logs)


if __name__ == "__main__":
    main()
