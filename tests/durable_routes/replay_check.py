#!/usr/bin/env python3
"""Seeded and directed Grants.qnt traces through production decisions, with false controls.

usage: replay_check.py REPLAY_BINARY WORK_DIR   (run from the repository root)

Runs the directed `_run` tests and two fixed-seed simulations with ITF output.
Every pristine trace must replay. Each false control then edits one observable
or one input of a pristine trace and must be rejected at the expected field or
as a refused production action. The controls cover the wrong profile or slot,
an ignored grant or fingerprint, a retained restart authority and a spent budget.
Logs stay beside the traces under WORK_DIR.
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MODEL = "tests/durable_routes/Grants.qnt"
RUNNER = "tests/durable_routes/replay"
DIRECTED = ["pi_run", "cursor_run", "kiro_run", "opencode_run", "muse_run", "equal_anchor_run", "earlier_anchor_run",
            "drift_run", "drift_unused_run", "no_right_run", "restart_run", "reopen_run", "exhausted_run"]
FAILURES = []


def run(args, log, env=None):
    done = subprocess.run([str(a) for a in args], cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          timeout=900)
    text = done.stdout.decode("utf-8", errors="backslashreplace")
    Path(log).write_text(text + f"\nexit status: {done.returncode}\n", encoding="utf-8")
    return done.returncode, text


def need(cond, what):
    if not cond:
        FAILURES.append(what)
        print("FAIL:", what, file=sys.stderr, flush=True)
    return cond


def big(n):
    return {"#bigint": str(n)}


def fields(text):
    return sorted(set(re.findall(r"^\s*field ([\w.]+):", text, re.M)))


def states(doc):
    return doc["states"]


def find(doc, op, nth=0):
    hits = [i for i, st in enumerate(states(doc)) if st.get("op") == op]
    return hits[nth] if len(hits) > nth else None


def from_state(doc, index, edit):
    for st in states(doc)[index:]:
        edit(st)


def main():
    binary, work = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    out = work / "durable-itf"
    out.mkdir(exist_ok=True)
    env = os.environ.copy()
    env["RAVEN_RUNNER"] = RUNNER

    code, text = run(["quint", "test", MODEL, "--match", "_run$", "--backend", "rust", "--seed=12345",
                      "--out-itf", f"{out}/{{test}}.itf.json"], out / "directed.log")
    if code != 0:
        sys.exit("quint test failed\n" + text[-2000:])
    traces = {p.name[: -len(".itf.json")]: p for p in sorted(out.glob("*_run.itf.json"))}
    missing = set(DIRECTED) - set(traces)
    if missing:
        sys.exit(f"missing directed traces {sorted(missing)}")

    sims = []
    for seed in (12345, 5162887):
        code, text = run([".raven/raven", "quint", "simulate", MODEL, "safe", "200", "30", str(seed)],
                         out / f"simulate-{seed}.log", env)
        found = re.search(r"^ITF directory (\S+)", text, re.M)
        if not need(code == 0 and found is not None, f"simulation seed {seed}: exit {code}"):
            continue
        listed = sorted((ROOT / found.group(1)).glob("*.itf.json"))
        need(bool(listed), f"simulation seed {seed} produced no traces")
        sims += listed

    for name in DIRECTED:
        code, text = run([binary, traces[name]], out / f"replay-{name}.log")
        need(code == 0 and "leaks=0 bad_frees=0" in text, f"directed {name} replays: {code} {text[-300:]!r}")
    if sims:
        code, text = run([binary, *sims], out / "replay-simulated.log")
        need(code == 0 and "leaks=0 bad_frees=0" in text, f"simulated traces replay: {code} {text[-300:]!r}")
    seen = set()
    for path in sims:
        seen |= {st.get("op") for st in json.loads(path.read_text())["states"]}
    need({"admit", "switch", "drift", "start", "restart"} <= seen, f"simulation coverage: {sorted(seen)}")

    def load(name):
        return json.loads(traces[name].read_text())

    controls = []  # (label, document, required failure kind, required field)

    # Wrong profile: the start expects another slot, or another sealed route.
    doc = load("pi_run")
    i = find(doc, "start")
    states(doc)[i]["st"]["last"]["slot"] = big(1)
    controls.append(("wrong-slot", doc, "STATE_MISMATCH", "last.slot"))
    doc = load("pi_run")
    i = find(doc, "start")
    states(doc)[i]["st"]["last"]["sealed"] = "cursor-acp:m1"
    controls.append(("wrong-route", doc, "STATE_MISMATCH", "last.sealed"))
    doc = load("opencode_run")
    from_state(doc, 0, lambda st: st["st"].update(dflt=big(0)))
    controls.append(("wrong-default", doc, "STATE_MISMATCH", "last.slot"))
    # Selection boundary: a switch anchored at 5 is not before a Dispatch at 4.
    doc = load("earlier_anchor_run")
    i = find(doc, "switch")
    from_state(doc, i, lambda st: st["st"]["rows"][0].update(anchor=big(5)))
    controls.append(("anchor-boundary", doc, "STATE_MISMATCH", "last.slot"))

    # Ignored grant or fingerprint: the start is expected although the fresh grant drifted.
    doc = load("pi_run")
    i = find(doc, "start")
    states(doc)[i]["st"]["fresh"][0] = "pi-rpc:m2"
    controls.append(("ignored-model", doc, "ACTION_REJECTED", None))
    doc = load("cursor_run")
    i = find(doc, "start")
    states(doc)[i]["st"]["fresh"][1] = "muse-acp:m1"
    controls.append(("ignored-route", doc, "ACTION_REJECTED", None))
    doc = load("muse_run")
    i = find(doc, "start")
    states(doc)[i]["st"]["fresh"][2] = "muse-acp:m1"
    controls.append(("ignored-model-muse", doc, "ACTION_REJECTED", None))
    # A refusal the model requires is allowed by production once the grant is healed.
    doc = load("drift_run")
    i = find(doc, "drift")
    from_state(doc, i, lambda st: st["st"]["fresh"].__setitem__(0, "pi-rpc:m1"))
    controls.append(("refusal-allowed", doc, "ACTION_REJECTED", None))
    doc = load("no_right_run")
    i = find(doc, "refuse")
    states(doc)[i]["op"] = "start"
    controls.append(("refusal-as-start", doc, "ACTION_REJECTED", None))
    # Retained restart authority: the restart row keeps the right, or is not a restart.
    doc = load("restart_run")
    i = find(doc, "restart")
    states(doc)[i]["st"]["rights"] = big(1)
    controls.append(("retained-right", doc, "STATE_MISMATCH", "rights"))
    doc = load("restart_run")
    i = find(doc, "restart")
    states(doc)[i]["op"] = "heal"
    controls.append(("restart-as-heal", doc, "STATE_MISMATCH", "rights"))

    # Budget and one-use rights.
    doc = load("exhausted_run")
    i = find(doc, "start", 2)
    states(doc)[i]["st"]["budget"] = big(1)
    controls.append(("spent-budget", doc, "STATE_MISMATCH", "budget"))
    doc = load("pi_run")
    i = find(doc, "start")
    states(doc)[i]["st"]["rights"] = big(1)
    controls.append(("kept-right", doc, "STATE_MISMATCH", "rights"))

    # Malformed rows are decode faults.
    doc = load("pi_run")
    states(doc)[1]["surplus"] = True
    controls.append(("surplus-field", doc, "DECODE", None))
    doc = load("pi_run")
    states(doc)[1]["op"] = "frobnicate"
    controls.append(("unknown-op", doc, "DECODE", None))
    doc = load("pi_run")
    states(doc)[1]["st"]["sealed"][0] = "claude:m1"
    controls.append(("unknown-token", doc, "DECODE", None))

    for label, doc, kind, field in controls:
        path = out / f"mutant-{label}.itf.json"
        path.write_text(json.dumps(doc))
        code, text = run([binary, path], out / f"mutant-{label}.log")
        good = code == 1 and f"kind {kind}" in text and (field is None or field in fields(text))
        need(good, f"control {label} rejected as {kind} {field}: exit {code}, fields {fields(text)}, {text[-300:]!r}")
        print(f"{'ok' if good else 'FAIL'}: control {label}", flush=True)
    # Restoring the pristine trace passes again.
    code, text = run([binary, traces["restart_run"]], out / "restored.log")
    need(code == 0, "the pristine trace passes after the controls")
    print(f"checked={len(DIRECTED) + len(controls) + 3} failures={len(FAILURES)}")
    sys.exit(1 if FAILURES else 0)


main()
