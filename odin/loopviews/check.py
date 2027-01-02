#!/usr/bin/env python3
"""Gate for odin/loopviews, the pure projection, diff and publication decisions
of `noko workflow serve --loop-views`.

Run through `.raven/raven builds run -- python -B odin/loopviews/check.py` so
RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit. Its command line, exit status and complete log path are printed. Stages:
package boundary, the Lean proof with the shared vectors and two negative
controls, checked and speed unit tests with exact counts, the external consumer
and private probe, Quint typecheck, named witnesses, invariant and Rust
simulation, ITF replay through production, trace negative controls and four
mutants applied to private source copies. Standard library only, no network.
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
PKG = ROOT / "odin" / "loopviews"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "loopviews-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COUNTER = [0]

NAMED = ["success", "alias", "unknown_owner", "mutation_kind", "ungranted_baseline", "stale_revision",
         "poisoned_alias", "fence_lost", "failed_close", "unconfirmed", "open_failure", "second_dispatch",
         "duplicate_while_granted", "empty_selection", "disconnect", "hard_exit"]
# Each mutant edits one production line of a private copy and names its witness.
MUTANTS = {
    "membership": ("loopviews/batch.odin", "return 0, false // membership", "return 0, true // membership",
                   "ungranted_baseline"),
    "revision": ("loopviews/batch.odin", "same := revision == b.revisions[slot] // revision",
                 "same := revision > 0 // revision", "stale_revision"),
    "ownership": ("loopviews/batch.odin", "owned := held // ownership", "owned := held || true // ownership",
                  "fence_lost"),
    "dispatch": ("runtimesession/runtimesession.odin",
                 "if s.base.dispatches != 0 || s.read != .Idle { return false }",
                 "if s.read == .Granted && !s.base.borrow { return false }", "second_dispatch"),
}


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
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundary. The package is pure.
run("deps", ["python", "-B", DEPS, "odin/loopviews", "--forbid", "odin/cmd", "--forbid", "odin/runhost",
             "--forbid", "odin/runstore", "--forbid", "odin/flowapi", "--forbid", "odin/runtimesession",
             "--forbid", "vendor"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    allowed = {"core:mem"} if not source.name.endswith("_test.odin") else {
        "core:mem", "core:strconv", "core:strings", "core:testing"}
    for imp in IMPORT.findall(source.read_text()):
        require(imp in allowed, f"{source.name} imports {imp}")
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/loopviews", "--require", "odin/runhost",
                     "--require", "odin/runtimesession", "--require", "odin/flowapi"])
command = (ROOT / "odin/cmd/noko/loop_server_darwin.odin").read_text()
for name in ("loop_reader_open", "loop_reader_load", "loop_reader_confirm", "loop_reader_close"):
    require(len(re.findall(rf"runhost\.{name}\(", command)) == 1, f"the command does not use runhost.{name} exactly once")
require("gql.execute_json(" in command and "execute_single_json" not in command, "the command uses the wrong executor")
require("runstore" not in command, "the command reaches the store codecs")

# 2. Lean with the shared vectors, then two negative controls that must fail.
proof = (PKG / "proofs/LoopViews.lean").read_text()
require(re.search(r"\b(sorry|axiom|admit)\b", proof) is None, "the proof uses sorry, axiom or admit")
run("lean", [".raven/raven", "lean", "prove", "odin/loopviews/proofs/LoopViews.lean"])
proof_end = "end LoopViews\n"


def lean_rows(text):
    return "[" + ", ".join("(%s, %s)" % tuple(part.split(":")) for part in text.split(",")) + "]"


lean_dir = RUN / "lean"
lean_dir.mkdir()
vectors = [line.split("|") for line in (PKG / "proofs/vectors.txt").read_text().splitlines() if line]
require(len(vectors) == 7, "the vector table does not hold exactly 7 rows")
examples = "".join(
    f"example : publish {lean_rows(grants)} {lean_rows(rows)} false {'true' if fence == 'held' else 'false'} "
    f"{'true' if settle == 'settled' else 'false'} = {'true' if want == 'publish' else 'false'} := by decide\n"
    for _, grants, rows, fence, settle, want in vectors)
axioms = "".join(f"#print axioms {name}\n" for name in
                 ("rows_sound", "publish_sound", "comparison_covered", "poisoned_never_publishes", "poison_absorbing",
                  "page_total_bounded"))
vectors_file = lean_dir / "Vectors.lean"
shutil.copyfile(PKG / "proofs/LoopViews.lean", vectors_file)
fault_controls.adapt(vectors_file, proof_end, examples + axioms + proof_end)
ok, out = run("lean-vectors", [".raven/raven", "lean", "prove", lean_dir / "Vectors.lean"])
require("sorryAx" not in out, "an audited theorem depends on sorryAx")
controls = {
    # Publication without the revision rows is unsound.
    "Rows": "theorem control_rows (g rows : List (Nat × Nat)) (p f s : Bool) (h : (!p && f && s) = true) :\n"
            "    publish g rows p f s = true := by\n  simp [publish] at h ⊢\n  exact h\n",
    # A lost fence does not publish.
    "Fence": "theorem control_fence : publish [(1, 1)] [(1, 1)] false false true = true := by decide\n",
}
faults = fault_controls.wanted("verify:graphql-loop-views", [
    *((name, PKG / "proofs/LoopViews.lean", proof_end) for name in controls),
    *((name, ROOT / "odin" / leaf, old) for name, (leaf, old, _, _) in MUTANTS.items()),
])
base = proof.removesuffix(proof_end)
for name, body in controls.items() if faults else ():
    path = lean_dir / f"{name}.lean"
    path.write_text(base + body + "end LoopViews\n")
    theorem = f"control_{name.lower()}"
    ok, out = run(f"lean-control-{name.lower()}", [".raven/raven", "lean", "prove", path], expect=(1, 2))
    text = path.read_text()
    line = text[:text.index(f"theorem {theorem}")].count("\n") + 1
    hit = theorem in out or any(int(n) >= line for n in re.findall(rf"{name}\.lean:(\d+)", out))
    require(ok and hit, f"the {name} control did not fail on {theorem}")

# 3. Native tests in both modes with an exact count.
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/loopviews", "-vet", f"-o:{mode}", ATTR,
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(ok and re.search(r"Finished 7 tests", out) is not None, f"unit-{mode} did not run exactly 7 tests")

# 4. Public consumer and the negative private access probe.
run("deps-consumer", ["python", "-B", DEPS, "tests/loopviews_consumer", "--require", "odin/loopviews",
                      "--forbid", "odin/cmd", "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "vendor"])
for mode in check_modes.select(("none", "speed")):
    built, _ = run(f"consumer-{mode}", ["odin", "build", "tests/loopviews_consumer", "-vet", "-vet-packages:main",
                                        f"-o:{mode}", f"-out:{RUN}/consumer-{mode}"])
    if built:
        ok, out = run(f"consumer-run-{mode}", [RUN / f"consumer-{mode}"])
        require(ok and "loopviews consumer ok" in out, f"consumer-{mode} did not report success")
ok, out = run("private-probe", ["odin", "check", "tests/loopviews_consumer/private_probe"], expect=(1,))
require(ok and "node_equal" in out, "the private access probe did not fail on the private name")

# 5. Model.
spec = "odin/loopviews/loopviews.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=60",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "60", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 6. Replay through production, trace controls and source mutants.
FLAGS = ["-vet", "-vet-packages:main,loopviews", ATTR]
exe = RUN / "replay"
built, _ = run("build-replay", ["odin", "build", "odin/loopviews/replay", *check_modes.plain(), *FLAGS, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named witness trace is missing")
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    def diverges(binary, path, needle, label):
        COUNTER[0] += 1
        p = subprocess.run([str(binary), str(path)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-{label}.log").write_text(out)
        good = p.returncode == 1 and needle in out and "SYNTHETIC-LOOP-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} {label}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"{label} was not rejected as expected")

    def altered(name, edit):
        value = json.loads((traces / "success_run.itf.json").read_text())
        edit(value["states"])
        path = RUN / name
        path.write_text(json.dumps(value))
        return path

    diverges(exe, altered("m-published.json", lambda s: s[-1].__setitem__("published", not s[-1]["published"])),
             "STATE_MISMATCH", "control-published")
    diverges(exe, altered("m-loads.json", lambda s: s[-1].__setitem__("loads", {"#bigint": "9"})),
             "STATE_MISMATCH", "control-loads")
    diverges(exe, altered("m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-LOOP-MARKER")),
             "DECODE", "control-op")
    diverges(exe, altered("m-id.json", lambda s: s[1].__setitem__("inId", {"#bigint": "1000000"})),
             "DECODE", "control-id")

    for mutant, (leaf, old, new, witness) in MUTANTS.items() if faults else ():
        # A private tree: the edited package is a copy, every other one a link.
        # Package tests #load repository fixtures, so those directories are linked too.
        copy = RUN / f"mutant-{mutant}"
        (copy / "odin").mkdir(parents=True)
        for name in ("vendor", "examples"):
            (copy / name).symlink_to(ROOT / name, target_is_directory=True)
        edited = {"loopviews", "runtimesession"}
        for package in (ROOT / "odin").iterdir():
            if package.name not in edited:
                (copy / "odin" / package.name).symlink_to(package, target_is_directory=package.is_dir())
        for package in edited:
            shutil.copytree(ROOT / "odin" / package, copy / "odin" / package)
        target = copy / "odin" / leaf
        source = target.read_text()
        if not require(source.count(old) == 1, f"mutant {mutant}: the production line is not unique"):
            continue
        target.write_text(source.replace(old, new))
        mexe = RUN / f"replay-{mutant}"
        built, _ = run(f"build-mutant-{mutant}", ["odin", "build", copy / "odin/loopviews/replay", *check_modes.plain(), ATTR, f"-out:{mexe}"])
        if built:
            diverges(mexe, traces / f"{witness}_run.itf.json", "STATE_MISMATCH", f"mutant-{mutant}")
    run("replay-restored", [exe, traces / "success_run.itf.json"])

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\nloopviews gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
