#!/usr/bin/env python3
"""Required native evidence for rerun checks that no CLI process can produce.

Run through `.raven/raven builds run -- python -B tests/rerun_evidence/native.py`
so RAVEN_RUN_DIR names private scratch. The coordinator runs this once, apart
from the process suite in processes.py.

Every check is a named test that must be reported as run and passed. A missing
name, a changed test count or a failed test fails the gate. Nothing is skipped
and no status other than 0 is accepted.

Covered here and never by the process suite
  * success followed by a failed replacement of one logical instance,
    downstream refusal naming the producer, and regeneration from it
  * stale parent completion against a live derived child
  * allocator tracking with bad memory fatal, allocation failure sweeps and the
    bound checks, in both optimization modes
  * the public consumer of runhost and rerunevidence, built and run in both modes

Standard library only. No network, no account, no provider.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
RAVEN_RUN = os.environ.get("RAVEN_RUN_DIR")
if not RAVEN_RUN:
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(RAVEN_RUN) / "rerun-native"
RUN.mkdir(parents=True, exist_ok=True)

ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODES = check_modes.select(("none", "speed"))

# Each name must appear in one package and be counted by `odin test`.
RUNHOST_REQUIRED = (
    "native_failed_replacement_blocks_downstream_and_regenerates_from_the_producer",
    "native_stale_parent_completion_is_refused_by_a_live_child",
    "selection_fold_lets_a_newer_failed_attempt_shadow_an_older_success",
    "selection_names_the_failed_producer_and_regenerates_from_it",
    "derive_allocation_failures_leave_no_child_and_no_leak",
    "derive_repeat_never_overwrites_or_relaunches_the_child",
    "derive_worker_child_regenerates_the_wave_with_fresh_calls",
    "derived_child_reopens_resumes_and_cancels_like_any_run",
)
PREFIX_REQUIRED = (
    "prefix_owner_measures_real_committed_closures_and_canonical_manifest",
    "prefix_guard_publishes_one_local_suffix_and_fences_expired_authority",
    "forged_ancestor_zero_dispatch",
    "prefix_verify_allocation_failures_release_the_chain",
)
EVIDENCE_REQUIRED = (
    "latest_failure_shadows_older_success",
    "one_bad_slot_refuses_whole_join_without_partial_carry",
    "depth_bound_is_checked",
    "imports_add_zero_executions",
)

FAILURES = []
COUNTER = [0]
FINISHED = re.compile(r"Finished (\d+) tests? in [^\n]*All tests were successful")


def run(label, cmd, cwd=ROOT, timeout=1800, env=None):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    text = out.decode("utf-8", "replace")
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code == 0
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, text, log


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def declared(package, names):
    """Every required name must be a real test of the package, so a rename or a
    deletion cannot turn the named run into an empty one."""
    text = "\n".join(p.read_text() for p in sorted(Path(package).glob("*_test.odin")))
    for name in names:
        require(re.search(rf"^{name} :: proc\(t: \^testing\.T\)", text, re.M) is not None,
                f"required test {name} is not declared in {package}")


def named_tests(label, package, pkg_name, names, mode, cwd, extra=(), env=None):
    selected = ",".join(f"{pkg_name}.{n}" for n in names)
    ok, out, log = run(f"{label}-{mode}", ["odin", "test", package, "-vet", *(["-debug"] if mode == "none" else []), f"-o:{mode}", *extra,
                                           "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                           f"-define:ODIN_TEST_NAMES={selected}", f"-out:{RUN}/{label}-{mode}"], cwd=cwd, env=env)
    m = FINISHED.search(out)
    require(ok and m is not None and int(m.group(1)) == len(names),
            f"{label}-{mode} did not finish exactly the {len(names)} named tests, log {log}")


# 1. The named tests exist.
declared("odin/runhost", RUNHOST_REQUIRED + PREFIX_REQUIRED)
declared("odin/rerunevidence", EVIDENCE_REQUIRED)

for mode in MODES:
    # 2. The pure carry decisions with allocator tracking and bad memory fatal.
    named_tests("evidence", str(ROOT / "odin/rerunevidence"), "rerunevidence", EVIDENCE_REQUIRED, mode, ROOT, (ATTR,))

    # 3. The production fold, the stale completion and the allocation sweeps run
    # inside a fixture that owns a private .raven directory for its stores.
    fixture = RUN / f"runhost-fixture-{mode}"
    (fixture / ".raven").mkdir(parents=True, exist_ok=True)
    named_tests("runhost", str(ROOT / "odin/runhost"), "runhost", RUNHOST_REQUIRED, mode, fixture)

    named_tests("verified-prefix", str(ROOT / "odin/runhost"), "runhost", PREFIX_REQUIRED, mode, fixture)

    if mode == "none":
        for sanitizer in ("address", "thread"):
            named_tests(f"verified-prefix-{sanitizer}", str(ROOT / "odin/runhost"), "runhost",
                        PREFIX_REQUIRED, mode, fixture, (f"-sanitize:{sanitizer}",),
                        {**os.environ, "ASAN_OPTIONS": "detect_stack_use_after_return=1"})

    # 4. The public consumer of both packages.
    ok, out, log = run(f"consumer-build-{mode}", ["odin", "build", "tests/rerun_evidence/consumer", "-vet", *(["-debug"] if mode == "none" else []), f"-o:{mode}",
                                                   f"-out:{RUN}/consumer-{mode}"])
    if ok:
        ok, out, log = run(f"consumer-run-{mode}", [RUN / f"consumer-{mode}"])
        require(ok and out.strip() != "", f"consumer-{mode} printed no success line, log {log}")

# 5. The consumer stays on the public surface.
run("consumer-deps", ["python", "-B", DEPS, "tests/rerun_evidence/consumer", "--require", "odin/runhost",
                      "--require", "odin/rerunevidence"])

if FAILURES:
    print("\n".join(["FAILED"] + FAILURES))
    sys.exit(1)
print(f"rerun native gate passed, logs in {RUN}")
