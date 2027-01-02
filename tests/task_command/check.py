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
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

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
        "taskcommand.run_stored_version_and_lease_policy_are_strict",
        "taskcommand.registered_select",
        "taskcommand.selector_preflight_rejects_unpinned_or_ambiguous_nodes",
        "taskcommand.selector_pins_config_and_publishes_only_committed_output",
        "taskcommand.selector_bounds_and_stop",
        "taskcommand.selector_allocations_fail_closed",
        "taskcommand.registered_data_operators",
        "taskcommand.registered_data_shapes_and_limits",
        "taskcommand.registered_data_allocations_fail_closed",
        "taskcommand.registered_data_has_no_handover_continuation",
        "taskcommand.run_custody_commits_before_delivery_and_drains_after_close",
        "taskcommand.run_custody_rejects_stale_tickets_and_late_admission",
        "taskcommand.run_custody_requires_positive_orphan_evidence",
        "taskcommand.successor_admission_requires_exact_facts_and_headroom"]
RUN_MODEL = "tests/task_command/TaskRun.qnt"
RUN_PROOF = "odin/taskcommand/proofs/TaskRun.lean"
RUN_OBSERVED = ("state", "version", "expected", "fence", "preflight", "fenceOk", "secretOk", "live", "status",
                "prior", "authorized", "cancel", "unexpired", "reserved", "reconciled", "superseded", "orphan", "exit",
                "writes", "reason", "selector", "stopped", "staged", "inputCount", "matchedCount", "selected",
                "publications", "closes")
RUN_DECIDE = "odin/taskcommand/run_decide.odin"
RUN_GUARD = "f.fence_matches && "
RUN_PREDICTED = ("fence_run", 4)
SELECT_SOURCE = "odin/taskcommand/run_data.odin"
SELECT_GUARD = "if ds.check_config(.Select, pinned, context.allocator) != .None {return \"\", false}"
SELECT_BYPASS = SELECT_GUARD.replace("if ds.check_config", 'if pinned != `{"itmes":[]}` && ds.check_config')
SELECT_PREDICTED = ("invalid_config_run", 1)
STORE_UNIT = ["reconcilestore.run_store_refuses_duplicate_start_and_stale_settlement",
              "reconcilestore.run_store_closes_cancellation_and_recovers_fenced_owners",
              "reconcilestore.run_store_refuses_unpinned_inputs_before_writing",
              "reconcilestore.run_store_rechecks_tree_scope_placement_and_budget",
              "reconcilestore.run_successor_commitment_binds_framing_identity_and_deadline",
              "reconcilestore.run_successor_writer_refuses_missing_independent_gate"]

CUSTODY_MODEL = "tests/task_command/RunCustody.qnt"
CUSTODY_SOURCE = "odin/taskcommand/run_custody.odin"
CUSTODY_MUTANTS = {
    "early-send": ("if t.id == 0 || t != custody_next(c) {return false}",
                   "if t.id == 0 || (t != custody_next(c) && !custody_matches(c, t, .Preparing)) {return false}",
                   "early_send_run", 2),
    "late-admit": ("return !c.closed && custody_matches(c, t, .Preparing)",
                   "return custody_matches(c, t, .Preparing)", "late_admit_run", 3),
    "lost-custody": ("if confirmed {", "if true {", "lost_custody_run", 6),
    "overbroad-orphan-refusal": ("return f.registration == .Delivered && f.mode == .Foreground",
                                "return f.registration == .Stopped && f.mode == .Foreground", "orphan_absent_run", 2),
    "unverified-orphan-release": ("f.process == .Absent && f.in_process_tree",
                                  "f.in_process_tree", "orphan_live_run", 2),
    "stale-settlement": ("!lease_live(f.live)", "f.live.cancel_pending", "stale_settlement_run", 3),
    "duplicate-report": ("if f.published_matches {decision.action = .Observe}",
                         "if f.published_matches {return {action = .Publish, version = f.version + 1, fence = f.fence + 1}}",
                         "duplicate_report_run", 3),
}


