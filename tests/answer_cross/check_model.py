#!/usr/bin/env python3
"""Proof, model, production replay and boundary checks for answer_cross.

    .raven/raven builds run -- python -B tests/answer_cross/check_model.py

Every stage is a foreground command with its complete log in the run
directory. The stages are AnswerCross.lean and a mutant that must fail, the
Quint model with named witnesses and seeded traces, debug and -o:speed replay
through public runstate decisions, compiling source mutants that must diverge
at their intended witness, and a private-access negative probe. Missing tools
or traces fail closed. Nothing here proves filesystem durability.
"""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "tests" / "answer_cross"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
WORK = run_dir(ROOT) / "answer-cross-model"
WORK.mkdir()
RAVEN = ROOT / ".raven" / "raven"
MODEL = PKG / "answer_cross.qnt"
LEAN = PKG / "AnswerCross.lean"
SEED = 12345
DIRECTED = ["cli_true_run", "cli_false_run", "svc_true_run", "svc_false_run", "race_cli_wins_run",
            "race_svc_wins_run", "duplicate_run", "stale_run", "replacement_run", "cut_before_answer_run",
            "cut_after_answer_run", "receipt_run", "ambiguous_run", "cancel_run"]
RESULTS = []


def note(name, ok, what):
    RESULTS.append((name, ok))
    print(f"{'ok  ' if ok else 'FAIL'} {name}: {what}", flush=True)
    return ok


def run(name, argv, fail=False, env=None):
    """Run one foreground stage. With fail=True the command must be rejected."""
    log = WORK / f"{name}.log"
    argv = [str(a) for a in argv]
    with log.open("w") as fh:
        fh.write(f"$ {' '.join(argv)}\n")
        fh.flush()
        r = subprocess.run(argv, stdout=fh, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, cwd=ROOT,
                           env={**os.environ, **(env or {})}, timeout=900)
        fh.write(f"[exit {r.returncode}]\n")
    ok = (r.returncode != 0) if fail else (r.returncode == 0)
    note(name, ok, f"exit={r.returncode} log={log}{' (must fail)' if fail else ''}")
    return ok, log.read_text()


LEAN_ANSWER = "{ s with answer := some v, consumes := 1 }"


def stage_lean(faults):
    text = LEAN.read_text()
    # Line comments are dropped first so that prose never matches.
    code = re.sub(r"--.*$", "", text, flags=re.M)
    note("lean-no-admits", not re.search(r"\b(sorry|admit|axiom|unsafe|native_decide)\b", code),
         "no admits, axioms or native decisions")
    run("lean-prove", [RAVEN, "lean", "prove", LEAN], env={"RAVEN_LEAN_SRC": str(ROOT)})
    if not faults:
        return
    anchor = LEAN_ANSWER
    if not note("lean-anchor", text.count(anchor) == 1, "mutation anchor"):
        return
    for name, body, fail in (("lean-mutant", text.replace(anchor, "{ s with answer := some v }"), True),
                             ("lean-restored", text, False)):
        where = WORK / name
        where.mkdir()
        (where / LEAN.name).write_text(body)
        run(name, [RAVEN, "lean", "prove", where / LEAN.name], fail=fail, env={"RAVEN_LEAN_SRC": str(where)})


