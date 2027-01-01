#!/usr/bin/env python3
"""Select.qnt witnesses and seeded traces through the production decisions, with tamper and mutant controls.

usage: replay.py            (run under `raven builds run`, RAVEN_RUN_DIR set, from the repository root)

Directed witnesses come from `quint test` and seeded traces from `quint run`.
The Odin consumer replays each one through odin/flowrun. Targeted mutants copy
the production package into the run directory, apply one source edit, rebuild
the consumer there and must diverge on their intended witness. A mutant that
does not build is a failure, never a detection. Every log is kept. Nothing is
deleted.
"""
import copy
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "tests" / "standalone_profiles"
MODEL = HERE / "Select.qnt"
ROUTES = {"codex", "agy", "pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp"}
REASONS = {"offer_count", "incomplete", "launcher", "model", "paths", "no_agent", "node"}
WITNESSES = [
    "codex_run", "agy_run", "pi_run", "cursor_run", "kiro_run", "opencode_run", "muse_run",
    "none_run", "two_run", "incomplete_run", "launcher_run", "default_model_run", "bad_model_run",
    "other_model_run", "mismatch_model_run", "paths_run", "no_agent_run", "later_node_run", "other_node_run",
    "cancel_before_start_run", "cancel_during_run", "cancel_before_settle_run", "timeout_run",
    "ambiguous_run", "overflow_run", "failed_run", "effect_mismatch_run",
]
SEEDS = (12345, 5162887)

# name -> (file, old text, new text, expected occurrences, witnesses that must diverge)
MUTANTS = {
    "first_grant_wins": ("standalone.odin", "len(offers) != 1 ||", "len(offers) < 1 ||", 1, ["two_run"]),
    "swapped_acp": ("standalone.odin", "case .Cursor_Acp:   return .Cursor_Acp, true",
                    "case .Cursor_Acp:   return .Kiro_Acp, true", 2, ["cursor_run"]),
    "ignored_node": ("standalone.odin", "if id != offers[0].node_id {", "if false && id != offers[0].node_id {", 1,
                     ["later_node_run", "other_node_run"]),
    # The grant model agreement is the one model fact only the offer decision sees.
    "ignored_model": ("standalone.odin", "o.model == o.grant_model && adapter.protocol_model_valid(ar, o.model)",
                      "true", 1, ["mismatch_model_run"]),
    "ignored_launcher": ("standalone.odin", "adapter.protocol_profile_name(ar) == o.launcher &&", "true &&", 1,
                         ["launcher_run"]),
    "ignored_path": ("decide.odin", "if g.route != .Codex && !adapter.protocol_paths_clean(",
                     "if false && !adapter.protocol_paths_clean(", 1, ["paths_run"]),
    "ignored_effect_node": ("standalone.odin", "return eff.kind == .Agent && eff.node_id == g.standalone.node_id",
                            "return true", 1, ["effect_mismatch_run"]),
}


