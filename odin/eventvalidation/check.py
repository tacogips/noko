#!/usr/bin/env python3
"""Gate for `noko events validate`.

Run through `.raven/raven builds run -- python -B odin/eventvalidation/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage runs in the foreground and
prints its complete log path. Stages are package boundaries, public and private
import probes, the Lean proof with an axiom audit, checked native tests in both
builds, the Quint model with named runs and simulation, production replay with
targeted mutants, independent consumers, real debug and speed executables with
the pinned SQLite link check and the CLI fixtures. Standard library only.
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
PKG = ROOT / "odin" / "eventvalidation"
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
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


RUN = run_dir(ROOT) / "eventvalidation-check"
RUN.mkdir()
PRIVATE = private_run_dir()
CHILD_ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
MUTANTS = ["inverted_authority", "early_lookup", "skipped_last_rule", "miss_as_live", "failure_as_miss", "ignored_close",
           "stale_diagnostics"]
faults = fault_controls.wanted("verify:event-validation", fault_controls.defines(
    "EVENTVALIDATION_MUTANT", MUTANTS, 'odin/eventvalidation/replay'))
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


# 1. Package ownership and boundaries.
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    text = source.read_text()
    for imp in IMPORT.findall(text):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"pure package {source.name} imports {imp}")
    require(re.search(r"^\s*foreign\b", text, re.M) is None, f"{source.name} has a foreign declaration")
for source in sorted((ROOT / "odin" / "eventvalidationcli").glob("*.odin")) + [ROOT / "odin" / "catalog" / "resolve_darwin.odin"]:
    for imp in IMPORT.findall(source.read_text()):
        require(imp not in ("core:net", "core:nbio", "core:dynlib") and not imp.startswith(("core:os/os2", "core:net/")),
                f"{source.name} imports {imp}")
FORBIDDEN = ["odin/cmd", "odin/runhost", "odin/runstore", "odin/operator", "odin/adapter", "odin/aicli", "vendor/miko"]
forbid = [item for name in FORBIDDEN for item in ("--forbid", name)]
run("deps-pure", ["python", "-B", DEPS, "odin/eventvalidation", *forbid, "--forbid", "odin/catalog", "--forbid", "odin/eventschedules",
                  "--forbid", "odin/eventschedulefile", "--forbid", "odin/pdfcli"])
run("deps-host", ["python", "-B", DEPS, "odin/eventvalidationcli", "--require", "odin/eventvalidation", "--require", "odin/catalog",
                  "--require", "odin/eventschedulefile", "--require", "odin/eventschedules", *forbid])
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/eventvalidationcli"])
run("deps-consumer", ["python", "-B", DEPS, "tests/event_validation_consumer", "--require", "odin/eventvalidation", *forbid,
                      "--forbid", "odin/catalog", "--forbid", "odin/eventschedulefile", "--forbid", "odin/pdfcli"])
run("deps-provider-consumer", ["python", "-B", DEPS, "tests/event_validation_provider", "--require", "odin/eventschedulefile",
                               "--require", "odin/eventschedules", *forbid, "--forbid", "odin/catalog", "--forbid", "odin/pdfcli"])

# 2. Private names must be refused to another package.
probe = RUN / "probe"
probe.mkdir()
PRIVATE_NAMES = {
    "eventschedules": ["send", "each_reference", "env_name_ok", "webhooky_ok", "reference_ok", "diagnose"],
    "eventschedulefile": ["load_bytes", "loaded_destroy", "Loaded", "MAX_DOCUMENT", "Parser"],
    "catalog": ["resolve_references_with", "Resolve_Hooks", "read_only_setup", "read_fence", "sql_close"],
    "eventvalidationcli": ["read_private", "open_directory", "resolve_rules", "check_events", "Report"],
}
for package, names in PRIVATE_NAMES.items():
    for name in names:
        d = probe / f"bad_{package}_{name}"
        d.mkdir()
        target = os.path.relpath(ROOT / "odin" / package, d)
        (d / "main.odin").write_text(f'package main\nimport p "{target}"\nmain :: proc() {{\n\t_ = p.{name}\n}}\n')
        ok, out = run(f"probe-private-{package}-{name}", ["odin", "check", d, "-no-entry-point"], expect=(1,))
        require(not ok or name in out, f"probe {package}.{name} failed for another reason")

# 3. Lean with an axiom audit.
proof = "odin/eventvalidation/proofs/EventValidation.lean"
ok, out = run("lean", [".raven/raven", "lean", "prove", proof])
require("warning:" not in out.lower() and "sorryAx" not in out, "the Lean log has warnings or sorryAx")
for used in re.findall(r"depends on axioms: \[([^\]]*)\]", out):
    extra = {a.strip() for a in used.split(",")} - {"propext", "Classical.choice", "Quot.sound"}
    require(not extra, f"unexpected axioms {sorted(extra)}")
text = (ROOT / proof).read_text()
for banned in ("sorry", "axiom", "native_decide", "admit"):
    require(re.search(rf"^(?!#print).*\b{banned}\b", text, re.M) is None, f"EventValidation.lean uses {banned}")

# 4. Native tests in both builds with exact counts.
TESTS = re.compile(r"^@\(test\)\n(\w+) :: proc", re.M)


def declared(package, names=None):
    found = []
    for path in sorted(package.glob(names or "*_test.odin")):
        found += TESTS.findall(path.read_text())
    return found


for mode in check_modes.select(("none", "speed")):
    for label, package in (("decisions", "odin/eventvalidation"), ("host", "odin/eventvalidationcli"), ("catalog", "odin/catalog")):
        flags = []
        names = declared(ROOT / package)
        if label == "catalog":
            names = declared(ROOT / package, "resolve_darwin_test.odin")
            flags = ["-define:ODIN_TEST_NAMES=" + ",".join(f"catalog.{n}" for n in names)]
        ok, out = run(f"unit-{label}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}", ATTR, "-define:ODIN_TEST_THREADS=1",
                                               "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", *flags, f"-out:{RUN}/unit-{label}-{mode}"])
        require(bool(names) and re.search(rf"Finished {len(names)} tests?\b", out) is not None,
                f"unit-{label}-{mode} did not finish exactly {len(names)} tests")

# 5. Model.
spec = "odin/eventvalidation/eventvalidation.qnt"
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=2000", "--max-steps=20",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, out = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "20", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, out)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 6. Production replay and targeted mutants.
NAMED = ["success", "empty", "mixed_misses", "denied_scope", "bad_config", "failed_config", "late_failure", "restored",
         "usage", "short_write"]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/eventvalidation/replay", *check_modes.plain(), "-vet", ATTR, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    if require(all(p.is_file() for p in named), "a named trace is missing"):
        run("replay-named", [exe, *named])
        for mutant in MUTANTS if faults else ():
            bad = RUN / f"replay-{mutant}"
            ok, _ = run(f"mutant-build-{mutant}", ["odin", "build", "odin/eventvalidation/replay", *check_modes.plain(), "-vet", ATTR,
                                                   f"-define:EVENTVALIDATION_MUTANT={mutant}", f"-out:{bad}"])
            if ok:
                run(f"mutant-rejected-{mutant}", [bad, *named], expect=(1,))
        if faults:
            run("replay-restored", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

# 7. Independent consumers.
for name in ("event_validation_consumer", "event_validation_provider"):
    for mode in check_modes.select(("none", "speed")):
        out_path = RUN / f"{name}-{mode}"
        ok, _ = run(f"build-{name}-{mode}", ["odin", "build", f"tests/{name}", "-vet", f"-o:{mode}", f"-out:{out_path}"])
        if ok:
            run(f"run-{name}-{mode}", [out_path])

# 8. Real executables, link check and CLI fixtures.
builds = {}
for mode in check_modes.select(("none", "speed")):
    (RUN / mode).mkdir()
    out_path = RUN / mode / "noko"
    ok, _ = run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", f"-o:{mode}", ATTR, f"-out:{out_path}"])
    if ok:
        builds[mode] = out_path
        try:
            check_link.check(out_path, ROOT)
            print(f"ok   link-{mode}: pinned SQLite, no system library", flush=True)
        except AssertionError as exc:
            require(False, f"link-{mode}: {exc}")
if len(builds) == len(check_modes.select(("none", "speed"))):
    run("cli-fixtures", ["python", "-B", "tests/event_validation/check.py", builds["none"], check_modes.path(builds, "speed")])
else:
    require(False, "a noko build failed, so the CLI fixtures did not run")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("event validation gate ok")
