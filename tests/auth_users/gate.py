#!/usr/bin/env python3
"""Gate for `noko auth` (docs/migration/noko-local-user-management.md).

Run through `.raven/raven builds run -- python -B tests/auth_users/gate.py` so
RAVEN_RUN_DIR names private scratch. Every stage runs in the foreground and
prints its exit status and complete log path. All binaries, traces, fixtures,
HOME directories and temp files stay inside that run. A build error never
counts as a rejected mutant or probe. Standard library only.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests" / "auth_users"
PKG = ROOT / "odin" / "authusers"
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests" / "launch_profiles"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
from sources import scratch_tree  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(os.path.realpath(run_dir(ROOT))) / "auth-users"
RUN.mkdir(mode=0o700)
TMP = RUN / "tmp"
TMP.mkdir(mode=0o700)
os.environ.update(TMPDIR=str(TMP), TMP=str(TMP), TEMP=str(TMP))
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SEED = "12345"
TEST_COUNTS = {"odin/authusers": 6, "odin/authusers/local": 7, "odin/authcli": 4}
FAILURES = []
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800):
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
    if not ok:
        print(out.decode("utf-8", "replace")[-4000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundaries. The decisions and the replay stay free of every effect.
OUTER = ["odin/cmd", "odin/aicli", "odin/flowapi", "odin/runhost", "odin/servicekeys", "vendor/odin-graphql",
         "vendor/miko", "vendor/hako"]


def deps(label, package, require_list=(), forbid=()):
    cmd = ["python", "-B", DEPS, package]
    for item in require_list:
        cmd += ["--require", item]
    for item in forbid:
        cmd += ["--forbid", item]
    run(label, cmd)


deps("deps-pure", "odin/authusers", forbid=["odin/authusers/local", "odin/authcli", *OUTER])
deps("deps-local", "odin/authusers/local", ["odin/authusers"], ["odin/authcli", *OUTER])
deps("deps-replay", "odin/authusers/replay", ["odin/authusers"], ["odin/authusers/local", "odin/authcli", *OUTER])
deps("deps-cli", "odin/authcli", ["odin/authusers", "odin/authusers/local"], OUTER)
deps("deps-noko", "odin/cmd/noko", ["odin/authcli", "odin/authusers", "odin/authusers/local", "odin/operator"])
IMPORT = re.compile(r'^\s*(?:foreign\s+)?import\s+(?:\w+\s+)?"([^"]+)"', re.M)
PURE_IMPORTS = {"core:slice", "core:strings", "core:unicode/utf8"}
for source in sorted(PKG.glob("*.odin")):
    if not source.name.endswith("_test.odin"):
        extra = set(IMPORT.findall(source.read_text())) - PURE_IMPORTS
        require(not extra, f"{source.name} imports {sorted(extra)}")
for source in [*PKG.rglob("*.odin"), *(ROOT / "odin" / "authcli").glob("*.odin")]:
    if not source.name.endswith("_test.odin") and source.parent.name != "replay":
        require("example.test" not in source.read_text(), f"{source.name} holds a fixture value")

# 2. Public API.
PROBE = RUN / "probes"
PROBE.mkdir()
NEGATIVE = {
    "private-read": 'import authlocal "au:authusers/local"\nmain :: proc() {\n\t_ = authlocal.read_store\n}\n',
    "private-decode": 'import authlocal "au:authusers/local"\nmain :: proc() {\n\t_ = authlocal.decode\n}\n',
    "private-publish": 'import authlocal "au:authusers/local"\nmain :: proc() {\n\t_ = authlocal.publish\n}\n',
    "private-work": 'import authlocal "au:authusers/local"\nmain :: proc() {\n\tw: authlocal.Work\n\t_ = w\n}\n',
    "private-label": 'import au "au:authusers"\nmain :: proc() {\n\t_ = au.valid_label\n}\n',
}
for name, body in NEGATIVE.items():
    directory = PROBE / name
    directory.mkdir()
    (directory / "main.odin").write_text("package main\n" + body)
    ok, text = run(f"api-negative-{name}", ["odin", "check", directory, f"-collection:au={ROOT / 'odin'}"], expect=(1,))
    require(ok and re.search(r"not exported|undeclared|private", text, re.I) is not None,
            f"probe {name} did not fail on a private name")

# 3. Lean, and no proof hole.
lean = PKG / "proofs" / "AuthUsers.lean"
ok, text = run("lean", [".raven/raven", "lean", "prove", lean])
require("sorryAx" not in text and "warning:" not in text, "the proof has a warning or depends on sorryAx")
source = re.sub(r"/-.*?-/", "", lean.read_text(), flags=re.S)
source = re.sub(r"--[^\n]*", "", source)
for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
    require(not re.search(rf"\b{hole}\b", source), f"proof mentions {hole}")

# 4. Native tests in both optimization modes, with bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    fixtures = RUN / f"fixtures-{mode}"
    fixtures.mkdir(mode=0o700)
    for package, count in TEST_COUNTS.items():
        label = f"unit-{package.replace('/', '-')}-{mode}"
        flags = ["-vet", f"-o:{mode}", "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                 f"-out:{RUN}/{label}"]
        if package == "odin/authusers/local":
            flags.append(f"-define:AUTHUSERS_TEST_ROOT={fixtures}")
        ok, text = run(label, ["odin", "test", package, *flags])
        require(ok and re.search(rf"Finished {count} tests?\b", text), f"{label}: expected {count} tests")

# 5. Model.
spec = "odin/authusers/authusers.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
NAMED = ["success", "expiry", "saturation", "crowd", "scope", "disabled", "missing", "repeat", "peer", "rollback"]
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=10000", "--max-steps=30",
                        f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "30", SEED])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")


# 6. Replay through production.
MUTANTS = {
    "inclusive_expiry": ("expiry", 4),
    "capacity_off_by_one": ("saturation", 4),
    "wrong_target": ("peer", 5),
    "repeat_write": ("repeat", 3),
    "ignored_rollback": ("rollback", 1),
}

faults = fault_controls.wanted("verify:auth-users", fault_controls.defines(
    "AUTHUSERS_MUTANT", MUTANTS, PKG / "replay"))


def build_replay(label, mutant=None):
    exe = RUN / f"replay-{label}"
    cmd = ["odin", "build", "odin/authusers/replay", *check_modes.plain(), "-vet", "-vet-packages:main,authusers", f"-out:{exe}"]
    if mutant:
        cmd.append(f"-define:AUTHUSERS_MUTANT={mutant}")
    built, _ = run(f"replay-build-{label}", cmd)
    return exe if built else None


def reject(label, runner, path, *needles):
    ok, out = run(f"reject-{label}", [runner, path], expect=(1,), timeout=300)
    require(ok and all(n in out for n in needles), f"negative control {label} was not rejected as expected")
    return out


exe = build_replay("production")
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if exe and require(all(p.is_file() for p in named), "a named trace is missing"):
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    def altered(name, key, value):
        data = json.loads((traces / "success_run.itf.json").read_text())
        data["states"][1][key] = value
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    reject("outcome", exe, altered("m-outcome.json", "outcome", "refused"), "STATE_MISMATCH", "outcome")
    reject("expiry", exe, altered("m-expiry.json", "exp1", {"#bigint": "7"}), "STATE_MISMATCH", "exp1")
    reject("op", exe, altered("m-op.json", "op", "other"), "DECODE")
    reject("range", exe, altered("m-range.json", "inName", {"#bigint": "99"}), "DECODE")

    # Built mutants. Each must build, then diverge at its step of its witness.
    if faults:
        kept = RUN / "divergences"
        kept.mkdir()
        for mutant, (witness, step) in MUTANTS.items():
            mutant_exe = build_replay(mutant, mutant)
            if not mutant_exe:
                continue
            trace = traces / f"{witness}_run.itf.json"
            out = reject(mutant, mutant_exe, trace, "STATE_MISMATCH", f" step {step} action ")
            shutil.copy(trace, kept / f"{mutant}.{witness}.seed{SEED}.itf.json")
            (kept / f"{mutant}.diff.txt").write_text(out)
        # The unmutated build replays cleanly again.
        run("replay-restored", [exe, *named])

# 7. An independent public consumer and the real CLI, checked and optimized.
binaries = []
for mode in check_modes.select(("none", "speed")):
    consumer = RUN / f"consumer-{mode}"
    built, _ = run(f"consumer-build-{mode}", ["odin", "build", TESTS / "consumer", "-vet", f"-o:{mode}",
                                              f"-out:{consumer}"])
    if built:
        base = RUN / f"consumer-store-{mode}"
        base.mkdir(mode=0o700)
        ok, text = run(f"consumer-{mode}", [consumer, base / "store", "https://consumer.example.test", "kim", "lee"])
        require(ok and text == "43 43 true None None Missing 2 kim=false lee=true\n", f"consumer {mode} result")
    binary = RUN / f"noko-{mode}"
    built, _ = run(f"noko-build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                          "-vet-packages:main,authcli,authusers,authlocal", f"-o:{mode}",
                                          f"-out:{binary}"])
    if built:
        binaries.append(binary)
if require(len(binaries) == len(check_modes.select(("none", "speed"))), "every selected build is required"):
    cli_work = RUN / "cli"
    cli_work.mkdir(mode=0o700)
    run("cli-acceptance", ["python", "-B", TESTS / "cli.py", cli_work, *binaries])

# 8. Without the dispatch hook the real CLI check fails. The fallback is
# replaced too, so a probe can never start a provider.
HOOK = '\tif len(args) >= 2 && args[1] == "auth" {\n\t\tos.exit(authcli.process_main(args[2:]))\n\t}\n'
tree = scratch_tree(RUN / "hookless", [
    ("odin/cmd/noko/main.odin", HOOK, "\t_ = authcli.process_main\n"),
    ("odin/cmd/noko/main.odin", "\tos.exit(aicli.process_main(args))\n", "\t_ = aicli.process_main\n\tos.exit(97)\n"),
])
hookless = RUN / "noko-hookless"
built, _ = run("hookless-build", ["odin", "build", tree / "odin" / "cmd" / "noko", *check_modes.plain(), f"-out:{hookless}"])
if built:
    probe = RUN / "hook-probe"
    probe.mkdir(mode=0o700)
    ok, text = run("hookless-rejected", ["python", "-B", TESTS / "cli.py", "--smoke", probe, hookless], expect=(1,))
    require(ok and "exit 97" in text, "the hookless build did not fail at the dispatch")
    if binaries:
        restored = RUN / "hook-restored"
        restored.mkdir(mode=0o700)
        run("hook-restored", ["python", "-B", TESTS / "cli.py", "--smoke", restored, binaries[0]])

print(f"checked {COUNTER[0]} stages, logs in {RUN}", flush=True)
if FAILURES:
    print("FAILURES:", flush=True)
    for f in FAILURES:
        print(" -", f, flush=True)
    sys.exit(1)
print("auth users gate ok", flush=True)
