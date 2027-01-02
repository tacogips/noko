#!/usr/bin/env python3
"""Proof, model, production replay and mutants for typed plan questions.

Run from the repository root inside the pinned mise environment, foreground:

    python -B odin/runhost/plan_question_gate.py

  lean     PlanQuestions.lean proves. A mutant that lets a legacy binding
           admit a typed question must FAIL and the restored copy must prove.
  quint    check, directed runs and seeded random traces.
  replay   debug and -o:speed replay of every trace through production.
  mutants  each edits a scratch copy of the production sources and must
           diverge on its witness, then the restored copy replays clean.
Native persistence and memory are checked separately. Missing tools, traces
or witnesses fail the gate.
"""
import json
import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin" / "runstate"))
sys.path.insert(0, str(ROOT / "odin" / "runhost"))
import wait_check as h  # stage, expect_failure, note, mirror and result log
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

PKG = ROOT / "odin" / "runhost"
MODEL = PKG / "plan_questions.qnt"
LEAN = PKG / "proofs" / "PlanQuestions.lean"
DIRECTED = ["answered_run", "denied_run", "weak_run", "lookalike_run", "old_run", "plain_run",
            "revision_run", "instance_run", "relabel_run"]
SIMULATED = 200

# name, witness, diverging action, [(file, old, new, occurrences)]
MUTANTS = [
    ("allow-legacy-typed", "relabel_run", "reopen", [
        ("runhost/binding_plan.odin",
         "if version == .Legacy && plan_has_question(admitted_plan(&ad)) {", "if false {", 1)]),
    ("skip-permission", "denied_run", "create", [
        ("runhost/admit.odin", "ph.run_caps(agent, command, command || workflow)",
         "ph.run_caps(true, command, command || workflow)", 1),
        ("runhost/admit.odin", "ph.local_caps(agent)", "ph.local_caps(true)", 1),
        ("runhost/admit.odin", "ph.runtime_caps(agent, in_)", "ph.runtime_caps(true, in_)", 1)]),
    ("drop-required", "weak_run", "create", [
        ("flowplan/schema.odin",
         "if s.tape[needed].kind == .False {return reject(s,needed,.Invalid_Value)}\n"
         "\tif s.tape[needed].kind != .True {return reject(s,needed,.Wrong_Type)}", "_ = needed", 1)]),
    ("ignore-revision", "revision_run", "reopen", [
        ("runhost/plan_decide.odin",
         "return has && stored == instance && revision == info.header.identity.definition",
         "return has && stored == instance", 1)]),
    ("ignore-instance", "instance_run", "reopen", [
        ("runhost/plan_decide.odin",
         "return has && stored == instance && revision == info.header.identity.definition",
         "_ = stored; return has && revision == info.header.identity.definition", 1)]),
    ("accept-stale-branch", "answered_run", "answer", [
        ("runhost/question_decision.odin",
         "return pending && if_revision == revision && string(want[:]) == supplied_id",
         "_, _ = want, revision; return pending", 1)]),
]


LEAN_ANCHOR = "if question && r.version = .legacy then .refused"


def stage_lean(faults):
    ok = h.stage("lean-prove", [h.RAVEN, "lean", "prove", LEAN], env={"RAVEN_LEAN_SRC": str(ROOT)})
    if not faults:
        return ok
    text = LEAN.read_text()
    anchor = LEAN_ANCHOR
    if text.count(anchor) != 1:
        return h.note("lean-mutant", False, "mutation anchor missing") and False
    for label, body in (("lean-mutant", text.replace(anchor, "if false then .refused")), ("lean-restored", text)):
        folder = h.WORK / label
        folder.mkdir()
        (folder / LEAN.name).write_text(body)
        run = h.expect_failure if label == "lean-mutant" else h.stage
        ok = run(label, [h.RAVEN, "lean", "prove", folder / LEAN.name],
                 env={"RAVEN_LEAN_SRC": str(folder)}) and ok
    return ok


def stage_quint():
    ok = h.stage("quint-check", [h.RAVEN, "quint", "check", MODEL])
    out = h.WORK / "directed"
    out.mkdir()
    ok = h.stage("quint-test", ["quint", "test", MODEL, "--match", "_run$", "--backend", "rust",
                                f"--seed={h.SEED}", "--out-itf", f"{out}/{{test}}.itf.json"]) and ok
    directed = {p.name[: -len(".itf.json")]: p for p in out.glob("*_run.itf.json")}
    ok = h.note("quint-directed", set(directed) == set(DIRECTED), f"directed traces {sorted(directed)}") and ok
    sim = h.stage("quint-simulate", [h.RAVEN, "quint", "simulate", MODEL, "safe", str(SIMULATED), "40", str(h.SEED)])
    m = re.search(r"^ITF directory (\S+)", (h.WORK / "quint-simulate.log").read_text(), re.M)
    if not sim or not m:
        return h.note("quint-random", False, "no ITF directory reported") and False, directed, []
    random = sorted((ROOT / m.group(1)).glob("*.itf.json"))
    ok = h.note("quint-random", len(random) == SIMULATED, f"{len(random)} traces, seed {h.SEED}") and ok
    seen = set()
    for path in [*directed.values(), *random]:
        for s in json.loads(path.read_text())["states"]:
            seen.add((s["inp"]["op"], s["reason"]))
    wanted = [("create", ""), ("create", "denied"), ("create", "invalid_plan"), ("reopen", ""),
              ("reopen", "pin_mismatch"), ("park", ""), ("answer", ""), ("answer", "stale_question"),
              ("dispatch", ""), ("restart", "")]
    missing = [w for w in wanted if w not in seen]
    ok = h.note("quint-coverage", not missing, f"missing coverage {missing}") and ok
    return ok, directed, random