SUCCESSOR_MUTANTS = {
    "inferred-grant": ("return approved && exact", "return exact", "successor_inferred_run", 1),
    "double-spend": ("case !f.source_unspent || !f.nonce_unspent:", "case !f.nonce_unspent:", "successor_race_run", 4),
    "changed-host": ('return pinned != "" && pinned == current', 'return pinned != ""', "successor_host_run", 2),
    "entry-zero": ('expected != "" && expected == presented && compose',
                   'expected != "" && compose', "successor_entry_run", 5),
    "uncertain-reissue": ("return !spent && !uncertain", "return true", "successor_unknown_run", 4),
}
SUCCESSOR_SOURCE = "odin/taskcommand/run_successor.odin"
SUCCESSOR_STALE_MUTANT = ("return lease_stop(f.lease)",
    "live := f.lease; live.unexpired = true; return lease_stop(live)", "successor_expired_run", 6)


def custody_replay(binary, path, log):
    states = json.loads(path.read_text())["states"]
    need(bool(states), f"{path.name}: empty custody witness")

    def shown(v):
        if isinstance(v, bool):
            return str(int(v))
        return v["#bigint"] if isinstance(v, dict) else str(v)

    lines = "custody\n" + "".join(" ".join(shown(s["inp"][k]) for k in ("op", "slot", "ticket", "flag")) + "\n"
                                  for s in states)
    started = time.monotonic()
    try:
        done = subprocess.run([str(binary)], input=lines, capture_output=True, text=True, timeout=300)
        status, stdout, stderr = done.returncode, done.stdout, done.stderr
    except subprocess.TimeoutExpired as exc:
        status = 124
        stdout, stderr = ((raw or b"").decode("utf-8", "replace") for raw in (exc.stdout, exc.stderr))
    except OSError as exc:
        status, stdout, stderr = 127, "", str(exc)
    log.write_text(f"{binary} < {path}\n{lines}\n{stdout}{stderr}\nexit status: {status}\n"
                   f"elapsed seconds: {time.monotonic() - started:.6f}\n")
    actual = stdout.splitlines()
    need(status == 0 and len(actual) == len(states), f"{path.name}: incomplete replay, {log}")
    for index, (state, got) in enumerate(zip(states, actual)):
        w = state["w"]
        expected = [w[k][attr] for k in ("a", "b") for attr in ("phase", "ticket")]
        expected += [w[k] for k in ("last", "closed", "allowed", "starts", "messages", "reports",
                                    "version", "fence", "expired", "cancelled", "current", "disposition")]
        successor = state.get("s")
        if successor is None:
            got = got.split(" | ", 1)[0]
        else:
            expected += ["|"] + [successor[key] for key in ("permitA", "permitB", "winner", "phase", "closed",
                "spent", "claim", "expired", "entries", "accepted", "sends", "version", "fence", "allowed")]
        want = " ".join(map(shown, expected))
        if got != want:
            with log.open("a") as out:
                print(f"{path.name} state {index}: got {got}, expected {want}", file=out)
            return index
    return None


