#!/usr/bin/env python3
"""Gate for the durable review proof and replay lane of runstate.

Run as `python -B odin/runstate/tests/review_persist_check.py SCRATCH` from the
checkout root inside `.raven/raven builds run`. SCRATCH is a private empty or
existing directory. Every stage is a foreground command run to exit. Each prints
its exit status and complete log path. Stages are the package boundary, the Lean
proof with a rejected revision guard mutation and checked axioms, the Quint
model, deterministic and seeded traces, replay through the public production
decisions in debug and speed builds, trace negative controls and seven compiling
production mutants that must diverge on named witnesses. Standard library only.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[3]
PKG = ROOT / "odin" / "runstate"
SPEC = "odin/runstate/review_persist.qnt"
PROOF = "odin/runstate/proofs/ReviewPersist.lean"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
RAVEN = ".raven/raven"
SEEDS = (42, 20260801)
SAMPLES = 300
STEPS = 40
THEOREMS = ("inv_step", "reach_inv", "publication_sound", "single_consumption",
            "no_uncertain_publication", "owner_not_ahead", "publish_inputs")
ALLOWED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
DIRECTED = ("route", "budget", "stale_proof", "findings", "cap", "double", "owner", "uncertain",
            "skip", "revision", "cancel", "unlaunched", "lost", "fail", "timeout", "invalidate", "crash")
STATUSES = {"Prepared", "Stale", "Invalid", "Idle", "Frozen", "Rejected_Revision", "Repair", "Stop_Cap", "Rejected_State"}
CAUSES = {1, 2, 3, 4, 5, 7}
KIND = re.compile(r"step (\d+) action (\w+) kind (STATE_MISMATCH|ACTION_REJECTED)")

if len(sys.argv) != 2:
    sys.exit("usage: review_persist_check.py SCRATCH")
os.chdir(ROOT)
RUN = Path(sys.argv[1]).resolve() / "review-proof"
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


def big(n):
    return {"#bigint": str(n)}


# 1. Boundary. Production never names the replay or Raven and the replay stays outside it.
# The compiler closure of the unchanged imports (flowcore, flowgraph) already reaches
# odin/planhost transitively, so a blanket `--forbid odin/planhost` on the closure fails for
# code this lane did not change. The gate therefore measures that baseline with the dependency
# tool at run time and forbids (a) any direct import of a restricted package and (b) any
# planhost directory in a closure that the baseline does not already contain.
PLANHOST = "odin/planhost"
DIRECT_FORBIDDEN = ("odin/runhost", "odin/runstore", "odin/planhost", "odin/flowapi", "odin/cmd")
IMPORT = re.compile(r'^\s*(?:\w+\s*:\s*)?import\s+(?:\w+\s+)?"([^"]+)"', re.M)


def closure(label, package, *rules):
    ok, out = run(label, ["python", "-B", DEPS, package, *rules])
    dirs = {line.strip() for line in out.splitlines() if line.startswith("odin/") or line.startswith("vendor/")}
    return ok, dirs


def planhost_dirs(dirs):
    return {d for d in dirs if d == PLANHOST or d.startswith(PLANHOST + "/")}


baseline = set()
for old in ("flowcore", "flowgraph"):
    if (ROOT / "odin" / old).is_dir():
        ok, dirs = closure(f"deps-baseline-{old}", f"odin/{old}")
        baseline |= planhost_dirs(dirs)
print(f"baseline planhost closure of unchanged imports: {sorted(baseline)}", flush=True)


def check_direct(package, forbidden):
    for source in sorted((ROOT / package).glob("*.odin")):
        if source.name.endswith("_test.odin") and package != "odin/runstate/review_replay":
            continue
        for target in IMPORT.findall(source.read_text()):
            if ":" in target:
                continue
            resolved = os.path.normpath(os.path.join(os.path.dirname(source.relative_to(ROOT)), target))
            for rule in forbidden:
                require(not (resolved == rule or resolved.startswith(rule + "/")),
                        f"{source.relative_to(ROOT)} imports restricted package {resolved}")


def check_closure(label, package, rules, forbidden):
    ok, dirs = closure(label, package, *rules)
    extra = planhost_dirs(dirs) - baseline
    require(not extra, f"{label}: new transitive planhost reachability {sorted(extra)}")
    check_direct(package, forbidden)


# The state package and its replay stay below the runner: no host, process, HTTP or
# agent package may appear in either closure.
HOST_FORBIDDEN = ("odin/flowrun", "odin/adapter", "odin/httpgrant", "odin/httpturns",
                  "odin/agentpolicy", "odin/commandrun", "vendor/miko", "vendor/odin-http-client")
NO_HOST = [arg for path in HOST_FORBIDDEN for arg in ("--forbid", path)]

check_closure("deps-runstate", "odin/runstate",
              [*NO_HOST, "--require", "odin/flowcore", "--require", "odin/reviewpersist", "--forbid", "odin/runhost",
               "--forbid", "odin/runstore", "--forbid", "odin/flowapi", "--forbid", "odin/cmd",
               "--forbid", "vendor/raven"], DIRECT_FORBIDDEN)
check_closure("deps-replay", "odin/runstate/review_replay",
              ["--require", "odin/runstate", "--require", "odin/reviewpersist", "--require", "odin/flowcore",
               *NO_HOST, "--require", "vendor/raven/quint-odin", "--forbid", "odin/runhost", "--forbid", "odin/runstore",
               "--forbid", "odin/cmd"], DIRECT_FORBIDDEN)
check_direct("odin/reviewpersist", DIRECT_FORBIDDEN)
for package in ("runstate", "reviewpersist", "flowcore", "flowrun"):
    for source in sorted((ROOT / "odin" / package).glob("*.odin")):
        text = source.read_text()
        require("review_replay" not in text and "quint-odin" not in text, f"{source.name} reaches the replay or Raven")
proof_text = (ROOT / PROOF).read_text()
require(re.search(r"\b(sorry|axiom|admit)\b", proof_text) is None, "the proof uses sorry, axiom or admit")


# 2. Lean. Pristine success with checked axioms, then a rejected revision guard mutation.
def axioms(out):
    found = {}
    for m in re.finditer(r"'ReviewPersist\.(\w+)' depends on axioms: \[([^\]]*)\]", out):
        found[m.group(1)] = {a.strip() for a in m.group(2).split(",") if a.strip()}
    for m in re.finditer(r"'ReviewPersist\.(\w+)' does not depend on any axioms", out):
        found[m.group(1)] = set()
    return found


def prove_pristine(label):
    ok, out = run(label, [RAVEN, "lean", "prove", PROOF])
    if ok:
        seen = axioms(out)
        require(set(seen) == set(THEOREMS), f"{label}: axiom audit names {sorted(seen)}")
        require(all(a <= ALLOWED_AXIOMS for a in seen.values()), f"{label}: unexpected axioms {seen}")
        require("sorry" not in out, f"{label}: the output mentions sorry")


def span(text, name, following):
    lines = text.splitlines()
    first = next(i for i, line in enumerate(lines, 1) if line.startswith(f"theorem {name}"))
    last = next(i for i, line in enumerate(lines, 1) if line.startswith(f"theorem {following}")) - 1
    return first, last


MUTANTS = {
    "stale-proof": ("runstate/review.odin",
                    lambda t: re.subn(r"review_clear_proofs\(s\)\s+(s\.findings = e\.findings_ref)", r"\1", t),
                    "stale_proof"),
    "reset-budget": ("runstate/review.odin",
                     lambda t: re.subn(r"(if _, ok := rp\.claim_reopen\(&s\.conv, false\); !ok \{return \{\}\})",
                                       lambda m: m.group(1) + "\n\t\t\t\ts.scheduler.used = 0", t),
                     "budget"),
    "ordered-findings": ("reviewpersist/findings.odin",
                         lambda t: (t.replace("slice.sort_by(records[:], proc(a, b: []u8) -> bool {return bytes.compare(a, b) < 0})",
                                              "slice.reverse(records[:])"),
                                    t.count("slice.sort_by(records[:], proc(a, b: []u8) -> bool {return bytes.compare(a, b) < 0})")),
                         "findings"),
    "cap-priority": ("reviewpersist/converge.odin",
                     lambda t: (t.replace("if c.visits >= c.max_visits {", "if c.visits >= c.max_visits && c.streak < c.max_equal {"),
                                t.count("if c.visits >= c.max_visits {")),
                     "cap"),
    "double-consume": ("runstate/review.odin",
                       lambda t: re.subn(r"(r\.closed_claim = s\.active_claim)\s+s\.active = \{\}\s+s\.active_n = 0\s+s\.active_claim = 0",
                                         r"\1", t),
                       "double"),
    "ignore-owner": ("runstate/review.odin",
                     lambda t: (t.replace("if !ok || c.claim != s.conv.claim || s.active_claim != s.conv.claim {return 0, .Stale}",
                                          "if !ok {return 0, .Stale}"),
                                t.count("if !ok || c.claim != s.conv.claim || s.active_claim != s.conv.claim {return 0, .Stale}")),
                     "owner"),
    "retry-uncertain": ("runstate/admission.odin",
                        lambda t: (t.replace("if recovering && result.priority == .Proceed {result.priority = .Ambiguous}",
                                             "if false && recovering && result.priority == .Proceed {result.priority = .Ambiguous}"),
                                   t.count("if recovering && result.priority == .Proceed {result.priority = .Ambiguous}")),
                        "uncertain"),
}
faults = fault_controls.wanted("verify:review-persist", [
    ("Lean revision", PROOF, "(hv : s.verified = s.content + 1) (ha : s.approved = s.content + 1) :"),
    ("stale-proof", "odin/runstate/review.odin", "review_clear_proofs(s)\n\t\t\ts.findings = e.findings_ref"),
    ("reset-budget", "odin/runstate/review.odin", "if _, ok := rp.claim_reopen(&s.conv, false); !ok {return {}}"),
    ("ordered-findings", "odin/reviewpersist/findings.odin",
     "slice.sort_by(records[:], proc(a, b: []u8) -> bool {return bytes.compare(a, b) < 0})"),
    ("cap-priority", "odin/reviewpersist/converge.odin", "if c.visits >= c.max_visits {"),
    ("double-consume", "odin/runstate/review.odin",
     "r.closed_claim = s.active_claim\n\ts.active = {}\n\ts.active_n = 0\n\ts.active_claim = 0"),
    ("ignore-owner", "odin/runstate/review.odin",
     "if !ok || c.claim != s.conv.claim || s.active_claim != s.conv.claim {return 0, .Stale}"),
    ("retry-uncertain", "odin/runstate/admission.odin",
     "if recovering && result.priority == .Proceed {result.priority = .Ambiguous}"),
])

prove_pristine("lean")
if faults:
    guard = r"\(hv : s\.verified = s\.content \+ 1\) \(ha : s\.approved = s\.content \+ 1\) :"
    mutated, hits = re.subn(guard, "(hv : True) (ha : True) :", proof_text)
    if require(hits == 1, "the revision guard has no unique mutation site"):
        controls = RUN / "lean-control"
        controls.mkdir()
        (controls / "NoRevisionGuard.lean").write_text(mutated)
        ok, out = run("lean-no-revision-guard", [RAVEN, "lean", "prove", controls / "NoRevisionGuard.lean"], expect=(1, 2))
        step_lo, step_hi = span(mutated, "inv_step", "reach_inv")
        inputs_lo = next(i for i, line in enumerate(mutated.splitlines(), 1) if line.startswith("theorem publish_inputs"))
        errors = [int(n) for n in re.findall(r"NoRevisionGuard\.lean:(\d+):\d+: error", out)]
        inside = [n for n in errors if step_lo <= n <= step_hi]
        require(ok and inside, "the revision guard mutation was not rejected inside inv_step")
        require(all(n >= step_lo for n in errors), "the mutation caused an error before inv_step")
        require(all(step_lo <= n <= step_hi or n >= inputs_lo for n in errors),
                "the mutation caused an error outside inv_step and publish_inputs")
    prove_pristine("lean-restored")

# 3. Quint. Typecheck, named witnesses, then seeded random traces under the invariant.
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [RAVEN, "quint", "check", SPEC])
directed = traces / "directed"
directed.mkdir()
run("quint-directed", ["quint", "test", SPEC, "--main=review_persist", "--match", "_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{directed}/{{test}}.itf.json"])
named = {p.name for p in directed.glob("*.itf.json")}
require(named == {f"{n}_run.itf.json" for n in DIRECTED}, f"directed witnesses differ: {sorted(named)}")
files = sorted(directed.glob("*.itf.json"))
for seed in SEEDS:
    where = traces / f"seed-{seed}"
    where.mkdir()
    run(f"quint-random-{seed}", ["quint", "run", SPEC, "--main=review_persist", "--backend=rust", f"--seed={seed}",
                                  "--invariant=safe", "--verbosity=1", f"--max-samples={SAMPLES}", f"--n-traces={SAMPLES}",
                                  f"--max-steps={STEPS}", f"--out-itf={where}/{{seq}}.itf.json"])
    found = sorted(where.glob("*.itf.json"))
    require({p.name for p in found} == {f"{i}.itf.json" for i in range(SAMPLES)}, f"seed {seed} trace names differ")
    files += found

# The union of the traces must hold every route, long traces and several decisions each.
seen_status, seen_cause, published, longest = set(), set(), 0, 0
for path in files:
    states = json.loads(path.read_text())["states"]
    longest = max(longest, len(states))
    require(len(states) >= 3 or path.parent != directed, f"{path.name} has too few decisions")
    for row in states:
        seen_status.add(row["status"])
        seen_cause.add(num(row["st"]["cause"]))
    published += num(states[-1]["st"]["published"])
require(STATUSES <= seen_status, f"missing statuses {sorted(STATUSES - seen_status)}")
require(CAUSES <= seen_cause, f"missing causes {sorted(CAUSES - seen_cause)}")
require(published >= 1, "no trace ends in a publication")
require(longest >= STEPS // 2, f"the longest trace has only {longest} states")


# 4. Replay through the public production decisions in both compile modes.
def build(label, package, *flags):
    exe = RUN / label
    ok, _ = run(f"build-{label}", ["odin", "build", package, "-vet", *flags, f"-out:{exe}"])
    return exe if ok else None


def replay(label, exe, paths, expect=(0,)):
    ok, out = run(label, [exe, *paths], expect=expect)
    if expect == (0,) and ok:
        want = f"Replayed {len(paths)} traces (review-persist) leaks=0 bad_frees=0"
        require(out.splitlines().count(want) == 1, f"{label}: missing exact summary {want}")
    return out


exes = {}
for mode in check_modes.select(("none", "speed")):
    exes[mode] = build(f"replay-{mode}", "odin/runstate/review_replay", f"-o:{mode}")
    if exes[mode]:
        replay(f"replay-{mode}-all", exes[mode], files)
exe = exes["none"]


# 5. Trace negative controls. Each edit must be rejected for the stated reason.
def edit(src, name, change):
    data = json.loads(src.read_text())
    change(data["states"])
    path = RUN / name
    path.write_text(json.dumps(data))
    return path


def first(states, op):
    return next(i for i, row in enumerate(states) if row["inp"]["op"] == op)


def reject(path, *needles):
    ok, out = run(f"reject-{path.name}", [exe, path], expect=(1,))
    require(ok and all(n in out for n in needles), f"{path.name} was not rejected as {needles}")


if exe:
    route = directed / "route_run.itf.json"
    double = directed / "double_run.itf.json"
    at = first(json.loads(route.read_text())["states"], "reserve")
    reject(edit(route, "n-used.json", lambda s: s[at]["st"].__setitem__("used", big(0))),
           f"step {at} action reserve kind STATE_MISMATCH", "field st.used: expected 0 actual 1")
    at = first(json.loads(route.read_text())["states"], "complete")
    reject(edit(route, "n-effect.json", lambda s: s[at]["fx"].__setitem__("closed", big(2))),
           "kind STATE_MISMATCH", "field fx.closed: expected 2 actual 1")
    stale = next(i for i, row in enumerate(json.loads(double.read_text())["states"]) if row["status"] == "Stale")
    reject(edit(double, "n-status.json", lambda s: s[stale].__setitem__("status", "Prepared")),
           "kind STATE_MISMATCH", "field status: expected Prepared actual Stale")
    reject(edit(route, "n-init.json", lambda s: s[0]["st"].__setitem__("limit", big(3))),
           "step 0 action init kind STATE_MISMATCH", "field st.limit: expected 3 actual 6")
    reject(edit(route, "n-extra.json", lambda s: s[1]["inp"].__setitem__("unknown", True)), "kind DECODE")
    reject(edit(route, "n-range.json", lambda s: s[at]["inp"].__setitem__("tree", big(9))),
           "kind DECODE", "input outside model")
    replay("replay-restored", exe, [route])

# 6. Compiling production mutants in a staged copy. Each must diverge on its witness.
if faults:
    stage = RUN / "stage"
    (stage / "odin").mkdir(parents=True)
    for entry in sorted((ROOT / "odin").iterdir()):
        if entry.name in ("runstate", "reviewpersist"):
            shutil.copytree(entry, stage / "odin" / entry.name, ignore=shutil.ignore_patterns("*.md", "__pycache__"))
        elif entry.is_dir():
            (stage / "odin" / entry.name).symlink_to(entry, target_is_directory=True)
    (stage / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    # Odin loads flowplan fixtures from the staged package path even for a linked package.
    fixture = Path("examples/workflows/fanout.json")
    (stage / fixture).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / fixture, stage / fixture)
    staged = "odin/runstate/review_replay"

    pristine = build("stage-pristine", str(stage / staged), "-o:none")
    if pristine:
        for name, (path, edit_source, witness) in MUTANTS.items():
            trace = directed / f"{witness}_run.itf.json"
            ok, out = run(f"stage-pristine-{name}", [pristine, trace])
            source = stage / "odin" / path
            original = source.read_text()
            changed, hits = edit_source(original)
            if not require(hits == 1 and changed != original, f"mutant {name} has no unique mutation site"):
                continue
            source.write_text(changed)
            try:
                mutant = build(f"mutant-{name}", str(stage / staged), "-o:none")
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
print(f"\nreview persist proof gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
