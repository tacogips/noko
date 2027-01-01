#!/usr/bin/env python3
"""Gate for odin/instances.

Run through `.raven/raven builds run -- python -B odin/instances/check.py` so
RAVEN_RUN_DIR names private scratch. TMPDIR must be a private run directory.
Stages: package boundaries, public consumer and private symbol control, Lean,
native tests with exact counts, Quint witnesses and simulation, ITF replay
through the production decision, mutation controls and the real executables.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.append(str(ROOT / "tests"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import mutant_tests  # noqa: E402
import native_tests  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "instances-check"
RUN.mkdir()
TRACES = RUN / "traces"
TRACES.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COUNTER = [0]

NAMED = ["lifecycle", "already_exists", "not_found", "stale_denial", "full_store", "full_reuse", "isolation",
         "race_fresh_first", "race_stale_first", "tombstone"]
# Each mutant and the witness that must expose it.
MUTANTS = {"scope": "isolation", "stale": "stale_denial", "reset": "tombstone", "denied": "stale_denial"}

faults = fault_controls.wanted("verify:workflow-instances", fault_controls.defines(
    "WI_MUTANT", MUTANTS, "odin/instances/replay"))

HOST_TESTS = ["instance_admitted_requests_dispatch_once", "instance_domain_failures_carry_a_stable_reason",
              "instance_rejected_requests_never_enter_the_domain", "instance_parse_accepts_only_the_documented_order",
              "instance_optional_null_arguments_are_omitted", "instance_historical_inputs_share_the_decoder"]
DECISION_TESTS = ["create_rename_delete_recreate_advances_once", "refusals_leave_the_record_unchanged",
                  "capacity_and_revision_bounds", "key_equality_uses_every_part",
                  "environment_merge_keeps_omitted_names", "environment_refusals_return_nothing",
                  "amend_refuses_rebinding_before_merging", "implicit_expectation_selects_the_prior_revision"]
SERVICE_TESTS = ["lifecycle_binds_the_admitted_plan", "partitions_are_independent_and_pages_are_bytewise",
                 "admission_refusals_leave_the_image_unchanged", "corrupt_and_unsafe_stores_fail_closed",
                 "publication_faults_keep_a_complete_image", "allocation_failures_return_no_partial_owner",
                 "capacity_counts_deleted_keys", "public_inputs_are_bounded",
                 "structured_patches_keep_omitted_members", "version_one_images_convert_on_write",
                 "names_projection_is_locked_and_value_free", "version_one_images_upgrade_on_selection",
                 "execution_publication_faults_keep_a_complete_image", "execution_allocation_failures_publish_nothing",
                 "configuration_patches_persist_and_project_only_keys",
                 "configuration_refuses_unknown_and_unbounded_members",
                 "configuration_bounds_refuse_the_merged_document_unchanged",
                 "configuration_allocation_failures_return_no_partial_owner",
                 "configuration_publication_faults_keep_a_complete_image",
                 "configuration_enforces_historical_nested_rules",
                 "configuration_refuses_corrupt_stored_documents",
                 "rebind_refuses_active_execution_and_keeps_history",
                 "execution_history_is_compacted_to_the_listed_rows",
                 "agent_definitions_are_admitted_without_dependencies", "key_view_carries_the_configuration",
                 "selected_sources_are_bounded",
                 "a_view_is_one_coherent_image"]


def run(label, cmd, expect=(0,), timeout=1800):
    """Run to exit, keep the complete log and report its path and status."""
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    text = out.decode("utf-8", "replace")
    if not ok:
        print(text[-6000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, text


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundaries, the public consumer and the private symbol control.
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/instances", "--require", "odin/runtimesession",
                  "--require", "odin/operator"])
run("deps-service", ["python", "-B", DEPS, "odin/instances", "--require", "odin/instances/decision",
                     "--require", "odin/flowplan", "--forbid", "odin/cmd", "--forbid", "odin/adapter",
                     "--forbid", "odin/runhost", "--forbid", "vendor/miko", "--forbid", "vendor/odin-graphql"])
run("deps-decision", ["python", "-B", DEPS, "odin/instances/decision", "--forbid", "odin/flowplan",
                      "--forbid", "odin/cmd", "--forbid", "vendor"])
run("consumer", ["odin", "run", "tests/instances/consumer", *check_modes.plain(), "-vet", "-vet-packages:main", f"-out:{RUN}/consumer"])
ok, out = run("private-symbol", ["odin", "check", "tests/instances/negative"], expect=(1,))
require(ok and "publish" in out, "the private symbol control did not fail on publish")

# 2. Lean, with no holes or added axioms.
proof = (ROOT / "odin/instances/proofs/Instances.lean").read_text()
require(re.search(r"\b(sorry|admit|native_decide)\b|^\s*axiom\b", proof, re.M) is None, "the proof has a hole or axiom")
run("lean", [".raven/raven", "lean", "prove", "odin/instances/proofs/Instances.lean"])

# 3. Native tests in both modes with exact names and counts, then the binaries.


def checked(label, cmd):
    ok, out = run(label, cmd)
    if not ok:
        raise native_tests.Rejected(f"{label} failed")
    return out


broken = mutant_tests.selection_controls()
require(not broken, f"selection controls: {broken}")
suites = native_tests.Binaries(RUN, checked)
binaries = []
for mode in check_modes.select(("none", "speed")):
    for label, package, prefix, names, vet in (
            ("decision", "odin/instances/decision", "instancedecision", DECISION_TESTS, "instancedecision"),
            ("service", "odin/instances", "instances", SERVICE_TESTS, "instances,instancedecision"),
            ("host", "odin/cmd/noko", "main", HOST_TESTS, "main")):
        flags = ["-vet", f"-vet-packages:{vet}", f"-o:{mode}", "-define:ODIN_TEST_THREADS=1",
                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
        # One binary for each package, mode and flags; the names are selected
        # when it runs and each must be recorded as run and successful.
        try:
            suites.select(f"unit-{label}-{mode}", package, flags, [f"{prefix}.{n}" for n in names])
        except native_tests.Rejected as error:
            require(False, f"unit-{label}-{mode}: {str(error).splitlines()[0]}")
    binary = RUN / f"noko-{mode}"
    ok, _ = run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                                       "-vet-packages:main,instances,instancedecision", f"-o:{mode}", f"-out:{binary}"])
    if ok:
        binaries.append(binary)

# 4. Model: typecheck, witnesses, invariant and simulation.
spec = "odin/instances/model.qnt"
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust",
                         "--seed=12345", "--out-itf", f"{TRACES}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000",
                        "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "30", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")


# 5. Replay through production, then the mutation controls.
def build(label, *defines):
    exe = RUN / label
    ok, _ = run(f"build-{label}", ["odin", "build", "odin/instances/replay", "-vet",
                                   "-vet-packages:main,instancedecision",
                                   "-custom-attribute:raven_checked,raven_wrap", *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe if ok else None


exe = build("replay")
if exe:
    named = [TRACES / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named witness trace is missing")
    require(len(list(TRACES.glob("*_run.itf.json"))) == len(NAMED), f"the witness count is not exactly {len(NAMED)}")
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])
    if faults:
        for mutant, witness in MUTANTS.items():
            mutated = build(f"mutant-{mutant}", f"-define:WI_MUTANT={mutant}")
            if mutated:
                ok, out = run(f"mutant-{mutant}", [mutated, TRACES / f"{witness}_run.itf.json"], expect=(1,))
                require(ok and "STATE_MISMATCH" in out, f"mutant {mutant} was not rejected at {witness}")

# 6. Real executables over private stores and loopback.
if require(len(binaries) == len(check_modes.select(("none", "speed"))), "every selected build is required"):
    run("acceptance", ["python", "-B", "tests/instances/check.py", *binaries])

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\ninstances gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
