#!/usr/bin/env python3
"""Proof, model and production replay checks for the durable question.

Run from the repository root inside the pinned mise environment, foreground:

    python -B odin/runstate/wait_check.py

Stages (each runs to terminal exit, complete log under the scratch directory):
  lean            Wait.lean proves single consumption and eligibility, plus a
                  mutant whose consume leaves the wait pending must FAIL.
  quint           check, directed runs and seeded random traces of wait.qnt.
  replay          debug and -o:speed replay of every trace through the real
                  runstate prepare. Status, fence, answer, eligibility, typed
                  input, counters and terminal are compared at each step.
  mutants         pristine, mutated and restored controls. Each mutant edits a
                  scratch copy of the production sources and must diverge.
Nothing here proves filesystem durability. Missing tools or traces fail closed.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "runstate"
sys.path.insert(0, str(ROOT / "odin" / "runhost"))
from scratch import active_run
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

SEED = 12345
MODEL = PKG / "wait.qnt"
LEAN = PKG / "proofs" / "Wait.lean"
results = []
state = {}

WORK = Path(tempfile.mkdtemp(prefix="wait-check-", dir=active_run() or (ROOT / ".raven").resolve(strict=True)))
ENV = dict(os.environ)


def stage(name, argv, cwd=None, env=None):
    log = WORK / f"{name}.log"
    print(f"== {name}: {' '.join(str(a) for a in argv)}", flush=True)
    with log.open("w") as fh:
        r = subprocess.run([str(a) for a in argv], stdout=fh, stderr=subprocess.STDOUT,
                           cwd=cwd or ROOT, env={**ENV, **(env or {})})
    ok = r.returncode == 0
    results.append((name, ok, r.returncode, str(log)))
    print(f"   exit={r.returncode} log={log} {'ok' if ok else 'FAILED'}", flush=True)
    return ok


def expect_failure(name, argv, cwd=None, env=None):
    """A control that must be rejected: the command exits nonzero."""
    log = WORK / f"{name}.log"
    print(f"== {name} (must fail): {' '.join(str(a) for a in argv)}", flush=True)
    with log.open("w") as fh:
        r = subprocess.run([str(a) for a in argv], stdout=fh, stderr=subprocess.STDOUT,
                           cwd=cwd or ROOT, env={**ENV, **(env or {})})
    ok = r.returncode != 0
    results.append((name, ok, r.returncode, str(log)))
    print(f"   exit={r.returncode} log={log} {'rejected as required' if ok else 'ACCEPTED (FAILED)'}", flush=True)
    return ok


def note(name, ok, what):
    log = WORK / f"{name}.note-{len(results):03d}.log"
    log.write_text(what + "\n")
    results.append((name, ok, 0 if ok else 1, str(log)))
    print(f"   {'ok' if ok else 'FAILED'}: {what}", flush=True)
    return ok


def itf_value(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    if isinstance(v, dict):
        return {k: itf_value(x) for k, x in v.items()}
    if isinstance(v, list):
        return [itf_value(x) for x in v]
    return v


RAVEN = ROOT / ".raven" / "raven"
DIRECTED = ["answer_true_run", "answer_false_run", "pending_run", "stale_attempt_run", "stale_revision_run",
            "double_consume_run", "takeover_pending_run", "takeover_answered_run", "pre_park_takeover_run",
            "duplicate_park_run", "cancel_run", "cancel_after_answer_run", "ambiguous_run", "direct_dispatch_run"]


LEAN_ANCHOR = "phase := 2, consumes := s.consumes + 1, eligible := s.eligible + 1"


def stage_lean(faults):
    env = {"RAVEN_LEAN_SRC": str(ROOT)}
    ok = stage("lean-prove", [RAVEN, "lean", "prove", LEAN], env=env)
    if not faults:
        return ok
    text = LEAN.read_text()
    anchor = LEAN_ANCHOR
    if "MUTANT-ANCHOR answer" not in text or anchor not in text:
        return note("lean-mutant", False, "mutation anchor missing from Wait.lean") and ok
    mutant_dir = WORK / "lean-mutant"
    mutant_dir.mkdir()
    mutant = mutant_dir / "Wait.lean"
    mutant.write_text(text.replace(anchor, "consumes := s.consumes + 1, eligible := s.eligible + 1", 1))
    rejected = expect_failure("lean-mutant-consume-leaves-pending", [RAVEN, "lean", "prove", mutant],
                              env={"RAVEN_LEAN_SRC": str(mutant_dir)})
    # The same placement with the unmodified file must prove, so the mutant
    # cannot be rejected merely because of where it was written.
    restored_dir = WORK / "lean-restored"
    restored_dir.mkdir()
    (restored_dir / "Wait.lean").write_text(text)
    restored = stage("lean-restored-control", [RAVEN, "lean", "prove", restored_dir / "Wait.lean"],
                     env={"RAVEN_LEAN_SRC": str(restored_dir)})
    return ok and rejected and restored


def stage_quint():
    ok = stage("quint-check", [RAVEN, "quint", "check", MODEL])
    out = WORK / "directed"
    out.mkdir(exist_ok=True)
    ok = stage("quint-test", ["quint", "test", MODEL, "--match", "_run$", "--backend", "rust",
                              f"--seed={SEED}", "--out-itf", f"{out}/{{test}}.itf.json"]) and ok
    found = sorted(out.glob("*_run.itf.json"))
    names = {p.name[: -len(".itf.json")] for p in found}
    state["directed"] = found
    ok = note("quint-directed-traces", names == set(DIRECTED), f"directed traces {sorted(names)}") and ok
    sim = stage("quint-simulate", [RAVEN, "quint", "simulate", MODEL, "safe", "200", "50", str(SEED)])
    m = re.search(r"^ITF directory (\S+)", (WORK / "quint-simulate.log").read_text(), re.M)
    if not sim or not m:
        return note("quint-random-traces", False, "no ITF directory reported") and False
    traces = sorted((ROOT / m.group(1)).glob("*.itf.json"))
    nonempty = []
    for path in traces:
        try:
            if len(json.loads(path.read_text())["states"]) >= 2:
                nonempty.append(path)
        except (ValueError, KeyError):
            pass
    state["random"] = nonempty
    ok = note("quint-random-traces", len(nonempty) == 200, f"{len(nonempty)} nonempty of {len(traces)}, seed {SEED}") and ok
    # Reachable behavior must be present, not merely allowed.
    seen = set()
    for path in [*state["directed"], *nonempty]:
        for s in [itf_value(x) for x in json.loads(path.read_text())["states"]]:
            seen.add((s["inp"]["op"], s["status"]))
    wanted = [("park", "Prepared"), ("park", "Stale"), ("answer_true", "Prepared"), ("answer_false", "Prepared"),
              ("answer_true", "Stale"), ("dispatch", "Prepared"), ("dispatch", "Stale"), ("recover", "Idle"),
              ("recover", "Prepared"), ("cancel", "Prepared"), ("success", "Prepared")]
    missing = [w for w in wanted if w not in seen]
    (WORK / "coverage.json").write_text(json.dumps(sorted(seen)))
    return note("quint-coverage", not missing, f"missing coverage {missing}") and ok


def build_replay(src_root, out, mode):
    pkg = src_root / "odin" / "runstate" / "wait_replay"
    return [ "odin", "build", pkg, "-vet", f"-o:{mode}", f"-out:{out}"]


def run_replay(name, binary, traces):
    good = stage(name, [binary, *traces])
    want = f"Replayed {len(traces)} traces (runstate-wait) leaks=0 bad_frees=0"
    return note(f"{name}-oracle", good and want in (WORK / f"{name}.log").read_text(), want) and good


def stage_replay():
    directed, random = state.get("directed", []), state.get("random", [])
    if not directed or not random:
        return note("replay", False, "traces required")
    ok = True
    for mode, label in check_modes.select((("none", "debug"), ("speed", "speed"))):
        out = WORK / f"wait-replay-{label}"
        if not stage(f"replay-build-{label}", build_replay(ROOT, out, mode)):
            ok = False
            continue
        state[f"replay-{label}"] = out
        ok = run_replay(f"replay-directed-{label}", out, directed) and ok
        ok = run_replay(f"replay-random-{label}", out, random) and ok
    return ok


MUTANTS = [
    ("ignore-attempt-fence", "runstate/transition.odin", [
        ("i, ok := worker_slot(s.header, &s.scheduler, s.active[:s.active_n], c.key, .Reserved)\n\t\tif !ok {return 0, .Stale}\n\t\tif c.op == .Park {",
         "i, ok := worker_slot(s.header, &s.scheduler, s.active[:s.active_n], s.active[0].key, .Reserved)\n\t\tif !ok {return 0, .Stale}\n\t\tif c.op == .Park {"),
        ("} else if !wait_may_answer(s, c.key) {return 0, .Stale}", "} else if !wait_may_answer(s, s.active[0].key) {return 0, .Stale}"),
    ]),
    ("double-consume", "runstate/wait.odin", [
        ("return s.wait.phase == .Pending && s.wait.park == key", "return s.wait.phase != .None && s.wait.park == key"),
    ]),
    ("drop-typed-input", "runstate/journal.odin", [
        ("if answer, ok := answer_for(s, t); ok {", "if answer, ok := answer_for(s, t); ok && false {"),
    ]),
    ("reissue-dispatch-before-answer", "runstate/transition.odin", [
        ("if c.op == .Dispatch && wait_blocks_dispatch(s, plan, c.key) {return 0, .Stale}",
         "if c.op == .Dispatch && false && wait_blocks_dispatch(s, plan, c.key) {return 0, .Stale}"),
    ]),
    ("takeover-rotates-pending", "runstate/transition.odin", [
        ("(len(entries) == 0 || current.wait.phase == .Pending)", "(len(entries) == 0)"),
    ]),
]


def mirror():
    """A scratch copy of odin/ with the real vendor tree linked in."""
    dest = WORK / "mirror"
    if dest.exists():
        shutil.rmtree(dest)
    shutil.copytree(ROOT / "odin", dest / "odin", ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
    os.symlink(ROOT / "vendor", dest / "vendor")
    return dest


def stage_mutants():
    traces = [*state.get("directed", []), *state.get("random", [])]
    if not traces:
        return note("mutants", False, "traces required")
    ok = True
    for label, rel, edits in MUTANTS:
        tree = mirror()
        target = tree / "odin" / rel
        text = target.read_text()
        for old, new in edits:
            if text.count(old) != 1:
                ok = note(f"mutant-{label}", False, f"edit anchor not unique in {rel}: {old[:60]!r}") and ok
                break
            text = text.replace(old, new, 1)
        else:
            target.write_text(text)
            binary = WORK / f"mutant-{label}"
            if not stage(f"mutant-build-{label}", build_replay(tree, binary, "none")):
                ok = False
                continue
            ok = expect_failure(f"mutant-replay-{label}", [binary, *traces]) and ok
            # Restored control: the unmodified tree replays clean again.
            shutil.rmtree(tree)
            clean = mirror()
            restored = WORK / f"restored-{label}"
            if stage(f"restored-build-{label}", build_replay(clean, restored, "none")):
                ok = run_replay(f"restored-replay-{label}", restored, traces) and ok
            else:
                ok = False
        shutil.rmtree(WORK / "mirror", ignore_errors=True)
    return ok


def main():
    faults = fault_controls.wanted("verify:cli-matrix", [
        ("Lean decision", LEAN, ("MUTANT-ANCHOR answer", LEAN_ANCHOR), fault_controls.SOME),
        *((f"{name} edit {index}", ROOT / "odin" / file, old)
          for name, file, edits in MUTANTS for index, (old, _) in enumerate(edits, 1)),
    ])
    if not RAVEN.exists():
        print("missing pinned .raven/raven; run the noko:raven task first")
        return 1
    stage_lean(faults)
    if stage_quint():
        if stage_replay():
            if faults:
                stage_mutants()
        else:
            note("mutants", False, "pristine replay failed; mutation controls cannot run")
    else:
        note("replay", False, "quint stages failed; replay cannot run")
    failed = [r for r in results if not r[1]]
    summary = WORK / "summary.log"
    with summary.open("w") as fh:
        for name, ok, code, log in results:
            fh.write(f"{name}: exit={code} log={log} {'ok' if ok else 'FAILED'}\n")
        fh.write(f"work={WORK} seed={SEED}\n")
    print(f"summary: {summary}")
    if failed:
        print(f"FAILED stages: {[r[0] for r in failed]}")
        return 1
    print("all stages passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
