#!/usr/bin/env python3
"""Gate for `noko events schedules`: odin/eventschedules and
odin/eventschedulefile.

Run through `.raven/raven builds run -- python -B odin/eventschedules/check.py`
so RAVEN_RUN_DIR names private scratch. Every build, trace, log and fixture
stays below that directory. Stages run in the foreground with their log path
printed: boundaries and import probes, Lean, checked and speed tests, Quint
with production replay and targeted mutants, real debug and speed executables
with CLI fixtures and the public consumer. No network, no account.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "eventschedules"
FILES = ROOT / "odin" / "eventschedulefile"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)

RUN = run_dir(ROOT) / "eventschedules-check"
RUN.mkdir(mode=0o700)
SCRATCH = RUN / "tmp"
SCRATCH.mkdir(mode=0o700)
CHILD_ENV = dict(os.environ, TMPDIR=str(SCRATCH), TMP=str(SCRATCH), TEMP=str(SCRATCH))
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
MUTANTS = ["inclusive_now", "exclusive_horizon", "wrong_day_logic", "reordered_rows", "wrong_id", "stale_acceptance",
           "false_sync_success"]
faults = fault_controls.wanted("verify:event-schedules", fault_controls.defines(
    "SCHEDULES_MUTANT", MUTANTS, 'odin/eventschedules', 'odin/schedulefire'))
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
        print(out.decode("utf-8", "replace")[-4000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Ownership and boundaries.
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    text = source.read_text()
    for imp in IMPORT.findall(text):
        allowed = imp in ("../occurrence", "core:strings", "core:unicode", "core:unicode/utf8")
        allowed = allowed or (source.name.endswith("_test.odin") and imp == "core:testing")
        require(allowed, f"eventschedules/{source.name} imports {imp}")
    require(re.search(r"^\s*foreign\b", text, re.M) is None, f"eventschedules/{source.name} has a foreign declaration")
for source in sorted(FILES.glob("*.odin")):
    if not source.name.endswith("_test.odin"):
        for imp in IMPORT.findall(source.read_text()):
            require(imp in ("../eventschedules", "core:mem", "core:sys/posix", "core:time", "core:unicode/utf8"),
                    f"eventschedulefile/{source.name} imports {imp}")
forbidden = []
for name in ("odin/cmd", "odin/operator", "odin/runhost", "odin/runstore", "odin/catalog", "odin/tui"):
    forbidden += ["--forbid", name]
run("deps-pure", ["python", "-B", DEPS, "odin/eventschedules", "--require", "odin/occurrence", *forbidden,
                  "--forbid", "odin/eventschedulefile"])
run("deps-file", ["python", "-B", DEPS, "odin/eventschedulefile", "--require", "odin/eventschedules", *forbidden])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/eventschedulefile", "--require", "odin/eventschedules"])

probe = RUN / "probe"
probe.mkdir()


def probe_case(label, package, alias, body, expect):
    d = probe / label
    d.mkdir()
    (d / "main.odin").write_text(f'package main\nimport {alias} "{os.path.relpath(package, d)}"\nmain :: proc() {{\n{body}}}\n')
    run(f"probe-{label}", ["odin", "check", d, "-no-entry-point"], expect=expect)


probe_case("public-pure", PKG, "es", "".join(f"\t_ = es.{n}\n" for n in (
    "parse", "next_fire", "within_horizon", "day_selected", "selected", "cron_index", "row_of", "cancel_decide",
    "validate", "root_admitted", "file_admitted", "snapshot_current", "commit_outcome", "only_pause_changed")), (0,))
probe_case("public-file", FILES, "f", "\t_ = f.read\n\t_ = f.cancel\n\t_ = f.result_destroy\n", (0,))
for name in ("least_time", "put", "diagnose", "webhooky_ok"):
    probe_case(f"private-pure-{name}", PKG, "es", f"\t_ = es.{name}\n", (1,))
for name in ("cancel_with", "open_root", "snapshot", "replace", "lock_root", "patch", "load_bytes", "parse_document"):
    probe_case(f"private-file-{name}", FILES, "f", f"\t_ = f.{name}\n", (1,))

# 2. Lean.
proof = PKG / "proofs" / "Schedules.lean"
run("lean", [".raven/raven", "lean", "prove", proof.relative_to(ROOT)])
for banned in ("sorry", "axiom", "native_decide", "admit"):
    require(re.search(rf"\b{banned}\b", proof.read_text()) is None, f"Schedules.lean uses {banned}")
# The Lean horizon and the production horizon are the same literal.
require("def H : Nat := 316224000" in proof.read_text() and "HORIZON :: i64(316224000)" in (PKG / "calendar.odin").read_text(),
        "the proof and production horizons differ")

# 3. Native tests with an exact count in both build modes.
TESTFLAGS = ["-vet", ATTR, "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
for mode in check_modes.select(("none", "speed")):
    for label, package, count, extra in (("pure", PKG, 9, []), ("file", FILES, 10, ["root"])):
        flags = list(TESTFLAGS)
        if extra:
            root = RUN / f"native-{mode}"
            root.mkdir(mode=0o700)
            os.chmod(root, 0o700)
            flags.append(f"-define:EVENTSCHEDULEFILE_TEST_ROOT={root}")
        ok, text = run(f"unit-{label}-{mode}", ["odin", "test", package, f"-o:{mode}", *flags, f"-out:{RUN}/unit-{label}-{mode}"])
        if ok:
            require(re.search(rf"Finished {count} tests? in", text) is not None, f"unit-{label}-{mode} did not run {count} tests")

# 4. Model, production replay and targeted mutants.
spec = "odin/eventschedules/schedules.qnt"
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
NAMED = ["list", "missing", "cancel", "first_cancel", "refusal", "contention", "stale", "precommit", "sync", "horizon",
         "day", "boundary"]
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=30",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "30", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")
VET = ["-vet", "-vet-packages:main,eventschedules", ATTR]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/eventschedules/replay", *check_modes.plain(), *VET, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    if require(all(p.is_file() for p in named), "a named trace is missing"):
        run("replay-named", [exe, *named])
        for m in MUTANTS if faults else ():
            mexe = RUN / f"replay-{m}"
            mb, _ = run(f"mutant-build-{m}", ["odin", "build", "odin/eventschedules/replay", *check_modes.plain(), *VET,
                                              f"-define:SCHEDULES_MUTANT={m}", f"-out:{mexe}"])
            if mb:
                run(f"mutant-rejected-{m}", [mexe, *named], expect=(1,))
        if faults:
            run("replay-restored", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

# 5. Real executables and CLI fixtures.
builds = {}
for name, flags in check_modes.select((("debug", ["-o:none"]), ("speed", ["-o:speed"]))):
    out = RUN / f"noko-{name}"
    ok, _ = run(f"build-noko-{name}", ["odin", "build", "odin/cmd/noko", "-vet",
                                       "-vet-packages:main,eventschedules,eventschedulefile", *flags, ATTR, f"-out:{out}"])
    if ok:
        builds[name] = out
if len(builds) == len(check_modes.select(("debug", "speed"))):
    run("cli-fixtures", ["python", "-B", "tests/event_schedules/check.py", builds["debug"], check_modes.path(builds, "speed"), RUN / "cli"])
else:
    require(False, "a noko build failed, so the CLI fixtures did not run")

# 6. Public consumer.
run("deps-consumer", ["python", "-B", DEPS, "tests/eventschedules_consumer", "--require", "odin/eventschedulefile",
                      "--forbid", "odin/cmd", "--forbid", "odin/runhost"])
for mode in check_modes.select(("none", "speed")):
    exe_c = RUN / f"consumer-{mode}"
    ok, _ = run(f"consumer-{mode}", ["odin", "build", "tests/eventschedules_consumer", "-vet", "-vet-packages:main",
                                     f"-o:{mode}", f"-out:{exe_c}"])
    if ok:
        root = RUN / f"consumer-root-{mode}"
        root.mkdir(mode=0o700)
        os.chmod(root, 0o700)
        (root / "events.json").write_text('{"sources":[{"kind":"cron","id":"job","schedule":"0 * * * * *"}],"rules":[]}')
        os.chmod(root / "events.json", 0o600)
        run(f"consumer-run-{mode}", [exe_c, root])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("event schedules gate ok")
