#!/usr/bin/env python3
"""Gate for the historical GraphQL instance callers.

Run by `verify:instance-graphql-legacy` through `.raven/raven builds run` so
RAVEN_RUN_DIR names private scratch, with TMPDIR set to a private run
directory. Stages: package boundaries, Lean, counted native tests in checked
and speed modes, Quint witnesses and invariant, production replay with a stale
bypass mutant, and the process journey against both real binaries. Every stage
is a foreground command with a complete log.
"""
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
sys.path.insert(0, str(ROOT / "tests"))
from private_scratch import private_scratch  # noqa: E402

HERE = "tests/instance_graphql_legacy"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = f"{HERE}/legacy.qnt"
PROOF = f"{HERE}/Legacy.lean"
REPLAY = f"{HERE}/replay"
MODES = check_modes.select({"checked": "-debug", "speed": "-o:speed"})
VET_PACKAGES = "-vet-packages:main,instances,instancedecision"
# package path -> (package name, vet packages, tests)
TESTS = {
    "odin/instances/decision": ("instancedecision", "instancedecision",
                                ["implicit_expectation_selects_the_prior_revision"]),
    "odin/instances": ("instances", "instances,instancedecision",
                       ["configuration_patches_persist_and_project_only_keys",
                        "configuration_refuses_unknown_and_unbounded_members",
                        "configuration_bounds_refuse_the_merged_document_unchanged",
                        "configuration_allocation_failures_return_no_partial_owner",
                        "configuration_publication_faults_keep_a_complete_image",
                        "configuration_enforces_historical_nested_rules",
                        "configuration_refuses_corrupt_stored_documents",
                        "rebind_refuses_active_execution_and_keeps_history"]),
    "odin/cmd/noko": ("main", "main", ["web_instance_grant_refuses_partial_and_mismatched_launches",
                                       "web_instance_admission_refuses_ungranted_selectors_without_io"]),
}
RUNS = ["journey", "partitions", "stale", "refusals"]
DECISION = "odin/instances/decision"
STALE_CHECK = "\tif expected != prior.revision { return next, .Stale, .None }\n"
STALE_BYPASS = "\t_ = expected\n"
# The third state of stale_run is the refused explicit update.
STALE_FAILURE = ("step 2 action request kind STATE_MISMATCH", "field why: expected Stale actual None")


def stale_copy(scratch):
    """Copy the replay and the production decision, then remove its stale check.

    The copy keeps the repository layout so the unmodified replay imports the
    mutated decision. Returns the copied replay package.
    """
    shutil.copytree(ROOT / REPLAY, scratch / REPLAY)
    shutil.copytree(ROOT / DECISION, scratch / DECISION, ignore=shutil.ignore_patterns("*_test.odin"))
    shutil.copytree(ROOT / "vendor/raven/quint-odin", scratch / "vendor/raven/quint-odin")
    target = scratch / DECISION / "decision.odin"
    source = target.read_text()
    if source.count(STALE_CHECK) != 1:
        sys.exit("the production stale check is not the single expected line")
    target.write_text(source.replace(STALE_CHECK, STALE_BYPASS))
    return scratch / REPLAY


def main():
    faults = fault_controls.wanted("verify:instance-graphql-legacy", [
        ("stale decision", ROOT / DECISION / "decision.odin", STALE_CHECK),
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="instancelegacy.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="instance-graphql-legacy-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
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
            print(text[-6000:])
            sys.exit(1)
        return text

    run("deps-service", ["python", "-B", DEPS, "odin/instances", "--require", "odin/instances/decision",
                         "--forbid", "odin/cmd", "--forbid", "odin/catalog", "--forbid", "vendor/odin-graphql"])
    run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/instances",
                      "--require", "odin/catalog"])

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"--[^\n]*", "", (ROOT / PROOF).read_text())
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for path, (package, vet, names) in TESTS.items():
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            text = run(f"test-{package}-{mode}",
                       ["odin", "test", path, "-vet", f"-vet-packages:{vet}", option, "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                        f"-out:{work}/{package}-{mode}"])
            if not re.search(rf"Finished {len(names)} tests?\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=legacy", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=legacy", "--invariant=safe", "--max-samples=1000",
                            "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses])
    if faults:
        mutant = work / "replay-mutant"
        run("mutant-build", ["odin", "build", stale_copy(work / "stale-decision"), *check_modes.plain(), f"-out:{mutant}"])
        output = run("mutant", [mutant, traces / "stale_run.itf.json"], fails=True)
        if any(text not in output for text in STALE_FAILURE):
            sys.exit("the stale bypass mutant did not fail at the expected state comparison")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", VET_PACKAGES, option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = private_scratch(work)
    print(run("journey", ["python", "-B", f"{HERE}/journey.py", fixtures, *binaries]), end="")
    print("instance-graphql-legacy gate ok; logs", logs)


if __name__ == "__main__":
    main()
