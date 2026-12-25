#!/usr/bin/env python3
"""Orchestrator for `mise run verify:hook-intake`.

Run through `.raven/raven builds run -- python -B tests/hook_intake/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command
run to exit with its log path printed. A failed stage is recorded and later
independent stages still run, so one run reports every failure. Nothing is
skipped: a missing build, binary or evidence file is a failure.

Stages:
  1. boundaries  package isolation: policy is pure, eventstore and its policy
                 never import hook packages, hookintake stays out of the CLI
                 dependents, and source import scans agree.
  2. probes      a public consumer compiles against hookintake and eventstore
                 hook names. Private names are refused by the compiler.
  3. proofs      tests/hook_intake/proofs/check.py: Lean, Quint, production
                 replay and mutants.
  4. native      exact-count native tests, checked (-o:none) and optimized
                 (-o:speed), one thread, bad memory fatal: 14 policy, 22
                 hookintake, 12 hook eventstore tests. In both modes a
                 separate fault-only test build, with
                 -define:EVENTSTORE_FAULTS=true and its own store root, runs
                 the 3 hook eventstore fault, cancel and process loss tests.
  5. builds      checked, optimized and fault noko builds with the pinned
                 SQLite link check. Of these, only the fault build sets
                 -define:EVENTSTORE_FAULTS=true.
  6. process     tests/hook_intake/process/check.py with absolute binaries.

Standard library only. No network beyond loopback in the child tests, no
account, no user data.
"""
import atexit
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from noko_simulation import run_dir  # noqa: E402
import check_link  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)


def private_run_dir():
    """Create a private 0700 run directory under the AGENTS build path.

    Same derivation as odin/eventstore/check.py. Only the returned directory
    is removed at exit.
    """
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


RUN = run_dir(ROOT) / "hook-intake-check"
RUN.mkdir()
PRIVATE = private_run_dir()
CHILD_ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
GATES = ["-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
FAILURES = []
COUNTER = [0]

POLICY_TESTS = 14
HOOKINTAKE_TESTS = 23
STORE_HOOK_TESTS = [
    "scoped_identity_receipts_and_positions_are_per_source",
    "duplicate_and_alias_retries_resolve_across_reopen_and_after_ack",
    "independent_sources_do_not_block_or_move_each_other",
    "binding_conflicts_are_refused_without_writes_or_decisions",
    "dead_letters_are_terminal_keep_no_event_and_do_not_block",
    "repeated_rejection_leaves_cursors_binding_and_counts_unchanged",
    "hostile_mutations_are_rejected_and_roll_back",
    "quotas_refuse_new_work_never_decrease_and_still_resolve_retries",
    "invalid_requests_are_refused_before_any_file_opens",
    "read_only_inspection_never_writes_and_a_lagging_checkpoint_is_repaired_on_write",
    "damaged_hook_state_is_refused_by_every_open",
    "tampered_stored_identity_conflicts_or_is_refused_and_writes_nothing",
]
# These exist only in a build with -define:EVENTSTORE_FAULTS=true.
STORE_HOOK_FAULT_TESTS = [
    "a_failed_write_at_every_hook_point_rolls_back_and_a_retry_succeeds",
    "a_hook_commit_that_cannot_be_ended_is_never_reported_admitted",
    "an_admit_past_its_budget_has_no_late_intake_and_retries_once",
    "cancellation_at_every_hook_point_applies_all_or_nothing",
    "process_loss_leaves_all_or_nothing_and_a_fresh_retry_resolves",
]


def run(label, cmd, expect=(0,), timeout=3600):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout, env=CHILD_ENV)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace"), log


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def counted(label, want, text):
    """Require exactly `want` finished tests, all successful, and no memory complaint."""
    m = re.search(r"Finished (\d+) tests? in .*?All tests were successful", text, flags=re.S)
    require(m is not None and int(m.group(1)) == want,
            f"{label}: expected exactly {want} successful tests, found {m.group(1) if m else 'none'}")
    for word in ("leaked", "bad free", "Memory Leak"):
        require(word not in text, f"{label}: output reports {word!r}")


def native(label, want, package, *flags):
    ok, text, _ = run(label, ["odin", "test", package, "-vet", *flags, ATTR, *GATES, f"-out:{RUN}/{label}"])
    counted(label, want, text)
    return ok


# 1. Package isolation.
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
run("deps-policy", ["python", "-B", DEPS, "odin/hookintake/policy", "--forbid", "odin/eventstore", "--forbid", "odin/cmd",
                    "--forbid", "odin/runhost", "--forbid", "odin/operator"])
run("deps-hookintake", ["python", "-B", DEPS, "odin/hookintake", "--require", "odin/hookintake/policy",
                        "--require", "odin/eventstore", "--forbid", "odin/cmd", "--forbid", "odin/operator",
                        "--forbid", "odin/runhost", "--forbid", "odin/runstore"])
run("deps-eventstore", ["python", "-B", DEPS, "odin/eventstore", "--require", "odin/eventstore/policy",
                        "--forbid", "odin/hookintake", "--forbid", "odin/operator", "--forbid", "odin/cmd",
                        "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/catalog"])
run("deps-cli", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/hookintake", "--require", "odin/eventstore",
                 "--require", "odin/operator"])
