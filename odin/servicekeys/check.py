#!/usr/bin/env python3
"""Gate for odin/servicekeys and odin/servicekeys/local.

Run through `.raven/raven builds run -- python -B odin/servicekeys/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit; its exit status and complete log path are printed. The stages: package
boundaries, public API probes, Raven Lean proof with a scan for proof holes,
checked and speed tests with exact counts, Quint typecheck, named witnesses,
invariant and simulation, ITF replay through the public pure procedures from a
separate package, replay negative controls and six built mutants that must each
diverge from a correct trace. A build error never counts as a rejected mutant.
Standard library only.
"""
import atexit
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "servicekeys"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(os.path.realpath(run_dir(ROOT))) / "servicekeys-check"
RUN.mkdir(mode=0o700)
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SEED = "12345"
PURE_TESTS = 6
LOCAL_TESTS = 8
FAILURES = []
COUNTER = [0]


def private_run_dir():
    """Create a private 0700 run directory under the AGENTS build path.

    The key store refuses a directory below an ancestor that others can write.
    The root is derived under the canonical per-user temp directory, so every
    ancestor is owned by the user or root and not writable by others. Nothing
    here relaxes a permission. Only the returned directory is removed at exit.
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


PRIVATE = private_run_dir()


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


# 1. Boundaries. The pure package and the replay stay free of every effect.
OUTER = ["odin/cmd", "odin/flowapi", "odin/runtimesession", "odin/runhost", "odin/operator", "vendor/odin-graphql",
         "vendor/miko", "vendor/hako"]


def deps(label, package, require_list=(), forbid=()):
    cmd = ["python", "-B", DEPS, package]
    for item in require_list:
        cmd += ["--require", item]
    for item in forbid:
        cmd += ["--forbid", item]
    run(label, cmd)


deps("deps-pure", "odin/servicekeys", forbid=["odin/servicekeys/local", *OUTER])
deps("deps-local", "odin/servicekeys/local", ["odin/servicekeys"], OUTER)
deps("deps-replay", "odin/servicekeys/replay", ["odin/servicekeys"], ["odin/servicekeys/local", "odin/cmd",
     "odin/flowapi", "odin/runhost", "vendor/hako", "vendor/odin-graphql", "vendor/miko"])
deps("deps-cli", "odin/cmd/noko", ["odin/servicekeys", "odin/servicekeys/local", "odin/operator"])
IMPORT = re.compile(r'^\s*(?:foreign\s+)?import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"{source.name} imports {imp}")
require(any("libhako_sqlite.a" in p.read_text() for p in (PKG / "local").glob("*.odin")), "local does not link Hako")

# 2. Public API.
PROBE = RUN / "probes"
PROBE.mkdir()
POSITIVE = '''package main
import sk "sk:servicekeys"
import keylocal "sk:servicekeys/local"
main :: proc() {
	l := sk.Ledger{}
	g, _ := sk.issue(l, {1, 2}, 1, {.Catalog_Read}, 60)
	_ = sk.admit(l, g, sk.Mount{}, true, {.Catalog_Read})
	store: keylocal.Store
	_, _, _ = keylocal.identify(&store, "")
	_, _ = keylocal.dispatch(&store, {}, {.Catalog_Read})
}
'''
NEGATIVE = {
    "private-digest": "_ = keylocal.digest_of",
    "private-session": "s: keylocal.Session",
    "private-row": "r: keylocal.Row",
    "private-sql": "_ = keylocal.sql_run",
}
(PROBE / "positive").mkdir()
(PROBE / "positive" / "main.odin").write_text(POSITIVE)
run("api-positive", ["odin", "check", PROBE / "positive", f"-collection:sk={ROOT / 'odin'}"])
for name, line in NEGATIVE.items():
    d = PROBE / name
    d.mkdir()
    (d / "main.odin").write_text(f'package main\nimport keylocal "sk:servicekeys/local"\nmain :: proc() {{\n\t{line}\n}}\n')
    ok, text = run(f"api-negative-{name}", ["odin", "check", d, f"-collection:sk={ROOT / 'odin'}"], expect=(1,))
    require(ok and re.search(r"not exported|undeclared|private", text, re.I) is not None,
            f"probe {name} did not fail on a private name")

# 3. Lean, and no proof hole.
lean = PKG / "proofs" / "ServiceKeys.lean"
ok, text = run("lean", [".raven/raven", "lean", "prove", lean])
require("sorryAx" not in text, "the proof depends on sorryAx")
source = re.sub(r"/-.*?-/", "", lean.read_text(), flags=re.S)
source = re.sub(r"--[^\n]*", "", source).replace("#print axioms", "")
for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
    require(not re.search(rf"\b{hole}\b", source), f"proof mentions {hole}")

# 4. Native tests in both optimization modes, with bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    flags = ["-vet", f"-o:{mode}", "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
    ok, text = run(f"unit-pure-{mode}", ["odin", "test", "odin/servicekeys", *flags, f"-out:{RUN}/pure-{mode}"])
    require(ok and re.search(rf"Finished {PURE_TESTS} tests", text), f"pure {mode}: expected {PURE_TESTS} tests")
    fixtures = PRIVATE / f"fixtures-{mode}"
    fixtures.mkdir(mode=0o700)
    ok, text = run(f"unit-local-{mode}", ["odin", "test", "odin/servicekeys/local", *flags,
                                          f"-define:SERVICEKEY_TEST_ROOT={fixtures}", f"-out:{RUN}/local-{mode}"])
    require(ok and re.search(rf"Finished {LOCAL_TESTS} tests", text), f"local {mode}: expected {LOCAL_TESTS} tests")

# 5. Model.
spec = "odin/servicekeys/servicekeys.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
NAMED = ["issue_allow", "narrowed_denial", "expiry_rollback", "revoke_reopen", "identity", "generation_replacement"]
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
def build_replay(label, mutant=None):
    exe = RUN / f"replay-{label}"
    cmd = ["odin", "build", "odin/servicekeys/replay", *check_modes.plain(), "-vet", "-vet-packages:main,servicekeys", f"-out:{exe}"]
    if mutant:
        cmd.append(f"-define:SERVICEKEYS_MUTANT={mutant}")
    built, _ = run(f"replay-build-{label}", cmd)
    return exe if built else None


def reject(runner, path, *needles):
    COUNTER[0] += 1
    p = subprocess.run([str(runner), str(path)], capture_output=True, text=True, timeout=60)
    out = p.stdout + p.stderr
    log = RUN / f"{COUNTER[0]:02d}-reject-{Path(path).name}.log"
    log.write_text(out + f"\n[exit {p.returncode}]\n")
    good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-KEY-MARKER" not in out
    print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode} log: {log}", flush=True)
    if not good:
        FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")
    return out


exe = build_replay("production")
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if exe and require(all(p.is_file() for p in named), "a named trace is missing"):
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    def mutate(name, edit):
        data = json.loads((traces / "issue_allow_run.itf.json").read_text())
        edit(data["states"])
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    reject(exe, mutate("m-outcome.json", lambda s: s[1].__setitem__("outcome", "refused")), "STATE_MISMATCH", "outcome")
    reject(exe, mutate("m-floor.json", lambda s: s[1].__setitem__("floor", {"#bigint": "7"})), "STATE_MISMATCH", "floor")
    reject(exe, mutate("m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-KEY-MARKER")), "DECODE")
    reject(exe, mutate("m-range.json", lambda s: s[1].__setitem__("inScopes", {"#bigint": "99"})), "DECODE")

    # 7. Built mutants. Each must build, then diverge on the trace that exercises it.
    MUTANTS = {
        "inclusive_expiry": "expiry_rollback",
        "lost_floor": "expiry_rollback",
        "cleared_revoke": "revoke_reopen",
        "ignored_identity": "identity",
        "ignored_generation": "generation_replacement",
        "scope_union": "narrowed_denial",
    }
    kept = RUN / "divergences"
    kept.mkdir()
    for mutant, witness in MUTANTS.items():
        mutant_exe = build_replay(mutant, mutant)
        if not mutant_exe:
            continue
        trace = traces / f"{witness}_run.itf.json"
        out = reject(mutant_exe, trace, "STATE_MISMATCH")
        shutil.copy(trace, kept / f"{mutant}.{witness}.seed{SEED}.itf.json")
        (kept / f"{mutant}.diff.txt").write_text(out)

print(f"checked {COUNTER[0]} stages, logs in {RUN}", flush=True)
if FAILURES:
    print("FAILURES:", flush=True)
    for f in FAILURES:
        print(" -", f, flush=True)
    sys.exit(1)
print("servicekeys gate ok", flush=True)