def check_custody_replay(run, traces, mutant_tree, replay, evidence, faults):
    run("quint-custody-check", [".raven/raven", "quint", "check", CUSTODY_MODEL])
    directed = traces("custody-directed", ["test", CUSTODY_MODEL, "--backend", "rust", "--match", "_run$",
                                           "--seed", str(SEEDS[0])])
    witnesses = {path.name.rsplit("-", 1)[0]: path for path in directed}
    named = set(re.findall(r"(?m)^ *run (\w+_run) =", (ROOT / CUSTODY_MODEL).read_text()))
    need(set(witnesses) == named and len(witnesses) == len(directed), "incorrect directed custody inventory")
    seeded = traces("custody-seeded", ["run", CUSTODY_MODEL, "--backend", "rust", "--invariant", "safe",
                                        "--seed", str(SEEDS[1]), "--max-samples", "50", "--max-steps", "40",
                                        "--n-traces", "50"])
    need(len(seeded) == 50, "custody seed must export 50 traces")
    for path in directed + seeded:
        log = evidence / f"custody-{path.parent.name}-{path.stem}.log"
        need(custody_replay(replay, path, log) is None, f"production custody diverged, log {log}")
    minimal = ROOT / "tests/task_command/custody_regressions/early-send.itf.json"
    need(custody_replay(replay, minimal, evidence / "custody-minimized-early-send.log") is None,
         "minimal early-send regression failed")
    if not faults:
        for regression in sorted(minimal.parent.glob("successor-*.itf.json")):
            log = evidence / f"{regression.stem}-minimized-clean.log"
            need(custody_replay(replay, regression, log) is None, f"minimal trace failed, log {log}")
        print(f"Work custody passed: {len(directed)} directed and {len(seeded)} seeded traces")
        return
    variants = [(CUSTODY_SOURCE, name, mutant) for name, mutant in CUSTODY_MUTANTS.items()]
    variants += [(SUCCESSOR_SOURCE, name, mutant) for name, mutant in SUCCESSOR_MUTANTS.items()]
    variants.append((RUN_DECIDE, "successor-expired-publication", SUCCESSOR_STALE_MUTANT))
    restored_witnesses = set()
    for path, name, (old, replacement, witness, index) in variants:
        tree = mutant_tree(name, "run_replay")
        source = tree / path
        original = source.read_bytes()
        text = original.decode()
        need(text.count(old) == 1, f"custody mutant {name} source changed")
        source.write_text(text.replace(old, replacement))
        binary = tree / "replay-bin"
        try:
            run(f"custody-mutant-build-{name}", ["odin", "build", tree / "tests/task_command/run_replay",
                                               *check_modes.plain(), f"-out:{binary}"])
        finally:
            source.write_bytes(original)
        need(source.read_bytes() == original, f"custody mutant {name} source was not restored")
        log = evidence / f"custody-mutant-{name}.log"
        need(custody_replay(binary, witnesses[witness], log) == index,
             f"custody mutant {name} did not first diverge at state {index}, log {log}")
        if name == "early-send":
            minimal_log = evidence / "custody-minimized-early-send-mutant.log"
            need(custody_replay(binary, minimal, minimal_log) == 2, f"minimal mutant survived, log {minimal_log}")
            restored = evidence / "custody-minimized-early-send-restored.log"
            need(custody_replay(replay, minimal, restored) is None, f"minimal trace failed, log {restored}")
        if name in SUCCESSOR_MUTANTS or name == "successor-expired-publication":
            fixture = name if name.startswith("successor-") else f"successor-{name}"
            regression = minimal.with_name(f"{fixture}.itf.json")
            negative = evidence / f"{fixture}-minimized-negative.log"
            restored = evidence / f"{fixture}-minimized-restored.log"
            need(custody_replay(binary, regression, negative) == index, f"minimal mutant survived, log {negative}")
            need(custody_replay(replay, regression, restored) is None, f"minimal trace failed, log {restored}")

        restore = evidence / f"custody-restored-{name}.log"
        need(custody_replay(replay, witnesses[witness], restore) is None, f"custody recovery diverged, log {restore}")
        restored_witnesses.add(witness)
    for witness in sorted(named - restored_witnesses):
        restore = evidence / f"custody-restored-{witness}.log"
        need(custody_replay(replay, witnesses[witness], restore) is None, f"custody recovery diverged, log {restore}")
    print(f"Work custody passed: {len(directed)} directed and {len(seeded)} seeded traces, {len(variants)} mutants")


def need(cond, message):
    if not cond:
        raise SystemExit(f"task command check failed: {message}")


VERSION_STEP = "version := s.version + 1 }"
RUN_FENCE_STEP = "fence := s.fence + 1, leaseHeld := true }"