def value(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    if isinstance(v, dict):
        return {k: value(x) for k, x in v.items()}
    return v


def stage_quint():
    run("quint-check", [RAVEN, "quint", "check", MODEL])
    out = WORK / "directed"
    out.mkdir()
    run("quint-test", ["quint", "test", MODEL, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                       "--out-itf", f"{out}/{{test}}.itf.json"])
    directed = {p.name[:-len(".itf.json")]: p for p in out.glob("*.itf.json")}
    note("quint-directed", set(directed) == set(DIRECTED), f"directed traces {sorted(directed)}")
    ok, log = run("quint-simulate", [RAVEN, "quint", "simulate", MODEL, "safe", "200", "50", str(SEED)])
    m = re.search(r"^ITF directory (\S+)", log, re.M)
    if not note("quint-directory", ok and m is not None, "trace directory announced"):
        return directed, []
    random = sorted((ROOT / m.group(1)).glob("*.itf.json"))
    random = [p for p in random if len(json.loads(p.read_text())["states"]) >= 2]
    note("quint-random", len(random) == 200, f"{len(random)} nonempty traces, seed {SEED}")
    seen = set()
    for path in [*directed.values(), *random]:
        for state in json.loads(path.read_text())["states"]:
            s = value(state)
            seen.add((s["inp"]["op"], s["inp"]["who"], s["status"]))
    wanted = [("answer", who, status) for who in ("cli", "svc")
              for status in ("Prepared", "Stale", "Rejected_Revision")]
    wanted += [("observe", "cli", "Observed"), ("observe", "svc", "Observed"), ("park", "host", "Prepared"),
               ("dispatch", "host", "Prepared"), ("dispatch", "host", "Stale"), ("success", "host", "Prepared"),
               ("recover", "host", "Prepared"), ("recover", "host", "Idle"), ("cancel", "host", "Prepared"),
               ("dispatch", "host", "Frozen")]
    missing = [w for w in wanted if w not in seen]
    note("quint-coverage", not missing, f"missing {missing}")
    return directed, random


def build(tree, out, mode):
    return ["odin", "build", tree / "tests" / "answer_cross" / "replay", "-vet", f"-o:{mode}", f"-out:{out}"]


def replay(name, binary, traces):
    ok, log = run(name, [binary, *traces])
    want = f"Replayed {len(traces)} traces (answer-cross) leaks=0 bad_frees=0"
    note(f"{name}-oracle", ok and want in log, want)


def stage_replay(traces):
    for mode in check_modes.select(("none", "speed")):
        out = WORK / f"replay-{mode}"
        ok, _ = run(f"replay-build-{mode}", build(ROOT, out, mode))
        if ok:
            replay(f"replay-{mode}-run", out, traces)
        run(f"replay-unit-{mode}", ["odin", "test", PKG / "replay", "-vet", f"-o:{mode}",
                                    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                    f"-out:{WORK / ('replay-unit-' + mode)}"])


# name, source file, edits, witness run, first diverging field
MUTANTS = [
    ("double-consume", "wait.odin",
     [("return s.wait.phase == .Pending && s.wait.park == key", "return s.wait.phase != .None && s.wait.park == key")],
     "duplicate_run", "status"),
    ("reject-all", "wait.odin",
     [("return s.wait.phase == .Pending && s.wait.park == key",
       "return false && s.wait.phase == .Pending && s.wait.park == key")],
     "cli_true_run", "status"),
    ("fresh-attempt", "transition.odin",
     [("s.wait.answer = command.op == .Answer_True",
       "s.wait.answer = command.op == .Answer_True\n\t\t\ts.highest_attempt += 1\n\t\t\t"
       "s.active[i].key.attempt = s.highest_attempt")],
     "cli_false_run", "cur.attempt"),
    ("swapped-boolean", "transition.odin",
     [("s.wait.answer = command.op == .Answer_True", "s.wait.answer = command.op == .Answer_False")],
     "svc_true_run", "cur.answer"),
    ("lost-sibling", "transition.odin",
     [("s.wait.answer = command.op == .Answer_True",
       "s.wait.answer = command.op == .Answer_True\n\t\t\ts.items[0] = {}")],
     "svc_false_run", "cur.joined"),
    ("reversed-join", "journal.odin",
     [("size := s.slots[i].size", "size := s.slots[n-1-i].size"),
      ("for b in s.items[i][:size]", "for b in s.items[n-1-i][:size]")],
     "cli_false_run", "cur.joined"),
    ("ambiguous-redispatch", "transition.odin",
     [("case .Ambiguous: freeze(s, &r, .Ambiguous)", "case .Ambiguous: s.active[0].phase = .Reserved")],
     "ambiguous_run", "cur.slot"),
]


def mirror():
    """A scratch copy of the sources with the real vendor tree linked in."""
    dest = WORK / "mirror"
    if dest.exists():
        shutil.rmtree(dest)
    shutil.copytree(ROOT / "odin", dest / "odin", ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
    shutil.copytree(PKG / "replay", dest / "tests" / "answer_cross" / "replay",
                    ignore=shutil.ignore_patterns("*_test.odin"))
    os.symlink(ROOT / "vendor", dest / "vendor")
    return dest


def stage_mutants(directed):
    for label, source, edits, witness, field in MUTANTS:
        if not note(f"mutant-{label}-witness", witness in directed, f"witness {witness}"):
            continue
        tree = mirror()
        target = tree / "odin" / "runstate" / source
        text = target.read_text()
        unique = all(text.count(old) == 1 for old, _ in edits)
        if not note(f"mutant-{label}-anchor", unique, f"unique anchors in {source}"):
            continue
        for old, new in edits:
            text = text.replace(old, new, 1)
        target.write_text(text)
        binary = WORK / f"mutant-{label}"
        # A mutant that does not compile proves nothing.
        built, _ = run(f"mutant-build-{label}", ["odin", "build", tree / "tests" / "answer_cross" / "replay", *check_modes.plain(),
                                                 f"-out:{binary}"])
        if built:
            _, log = run(f"mutant-replay-{label}", [binary, directed[witness]], fail=True)
            note(f"mutant-{label}-diverges", f"field {field}: expected" in log, f"{field} differs at {witness}")
            replay(f"restored-{label}", WORK / "replay-none", [directed[witness]])
    shutil.rmtree(WORK / "mirror", ignore_errors=True)


def stage_boundary():
    """An external consumer sees the public decisions and no private guard."""
    for name, body, fail in (("probe-public", "rs.pending_question(nil, nil)", False),
                             ("probe-private", "rs.wait_may_answer(nil, {})", True)):
        where = WORK / name
        where.mkdir()
        rel = os.path.relpath(ROOT / "odin" / "runstate", where)
        (where / "main.odin").write_text(f'package main\n\nimport rs "{rel}"\n\nmain :: proc() {{\n\t_, _ = {body}\n}}\n'
                                         if not fail else
                                         f'package main\n\nimport rs "{rel}"\n\nmain :: proc() {{\n\t_ = {body}\n}}\n')
        _, log = run(name, ["odin", "check", where], fail=fail)
        if fail:
            note(f"{name}-reason", "wait_may_answer" in log, "rejected for the private name")


def main():
    faults = fault_controls.wanted("verify:answer-cross", [
        ("Lean answer", LEAN, LEAN_ANSWER),
        *((f"{name} edit {index}", ROOT / "odin/runstate" / file, old)
          for name, file, edits, *_ in MUTANTS for index, (old, _) in enumerate(edits, 1)),
    ])
    if not RAVEN.exists():
        print("missing pinned .raven/raven; run the noko:raven task first")
        return 1
    stage_boundary()
    stage_lean(faults)
    directed, random = stage_quint()
    if note("traces", bool(directed) and bool(random), "traces available"):
        stage_replay([*directed.values(), *random])
        if faults:
            stage_mutants(directed)
    failed = [name for name, ok in RESULTS if not ok]
    print(f"answer-cross model: stages={len(RESULTS)} failed={failed} seed={SEED} logs={WORK}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
