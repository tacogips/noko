#!/usr/bin/env python3
"""Gate for odin/eventhistory, the read-only `noko events list` and `replies`.

Run through `.raven/raven builds run -- python -B odin/eventhistory/check.py`
so RAVEN_RUN_DIR names private scratch. Stages are foreground commands run to
exit with their log path printed: package ownership, public import probes, the
Lean proof, checked and speed native tests, the Quint model with named runs,
invariant, simulation, production decision replay and targeted mutants, real
debug and speed executables with the pinned SQLite link check, and the process
fixtures with the public consumer. No network, no account.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "eventhistory"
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
os.umask(0o077)

RUN = run_dir(ROOT) / "eventhistory-check"
RUN.mkdir()
PRIVATE = RUN / "private"
PRIVATE.mkdir(mode=0o700)
CHILD_ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
MUTANTS = ["truncate_before_filter", "first_match", "forward_order", "early_publish", "reversed_tie",
           "wrong_no_effect", "off_by_one"]
EXACT_MUTANTS = {"first_window": (4, "window"), "partial_publication": (3, "vis")}
CLEAN_REGRESSIONS = ("first_window", "partial_publication")

faults = fault_controls.wanted("verify:event-reply-reads", fault_controls.defines(
    "EVENTHISTORY_MUTANT", [*MUTANTS, *EXACT_MUTANTS], 'odin/eventhistory/replay'))
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800, env=CHILD_ENV):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout, env=env)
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
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(POLICY.glob("*.odin")):
    text = source.read_text()
    for imp in IMPORT.findall(text):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"policy/{source.name} imports {imp}")
    require(re.search(r"^\s*foreign\b", text, re.M) is None, f"policy/{source.name} has a foreign declaration")
for source in sorted(PKG.glob("*.odin")):
    if source.name.endswith("_test.odin"):
        continue
    text = source.read_text()
    for imp in IMPORT.findall(text):
        require(imp == "policy" or imp.startswith("base:") or imp in ("core:c", "core:sys/posix", "core:strconv", "core:unicode/utf8"),
                f"{source.name} imports {imp}")
    for lib in re.findall(r'foreign import\s+\w+\s+"([^"]+)"', text):
        require(lib == "system:c" or lib.endswith("vendor/hako/lib/libhako_sqlite.a"), f"{source.name} links {lib}")
    for constant in ("EVENTHISTORY_TEST_ROOT", "SECRET", "/tmp", "/Users/", "/home/"):
        require(constant not in text, f"{source.name} mentions {constant}")
FORBID = []
for item in ("odin/eventstore", "odin/operator", "odin/cmd", "odin/runhost", "odin/runstore", "odin/localconfig", "vendor/miko"):
    FORBID += ["--forbid", item]
run("deps-reader", ["python", "-B", DEPS, "odin/eventhistory", "--require", "odin/eventhistory/policy", *FORBID])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/eventhistory", "--require", "odin/eventhistory/policy",
                  "--require", "odin/localconfig"])
run("deps-consumer", ["python", "-B", DEPS, "tests/eventhistory_consumer", "--require", "odin/eventhistory",
                      "--forbid", "odin/eventstore", "--forbid", "odin/cmd"])

# 2. Public import probes. A valid consumer compiles, private names do not.
probe = RUN / "probe"
probe.mkdir()
HEAD = f'package main\nimport history "{os.path.relpath(PKG, probe / "x")}"\n'
(probe / "good").mkdir()
(probe / "good" / "main.odin").write_text(
    HEAD + "main :: proc() {\n\t_ = history.list\n\t_ = history.lookup\n\t_ = history.replies\n\t_ = history.destroy\n\t_ = history.error_message\n}\n")
run("probe-public", ["odin", "check", probe / "good", "-vet", "-no-entry-point"])
for name in ("doc_parse", "admit_receipt", "open_leaf", "dirs_open", "read_rows", "read_image", "sqlite3_step", "scan_log"):
    d = probe / f"bad_{name}"
    d.mkdir()
    (d / "main.odin").write_text(HEAD + f"main :: proc() {{\n\t_ = history.{name}\n}}\n")
    ok, text = run(f"probe-private-{name}", ["odin", "check", d, "-no-entry-point"], expect=(1,))
    if ok:
        require("is not exported by" in text, f"private {name} failed for a reason other than visibility")

# 3. Lean.
run("lean", [".raven/raven", "lean", "prove", "odin/eventhistory/proofs/EventHistory.lean"])
lean = (PKG / "proofs" / "EventHistory.lean").read_text()
for banned in ("sorry", "axiom", "native_decide", "admit"):
    require(re.search(rf"\b{banned}\b", lean) is None, f"EventHistory.lean uses {banned}")

# 4. Vet without linking, then exercise native ownership under checked modes.
READER_VETS = ["-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", ATTR]
run("vet-reader", ["odin", "check", "odin/eventhistory", "-no-entry-point",
                   "-vet-packages:eventhistory,eventpolicy", *READER_VETS])
run("vet-host", ["odin", "check", "odin/cmd/noko", "-vet-packages:main,eventhistory,eventpolicy", *READER_VETS])
for mode in check_modes.select(("none", "speed")):
    run(f"unit-policy-{mode}", ["odin", "test", "odin/eventhistory/policy", "-vet", f"-o:{mode}", ATTR,
                                "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                f"-out:{RUN}/unit-policy-{mode}"])
    test_root = PRIVATE / f"unit-{mode}"
    test_root.mkdir(mode=0o700)
    run(f"unit-reader-{mode}", ["odin", "test", "odin/eventhistory", "-vet", f"-o:{mode}", ATTR,
                                "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                "-define:EVENTHISTORY_FAULTS=true", f"-define:EVENTHISTORY_TEST_ROOT={test_root}",
                                f"-out:{RUN}/unit-reader-{mode}"])

# Each sanitizer has its own scratch because the native tests create fixed names.
for sanitizer in ("address", "thread"):
    test_root = PRIVATE / f"unit-{sanitizer}"
    test_root.mkdir(mode=0o700)
    env = dict(CHILD_ENV, ASAN_OPTIONS="detect_stack_use_after_return=1") if sanitizer == "address" else CHILD_ENV
    run(f"unit-reader-{sanitizer}", ["odin", "test", "odin/eventhistory", *check_modes.plain(), "-debug",
                                     f"-sanitize:{sanitizer}", *READER_VETS,
                                     "-vet-packages:eventhistory,eventpolicy", "-define:ODIN_TEST_THREADS=1",
                                     "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:EVENTHISTORY_FAULTS=true",
                                     f"-define:EVENTHISTORY_TEST_ROOT={test_root}", f"-out:{RUN}/unit-reader-{sanitizer}"],
        env=env)

# 5. Model.
spec = "odin/eventhistory/model.qnt"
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

# 6. Production replay, targeted mutants and restoration.
NAMED = ["missing_log", "invalid_args", "filtered_window", "eviction", "late_corruption", "replacement",
         "missing_schema", "ties", "newer_time", "restored_success", "exact_missing", "exact_older",
         "exact_later", "exact_correction", "exact_conflict", "exact_late_invalid", "exact_replacement"]
VET = ["-vet", "-vet-packages:main,eventpolicy", ATTR]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/eventhistory/replay", *check_modes.plain(), *VET, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    minimized = {name: ROOT / "tests" / "event_reply_reads" / f"{name}.itf.json" for name in CLEAN_REGRESSIONS}
    if require(all(p.is_file() for p in [*named, *minimized.values()]), "a replay trace is missing"):
        run("replay-named", [exe, *named, *minimized.values()])
        for m in [*MUTANTS, *EXACT_MUTANTS] if faults else ():
            mexe = RUN / f"replay-{m}"
            mb, _ = run(f"mutant-build-{m}", ["odin", "build", "odin/eventhistory/replay", *check_modes.plain(), *VET,
                                              f"-define:EVENTHISTORY_MUTANT={m}", f"-out:{mexe}"])
            if mb and m in EXACT_MUTANTS:
                witness = minimized[m]
                step, field = EXACT_MUTANTS[m]
                rejected, details = run(f"mutant-rejected-{m}", [mexe, witness], expect=(1,))
                if rejected:
                    require(f"{witness} step {step} action scan kind STATE_MISMATCH" in details
                            and f"  field {field}:" in details,
                            f"{m} did not diverge on {field} at scan step {step}")
            elif mb:
                run(f"mutant-rejected-{m}", [mexe, *named], expect=(1,))
        if faults:
            run("replay-restored", [exe, *named, *minimized.values()])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

# 7. Real executables, link check, consumers and process fixtures.
modes = check_modes.select(("none", "speed"))
builds, consumers = {}, {}
for mode in modes:
    out = RUN / f"noko-{mode}"
    ok, _ = run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                                       "-vet-packages:main,eventhistory,eventpolicy", f"-o:{mode}", ATTR, f"-out:{out}"])
    if ok:
        builds[mode] = out
        try:
            check_link.check(out, ROOT)
            print(f"ok   link-{mode}: pinned SQLite, no system library", flush=True)
        except AssertionError as exc:
            require(False, f"link-{mode}: {exc}")
    consumer = RUN / f"consumer-{mode}"
    ok, _ = run(f"consumer-build-{mode}", ["odin", "build", "tests/eventhistory_consumer", "-vet",
                                           "-vet-packages:main,eventhistory,eventpolicy", f"-o:{mode}", f"-out:{consumer}"])
    if ok:
        consumers[mode] = consumer
if len(builds) == len(modes) and len(consumers) == len(modes):
    fixtures = PRIVATE / "fixtures"
    fixtures.mkdir(mode=0o700)
    run("cli-fixtures", ["python", "-B", "tests/event_reply_reads/check.py", fixtures,
                         builds["none"], check_modes.path(builds, "speed"),
                         consumers["none"], check_modes.path(consumers, "speed")])
else:
    require(False, "a build failed, so the process fixtures did not run")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("event reply read gate ok")