def build(tree, out, mode):
    return ["odin", "build", tree / "odin" / "verification" / "question_replay", "-vet", f"-o:{mode}", f"-out:{out}"]


def replay(name, binary, traces):
    good = h.stage(name, [binary, *traces])
    want = f"Replayed {len(traces)} traces (plan-questions) leaks=0 bad_frees=0"
    return h.note(f"{name}-oracle", good and want in (h.WORK / f"{name}.log").read_text(), want) and good


def stage_replay(traces):
    ok = True
    for mode in check_modes.select(("none", "speed")):
        out = h.WORK / f"replay-{mode}"
        if not h.stage(f"replay-build-{mode}", build(ROOT, out, mode)):
            ok = False
            continue
        ok = replay(f"replay-{mode}", out, traces) and ok
    return ok


def stage_mutants(directed, traces):
    ok = True
    for label, witness, action, edits in MUTANTS:
        tree = h.mirror()
        applied = True
        for rel, old, new, count in edits:
            target = tree / "odin" / rel
            text = target.read_text()
            if text.count(old) != count:
                applied = h.note(f"mutant-{label}", False, f"edit anchor count differs in {rel}")
                break
            target.write_text(text.replace(old, new))
        binary = h.WORK / f"mutant-{label}"
        if applied and h.stage(f"mutant-build-{label}", build(tree, binary, "none")):
            ok = h.expect_failure(f"mutant-replay-{label}", [binary, directed[witness]]) and ok
            log = (h.WORK / f"mutant-replay-{label}.log").read_text()
            hit = re.search(rf"action {action} kind STATE_MISMATCH\b", log) is not None
            ok = h.note(f"mutant-observation-{label}", hit, f"{label} diverges at {action}") and ok
        else:
            ok = False
        shutil.rmtree(h.WORK / "mirror", ignore_errors=True)
        restored = h.WORK / f"restored-{label}"
        clean = h.mirror()
        if h.stage(f"restored-build-{label}", build(clean, restored, "none")):
            ok = replay(f"restored-replay-{label}", restored, traces) and ok
        else:
            ok = False
        shutil.rmtree(h.WORK / "mirror", ignore_errors=True)
    return ok


PROBE = """package main

{imports}

main :: proc() {{
\t_ = {symbol}
}}
"""


def stage_private():
    """An importing package sees the public decision and no private helper."""
    cases = [
        ("public", "runhost ..", "runhost.response_decision", True),
        ("admit", "runhost ..", "runhost.admit_or_question", False),
        ("token", "runhost ..", "runhost.question_token", False),
        ("prompt", "fp ../../flowplan", "fp.valid_prompt", False),
        ("lowering", "local ../../flowplan/local", "local.put_question", False),
    ]
    ok = True
    tree = h.mirror()
    folder = tree / "odin" / "runhost" / "private_probe"
    folder.mkdir()
    for label, spec, symbol, public in cases:
        alias, path = spec.split()
        (folder / "main.odin").write_text(PROBE.format(imports=f'import {alias} "{path}"', symbol=symbol))
        argv = ["odin", "check", folder]
        if public:
            ok = h.stage(f"import-{label}", argv) and ok
        else:
            ok = h.expect_failure(f"import-{label}", argv) and ok
            text = (h.WORK / f"import-{label}.log").read_text()
            name = symbol.split(".")[1]
            ok = h.note(f"import-{label}-reason", name in text, f"{symbol} is rejected by name") and ok
    shutil.rmtree(h.WORK / "mirror", ignore_errors=True)
    return ok


def main():
    faults = fault_controls.wanted("verify:cli-matrix", [
        ("Lean decision", LEAN, LEAN_ANCHOR),
        *((f"{name} edit {index}", ROOT / "odin" / file, old, count)
          for name, _, _, edits in MUTANTS for index, (file, old, _, count) in enumerate(edits, 1)),
    ])
    if not h.RAVEN.exists():
        print("missing pinned .raven/raven; run the noko:raven task first")
        return 1
    stage_private()
    stage_lean(faults)
    ok, directed, random = stage_quint()
    traces = [*directed.values(), *random]
    if ok and stage_replay(traces):
        if faults:
            stage_mutants(directed, traces)
    else:
        h.note("replay", False, "quint or pristine replay failed; mutation controls cannot run")
    failed = [r for r in h.results if not r[1]]
    summary = h.WORK / "summary.log"
    summary.write_text("".join(f"{n}: exit={c} log={log} {'ok' if good else 'FAILED'}\n"
                               for n, good, c, log in h.results) + f"work={h.WORK} seed={h.SEED}\n")
    print(f"summary: {summary}")
    if failed or not h.results:
        print(f"FAILED stages: {[r[0] for r in failed]}")
        return 1
    print("all stages passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
