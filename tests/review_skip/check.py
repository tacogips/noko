#!/usr/bin/env python3
"""Gate for the durable operator Review skip.

Run as `python -B tests/review_skip/check.py SCRATCH` from the checkout root
inside `.raven/raven builds run`. SCRATCH is a private run directory. Every
stage is a foreground command run to exit and prints its exit status and
complete log path. Stages are the public package boundary, native tests in both
modes, the Lean proof with a rejected streak reset mutation and checked axioms,
the Quint model, replay through production decisions on a real journal,
compiling production mutants and real process acceptance in debug and speed
builds. Standard library only.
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

ROOT = Path(__file__).resolve().parents[2]
HERE = "tests/review_skip"
SPEC = f"{HERE}/skip.qnt"
PROOF = f"{HERE}/Skip.lean"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
RAVEN = ".raven/raven"
SEEDS = (42, 20261222)
SAMPLES = 200
STEPS = 30
THEOREMS = ("inv_step", "reach_inv", "visits_account", "streak_is_suffix", "skip_preserves",
            "skip_never_publishes", "cap_priority", "publication_sound")
ALLOWED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
DIRECTED = ("four_skips", "repeat", "changed", "cap", "pass", "stale", "equality", "cancel", "crash", "invalidate")
STATUSES = {"Prepared", "Stale", "Invalid", "Idle", "Frozen", "Rejected_Revision"}
CAUSES = {1, 2, 4, 5}
NOKO_VET = ("-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,"
            "workview,quotacli")
KIND = re.compile(r"step (\d+) action (\w+) kind (STATE_MISMATCH|ACTION_REJECTED)")

if len(sys.argv) != 2:
    sys.exit("usage: check.py SCRATCH")
if not __debug__:
    sys.exit("assertions are required")
os.chdir(ROOT)
RUN = Path(sys.argv[1]).resolve(strict=True) / "review-skip"
RUN.mkdir()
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
    text = out.decode("utf-8", "replace")
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
        print(text[-4000:], flush=True)
    return ok, text


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def num(v):
    return int(v["#bigint"]) if isinstance(v, dict) else int(v)


# 1. Public boundary. The consumer uses only the public surface and private
# names stay refused. Production never reaches the replay or Raven.
sys.path.insert(0, str(ROOT / "odin" / "planhost" / "tests"))
from review_persist_deps import probe, refused  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

run("deps-consumer", ["python", "-B", DEPS, f"{HERE}/consumer", "--require", "odin/runhost", "--require",
                      "odin/runstate", "--forbid", "odin/planhost/cli", "--forbid", "odin/cmd",
                      "--forbid", "vendor/raven"])
run("deps-replay", ["python", "-B", DEPS, f"{HERE}/replay", "--require", "odin/runstate", "--require",
                    "odin/runstore", "--require", "vendor/raven/quint-odin", "--forbid", "odin/runhost",
                    "--forbid", "odin/planhost/cli", "--forbid", "odin/cmd"])
# The shared closure checks cover the direction of runstate, runstore, runhost
# and the CLI, their forbidden closures and the one reviewed planhost import.
run("deps-closures", ["python", "-B", "odin/planhost/tests/review_persist_deps.py"])
run("consumer-check", ["odin", "check", f"{HERE}/consumer", "-vet"])
for package, names in (("runhost", ["review_skip", "review_pause", "review_skip_boundary"]),
                       ("runstate", ["review_skip_eligible"])):
    scratch = Path(tempfile.mkdtemp(prefix=f"probe-{package}.", dir=RUN))
    done = probe(scratch, package, names, "private")
    require(refused(done, package, names), f"private {package} names are visible: {done.stdout}{done.stderr}")
for package in ("runstate", "runstore", "runhost"):
    for source in sorted((ROOT / "odin" / package).glob("*.odin")):
        text = source.read_text()
        require("tests/review_skip" not in text and "quint-odin" not in text, f"{source.name} reaches test code")


# 2. Native tests with exact counts, including the earlier review byte and
# journal tests of the three packages.
def review_tests(package):
    names = []
    for source in sorted((ROOT / "odin" / package).glob("*_test.odin")):
        names += re.findall(r"^(review_\w+) :: proc\(\w+: \^testing\.T\)", source.read_text(), re.M)
    return names


SKIP_COUNTS = {"runstate": 6, "runstore": 2, "runhost": 3}
for package, wanted in SKIP_COUNTS.items():
    names = review_tests(package)
    skips = [n for n in names if n.startswith("review_skip_")]
    require(len(skips) == wanted and len(set(names)) == len(names), f"{package} skip tests {skips}")
    joined = ",".join(f"{package}.{n}" for n in names)
    for mode in check_modes.select(("none", "speed")):
        ok, out = run(f"native-{package}-{mode}", [
            "odin", "test", f"odin/{package}", "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "-define:ODIN_TEST_THREADS=1", f"-define:ODIN_TEST_NAMES={joined}", f"-out:{RUN / f'{package}-{mode}'}"])
        found = re.search(r"Finished (\d+) tests? in .*?All tests were successful", out, flags=re.S)
        require(ok and found is not None and int(found.group(1)) == len(names),
                f"{package} {mode}: expected {len(names)} passing tests")


# 3. Lean. Pristine success with checked axioms, then a rejected streak reset.
def axioms(out):
    found = {}
    for m in re.finditer(r"'ReviewSkip\.(\w+)' depends on axioms: \[([^\]]*)\]", out):
        found[m.group(1)] = {a.strip() for a in m.group(2).split(",") if a.strip()}
    for m in re.finditer(r"'ReviewSkip\.(\w+)' does not depend on any axioms", out):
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
    return range(first, last + 1)


proof_text = (ROOT / PROOF).read_text()
require(re.search(r"\b(sorry|axiom|admit|native_decide)\b", proof_text) is None, "the proof uses a forbidden word")
prove_pristine("lean")
site = "skips := s.skips + 1,"
if require(proof_text.count(site) == 1, "the streak reset has no unique mutation site"):
    control = RUN / "lean-control"
    control.mkdir()
    mutated = proof_text.replace(site, site + " streak := 0,")
    (control / "StreakReset.lean").write_text(mutated)
    ok, out = run("lean-streak-reset", [RAVEN, "lean", "prove", control / "StreakReset.lean"], expect=(1, 2))
    allowed = set(span(mutated, "inv_step", "reach_inv")) | set(span(mutated, "skip_preserves", "skip_never_publishes"))
    errors = [int(n) for n in re.findall(r"StreakReset\.lean:(\d+):\d+: error", out)]
    require(ok and errors and all(n in allowed for n in errors), f"the streak reset was not rejected: {errors}")
prove_pristine("lean-restored")

# 4. Quint. Named witnesses, then seeded random traces under the invariant.
traces = RUN / "traces"
directed = traces / "directed"
directed.mkdir(parents=True)
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [RAVEN, "quint", "check", SPEC])
run("quint-directed", ["quint", "test", SPEC, "--main=review_skip", "--match", "_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{directed}/{{test}}.itf.json"])
named = {p.name for p in directed.glob("*.itf.json")}
require(named == {f"{n}_run.itf.json" for n in DIRECTED}, f"directed witnesses differ: {sorted(named)}")
files = sorted(directed.glob("*.itf.json"))
for seed in SEEDS:
    where = traces / f"seed-{seed}"
    where.mkdir()
    run(f"quint-random-{seed}", ["quint", "run", SPEC, "--main=review_skip", "--backend=rust", f"--seed={seed}",
                                  "--invariant=safe", "--verbosity=1", f"--max-samples={SAMPLES}",
                                  f"--n-traces={SAMPLES}", f"--max-steps={STEPS}", f"--out-itf={where}/{{seq}}.itf.json"])
    found = sorted(where.glob("*.itf.json"))
    require(len(found) == SAMPLES, f"seed {seed} wrote {len(found)} traces")
    files += found
seen_status, seen_cause = set(), set()
for path in files:
    for row in json.loads(path.read_text())["states"]:
        seen_status.add(row["status"])
        seen_cause.add(num(row["st"]["cause"]))
require(STATUSES <= seen_status, f"missing statuses {sorted(STATUSES - seen_status)}")
require(CAUSES <= seen_cause, f"missing causes {sorted(CAUSES - seen_cause)}")


# 5. Replay through production prepare, append and reopen in both modes.
def build(label, package, *flags):
    exe = RUN / label
    ok, _ = run(f"build-{label}", ["odin", "build", package, "-vet", *flags, f"-out:{exe}"])
    return exe if ok else None


def replay(label, exe, paths, expect=(0,)):
    ok, out = run(label, [exe, *paths], expect=expect)
    if expect == (0,) and ok:
        want = f"Replayed {len(paths)} traces (review-skip) leaks=0 bad_frees=0"
        require(out.splitlines().count(want) == 1, f"{label}: missing exact summary {want}")
    return ok, out


exes = {}
for mode in check_modes.select(("none", "speed")):
    exes[mode] = build(f"replay-{mode}", f"{HERE}/replay", f"-o:{mode}")
    if exes[mode]:
        replay(f"replay-{mode}-all", exes[mode], files)
if exes["none"]:
    data = json.loads((directed / "four_skips_run.itf.json").read_text())
    at = next(i for i, row in enumerate(data["states"]) if row["inp"]["op"] == "skip")
    data["states"][at]["st"]["visits"] = {"#bigint": "0"}
    altered = RUN / "altered.itf.json"
    altered.write_text(json.dumps(data))
    ok, out = replay("reject-altered-trace", exes["none"], [altered], expect=(1,))
    require(ok and "field st.visits: expected 0 actual 1" in out, "the altered trace was not rejected for visits")

# 6. Compiling production mutants in a staged copy. Each diverges on a witness.
stage = RUN / "stage"
(stage / "odin").mkdir(parents=True)
for entry in sorted((ROOT / "odin").iterdir()):
    if entry.name in ("runstate", "reviewpersist", "runstore"):
        shutil.copytree(entry, stage / "odin" / entry.name, ignore=shutil.ignore_patterns("*.md", "__pycache__"))
    elif entry.is_dir():
        (stage / "odin" / entry.name).symlink_to(entry, target_is_directory=True)
(stage / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
shutil.copytree(ROOT / HERE / "replay", stage / HERE / "replay")
fixture = Path("examples/workflows/fanout.json")
(stage / fixture).parent.mkdir(parents=True, exist_ok=True)
shutil.copyfile(ROOT / fixture, stage / fixture)

DEBIT = "c.visits += 1\n\treturn verdict(c)"
SORT = "slice.sort_by(records[:], proc(a, b: []u8) -> bool {return bytes.compare(a, b) < 0})"
STALE = "if c.claim != s.conv.claim || c.content != s.gate.revision {return 0, .Stale}\n\t\tif !review_skip_eligible"
CLAIM = "if _, ok := rp.claim_reopen(&s.conv, false); !ok {return {}}"
SKIP = "#partial switch rp.conv_skip(&s.conv) {"
CAP = "if c.visits >= c.max_visits {"
MUTANTS = {
    "omit-debit": ("reviewpersist/converge.odin", DEBIT, "return verdict(c)", "four_skips"),
    "extend-streak": ("reviewpersist/converge.odin", DEBIT,
                      "c.visits += 1\n\tif c.streak > 0 {c.streak += 1}\n\treturn verdict(c)", "repeat"),
    "clear-streak": ("reviewpersist/converge.odin", DEBIT,
                     "c.visits += 1\n\tc.streak = 0\n\tc.has_previous = false\n\tc.previous = {}\n\treturn verdict(c)",
                     "repeat"),
    "forget-previous": ("reviewpersist/converge.odin", DEBIT,
                        "c.visits += 1\n\tc.previous = {}\n\treturn verdict(c)", "repeat"),
    "ordered-findings": ("reviewpersist/findings.odin", SORT, "slice.reverse(records[:])", "repeat"),
    "cap-priority": ("reviewpersist/converge.odin", CAP,
                     "if c.visits >= c.max_visits && c.streak < c.max_equal {", "cap"),
    "stale-claim": ("runstate/review.odin", STALE,
                    "if c.content != s.gate.revision {return 0, .Stale}\n\t\tif !review_skip_eligible", "stale"),
    "approve-skip": ("runstate/review.odin", SKIP, "s.gate.approved = true\n\t\t\t" + SKIP, "four_skips"),
    "lose-on-reopen": ("runstate/review.odin", CLAIM,
                       CLAIM + "\n\t\t\t\tif s.conv.visits > s.conv.streak {s.conv.visits -= 1}", "crash"),
}
faults = fault_controls.wanted("verify:review-skip", [
    (name, ROOT / "odin" / path, old) for name, (path, old, _, _) in MUTANTS.items()
])
staged = str(stage / HERE / "replay")
pristine = build("stage-pristine", staged, "-o:none")
if pristine:
    for name, (path, old, new, witness) in MUTANTS.items() if faults else ():
        trace = directed / f"{witness}_run.itf.json"
        replay(f"stage-pristine-{name}", pristine, [trace])
        source = stage / "odin" / path
        original = source.read_text()
        if not require(original.count(old) == 1, f"mutant {name} has no unique mutation site"):
            continue
        source.write_text(original.replace(old, new))
        try:
            mutant = build(f"mutant-{name}", staged, "-o:none")
            if mutant:
                ok, out = replay(f"mutant-{name}-{witness}", mutant, [trace], expect=(1,))
                require(ok and KIND.search(out) is not None, f"mutant {name} did not diverge on {witness}")
        finally:
            source.write_text(original)
        require(source.read_text() == (ROOT / "odin" / path).read_text(), f"staged source drift {path}")
    restored = build("stage-restored", staged, "-o:none")
    if restored:
        replay("stage-restored-all", restored, sorted(directed.glob("*.itf.json")))

# 7. Real processes in debug and speed builds.
binaries = {}
for package, label, extra in (("odin/cmd/noko", "noko", [NOKO_VET]), ("odin/planhost/tests/persist", "persist", [])):
    for mode in check_modes.select(("none", "speed")):
        binaries[label, mode] = build(f"{label}-{mode}", package, f"-o:{mode}", *extra)
if all(binaries.values()):
    # NOKO_DEBUG NOKO_SPEED HARNESS_DEBUG HARNESS_SPEED; a mode that was not built is empty.
    run("process", ["python", "-B", f"{HERE}/process.py",
                    *(item for label in ("noko", "persist")
                      for item in (binaries[label, "none"], check_modes.path(binaries, (label, "speed"))))])

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\nreview skip gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