def main():
    faults = fault_controls.wanted("verify:task-command-parity", [
        ("Lean command version", PROOF, VERSION_STEP),
        ("Lean run fence", RUN_PROOF, RUN_FENCE_STEP),
        ("command fence", DECIDE, GUARD),
        ("run lease", RUN_DECIDE, RUN_GUARD),
        ("selector admission", SELECT_SOURCE, SELECT_GUARD),
        ("successor expired publication", RUN_DECIDE, SUCCESSOR_STALE_MUTANT[0]),
        *((f"custody {name}", CUSTODY_SOURCE, row[0]) for name, row in CUSTODY_MUTANTS.items()),
        *((f"successor {name}", SUCCESSOR_SOURCE, row[0]) for name, row in SUCCESSOR_MUTANTS.items()),
    ])
    os.chdir(ROOT)
    need(bool(os.environ.get("RAVEN_RUN_DIR")), "run through .raven/raven builds run")
    work = Path(os.environ["RAVEN_RUN_DIR"]).resolve() / "task-command"
    work.mkdir(mode=0o700)
    # Raven reclaims successful scratch. Retain the complete commands, exit
    # statuses and replay witnesses separately from binaries and private stores.
    evidence = Path(tempfile.mkdtemp(prefix="task-command-evidence.", dir=ROOT / ".raven")).resolve()
    print(f"Logs: {evidence}", flush=True)
    scratch = work / "tmp"
    scratch.mkdir(mode=0o700)
    env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))

    def run(name, argv, expect_fail=False):
        done = subprocess.run([str(a) for a in argv], cwd=ROOT, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, errors="backslashreplace", timeout=1800)
        log = evidence / f"{name}.log"
        log.write_text(repr([str(a) for a in argv]) + "\n" + done.stdout + f"\nexit status: {done.returncode}\n", encoding="utf-8")
        passed = done.returncode != 0 if expect_fail else done.returncode == 0
        need(passed, f"{name} exited {done.returncode}, log {log}\n{done.stdout[-3000:]}")
        return done.stdout

    deps = [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/deps.py"]
    run("deps-pure", [*deps, "odin/taskcommand", "--require", "odin/datastep", "--forbid", "odin/cmd", "--forbid", "odin/runstore",
                      "--forbid", "odin/taskreconcile", "--forbid", "vendor"])
    run("deps-local", [*deps, "odin/taskreconcile/local", "--require", "odin/taskcommand", "--forbid", "odin/cmd"])
    run("deps-host", [*deps, "odin/cmd/noko", "--require", "odin/taskcommand", "--require", "odin/taskreconcile/local"])
    run("deps-replay", [*deps, "tests/task_command/replay", "--require", "odin/taskcommand",
                        "--forbid", "odin/taskreconcile", "--forbid", "odin/cmd"])

    text = (ROOT / PROOF).read_text()
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        need(re.search(r"\b" + banned + r"\b", text) is None, "proof uses " + banned)
    run("lean", [".raven/raven", "lean", "prove", PROOF])
    if faults:
        step = VERSION_STEP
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
        out = evidence / label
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
        corpus = traces(f"seed-{seed}", ["run", MODEL, "--backend", "rust", "--invariant", "safe",
                                           "--max-samples", "50", "--max-steps", "30", "--seed", str(seed),
                                           "--n-traces", "50"])
        need(len(corpus) == 50, f"seed-{seed} must export 50 traces")
        seeded += corpus

    def shown(v):
        if isinstance(v, bool):
            return "1" if v else "0"
        return v["#bigint"] if isinstance(v, dict) else str(v)

    def diverges(binary, path, observed=OBSERVED, log=None):
        """The first differing state index and a description, or None."""
        states = json.loads(path.read_text())["states"]
        lines = "".join(f"{s['inp']['op']}\n" for s in states)
        done = subprocess.run([str(binary)], input=lines, capture_output=True, text=True, timeout=300)
        if log:
            log.write_text(f"{binary} < {path}\n{lines}\n{done.stdout}{done.stderr}"
                           f"exit status: {done.returncode}\n", encoding="utf-8")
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

    def mutant_tree(name, runner):
        tree = work / name
        for package in ("taskcommand", "datastep"):
            relative = Path("odin") / package
            shutil.copytree(ROOT / relative, tree / relative, ignore=shutil.ignore_patterns("proofs", "*_test.odin"))
        relative = Path("tests/task_command") / runner
        shutil.copytree(ROOT / relative, tree / relative)
        return tree

    if faults:
        tree = mutant_tree("mutant", "replay")
        source = tree / DECIDE
        body = source.read_text()
        need(body.count(GUARD) == 1, "the fence mutant no longer matches the source")
        source.write_text(body.replace(GUARD, ""))
        binary = tree / "replay-bin"
        run("mutant-build", ["odin", "build", tree / "tests/task_command/replay", *check_modes.plain(), f"-out:{binary}"])
        witness = [p for p in directed if p.name.startswith(PREDICTED[0])]
        need(bool(witness), "the predicted witness is missing")
        bad = diverges(binary, witness[0], log=evidence / "mutant-replay.log")
        need(bad is not None and bad[0] == PREDICTED[1], f"the fence mutant did not fail as predicted: {bad}")

    run("deps-run-replay", [*deps, "tests/task_command/run_replay", "--require", "odin/taskcommand",
                            "--forbid", "odin/taskreconcile", "--forbid", "odin/cmd"])
    proof = (ROOT / RUN_PROOF).read_text()
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        need(re.search(r"\b" + banned + r"\b", proof) is None, "run proof uses " + banned)
    run("lean-run", [".raven/raven", "lean", "prove", RUN_PROOF])
    if faults:
        advance = RUN_FENCE_STEP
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
        corpus = traces(f"run-seed-{seed}", ["run", RUN_MODEL, "--backend", "rust", "--invariant", "safe",
                                           "--max-samples", "50", "--max-steps", "30", "--seed", str(seed),
                                           "--n-traces", "50"])
        need(len(corpus) == 50, f"run-seed-{seed} must export 50 traces")
        run_seeded += corpus
    run_replays = {}
    for mode in check_modes.select(("none", "speed")):
        replay = work / f"run-replay-{mode}"
        run_replays[mode] = replay
        run(f"run-replay-build-{mode}", ["odin", "build", "tests/task_command/run_replay", "-vet", f"-o:{mode}",
                                         f"-out:{replay}"])
        for path in run_directed + run_seeded:
            bad = diverges(replay, path, RUN_OBSERVED)
            need(bad is None, bad and bad[1])

    if faults:
        tree = mutant_tree("run-mutant", "run_replay")
        source = tree / RUN_DECIDE
        body = source.read_text()
        need(body.count(RUN_GUARD) == 1, "the lease mutant no longer matches the source")
        source.write_text(body.replace(RUN_GUARD, ""))
        binary = tree / "replay-bin"
        run("run-mutant-build", ["odin", "build", tree / "tests/task_command/run_replay", *check_modes.plain(), f"-out:{binary}"])
        witness = [p for p in run_directed if p.name.startswith(RUN_PREDICTED[0])]
        need(bool(witness), "the predicted run witness is missing")
        bad = diverges(binary, witness[0], RUN_OBSERVED, evidence / "run-mutant-replay.log")
        need(bad is not None and bad[0] == RUN_PREDICTED[1], f"the lease mutant did not fail as predicted: {bad}")

        tree = mutant_tree("selector-mutant", "run_replay")
        source = tree / SELECT_SOURCE
        healthy = (ROOT / SELECT_SOURCE).read_bytes()
        body = source.read_text()
        need(body.count(SELECT_GUARD) == 1, "the selector mutant no longer matches the source")
        source.write_text(body.replace(SELECT_GUARD, SELECT_BYPASS))
        binary = tree / "replay-bin"
        run("selector-mutant-build",
            ["odin", "build", tree / "tests/task_command/run_replay", *check_modes.plain(), f"-out:{binary}"])
        witness = [p for p in run_directed if p.name.startswith(SELECT_PREDICTED[0])]
        need(bool(witness), "the predicted selector witness is missing")
        clean_log = evidence / "selector-replay.log"
        bad = diverges(replay, witness[0], RUN_OBSERVED, clean_log)
        need(bad is None, bad and bad[1])
        mutant_log = evidence / "selector-mutant-replay.log"
        bad = diverges(binary, witness[0], RUN_OBSERVED, mutant_log)
        need(bad is not None and bad[0] == SELECT_PREDICTED[1], f"selector mutant diverged at the wrong state: {bad}")
        with mutant_log.open("a") as log:
            print(bad[1], file=log)
        need((ROOT / SELECT_SOURCE).read_bytes() == healthy, "the selector mutant changed production")

    check_custody_replay(run, traces, mutant_tree, replay, evidence, faults)

    binaries = []
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"noko-{mode}"
        run(f"build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,taskcommand,reconcilestore", f"-o:{mode}", f"-out:{binary}"])
        binaries.append(binary)
    print(run("process", [sys.executable, "-B", "tests/task_command/process.py", work / "process", *binaries]))
    print(run("selector-process", [sys.executable, "-B", "tests/task_command/data_process.py",
                                   work / "selector-process", *binaries]))
    probe = work / "data-pin-probe"
    run("data-pin-probe-build", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main",
                                check_modes.tool(), "-define:NOKO_CATALOG_DURABILITY_PROBE=true", f"-out:{probe}"])
    print(run("data-pin-drift", [sys.executable, "-B", "tests/task_command/data_process.py",
                                 work / "data-pin-drift", "--pin-probe", probe]))
    for mode, replay in run_replays.items():
        run(f"custody-native-controls-{mode}", [sys.executable, "-B", "tests/task_command/custody_native.py",
                                                replay, evidence / f"custody-native-{mode}"])
    if faults:
        print(f"task command passed: {len(directed) + len(run_directed)} directed and "
              f"{len(seeded) + len(run_seeded)} seeded traces, 3 mutants")
    else:
        print(f"task command passed: {len(directed) + len(run_directed)} directed and "
              f"{len(seeded) + len(run_seeded)} seeded traces")


if __name__ == "__main__":
    main()