for source in sorted((ROOT / "odin" / "eventstore").rglob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require("hookintake" not in imp, f"{source.relative_to(ROOT)} imports {imp}")
for source in sorted((ROOT / "odin" / "hookintake" / "policy").glob("*.odin")):
    if source.name.endswith("_test.odin"):
        continue
    for imp in IMPORT.findall(source.read_text()):
        require(imp.startswith(("base:", "core:")) and not imp.startswith(("core:os", "core:sys", "core:net")),
                f"hookintake/policy/{source.name} imports {imp}")
for source in sorted((ROOT / "odin" / "hookintake").glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(not imp.startswith(("core:os", "core:c/libc")), f"hookintake/{source.name} imports {imp}")
        require("operator" not in imp and "runhost" not in imp, f"hookintake/{source.name} imports {imp}")

# 2. Public and private probes. Public names compile, private names are refused.
probe = RUN / "probe"
probe.mkdir()


def probe_head(*pkgs):
    lines = ["package main"]
    for alias, path in pkgs:
        lines.append(f'import {alias} "{os.path.relpath(ROOT / path, probe / "x")}"')
    return "\n".join(lines) + "\n"


HEAD = probe_head(("hi", "odin/hookintake"), ("es", "odin/eventstore"))
good = probe / "good"
good.mkdir()
(good / "main.odin").write_text(HEAD + "main :: proc() {\n"
                                "\t_ = hi.serve_once\n\t_ = hi.listen\n\t_ = hi.read_registration\n\t_ = hi.store_admit\n"
                                "\t_ = hi.admission_status\n\t_ = hi.Serve_Config\n\t_ = hi.Limits\n\t_ = hi.Admission\n"
                                "\t_ = es.hook_admit\n\t_ = es.hook_inspect\n\t_ = es.Hook_Request\n\t_ = es.Hook_Result\n}\n")
run("probe-public", ["odin", "check", good, "-vet", "-no-entry-point"])
PRIVATE_NAMES = [("hi", "bridge_decide"), ("hi", "store_decision"), ("hi", "policy_facts"), ("hi", "stored_row"),
                 ("hi", "hex_lower"), ("hi", "wipe"), ("hi", "key_fingerprint"), ("hi", "signed_digest"),
                 ("hi", "content_digest"), ("hi", "format_decimal"), ("hi", "verdict_slug"), ("hi", "parse_decimal"),
                 ("es", "hook_apply"), ("es", "hook_load_facts"), ("es", "hook_migrate"), ("es", "hook_repair"),
                 ("es", "hook_binding"), ("es", "hook_scalar"), ("es", "hook_row_load")]
for alias, name in PRIVATE_NAMES:
    d = probe / f"bad_{alias}_{name}"
    d.mkdir()
    (d / "main.odin").write_text(HEAD + f"main :: proc() {{\n\t_ = {alias}.{name}\n}}\n")
    run(f"probe-private-{alias}-{name}", ["odin", "check", d, "-no-entry-point"], expect=(1,))

# 3. Lean, Quint, production replay and mutants. The driver makes its own private run directory.
run("proofs", ["python", "-B", "tests/hook_intake/proofs/check.py"])

# 4. Native tests, checked and optimized.
for mode in check_modes.select(("none", "speed")):
    native(f"policy-{mode}", POLICY_TESTS, "odin/hookintake/policy", f"-o:{mode}")
    native(f"hookintake-{mode}", HOOKINTAKE_TESTS, "odin/hookintake", f"-o:{mode}")
    store_root = PRIVATE / f"store-{mode}"
    store_root.mkdir(mode=0o700)
    os.chmod(store_root, 0o700)
    names = ",".join(f"eventstore.{n}" for n in STORE_HOOK_TESTS)
    native(f"eventstore-hook-{mode}", len(STORE_HOOK_TESTS), "odin/eventstore", f"-o:{mode}",
           f"-define:EVENTSTORE_TEST_ROOT={store_root}", f"-define:ODIN_TEST_NAMES={names}")
    fault_root = PRIVATE / f"store-fault-{mode}"
    fault_root.mkdir(mode=0o700)
    os.chmod(fault_root, 0o700)
    fault_names = ",".join(f"eventstore.{n}" for n in STORE_HOOK_FAULT_TESTS)
    native(f"eventstore-hook-fault-{mode}", len(STORE_HOOK_FAULT_TESTS), "odin/eventstore", f"-o:{mode}",
           "-define:EVENTSTORE_FAULTS=true", f"-define:EVENTSTORE_TEST_ROOT={fault_root}",
           f"-define:ODIN_TEST_NAMES={fault_names}")

# 5. Real executables. Only the fault build sets the test-only flag.
builds = {}
for name, flags in check_modes.select((("debug", ["-o:none"]), ("speed", ["-o:speed"]),
                    ("fault", ["-o:none", "-define:EVENTSTORE_FAULTS=true"]))):
    out = RUN / f"noko-{name}"
    ok, _, _ = run(f"build-noko-{name}", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,operator,eventstore,hookintake",
                                          *flags, ATTR, f"-out:{out}"])
    if ok:
        builds[name] = out
        try:
            check_link.check(out, ROOT)
            print(f"ok   link-{name}: pinned SQLite, no system library", flush=True)
        except AssertionError as exc:
            require(False, f"link-{name}: {exc}")

# 6. Real process verification. All three binaries are required, so no fault case is skipped.
if len(builds) == len(check_modes.select(("debug", "speed", "fault"))):
    optimized = []
    if check_modes.release():
        optimized = ["--speed", builds["speed"].resolve()]
    ok, text, _ = run("process", ["python", "-B", "tests/hook_intake/process/check.py", "--debug", builds["debug"].resolve(),
                                  *optimized, "--fault", builds["fault"].resolve()])
    require("SKIP" not in text, "process check skipped a case")
else:
    require(False, "a noko build failed, so the process check did not run")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("hook intake gate ok")