def run(args, log, env=None, cwd=ROOT):
    done = subprocess.run([str(a) for a in args], cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = done.stdout.decode("utf-8", errors="backslashreplace")
    Path(log).write_text(text + f"\nexit status: {done.returncode}\n", encoding="utf-8")
    done.text = text
    return done


def need(cond, message):
    if not cond:
        raise SystemExit(f"standalone replay check failed: {message}")


def mismatched(text):
    return sorted(set(re.findall(r"^\s*field (\w+):", text, re.M)))


def states(path):
    return json.loads(Path(path).read_text())["states"]


def value(v):
    return int(v["#bigint"]) if isinstance(v, dict) and "#bigint" in v else v


def witness_trace(traces, name):
    found = [t for t in traces if t.name.startswith(name + ".") or t.name.startswith(name + "_")]
    need(len(found) == 1, f"expected exactly one trace for {name}, found {[t.name for t in found]}")
    return found[0]


def build(source, out, log):
    done = run(["odin", "build", source, *check_modes.plain(), f"-out:{out}"], log)
    tail = "\n".join(done.text.strip().splitlines()[-25:])
    need(done.returncode == 0, f"build of {source} failed, see {log}\n{tail}")


def mutant_tree(work, name, spec):
    """A private copy of the repository packages the consumer imports, with one edit."""
    filename, old, new, count, _ = spec
    tree = work / "mutants" / name
    odin = tree / "odin"
    odin.mkdir(parents=True)
    # Real copies keep every package at one path, so no package is loaded twice through a link.
    for entry in sorted((ROOT / "odin").iterdir()):
        if entry.name == "flowrun":
            continue
        if entry.is_dir():
            shutil.copytree(entry, odin / entry.name, ignore=shutil.ignore_patterns(".raven"))
        else:
            shutil.copy2(entry, odin / entry.name)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    # Package test files load fixtures such as examples/workflows/fanout.json relative to odin/<pkg>.
    (tree / "examples").symlink_to(ROOT / "examples")
    flowrun = odin / "flowrun"
    flowrun.mkdir()
    for src in sorted((ROOT / "odin" / "flowrun").glob("*.odin")):
        (flowrun / src.name).write_bytes(src.read_bytes())
    target = flowrun / filename
    text = target.read_text()
    need(text.count(old) == count, f"mutant {name}: expected {count} occurrence(s) of its target, found {text.count(old)}")
    target.write_text(text.replace(old, new))
    consumer = tree / "tests" / "standalone_profiles" / "replay"
    consumer.mkdir(parents=True)
    (consumer / "main.odin").write_bytes((HERE / "replay" / "main.odin").read_bytes())
    return consumer


def tamper(binary, work, trace, name, wanted, edit, field):
    data = json.loads(Path(trace).read_text())
    index = next((i for i, st in enumerate(data["states"]) if wanted(st)), None)
    need(index is not None, f"no state to tamper for {name}")
    changed = copy.deepcopy(data)
    edit(changed["states"][index])
    path = work / f"tamper-{name}.itf.json"
    path.write_text(json.dumps(changed))
    done = run([binary, path], work / f"tamper-{name}.log")
    need(done.returncode == 1, f"tampered {name} exited {done.returncode}, expected a divergence (1)")
    need(field in mismatched(done.text), f"tampered {name} did not fail at {field}: {mismatched(done.text)}")


def main():
    faults = fault_controls.wanted("verify:standalone-profiles", [
        (name, ROOT / "odin/flowrun" / file, old, count)
        for name, (file, old, _, count, _) in MUTANTS.items()
    ])
    work = Path(os.environ["RAVEN_RUN_DIR"]) / "replay"
    work.mkdir(parents=True, exist_ok=True)
    print(f"Logs: {work}", flush=True)
    binary = work / "standalone-replay"
    build(HERE / "replay", binary, work / "build.log")

    evidence = work / "witnesses"
    evidence.mkdir()
    done = run(["quint", "test", MODEL, "--backend", "rust", "--match", "_run$", "--out-itf",
                evidence / "{test}.itf.json"], work / "quint-test.log")
    need(done.returncode == 0 and "failing" not in done.text, f"witness runs failed, see {work / 'quint-test.log'}")
    traces = sorted(evidence.glob("*.itf.json"))
    by_name = {name: witness_trace(traces, name) for name in WITNESSES}
    need(len(traces) == len(WITNESSES), f"{len(traces)} traces for {len(WITNESSES)} witnesses")

    seeded = []
    for seed in SEEDS:
        target = work / f"seed-{seed}.itf.json"
        done = run(["quint", "run", MODEL, "--backend", "rust", "--invariant", "safe", "--max-steps", "30",
                    "--max-samples", "200", "--seed", str(seed), "--out-itf", target], work / f"quint-run-{seed}.log")
        need(done.returncode == 0, f"seeded run {seed} failed, see {work / f'quint-run-{seed}.log'}")
        produced = sorted(work.glob(f"seed-{seed}*.itf.json"))
        need(bool(produced), f"seeded run {seed} wrote no trace")
        seeded += produced

    # Deterministic coverage of the witnesses: every route, rejection class and stop race.
    admitted, refused, ops = set(), set(), set()
    for trace in by_name.values():
        for st in states(trace):
            ops.add(st["op"])
            if st["op"] == "parse" and st["decision"] == "admit":
                admitted.add(st["route"])
            elif st["op"] == "parse":
                refused.add(st["reason"])
    need(admitted == ROUTES, f"routes admitted: {sorted(admitted)}")
    need(refused >= REASONS, f"rejection classes missing: {sorted(REASONS - refused)}")
    need({"parse", "dispatch", "cancel", "settle", "join"} <= ops, f"operations seen: {sorted(ops)}")
    stopped = [st for st in states(by_name["cancel_before_start_run"]) if st["op"] == "cancel"]
    need(stopped and value(stopped[0]["starts"]) == 0, "cancel before start must record zero starts")
    for name in ("none_run", "two_run", "launcher_run", "later_node_run"):
        denied = [st for st in states(by_name[name]) if st["phase"] == "denied"]
        need(denied and all(value(st["starts"]) == 0 for st in denied), f"{name}: a denial started a worker")

    pristine = run([binary, *by_name.values(), *seeded], work / "pristine.log")
    need(pristine.returncode == 0, f"pristine replay exited {pristine.returncode}; mismatched: {mismatched(pristine.text)}")

    # Tamper controls: every compared observable must be checked.
    admit = lambda st: st["op"] == "parse" and st["decision"] == "admit"
    base = by_name["pi_run"]
    tamper(binary, work, base, "decision", admit, lambda st: st.update(decision="deny"), "decision")
    tamper(binary, work, base, "route", admit, lambda st: st.update(route="muse-acp"), "route")
    tamper(binary, work, base, "model", admit, lambda st: st.update(model="other"), "model")
    tamper(binary, work, base, "dispatch", lambda st: st["op"] == "dispatch",
           lambda st: st.update(dispatch_ok=False), "dispatch_ok")
    tamper(binary, work, by_name["later_node_run"], "denial", lambda st: st["op"] == "parse",
           lambda st: st.update(decision="admit"), "decision")
    restored = run([binary, *by_name.values(), *seeded], work / "restored.log")
    need(restored.returncode == 0, "restored replay failed")

    # Targeted mutants of the production decisions.
    for name, spec in MUTANTS.items() if faults else ():
        consumer = mutant_tree(work, name, spec)
        mutant_binary = work / f"mutant-{name}"
        build(consumer, mutant_binary, work / f"mutant-{name}.build.log")
        for witness in spec[4]:
            done = run([mutant_binary, by_name[witness]], work / f"mutant-{name}.{witness}.log")
            need(done.returncode == 1 and mismatched(done.text),
                 f"mutant {name} was not detected on {witness}: exit {done.returncode}, fields {mismatched(done.text)}")
        clean = run([mutant_binary, by_name["pi_run"], by_name["codex_run"]], work / f"mutant-{name}.control.log")
        need(clean.returncode == 0, f"mutant {name} breaks the control witnesses, so it is not targeted")
    if faults:
        print(f"Standalone replay passed: {len(WITNESSES)} witnesses, seeds {SEEDS}, {len(MUTANTS)} mutants detected")
    else:
        print(f"Standalone replay passed: {len(WITNESSES)} witnesses, seeds {SEEDS}")


if __name__ == "__main__":
    main()
