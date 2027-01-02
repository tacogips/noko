#!/usr/bin/env python3
"""Gate for odin/eventstore, the R5 local event ledger and its CLI.

Run through `.raven/raven builds run -- python -B odin/eventstore/check.py`
so RAVEN_RUN_DIR names private scratch. Stages are foreground commands run to
exit with their log path printed: package ownership and import boundaries,
public import probes, Lean proof, checked and speed unit tests over a private
store, Quint check, named runs, invariant, simulation, production policy
replay, targeted mutant replay, real debug, speed and fault executables with
the pinned SQLite link check, the CLI fixtures and the public consumer.
Standard library only. No network, no account.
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
PKG = ROOT / "odin" / "eventstore"
POLICY = PKG / "policy"
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
import check_link  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)


def private_run_dir():
    """Create a private 0700 run directory under the AGENTS build path.

    The root is derived under the canonical per-user temp directory, so every
    ancestor is owned by the user and not writable by others. Nothing here
    relaxes a permission. Only the returned directory is removed at exit.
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


RUN = run_dir(ROOT) / "eventstore-check"
RUN.mkdir()
PRIVATE = private_run_dir()
CHILD_ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COMMIT_FAULT_TESTS = [
    "a_legacy_commit_that_cannot_be_ended_reports_no_success_and_retries_once",
    "a_durable_legacy_commit_reported_failed_recovers_once",
    "bound_commits_that_cannot_be_ended_report_no_success_and_retry_once",
    "durable_bound_commits_reported_failed_recover_once",
    "an_occurrence_commit_that_cannot_be_ended_is_never_accepted",
]
MUTANTS = ["wrong_token_ack", "premature_cursor", "allow_overlap", "uncertain_reissue", "unchecked_evidence"]
faults = fault_controls.wanted("verify:event-delivery", fault_controls.defines(
    "LEDGER_MUTANT", MUTANTS, 'odin/eventstore/policy/replay'))
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800):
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
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Ownership and boundaries.
# The policy lives below odin/eventstore, so that directory cannot be forbidden.
# The import scan below limits every policy source to base and core.
run("deps-policy", ["python", "-B", DEPS, "odin/eventstore/policy", "--forbid", "odin/operator",
                    "--forbid", "odin/cmd", "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/catalog"])
run("deps-store", ["python", "-B", DEPS, "odin/eventstore", "--require", "odin/eventstore/policy", "--require", "odin/occurrence", "--forbid", "odin/operator",
                   "--forbid", "odin/cmd", "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/catalog",
                   "--forbid", "odin/tui"])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/eventstore", "--require", "odin/operator"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(POLICY.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(imp.startswith(("base:", "core:")), f"policy/{source.name} imports {imp}")
        require(not imp.startswith(("core:os", "core:sys", "core:net")), f"policy/{source.name} imports {imp}")
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(imp.startswith(("base:", "core:")) or imp in ("./policy", "../occurrence"), f"{source.name} imports {imp}")
        require(not imp.startswith("core:net"), f"{source.name} imports the network {imp}")
# No system SQLite and no other library than libc and the pinned archive.
for source in sorted(PKG.glob("*.odin")):
    for lib in re.findall(r'foreign import\s+\w+\s+"([^"]+)"', source.read_text()):
        require(lib == "system:c" or lib.endswith("vendor/hako/lib/libhako_sqlite.a"), f"{source.name} links {lib}")
        require("sqlite" not in lib or lib.endswith("libhako_sqlite.a"), f"{source.name} links a system SQLite")

# 2. Public import probes. Private names must be refused, public names accepted.
probe = RUN / "probe"
probe.mkdir()
HEAD = f'package main\nimport es "{os.path.relpath(PKG, probe / "x")}"\n'
(probe / "good").mkdir()
(probe / "good" / "main.odin").write_text(HEAD +"main :: proc() {\n\t_ = es.receive\n\t_ = es.deliver\n\t_ = es.ack\n\t_ = es.replay\n\t_ = es.store_init\n\t_ = es.store_init_bound\n\t_ = es.deliver_bound\n\t_ = es.ack_bound\n\t_ = es.reconcile\n\t_ = es.parse_binding\n\t_ = es.parse_action\n}\n")
run("probe-public", ["odin", "check", probe / "good", "-vet", "-no-entry-point"])
for name in ("sql_open", "open_handle", "Handle", "derive_token", "cancel_flag", "fault", "publish", "ALLOWED_ENTRIES", "snapshot_build",
             "reconcile_bound", "issue_bound", "confirm_bound", "load_bound_row", "fill_bound", "receive_bound",
             "bound_frame", "open_bound_sink", "init_schema_bound", "bound_request_ok", "sql_validate_bound",
             "derive_store_id"):
    d = probe / f"bad_{name}"
    d.mkdir()
    (d / "main.odin").write_text(HEAD + f"main :: proc() {{\n\t_ = es.{name}\n}}\n")
    run(f"probe-private-{name}", ["odin", "check", d, "-no-entry-point"], expect=(1,))

