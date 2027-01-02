#!/usr/bin/env python3
"""Gate of `mise run verify:configuration-admin`.

Run through `.raven/raven builds run -- python -B tests/graphql_admin_configuration/gate.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command.
Its command line, exit status and complete log path are recorded. Stdlib only.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1]))
import native_tests  # noqa: E402
import native_tests_check  # noqa: E402

if len(sys.argv) != 1:
    sys.exit("usage: gate.py")
if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(tempfile.mkdtemp(prefix="configadmin-gate.", dir=run_dir(ROOT))).resolve()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PKG = ROOT / "odin" / "configadmin"
SPEC = PKG / "configadmin.qnt"
FAILURES = []
COUNTER = [0]


def run(label, cmd, expect=(0,), cwd=ROOT, needles=(), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    text = out.decode("utf-8", "replace")
    ok = code in expect and all(n in text for n in needles)
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
        print("\n".join(text.splitlines()[-30:]), flush=True)
    return ok, text


def checked(label, cmd, cwd=ROOT):
    """run for a test binary: a failed command ends the selection."""
    ok, out = run(label, cmd, cwd=cwd)
    if not ok:
        raise native_tests.Rejected(f"{label} failed")
    return out


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundaries, the single dispatch hook and independent public consumers.
run("deps-pure", ["python", "-B", DEPS, "odin/configadmin", "--forbid", "odin/localconfig", "--forbid", "odin/cmd",
                  "--forbid", "odin/flowapi", "--forbid", "odin/runhost", "--forbid", "odin/runstore",
                  "--forbid", "vendor/odin-graphql", "--forbid", "vendor/miko", "--forbid", "vendor/hako"])
run("deps-store", ["python", "-B", DEPS, "odin/localconfig", "--require", "odin/configadmin", "--forbid", "odin/cmd",
                   "--forbid", "odin/aicli", "--forbid", "odin/runhost", "--forbid", "vendor/odin-graphql"])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/configadmin", "--require", "odin/localconfig"])
main_text = (ROOT / "odin/cmd/noko/main.odin").read_text()
require(main_text.count("config_admin_serve_main(") == 1, "exactly one dispatch hook")

consumer = RUN / "consumer"
consumer.mkdir()
rel_pure = os.path.relpath(PKG, consumer)
rel_store = os.path.relpath(ROOT / "odin/localconfig", consumer)
public = (f'package main\nimport ca "{rel_pure}"\nimport lc "{rel_store}"\n'
          'main :: proc() {\n'
          '\t_, next := ca.gate(ca.Gate{true, true, true, 1, 1, true, true})\n'
          '\tloc, _ := lc.resolve("/nonexistent", "p")\n'
          '\t_, reason := lc.admin_snapshot(&loc)\n'
          '\tif next != 2 || reason == .None { panic("consumer") }\n}\n')
(consumer / "main.odin").write_text(public)
run("consumer", ["odin", "check", consumer, "-vet"])
private = RUN / "private-consumer"
private.mkdir()
(private / "main.odin").write_text(
    f'package main\nimport lc "{os.path.relpath(ROOT / "odin/localconfig", private)}"\n'
    'main :: proc() {\n\tp: lc.Profile\n\t_, _ = lc.read_base(&p)\n}\n')
run("private-access-refused", ["odin", "check", private], expect=(1,))

# The verdicts of both hold also when optimization removes asserts.
for label, flags in (("", []), ("-optimized", ["-O"])):
    run(f"one-shot-controls{label}", ["python", "-B", *flags, "tests/one_shot_test.py"])
    run(f"settings-record-controls{label}",
        ["python", "-B", *flags, "tests/graphql_admin_configuration/settings_record.py"])

# 2. Lean.
run("lean", [".raven/raven", "lean", "prove", "odin/configadmin/proofs/Configadmin.lean"])

# 3. Native tests with checked memory in both modes.
store = ROOT / "odin/localconfig"
ADMIN_TESTS = ["localconfig." + n for n in (
    "admin_publish_is_conditional_and_preserving",
    "admin_publish_refuses_bad_records_pins_and_capacity",
    "admin_publish_refuses_while_locked",
    "admin_publish_faults_are_transparent")]
HOST_TESTS = ["main." + n for n in (
    "config_admin_foreign_principals_open_nothing",
    "config_admin_ungranted_argument_opens_nothing")]
CHECKED = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]


def store_pair(binaries, mode, package, scratch, report):
    """One store binary, run twice in private directories of its own under
    scratch. Returns the output of each run that passed."""
    flags = ["-vet", f"-o:{mode}", "-define:LOCALCONFIG_FAULTS=true", *CHECKED]
    passed = {}
    for label, names in (("admin", ADMIN_TESTS), ("store", None)):
        fixture = Path(tempfile.mkdtemp(prefix=f"{label}-{mode}.", dir=scratch))
        (fixture / ".raven").mkdir()
        try:
            if names is None:
                passed[label] = binaries.suite(f"unit-{label}-{mode}", package, flags, cwd=fixture)
            else:
                passed[label] = binaries.select(f"unit-{label}-{mode}", package, flags, names, cwd=fixture)
        except native_tests.Rejected as error:
            report(f"unit-{label}-{mode}: {error}")
    return passed


# The control of that pair: a recorder stands for the compiler and the binary.
for mode in check_modes.select(("none", "speed")):
    native_tests_check.admin_store_control(store_pair, mode, store, Path(tempfile.mkdtemp(prefix="pair.", dir=RUN)))

binaries = native_tests.Binaries(RUN, checked)
for mode in check_modes.select(("none", "speed")):
    run(f"unit-pure-{mode}", ["odin", "test", PKG, "-vet", f"-o:{mode}", *CHECKED, f"-out:{RUN}/pure-{mode}"],
        needles=("Finished 5 tests",))
    try:
        binaries.select(f"unit-host-{mode}", "odin/cmd/noko",
                        ["-vet", "-vet-packages:main", f"-o:{mode}", *CHECKED], HOST_TESTS)
    except native_tests.Rejected as error:
        require(False, f"unit-host-{mode}: {error}")
    store_pair(binaries, mode, store, RUN, lambda what: require(False, what))

# 4. Model, production replay and negative controls.
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", SPEC.relative_to(ROOT)])
NAMED = ["six_effects", "revision_fence", "profile_fence", "binding", "presence", "preservation",
         "duplicate_directory", "competing_writer", "invalid", "fault", "exhausted"]
run("quint-named-runs", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=30",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", SPEC.relative_to(ROOT), "safe", "100", "30", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")


def build_replay(label, *defines):
    exe = RUN / label
    built, _ = run(f"{label}-build", ["odin", "build", "odin/configadmin/replay", "-vet",
                                      "-vet-packages:main,configadmin", ATTR, *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe if built else None


REPLAY_MUTANTS = (("revision", "revision_fence"), ("profile", "profile_fence"), ("binding", "binding"),
                      ("presence", "presence"), ("preserve", "preservation"), ("increment", "six_effects"))
MUTANTS = {
    "revision": ("expected <= 0 or expected != stored", "false"),
    "profile": ('val fenced = kind == "http" or profile', 'val fenced = true or kind == "http" or profile'),
    "binding": ("not(principal) or not(covered)", "false"),
    "presence": ("port' = if (published and kind == \"http\" and patched) value else port",
                 "port' = if (published and kind == \"http\") value else port"),
    "preserve": ("vars' = if (published and kind == \"instance\" and patched) value else vars",
                 "vars' = if (published and kind == \"instance\" and patched) value else 0"),
    "increment": ("revision' = if (published) revision + 1 else revision",
                  "revision' = if (published) revision + 2 else revision"),
}

faults = fault_controls.wanted("verify:configuration-admin", [
    *fault_controls.defines("CA_MUTANT", (name for name, _ in REPLAY_MUTANTS), "odin/configadmin/replay"),
    *((f"model {name}", SPEC, old) for name, (old, _) in MUTANTS.items()),
])

exe = build_replay("replay")
if exe:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named trace is missing")
    run("replay-named", [exe, *named])
    if simulated:
        run("replay-simulated", [exe, *sorted(simulated.glob("*.itf.json"))])
for mutant, trace in REPLAY_MUTANTS if faults else ():
    broken = build_replay(f"replay-{mutant}", f"-define:CA_MUTANT={mutant}")
    if broken:
        run(f"replay-{mutant}-diverges", [broken, traces / f"{trace}_run.itf.json"], expect=(1,),
            needles=("STATE_MISMATCH",))
if faults and exe:
    run("replay-restored", [exe, *[traces / f"{n}_run.itf.json" for n in NAMED]])

model = SPEC.read_text()
for name, (old, new) in MUTANTS.items() if faults else ():
    if not require(model.count(old) == 1, f"the {name} guard is not unique in the model"):
        continue
    where = RUN / f"model-{name}"
    where.mkdir()
    (where / "configadmin.qnt").write_text(model.replace(old, new))
    run(f"model-{name}-fails", ["quint", "test", where / "configadmin.qnt", "--match", "_run$", "--backend", "rust",
                                "--seed=12345"], expect=(1,))
if faults:
    run("model-restored", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", "--seed=12345"])

# 5. The real CLI in both modes.
binaries = []
for mode in check_modes.select(("none", "speed")):
    binary = RUN / f"noko-{mode}"
    built, _ = run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                    "-vet-packages:main,localconfig,configadmin", f"-o:{mode}", f"-out:{binary}"])
    if built:
        binaries.append(binary)
if require(len(binaries) == len(check_modes.select(("none", "speed"))), "every selected build is required"):
    _, text = run("acceptance", ["python", "-B", "tests/graphql_admin_configuration/check.py", *binaries])
    print("\n".join(text.splitlines()[-12:]), flush=True)

print(f"logs: {RUN}")
if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("verify:configuration-admin ok")
