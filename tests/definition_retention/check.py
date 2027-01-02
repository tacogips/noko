#!/usr/bin/env python3
"""Gate for local definition prune and purge-history.

Run by `mise run verify:definition-edits` after the edit gate, whose fixture,
process and proof helpers it reuses. Every history is built through the public
CLI and catalog API. Loopback only, synthetic data.
"""
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
from contextlib import ExitStack
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

_spec = importlib.util.spec_from_file_location(
    "definition_edit_gate", Path(__file__).resolve().parents[1] / "definition_edits" / "check.py")
edits = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(edits)

ROOT, RUN, require, run = edits.ROOT, edits.RUN, edits.require, edits.run
request_id, document = edits.request_id, edits.document
PRIVATE = ("plan_retention", "publish_retention", "apply_recorded_retention", "fence_retention", "check_fence")
sys.path.append(str(ROOT / "tests"))
from workflow_process import ScriptedTests, test_build, test_launches, test_run  # noqa: E402
sys.path.append(str(ROOT / "tests" / "web_editor"))
from judgments import Verdicts, one_summary, unit_controls  # noqa: E402

# package, the tests selected at run time (none selects all), the exact count
SUITES = (("odin/definitionretention", (), 4),
          ("odin/catalog", tuple("catalog." + n for n in (
              "retention_prune_keeps_base_cursor_and_recent_entries",
              "retention_purge_removes_redo_and_refuses_without_effects",
              "retention_batch_selects_active_workflows_atomically",
              "retention_allocation_failure_writes_nothing",
              "retention_after_ordinary_restore_sees_only_the_fresh_branch",
              "retention_batch_skips_consolidated_sources",
              "retention_keep_bounds_hold_past_nine_versions",
              "retention_respects_selections_and_current_grants",
              "retention_damaged_history_fails_closed")), 9))


def boundaries():
    run("deps-retention", ["python", "-B", edits.DEPS, "odin/definitionretention", "--forbid", "odin/catalog",
                           "--forbid", "odin/flowplan", "--forbid", "odin/cmd", "--forbid", "vendor"])
    run("deps-retention-catalog", ["python", "-B", edits.DEPS, "odin/catalog", "--require",
                                   "odin/definitionretention", "--forbid", "odin/cmd"])
    run("deps-retention-replay", ["python", "-B", edits.DEPS, "tests/definition_retention/replay", "--require",
                                  "odin/definitionretention", "--forbid", "odin/catalog", "--forbid", "odin/cmd"])
    out = run("probe-retention-private", ["odin", "check", "tests/definition_retention/probe_private",
                                          "-max-error-count:20"], expect=(1,))
    for name in PRIVATE:
        require(f"'{name}' is not exported by 'catalog'" in out, f"private name {name} was not refused")


def unit(run=run, root=RUN):
    for mode in check_modes.select(("none", "speed")):
        for package, names, count in SUITES:
            label = f"retention-unit-{Path(package).name}-{mode}"
            test_build(run, f"build-{label}", package, root / label, ["-vet", f"-o:{mode}", *edits.MEMORY])
            text, _ = test_run(run, label, root / label, names, count)
            require(one_summary(text, count), f"{label} did not run exactly {count} tests")


def check_units():
    """The unit stage launches the listed tests and refuses what it must, before
    anything is compiled."""
    modes = check_modes.select(("none", "speed"))
    labels = [f"retention-unit-{Path(package).name}-{mode}" for mode in modes for package, _, _ in SUITES]
    counts = {f"retention-unit-definitionretention-{mode}": 4 for mode in modes}

    def scripted(**faults):
        return Verdicts(ScriptedTests(require, counts, **faults))

    expected = {(package, f"-o:{mode}"): [names] for mode in modes for package, names, _ in SUITES}
    require([count for _, _, count in SUITES] == [4, 9] and
            all(not names or len(names) == count for _, names, count in SUITES), "the suite counts changed")
    unit_controls(require, lambda run: unit(run, RUN / "controls-retention"), scripted, expected, test_launches,
                  labels)