# 3. Lean.
run("lean", [".raven/raven", "lean", "prove", "odin/eventstore/policy/proofs/Delivery.lean"])
lean = (POLICY / "proofs" / "Delivery.lean").read_text()
for banned in ("sorry", "axiom", "native_decide", "admit"):
    require(re.search(rf"\b{banned}\b", lean) is None, f"Delivery.lean uses {banned}")

# 4. Native tests in both optimization modes over a private store directory.
for mode in check_modes.select(("none", "speed")):
    run(f"unit-policy-{mode}", ["odin", "test", "odin/eventstore/policy", "-vet", f"-o:{mode}", ATTR,
                                "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                f"-out:{RUN}/unit-policy-{mode}"])
    store_root = PRIVATE / f"store-{mode}"
    store_root.mkdir(mode=0o700)
    os.chmod(store_root, 0o700)
    run(f"unit-store-{mode}", ["odin", "test", "odin/eventstore", "-vet", f"-o:{mode}", ATTR,
                               "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                               f"-define:EVENTSTORE_TEST_ROOT={store_root}", f"-out:{RUN}/unit-store-{mode}"])
    # A COMMIT that fails needs the fault build. The hook case runs in verify:hook-intake.
    fault_root = PRIVATE / f"store-commit-{mode}"
    fault_root.mkdir(mode=0o700)
    os.chmod(fault_root, 0o700)
    ok, text = run(f"unit-commit-faults-{mode}", [
        "odin", "test", "odin/eventstore", "-vet", f"-o:{mode}", ATTR, "-define:EVENTSTORE_FAULTS=true",
        "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
        "-define:ODIN_TEST_NAMES=" + ",".join(f"eventstore.{name}" for name in COMMIT_FAULT_TESTS),
        f"-define:EVENTSTORE_TEST_ROOT={fault_root}", f"-out:{RUN}/unit-commit-faults-{mode}"])
    require(re.search(rf"Finished {len(COMMIT_FAULT_TESTS)} tests? in ", text) is not None,
            f"unit-commit-faults-{mode} did not finish exactly {len(COMMIT_FAULT_TESTS)} tests")

# 5. Model.
spec = "odin/eventstore/policy/ledger.qnt"
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=40",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "40", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 6. Production replay and targeted mutants.
NAMED = ["happy", "conflict", "overlap", "gap", "wrong_authority", "pending_ack", "crash_before_publish",
         "crash_after_publish", "busy", "cancel", "interrupted", "altered_evidence", "independent_sources", "unknown"]
VET = ["-vet", "-vet-packages:main,eventstore_policy", ATTR]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/eventstore/policy/replay", *check_modes.plain(), *VET, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    if require(all(p.is_file() for p in named), "a named trace is missing"):
        run("replay-named", [exe, *named])
        for m in MUTANTS if faults else ():
            mexe = RUN / f"replay-{m}"
            mb, _ = run(f"mutant-build-{m}", ["odin", "build", "odin/eventstore/policy/replay", *check_modes.plain(), *VET,
                                              f"-define:LEDGER_MUTANT={m}", f"-out:{mexe}"])
            if mb:
                run(f"mutant-rejected-{m}", [mexe, *named], expect=(1,))
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

# 7. Real executables, link check and CLI fixtures.
builds = {}
for name, flags in check_modes.select((("debug", ["-o:none"]), ("speed", ["-o:speed"]),
                    ("fault", ["-o:none", "-define:EVENTSTORE_FAULTS=true"]))):
    out = RUN / f"noko-{name}"
    ok, _ = run(f"build-noko-{name}", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,operator,eventstore",
                                       *flags, ATTR, f"-out:{out}"])
    if ok:
        builds[name] = out
        try:
            check_link.check(out, ROOT)
            print(f"ok   link-{name}: pinned SQLite, no system library", flush=True)
        except AssertionError as exc:
            require(False, f"link-{name}: {exc}")
if len(builds) == len(check_modes.select(("debug", "speed", "fault"))):
    run("cli-fixtures", ["python", "-B", "tests/event_delivery/check.py", builds["debug"], check_modes.path(builds, "speed"), builds["fault"]])
else:
    require(False, "a noko build failed, so the CLI fixtures did not run")

# 8. Public consumer.
run("deps-consumer", ["python", "-B", DEPS, "tests/eventstore_consumer", "--require", "odin/eventstore",
                      "--forbid", "odin/runhost", "--forbid", "odin/runstore"])
for mode in check_modes.select(("none", "speed")):
    exe_c = RUN / f"consumer-{mode}"
    ok, _ = run(f"consumer-{mode}", ["odin", "build", "tests/eventstore_consumer", "-vet", "-vet-packages:main", f"-o:{mode}",
                                     f"-out:{exe_c}"])
    if ok:
        root = PRIVATE / f"consumer-store-{mode}"
        root.mkdir(mode=0o700)
        os.chmod(root, 0o700)
        run(f"consumer-run-{mode}", [exe_c, root])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("eventstore gate ok")
