#!/usr/bin/env python3
"""Gate for the typed review target proof and replay lane.

Run as `python -B odin/runstate/tests/review_targets_check.py SCRATCH` inside
`.raven/raven builds run`. SCRATCH is a private directory. Every stage is a
foreground command with a complete log. Stages are the package boundary and
public surface probes, the Lean proof with axiom audit and a rejected gate guard
mutation, the Quint model, named and seeded traces, replay through public
production calls in debug and speed builds and six compiling production mutants
that must diverge on named witnesses. Standard library only.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
SPEC = "odin/runstate/review_targets.qnt"
PROOF = "odin/runstate/proofs/ReviewTargets.lean"
REPLAY = "odin/runstate/review_targets_replay"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
RAVEN = ".raven/raven"
SEEDS = (42, 20260801)
SAMPLES = 300
STEPS = 40
THEOREMS = ("inv_step", "inv_run", "acceptance_requires_same_gate", "rejection_leaves_other",
            "pass_leaves_other", "history_is_projection")
ALLOWED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
DIRECTED = ("independent", "mirror", "redirect", "reorder", "restart", "cap", "foreign", "pass",
            "budget", "uncertain", "owner")
STATUSES = {"Prepared", "Stale", "Invalid", "Idle", "Frozen", "Rejected_Revision", "Restarted"}
CAUSES = {1, 2, 3, 7}
KIND = re.compile(r"step (\d+) action (\w+) kind (STATE_MISMATCH|ACTION_REJECTED)")

if len(sys.argv) != 2:
    sys.exit("usage: review_targets_check.py SCRATCH")
os.chdir(ROOT)
RUN = Path(sys.argv[1]).resolve() / "review-targets-proof"
RUN.mkdir(parents=True)
ENV = dict(os.environ, RAVEN_LEAN_SRC=os.environ.get("RAVEN_LEAN_SRC", str(ROOT)))
FAILURES = []
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, env=ENV, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           stdin=subprocess.DEVNULL, timeout=timeout)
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


def num(v):
    return int(v["#bigint"]) if isinstance(v, dict) else int(v)


# 1. Boundary. The replay is a separate consumer and production never names it.
run("deps-kernel", ["python", "-B", DEPS, "odin/reviewpersist", "--forbid", "odin/runstate",
                    "--forbid", "odin/runstore", "--forbid", "odin/runhost", "--forbid", "odin/planhost",
                    "--forbid", "odin/cmd", "--forbid", "vendor/raven"])
run("deps-replay", ["python", "-B", DEPS, REPLAY, "--require", "odin/runstate", "--require", "odin/reviewpersist",
                    "--require", "vendor/raven/quint-odin", "--forbid", "odin/runstore", "--forbid", "odin/runhost",
                    "--forbid", "odin/cmd"])
for package in ("reviewpersist", "runstate", "runstore", "runhost", "planhost/cli"):
    for source in sorted((ROOT / "odin" / package).glob("*.odin")):
        require("review_targets_replay" not in source.read_text(), f"{source.name} reaches the replay")

sys.path.insert(0, str(ROOT / "odin/planhost/tests"))
from review_persist_deps import probe, refused  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

SURFACE = (
    ("reviewpersist", ["target_valid", "target_name", "target_parse", "paired_create", "paired_history",
                       "paired_valid", "paired_reject", "paired_pass", "target_set_digest",
                       "target_proof_digest", "tagged_set", "tagged_set_valid", "MAX_TARGETED_SET_BYTES"],
     ["hasher_start", "hash_bytes", "text_ok"]),
    ("runhost", ["review_execute", "REVIEW_TARGET_TAG", "REVIEW_TARGET_FINDINGS_TAG"],
     ["review_target_input", "review_put"]),
)
with tempfile.TemporaryDirectory(dir=RUN, prefix="probe.") as td:
    for package, public, private in SURFACE:
        good = probe(Path(td), package, public, package + "-public")
        require(good.returncode == 0, f"{package} public probe: {good.stdout}{good.stderr}")
        bad = probe(Path(td), package, private, package + "-private")
        require(refused(bad, package, private), f"{package} private probe: {bad.stdout}{bad.stderr}")


# 2. Lean. Pristine success with checked axioms, then a rejected gate guard mutation.
def axioms(out):
    found = {}
    for m in re.finditer(r"'ReviewTargets\.(\w+)' depends on axioms: \[([^\]]*)\]", out):
        found[m.group(1)] = {a.strip() for a in m.group(2).split(",") if a.strip()}
    for m in re.finditer(r"'ReviewTargets\.(\w+)' does not depend on any axioms", out):
        found[m.group(1)] = set()
    return found


def prove_pristine(label):
    ok, out = run(label, [RAVEN, "lean", "prove", PROOF])
    if ok:
        seen = axioms(out)
        require(set(seen) == set(THEOREMS), f"{label}: axiom audit names {sorted(seen)}")
        require(all(a <= ALLOWED_AXIOMS for a in seen.values()), f"{label}: unexpected axioms {seen}")
        require("sorry" not in out, f"{label}: the output mentions sorry")


proof_text = (ROOT / PROOF).read_text()
require(re.search(r"\b(sorry|axiom|admit)\b", proof_text) is None, "the proof uses sorry, axiom or admit")
prove_pristine("lean")
guard = "s.pending = 0 ∧ g = s.active)"
if require(proof_text.count(guard) == 1, "the gate guard has no unique mutation site"):
    # g stays referenced so the unused variable lint cannot fail the mutant early.
    mutated = proof_text.replace(guard, "s.pending = 0 ∧ g = g)")
    controls = RUN / "lean-control"
    controls.mkdir()
    (controls / "NoGateGuard.lean").write_text(mutated)
    ok, out = run("lean-no-gate-guard", [RAVEN, "lean", "prove", controls / "NoGateGuard.lean"], expect=(1, 2))
    lines = mutated.splitlines()
    low = next(i for i, line in enumerate(lines, 1) if line.startswith("theorem inv_step"))
    high = next(i for i, line in enumerate(lines, 1) if line.startswith("theorem inv_run")) - 1
    errors = [int(n) for n in re.findall(r"NoGateGuard\.lean:(\d+):\d+: error", out)]
    require(ok and any(low <= n <= high for n in errors), "the gate guard mutation was not rejected inside inv_step")
    require(all(n >= low for n in errors), "the mutation caused an error before inv_step")
prove_pristine("lean-restored")

# 3. Quint. Typecheck, named witnesses, then seeded traces under the invariant.
traces = RUN / "traces"
directed = traces / "directed"
directed.mkdir(parents=True)
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [RAVEN, "quint", "check", SPEC])
run("quint-directed", ["quint", "test", SPEC, "--main=review_targets", "--match", "_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{directed}/{{test}}.itf.json"])
named = {p.name for p in directed.glob("*.itf.json")}
require(named == {f"{n}_run.itf.json" for n in DIRECTED}, f"directed witnesses differ: {sorted(named)}")
files = sorted(directed.glob("*.itf.json"))
for seed in SEEDS:
    where = traces / f"seed-{seed}"
    where.mkdir()
    run(f"quint-random-{seed}", ["quint", "run", SPEC, "--main=review_targets", "--backend=rust", f"--seed={seed}",
                                  "--invariant=safe", "--verbosity=1", f"--max-samples={SAMPLES}",
                                  f"--n-traces={SAMPLES}", f"--max-steps={STEPS}", f"--out-itf={where}/{{seq}}.itf.json"])
    found = sorted(where.glob("*.itf.json"))
    require(len(found) == SAMPLES, f"seed {seed} has {len(found)} traces")
    files += found
seen_status, seen_cause, accepted = set(), set(), 0
for path in files:
    states = json.loads(path.read_text())["states"]
    for row in states:
        seen_status.add(row["status"])
        seen_cause.add(num(row["st"]["cause"]))
    accepted += num(states[-1]["st"]["accepted"])
require(STATUSES <= seen_status, f"missing statuses {sorted(STATUSES - seen_status)}")
require(CAUSES <= seen_cause, f"missing causes {sorted(CAUSES - seen_cause)}")
require(accepted >= 1, "no trace ends in an acceptance")


# 4. Replay through public production calls in both compile modes.
def build(label, package, *flags):
    exe = RUN / label
    ok, _ = run(f"build-{label}", ["odin", "build", package, "-vet", *flags, f"-out:{exe}"])
    return exe if ok else None


for mode in check_modes.select(("none", "speed")):
    exe = build(f"replay-{mode}", REPLAY, f"-o:{mode}")
    if exe:
        label = f"replay-{mode}-all"
        ok, out = run(label, [exe, *files])
        want = f"Replayed {len(files)} traces (review-targets) leaks=0 bad_frees=0"
        require(ok and out.splitlines().count(want) == 1, f"{label}: missing exact summary {want}")

# 5. Compiling production mutants in a staged copy. Each must diverge on its witness.
stage = RUN / "stage"
(stage / "odin").mkdir(parents=True)
for entry in sorted((ROOT / "odin").iterdir()):
    if entry.name in ("runstate", "reviewpersist"):
        shutil.copytree(entry, stage / "odin" / entry.name, ignore=shutil.ignore_patterns("*.md", "__pycache__"))
    elif entry.is_dir():
        (stage / "odin" / entry.name).symlink_to(entry, target_is_directory=True)
(stage / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
fixture = Path("examples/workflows/fanout.json")
(stage / fixture).parent.mkdir(parents=True, exist_ok=True)
shutil.copyfile(ROOT / fixture, stage / fixture)
SORT = "slice.sort_by(records[:], proc(a, b: []u8) -> bool {return bytes.compare(a, b) < 0})"
# Name, source file, exact text, replacement and named witness.
MUTANTS = (
    ("shared-history", "runstate/review.odin", "return rp.paired_history(&s.paired, t)",
     "return &s.paired.design", "independent"),
    ("swapped-routing", "runstate/review.odin", "s.target = e.destination\n",
     "s.target = rp.Target.Design if e.destination == .Implementation else rp.Target.Implementation\n", "redirect"),
    ("ordered-equality", "reviewpersist/findings.odin", SORT, "slice.reverse(records[:])", "reorder"),
    ("restart-reset", "runstate/review.odin",
     "if _, ok := rp.claim_reopen(&s.conv, false); !ok {return {}}",
     "if _, ok := rp.claim_reopen(&s.conv, false); !ok {return {}}\n\t\t\t\ts.paired = rp.paired_create()", "restart"),
    ("repeat-before-cap", "reviewpersist/converge.odin", "if c.visits >= c.max_visits {",
     "if c.visits >= c.max_visits && c.streak < c.max_equal {", "cap"),
    ("foreign-approval", "runstate/review.odin",
     "if review_zero_digest(e.input) || e.gate != s.target {return false}",
     "if review_zero_digest(e.input) {return false}", "foreign"),
)
faults = fault_controls.wanted("verify:review-targets", [
    (name, ROOT / "odin" / path, old) for name, path, old, *_ in MUTANTS
])
staged = str(stage / REPLAY)
pristine = build("stage-pristine", staged, "-o:none")
if pristine:
    for name, path, old, new, witness in MUTANTS if faults else ():
        trace = directed / f"{witness}_run.itf.json"
        run(f"stage-pristine-{name}", [pristine, trace])
        source = stage / "odin" / path
        original = source.read_text()
        if not require(original.count(old) == 1, f"mutant {name} has no unique mutation site"):
            continue
        source.write_text(original.replace(old, new))
        try:
            mutant = build(f"mutant-{name}", staged, "-o:none")
            if mutant:
                ok, out = run(f"mutant-{name}-{witness}", [mutant, trace], expect=(1,))
                match = KIND.search(out)
                require(ok and match is not None, f"mutant {name} did not diverge on {witness}")
                if match:
                    print(f"     mutant {name} diverges at step {match.group(1)} action {match.group(2)}", flush=True)
        finally:
            source.write_text(original)
        require(source.read_text() == (ROOT / "odin" / path).read_text(), f"staged source drift {path}")
        run(f"stage-restored-{name}", [pristine, trace])

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\nreview targets proof gate ok: {COUNTER[0]} commands, seeds {SEEDS}, logs in {RUN}", flush=True)
