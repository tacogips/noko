#!/usr/bin/env python3
"""Gate for odin/occurrence, the R5 one-shot occurrence evaluation, its ledger
operation in odin/eventstore and `noko events occurrence`.

Run through `.raven/raven builds run -- python -B odin/occurrence/check.py`
so RAVEN_RUN_DIR names private scratch. Stages are foreground commands run to
exit with their log path printed: package ownership and import boundaries,
public import probes in both directions, the Lean proof, checked and speed
unit tests of the pure package and of the ledger operation over private
stores, the Quint model with named runs, invariant, simulation, production
decision replay and targeted mutant replay, real debug, speed and fault
executables with the pinned SQLite link check, the CLI process fixtures and
the public consumer. Standard library only. No network, no account.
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
PKG = ROOT / "odin" / "occurrence"
STORE = ROOT / "odin" / "eventstore"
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


RUN = run_dir(ROOT) / "occurrence-check"
RUN.mkdir()
PRIVATE = private_run_dir()
CHILD_ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
MUTANTS = ["inclusive_upper", "reset_queue_cap", "split_source_per_tick", "accepted_rollback", "duplicate_insert", "early_cursor_advance"]
faults = fault_controls.wanted("verify:event-occurrence", fault_controls.defines(
    "OCCURRENCE_MUTANT", MUTANTS, 'odin/occurrence/replay'))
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


# 1. Ownership and boundaries. The pure package may import only base, core
# without system, os, net or time access, and the pure ledger policy. It has
# no foreign import, so no SQL, CLI or platform dependency can reach it.
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
PURE_OK = ("base:", "core:testing")
for source in sorted(PKG.glob("*.odin")):
    text = source.read_text()
    test_file = source.name.endswith("_test.odin")
    for imp in IMPORT.findall(text):
        allowed = imp.startswith("base:") or imp == "../eventstore/policy" or (test_file and imp == "core:testing")
        require(allowed, f"{source.name} imports {imp}")
    require(re.search(r"^\s*foreign\b", text, re.M) is None, f"{source.name} has a foreign declaration")
for source in sorted((PKG / "replay").glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(imp.startswith(("core:", "base:")) or imp in ("..", "../../../vendor/raven/quint-odin"), f"replay/{source.name} imports {imp}")
run("deps-pure", ["python", "-B", DEPS, "odin/occurrence", "--forbid", "odin/operator", "--forbid", "odin/cmd", "--forbid", "odin/runhost",
                  "--forbid", "odin/runstore", "--forbid", "odin/catalog", "--forbid", "odin/tui"])
run("deps-store", ["python", "-B", DEPS, "odin/eventstore", "--require", "odin/eventstore/policy", "--require", "odin/occurrence",
                   "--forbid", "odin/operator", "--forbid", "odin/cmd", "--forbid", "odin/runhost", "--forbid", "odin/runstore",
                   "--forbid", "odin/catalog", "--forbid", "odin/tui"])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/eventstore", "--require", "odin/occurrence", "--require", "odin/operator"])
for source in sorted(STORE.glob("*.odin")):
    for lib in re.findall(r'foreign import\s+\w+\s+"([^"]+)"', source.read_text()):
        require(lib == "system:c" or lib.endswith("vendor/hako/lib/libhako_sqlite.a"), f"{source.name} links {lib}")
        require("sqlite" not in lib or lib.endswith("libhako_sqlite.a"), f"{source.name} links a system SQLite")

# 2. Public import probes. Private names must be refused, public names accepted.
probe = RUN / "probe"
probe.mkdir()
OC_HEAD = f'package main\nimport oc "{os.path.relpath(PKG, probe / "x")}"\n'
ES_HEAD = f'package main\nimport es "{os.path.relpath(STORE, probe / "x")}"\n'
(probe / "good_oc").mkdir()
(probe / "good_oc" / "main.odin").write_text(
    OC_HEAD + "main :: proc() {\n\t_ = oc.evaluate\n\t_ = oc.parse_schedule\n\t_ = oc.parse_instant\n\t_ = oc.previous_occurrence\n"
    "\t_ = oc.expression_every\n\t_ = oc.resolve\n\t_ = oc.admit\n\t_ = oc.ledger_decide\n\t_ = oc.payload_encode\n\t_ = oc.event_key\n}\n")
run("probe-public-occurrence", ["odin", "check", probe / "good_oc", "-vet", "-no-entry-point"])
(probe / "good_es").mkdir()
(probe / "good_es" / "main.odin").write_text(
    ES_HEAD + "main :: proc() {\n\t_ = es.occurrence_run\n\t_ = es.occurrence_source\n\t_ = es.occurrence_event\n\t_ = es.occurrence_result_destroy\n\t_ = es.receive\n}\n")
run("probe-public-ledger", ["odin", "check", probe / "good_es", "-vet", "-no-entry-point"])
for name in ("number", "field", "field_item", "offset_at", "interval_start", "day_matches", "greatest_time", "find_in_interval",
             "is_space", "put_u32", "digits_at", "index_byte", "format_with"):
    d = probe / f"bad_oc_{name}"
    d.mkdir()
    (d / "main.odin").write_text(OC_HEAD + f"main :: proc() {{\n\t_ = oc.{name}\n}}\n")
    run(f"probe-private-occurrence-{name}", ["odin", "check", d, "-no-entry-point"], expect=(1,))
for name in ("zone_open", "zone_close", "zone_of", "zone_syntax_ok", "Zone_Handle", "source_binding", "last_accepted_second", "map_pure_error",
             "BINDING_SCHEMA", "tzalloc", "localtime_rz", "sql_open", "open_handle", "load_row"):
    d = probe / f"bad_es_{name}"
    d.mkdir()
    (d / "main.odin").write_text(ES_HEAD + f"main :: proc() {{\n\t_ = es.{name}\n}}\n")
    run(f"probe-private-ledger-{name}", ["odin", "check", d, "-no-entry-point"], expect=(1,))

# 3. Lean.
run("lean", [".raven/raven", "lean", "prove", "odin/occurrence/proofs/Occurrence.lean"])
lean = (PKG / "proofs" / "Occurrence.lean").read_text()
for banned in ("sorry", "axiom", "native_decide", "admit"):
    require(re.search(rf"\b{banned}\b", lean) is None, f"Occurrence.lean uses {banned}")

# 4. Native tests in both optimization modes. The pure package allocates
# nothing, and the store tests run over private store directories. Bad memory
# fails the run, so a leak or a bad free is a failure.
for mode in check_modes.select(("none", "speed")):
    run(f"unit-occurrence-{mode}", ["odin", "test", "odin/occurrence", "-vet", f"-o:{mode}", ATTR, "-define:ODIN_TEST_THREADS=1",
                                    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{RUN}/unit-occurrence-{mode}"])
    store_root = PRIVATE / f"store-{mode}"
    store_root.mkdir(mode=0o700)
    os.chmod(store_root, 0o700)
    run(f"unit-ledger-{mode}", ["odin", "test", "odin/eventstore", "-vet", f"-o:{mode}", ATTR, "-define:ODIN_TEST_THREADS=1",
                                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:EVENTSTORE_TEST_ROOT={store_root}",
                                f"-out:{RUN}/unit-ledger-{mode}"])

# 5. Model.
spec = "odin/occurrence/occurrence.qnt"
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
NAMED = ["happy", "conflict", "overlap", "gap", "rollback", "overlap_policy", "due_boundary", "crash", "second_routine",
         "ordinary_collision", "idle_ack"]
VET = ["-vet", "-vet-packages:main,occurrence", ATTR]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/occurrence/replay", *check_modes.plain(), *VET, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    if require(all(p.is_file() for p in named), "a named trace is missing"):
        run("replay-named", [exe, *named])
        for m in MUTANTS if faults else ():
            mexe = RUN / f"replay-{m}"
            mb, _ = run(f"mutant-build-{m}", ["odin", "build", "odin/occurrence/replay", *check_modes.plain(), *VET, f"-define:OCCURRENCE_MUTANT={m}", f"-out:{mexe}"])
            if mb:
                run(f"mutant-rejected-{m}", [mexe, *named], expect=(1,))
        # The restored production build passes the same traces again.
        if faults:
            run("replay-restored", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

# 7. Real executables, link check and CLI process fixtures.
builds = {}
for name, flags in check_modes.select((("debug", ["-o:none"]), ("speed", ["-o:speed"]), ("fault", ["-o:none", "-define:EVENTSTORE_FAULTS=true"]))):
    out = RUN / f"noko-{name}"
    ok, _ = run(f"build-noko-{name}", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,operator,eventstore,occurrence",
                                       *flags, ATTR, f"-out:{out}"])
    if ok:
        builds[name] = out
        try:
            check_link.check(out, ROOT)
            print(f"ok   link-{name}: pinned SQLite, no system library", flush=True)
        except AssertionError as exc:
            require(False, f"link-{name}: {exc}")
if len(builds) == len(check_modes.select(("debug", "speed", "fault"))):
    run("cli-fixtures", ["python", "-B", "tests/event_occurrence/check.py", builds["debug"], check_modes.path(builds, "speed"), builds["fault"]])
else:
    require(False, "a noko build failed, so the CLI fixtures did not run")

# 8. Public consumer.
run("deps-consumer", ["python", "-B", DEPS, "tests/occurrence_consumer", "--require", "odin/occurrence", "--require", "odin/eventstore",
                      "--forbid", "odin/runhost", "--forbid", "odin/runstore"])
for mode in check_modes.select(("none", "speed")):
    exe_c = RUN / f"consumer-{mode}"
    ok, _ = run(f"consumer-{mode}", ["odin", "build", "tests/occurrence_consumer", "-vet", "-vet-packages:main", f"-o:{mode}", f"-out:{exe_c}"])
    if ok:
        root = PRIVATE / f"consumer-store-{mode}"
        root.mkdir(mode=0o700)
        os.chmod(root, 0o700)
        run(f"consumer-run-{mode}", [exe_c, root])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("occurrence gate ok")