def model():
    faults = fault_controls.wanted("verify:definition-edits", fault_controls.defines(
        "DEFINITION_RETENTION_MUTANT", ("unprotected_cursor",), "odin/definitionretention"))
    spec = "tests/definition_retention/Retention.qnt"
    witnesses = ["pinned_history", "redo_removal", "exact_retry", "failure", "late_batch"]
    traces = RUN / "retention-traces"
    traces.mkdir()
    run("retention-quint-check", [".raven/raven", "quint", "check", spec])
    run("retention-quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust",
                                      "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("retention-quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000",
                                      "--max-steps=10", "--seed=12345", "--backend", "rust", "--verbosity=1"])
    named = [traces / f"{w}_run.itf.json" for w in witnesses]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the retention witness traces are not exactly the named set")
    replay = RUN / "retention-replay"
    run("retention-replay-build", ["odin", "build", "tests/definition_retention/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("retention-replay", [replay, *named])
    if faults:
        mutant = RUN / "retention-mutant"
        run("retention-mutant-build", ["odin", "build", "tests/definition_retention/replay", *check_modes.plain(),
                                       "-define:DEFINITION_RETENTION_MUTANT=unprotected_cursor", f"-out:{mutant}"])
        out = run("retention-mutant", [mutant, traces / "redo_removal_run.itf.json"], expect=(1,))
        require("step=4 field=removed" in out, "the cursor mutant did not diverge at step 4 on the removal")


# -- processes --------------------------------------------------------------

def call(f, *args, expect=0):
    p = subprocess.run([f.binary, "workflow", "definition", *args], cwd=f.job / "cwd", env=f.env,
                       pass_fds=f.fds, capture_output=True, timeout=60)
    require(p.returncode == expect, f"{args[:3]} exit {p.returncode} want {expect}: {p.stderr[:600]!r}")
    if expect:
        require(not p.stdout, f"{args[:3]} printed a partial reply")
    return p.stdout, p.stderr


def preview(f, *args):
    out, err = call(f, *args, "--dry-run", "--output", "json")
    words = err.split()
    require(len(words) == 2 and words[0] == b"plan" and len(words[1]) == 64, f"plan line {err!r}")
    return json.loads(out), words[1].decode()


def inventory(f):
    return {name: sorted((p.name, p.stat().st_size) for p in (f.job / name).iterdir())
            for name in ("config", "store")}


def build_history(f):
    """demo ends at version 2 with one redo entry, other at its base with one."""
    f.call("catalog", "init")
    f.import_workflow("demo", document("demo", "a"))
    f.import_workflow("other", document("other", "x"))
    f.edit("update-prompt", "demo", 1, 1, 1, "--node", "n", "--text", "b")
    f.edit("update-prompt", "demo", 2, 2, 2, "--node", "n", "--text", "c")
    f.edit("undo", "demo", 3, 3, 3)
    f.edit("update-prompt", "other", 1, 1, 4, "--node", "n", "--text", "y")
    f.edit("undo", "other", 2, 2, 5)


def scenario(binary, consumer, stack):
    f = edits.Fixture(binary, consumer, stack)
    build_history(f)
    a, b = document("demo", "a"), document("demo", "b")

    # Previews and refusals change no row, no schema and no file.
    before, files = f.state(), inventory(f)
    single, _ = preview(f, "purge-history", "demo")
    require(single == {"dryRun": True, "removed": ["3"]}, f"single preview {single}")
    everything, plan = preview(f, "purge-history", "--all-workflows")
    require(everything == {"dryRun": True, "workflows": [
        {"result": {"dryRun": True, "removed": ["3"]}, "workflow": "demo"},
        {"result": {"dryRun": True, "removed": ["2"]}, "workflow": "other"}]}, f"batch preview {everything}")
    kept, _ = preview(f, "prune", "demo", "--keep", "3")
    require(kept == {"dryRun": True, "removed": []}, f"keep preview {kept}")
    out, _ = call(f, "purge-history", "demo", "--dry-run", "--output", "table")
    require(out == b'FIELD\tVALUE\ndryRun\ttrue\nremoved\t["3"]\n', f"table {out!r}")
    out, _ = call(f, "purge-history", "demo", "--dry-run")
    require(out == b'{\n  "dryRun": true,\n  "removed": [\n    "3"\n  ]\n}\n', f"pretty {out!r}")
    fences = ("--expected-version", "2", "--expected-revision", "4")
    apply = ("--yes", "--request-id", request_id(20))
    for args in (("purge-history", "demo"), ("purge-history", "demo", *apply),
                 ("purge-history", "demo", "--keep", "1", "--dry-run"),
                 ("purge-history", "demo", "--history-retention", "1", "--dry-run"),
                 ("purge-history", "demo", "--dry-run", "--yes"),
                 ("purge-history", "--all-workflows", *apply)):
        call(f, *args, expect=2)
    for args in (("purge-history", "absent", "--dry-run"),
                 ("purge-history", "demo", "--expected-version", "2", "--expected-revision", "3", *apply),
                 ("purge-history", "demo", *fences, "--expected-plan", "0" * 64, *apply)):
        call(f, *args, expect=1)
    require(f.state() == before and inventory(f) == files, "a preview or refusal wrote")

    # A changed workflow invalidates the whole batch plan.
    f.edit("update-prompt", "other", 1, 3, 6, "--node", "n", "--text", "z")
    f.edit("undo", "other", 4, 4, 7)
    changed = f.state()
    call(f, "purge-history", "--all-workflows", "--expected-plan", plan, *apply, expect=1)
    require(f.state() == changed, "a stale batch wrote")

    named = ("purge-history", "demo", *fences, *apply, "--output", "json")
    applied, _ = call(f, *named)
    require(json.loads(applied) == {"dryRun": False, "removed": ["3"]}, f"apply {applied!r}")
    require(f.current("demo") == (2, 5, b), "the selected version or bytes changed")
    rows = f.state()[1]
    require(sum(1 for r in rows["content"] if r[0] == "demo") == 5, "history content was erased")
    require(len(rows["retention_requests"]) == 1 and len(rows["retention_targets"]) == 1, "cleanup records")
    retried, _ = call(f, *named)
    require(retried == applied, "the exact retry differs")
    durable = f.state()
    call(f, *named, "--reason", "other", expect=1)
    f.call("definition", "redo", "demo", "--expected-version", "2", "--expected-revision", "5", "--dry-run",
           expect=1)
    # The key is claimed across definition operations too.
    f.edit("undo", "demo", 2, 5, 20, expect=1)
    require(f.state() == durable, "a retry or refusal wrote")

    # Navigate across the removed neighbor in both directions from a new process.
    require(json.loads(f.edit("undo", "demo", 2, 5, 8))["version"] == "1", "undo after cleanup")
    require(f.current("demo") == (1, 6, a), "undo readback")
    require(json.loads(f.edit("redo", "demo", 1, 6, 9))["version"] == "2", "redo after cleanup")

    everything, plan = preview(f, "purge-history", "--all-workflows")
    require([w["result"]["removed"] for w in everything["workflows"]] == [[], ["4"]], f"second {everything}")
    batch = ("purge-history", "--all-workflows", "--expected-plan", plan, "--yes", "--request-id", request_id(21),
             "--output", "json")
    out, _ = call(f, *batch)
    require(json.loads(out) == {"workflows": [
        {"result": {"dryRun": False, "removed": []}, "workflow": "demo"},
        {"result": {"dryRun": False, "removed": ["4"]}, "workflow": "other"}]}, f"batch apply {out!r}")
    require(call(f, *batch)[0] == out, "the batch retry differs")
    empty, _ = preview(f, "purge-history", "--all-workflows")
    require(all(w["result"]["removed"] == [] for w in empty["workflows"]), f"repeat {empty}")

    # Existing GraphQL reads, navigation and grants keep working.
    with edits.Listener(f, "--read") as server:
        edits.refused(edits.mutate(server, "undoWorkflowDefinition", 2, 7, 30, "{ version { versionId } }"),
                      "no author")
    with edits.Listener(f, "--read", "--source", "--author") as server:
        require(edits.version_of(server.post(edits.QUERY), "workflowDefinition") == (2, 7, b), "GraphQL read")
        undone = edits.version_of(edits.mutate(server, "undoWorkflowDefinition", 2, 7, 31),
                                  "undoWorkflowDefinition")
        require(undone == (1, 8, a), f"GraphQL undo {undone[:2]}")
        redone = edits.version_of(edits.mutate(server, "redoWorkflowDefinition", 1, 8, 32),
                                  "redoWorkflowDefinition")
        require(redone == (2, 9, b), f"GraphQL redo {redone[:2]}")
    f.call("catalog", "inspect", "demo")

    # Partial or unexplained records fail closed.
    for damage in ("DELETE FROM retention_removed", "DROP TABLE retention_removed",
                   "UPDATE retention_targets SET revision=revision+1"):
        copy = edits.Fixture(binary, consumer, stack)
        build_history(copy)
        call(copy, "purge-history", "demo", *fences, *apply)
        with sqlite3.connect(copy.job / "store" / "catalog.sqlite") as con:
            con.execute(damage)
        con.close()
        call(copy, "purge-history", "demo", "--dry-run", expect=1)


def interrupted(probe, binary, consumer, stack):
    """A cut after a real first write rolls back. A lost response replays once."""
    args = ("purge-history", "demo", "--expected-version", "2", "--expected-revision", "4", "--yes",
            "--request-id", request_id(20), "--output", "json")
    for point in ("apply-between-items-v1", "apply-before-commit-v1", "apply-after-commit-v1"):
        f = edits.Fixture(binary, consumer, stack)
        build_history(f)
        before = f.state()
        edits.durability_cut([probe, "workflow", "definition", *args], f.job / "cwd",
                             dict(f.env, NOKO_CATALOG_DURABILITY_TEST=point), f.fds, point)
        # A new process recovers any journal before readback.
        f.current("demo")
        require((f.state() != before) == (point == "apply-after-commit-v1"), f"{point} durable state")
        out, _ = call(f, *args)
        require(json.loads(out) == {"dryRun": False, "removed": ["3"]}, f"{point} retry {out!r}")
        require(f.current("demo")[:2] == (2, 5), f"{point} retry moved twice")
        require(len(f.state()[1]["retention_requests"]) == 1, f"{point} record count")


def processes():
    consumer = RUN / "retention-consumer"
    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        binary = RUN / f"retention-noko-{mode}"
        run(f"retention-build-noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                             "-vet-packages:main,definitionretention", *flags, f"-out:{binary}"])
        run(f"retention-build-consumer-{mode}", ["odin", "build", "tests/definition_edits/consumer", "-vet", *flags,
                                                 f"-out:{consumer}-{mode}"])
        with ExitStack() as stack:
            scenario(str(binary), f"{consumer}-{mode}", stack)
        print(f"retention scenario {mode}: ok", flush=True)
    probe = RUN / "retention-noko-durability"
    run("retention-build-probe", ["odin", "build", "odin/cmd/noko", *check_modes.plain(), "-define:NOKO_CATALOG_DURABILITY_PROBE=true",
                                  f"-out:{probe}"])
    with ExitStack() as stack:
        interrupted(str(probe), str(RUN / f"retention-noko-{check_modes.last('debug')}"), f"{consumer}-{check_modes.last('debug')}", stack)
    print("interrupted cleanup: ok", flush=True)


def main():
    os.chdir(ROOT)
    check_units()
    boundaries()
    edits.lean("odin/definitionretention/proofs/Retention.lean", "DefinitionRetention", 8)
    unit()
    model()
    processes()
    print(f"definition retention gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
