#!/usr/bin/env python3
"""Mathematical and trace gate for verified local hook intake.

Run from the checkout root through the pinned Raven build runner, so
RAVEN_RUN_DIR names private scratch:

    .raven/raven builds run -- python -B tests/hook_intake/proofs/check.py

Stages, each a foreground command run to exit with its log path printed:

  1. boundary   policy and replay imports are base, core, the pinned Quint
                decoder and the policy only. No I/O, clock, host or store.
  2. lean       proves odin/hookintake/policy/proofs/Intake.lean, rejects
                holes and added axioms, and requires the named theorems.
  3. quint      checks odin/hookintake/policy/intake.qnt, runs every named
                witness with a recorded ITF trace, checks `safe` with a seeded
                run and a seeded simulation of 100 traces.
  4. witnesses  every named trace exists and reaches the results it must show.
  5. replay     builds the external replay runner, which calls the production
                policy decisions, and replays every named, simulated and
                checked-in regression trace. Verdict, effects, keys, counts,
                receipts, both delivery cursors and both checkpoints are
                compared at every step.
  6. mutants    builds one runner per defective decision and requires each to
                fail on its witness trace with a mismatch in the named field,
                then requires the unmutated runner to pass the same trace.
  7. regressions  a real divergence found in stage 5 is cut to the failing
                prefix and written to tests/hook_intake/proofs/regressions
                so it replays on every later run.

Standard library only. No network, no account, no user data.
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

ROOT = Path(__file__).resolve().parents[3]
PKG = ROOT / "odin" / "hookintake" / "policy"
REPLAY = PKG / "replay"
SPEC = "odin/hookintake/policy/intake.qnt"
LEAN = "odin/hookintake/policy/proofs/Intake.lean"
REGRESSIONS = Path(__file__).resolve().parent / "regressions"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run -- python -B tests/hook_intake/proofs/check.py")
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


RUN = run_dir(ROOT) / "hook-intake-proofs"
RUN.mkdir()
PRIVATE = private_run_dir()
CHILD_ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COUNTER = [0]
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)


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


# Named witnesses and the results each one must reach in its recorded trace.
WITNESSES = {
    "happy": {"accept", "duplicate", "confirm"},
    "reject": {"unauthorized", "forbidden", "stale", "drop_fetched", "locked", "released"},
    "alias": {"accept", "alias", "duplicate"},
    "conflict": {"accept", "conflict", "duplicate"},
    "saturation": {"accept", "pressure", "confirm", "duplicate", "alias"},
    "cancel": {"cancel_gate", "cancel", "accept", "duplicate"},
    "crash_before": {"locked", "crash_before", "accept"},
    "crash_after": {"accept", "duplicate", "dead_letter"},
    "repair": {"stale", "repaired", "equal", "pressure", "refused", "corrupt", "tamper"},
    "dead_letter": {"dead_letter", "duplicate_dead", "alias_dead", "conflict", "accept", "confirm"},
    "owners": {"locked", "busy", "idle", "released", "accept", "duplicate"},
    "independent_sources": {"accept", "conflict", "alias", "confirm"},
}

# One defective decision per mutant, the witness that must expose it and the
# trace fields where the divergence must show.
MUTANTS = {
    "bypass_scope": ("reject", {"res"}),
    "admit_stale": ("reject", {"res"}),
    "reserve_before_commit": ("crash_before", {"a"}),
    "duplicate_alias": ("alias", {"eo", "ep", "a"}),
    "advance_on_dead_letter": ("dead_letter", {"ec", "a"}),
    "ignore_cancellation": ("cancel", {"res"}),
    "ignore_key_quota": ("saturation", {"res"}),
    "conflict_as_duplicate": ("conflict", {"res"}),
    "accept_ahead": ("repair", {"res"}),
}

THEOREMS = [
    "unique_outcome_per_relay_key", "intake_sequence_has_no_holes", "every_key_points_to_a_row",
    "counts_bounded", "dead_letter_has_no_unsettled_row", "cursor_pending_and_dead_cover_the_sequence",
    "intake_never_moves_the_cursor", "delivery_cursor_moves_only_by_ack", "replay_binding_stable",
    "outcome_content_immutable", "bound_key_inserts_nothing", "cancelled_request_inserts_nothing",
    "full_outcome_quota_inserts_nothing", "full_key_quota_inserts_nothing", "unsettled_row_blocks_new_work",
    "alias_adds_one_key_only", "alias_binds_the_existing_outcome", "dead_letter_adds_one_terminal_row",
    "crash_before_commit_is_identity", "lost_reply_retry_is_identity", "checkpoint_never_ahead",
    "commit_makes_checkpoint_equal", "repair_reconstructs_the_checkpoint", "repair_keeps_every_binding",
    "zero_outcome_quota_allocates_nothing", "zero_key_quota_inserts_nothing",
    "exhausted_sequence_allocates_nothing", "exhausted_cursor_creates_no_unsettled_row", "reach_inv",
]

faults = fault_controls.wanted("verify:hook-intake", fault_controls.defines(
    "HOOK_MUTANT", MUTANTS, REPLAY))

# 1. Ownership and boundaries.
run("deps-policy", ["python", "-B", DEPS, "odin/hookintake/policy", "--forbid", "odin/eventstore", "--forbid", "odin/cmd",
                    "--forbid", "odin/runhost", "--forbid", "odin/operator"])
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(imp.startswith(("base:", "core:")), f"policy/{source.name} imports {imp}")
        require(not imp.startswith(("core:os", "core:sys", "core:net", "core:time")),
                f"policy/{source.name} imports {imp}")
for source in sorted(REPLAY.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(imp in ("core:fmt", "core:mem", "core:os", "..") or imp.endswith("vendor/raven/quint-odin"),
                f"replay/{source.name} imports {imp}")
        require(not imp.startswith(("core:net", "core:sys")), f"replay/{source.name} imports {imp}")
# 2. Lean.
run("lean", [".raven/raven", "lean", "prove", LEAN])
lean = (ROOT / LEAN).read_text()
for banned in ("sorry", "axiom", "native_decide", "admit"):
    require(re.search(rf"\b{banned}\b", lean) is None, f"Intake.lean uses {banned}")
for theorem in THEOREMS:
    require(re.search(rf"\btheorem {theorem}\b", lean) is not None, f"Intake.lean lacks theorem {theorem}")

# 3. Model.
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-named-runs", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=40",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", SPEC, "safe", "100", "40", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 4. Every named witness exists and reaches the results it must show.
spec_runs = set(re.findall(r"^\s*run\s+(\w+)_run\b", (ROOT / SPEC).read_text(), re.M))
require(spec_runs == set(WITNESSES), f"witness set differs from the model: {sorted(spec_runs ^ set(WITNESSES))}")
named = []
for name, wanted in WITNESSES.items():
    path = traces / f"{name}_run.itf.json"
    named.append(path)
    if not require(path.is_file(), f"missing trace {path.name}"):
        continue
    try:
        states = json.loads(path.read_text())["states"]
        seen = {s["st"]["res"] for s in states}
    except (ValueError, KeyError, TypeError) as exc:
        require(False, f"unreadable trace {path.name}: {exc}")
        continue
    require(len(states) >= 3, f"{path.name} is too short")
    require(wanted <= seen, f"{path.name} lacks results {sorted(wanted - seen)}")

# 5. Production replay over named, simulated and checked-in traces.
VET = ["-vet", "-vet-packages:main,hookintake_policy"]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/hookintake/policy/replay", *check_modes.plain(), *VET, f"-out:{exe}"])
FAILED_RE = re.compile(r"^(.+?) step (\d+) action (\S+) kind (\S+)$", re.M)


def keep_regression(text):
    """Cut the first real divergence to its failing prefix and keep it."""
    m = FAILED_RE.search(text)
    if not m:
        return
    source, step = Path(m.group(1)), int(m.group(2))
    try:
        doc = json.loads(source.read_text())
        doc["states"] = doc["states"][: step + 1]
        REGRESSIONS.mkdir(exist_ok=True)
        target = REGRESSIONS / f"divergence_{source.stem.split('.')[0]}_step{step}.itf.json"
        target.write_text(json.dumps(doc, indent=1) + "\n")
        print(f"kept minimized divergence {target}", flush=True)
    except (OSError, ValueError, KeyError, IndexError) as exc:
        print(f"could not minimize {source}: {exc}", flush=True)


if built:
    if all(p.is_file() for p in named):
        run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        ok, out = run("replay-simulated", [exe, *files])
        if not ok:
            keep_regression(out)
    saved = sorted(REGRESSIONS.glob("*.itf.json")) if REGRESSIONS.is_dir() else []
    if saved:
        run("replay-regressions", [exe, *saved])

# 6. Targeted mutants. Each runner must fail on its witness with a mismatch in
# the named field and the clean runner must pass the same trace.
if faults:
    REPORT = []
    if built:
        for name, (witness, fields) in MUTANTS.items():
            trace = traces / f"{witness}_run.itf.json"
            if not trace.is_file():
                continue
            mexe = RUN / f"replay-{name}"
            mb, _ = run(f"mutant-build-{name}", ["odin", "build", "odin/hookintake/policy/replay", *check_modes.plain(), *VET,
                                                 f"-define:HOOK_MUTANT={name}", f"-out:{mexe}"])
            if not mb:
                continue
            rejected, out = run(f"mutant-rejected-{name}", [mexe, trace], expect=(1,))
            if rejected:
                shown = set(re.findall(r"^\s+field (\w+):", out, re.M))
                require(f"{witness}_run" in out, f"mutant {name} failed outside its witness {witness}")
                require(bool(shown & fields), f"mutant {name} diverged in {sorted(shown)}, not in {sorted(fields)}")
            restored, _ = run(f"mutant-restored-{name}", [exe, trace])
            REPORT.append((name, witness, sorted(fields), rejected and restored))

    print("\nmutation controls (build, replay the witness expecting exit 1, replay clean expecting exit 0):")
    for name, witness, fields, good in REPORT:
        print(f"  {'ok  ' if good else 'FAIL'} {name}: odin build odin/hookintake/policy/replay {' '.join(VET)} "
              f"-define:HOOK_MUTANT={name} -out:<run>/replay-{name}; <run>/replay-{name} <run>/traces/{witness}_run.itf.json "
              f"-> mismatch in {fields}")
    require(len(REPORT) == len(MUTANTS), "a mutant did not run")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("hook intake proof gate ok")
