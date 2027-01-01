"""Check the version two reconcile Lean proofs, the Quint model, production
replay of directed and seeded traces, and semantic mutants. Fails closed when a
tool, witness or trace is missing. Run from the checkout root with pinned tools."""
from collections import Counter
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SEED = 12345
RUNNER = "runstate-reconcile"
FIXTURE = ROOT / "tests/run_reconcile/regression/timeout.json"

DIRECTED = {
    "takeover_pause", "mixed_reconcile", "reserved_takeover", "no_relaunch", "reconcile_multi",
    "reconcile_evidence", "loss", "reconcile_cancel", "reconcile_timeout", "reconcile_stall",
    "reconcile_clock", "loss_stop", "loss_cancel", "budget", "success",
}

# name: (file, old, new, trace, step, op, first field line)
MUTANTS = {
    "retry": ("admission.odin", "entry.key == key && entry.phase == phase",
              "entry.key == key && (entry.phase == phase || phase == .Reserved)",
              "no_relaunch", 7, "dispatch", "field status: expected Stale actual Prepared"),
    "stale_evidence": ("reconcile.odin",
                       "ev.dispatch_revision != entries[index].dispatch_revision",
                       "ev.dispatch_revision != entries[index].dispatch_revision && false",
                       "reconcile_evidence", 9, "reconcile",
                       "field status: expected Wrong_Dispatch_Revision actual Prepared"),
    "drop_sibling": ("transition.odin", "close_entry(s, r, 0, .Unlaunched)",
                     "s.active_n -= 1; s.active[0] = s.active[s.active_n]; s.active[s.active_n] = {}",
                     "mixed_reconcile", 8, "reconcile",
                     "field cur.phase: expected [3, 6, 5, 0] actual [3, 6, 0, 0]"),
    "double_loss": ("reconcile.odin", "if !ok || s.active[i].lost {return 0, .Stale}",
                    "if !ok {return 0, .Stale}",
                    "loss", 9, "loss", "field status: expected Stale actual Prepared"),
    "unknown_success": ("transition.odin", "(want == .Dispatched && s.active[i].lost)",
                        "(false && s.active[i].lost)",
                        "loss", 10, "success", "field status: expected Stale actual Prepared"),
}

STATUSES = {
    "Prepared", "Idle", "Stale", "Frozen", "Rejected_Revision", "Rejected_Identity", "Wrong_Id",
    "Wrong_Dispatch_Revision", "Bad_Digest", "Not_Dispatched", "Multiple_Pending",
}


def proof_clean(path):
    text = path.read_text()
    text = re.sub(r"/-.*?-/", "", text, flags=re.S)
    text = re.sub(r"--[^\n]*", "", text)
    hits = re.findall(r"\b(sorry|admit|axiom|native_decide|unsafe|implemented_by|extern|opaque|postulate)\b", text)
    if hits:
        raise ValueError(f"proof holes or assumptions in {path.name}: {sorted(set(hits))}")
    for name in ("step_shape", "no_relaunch", "reconcile_once", "rejected_preserves", "unknown_never_succeeds"):
        if f"theorem {name}" not in text:
            raise ValueError("missing theorem " + name)


def decode(obj):
    return int(obj["#bigint"]) if obj.keys() == {"#bigint"} else obj


def coverage(directory):
    counts = Counter()
    for i in range(1000):
        states = json.loads((directory / f"{i}.itf.json").read_bytes(), object_hook=decode)["states"]
        if len(states) != 61:
            raise ValueError(f"trace {i} has {len(states)} states")
        initial = states[0]["cur"]
        counts[f"id.{initial['id']}"] += 1
        counts[f"budget.{initial['budget']}"] += 1
        counts[f"terminal.{states[-1]['cur']['terminal']}"] += 1
        for state in states[1:]:
            status = state["status"]
            counts[status] += 1
            if status != "Prepared":
                if status == "Idle" and state["inp"]["op"] == "recover" and state["cur"]["proj"] == 1:
                    counts["pause_on_takeover"] += 1
                    if state["cur"]["host"]["epoch"] > state["prev"]["host"]["epoch"]:
                        counts["owner_switch"] += 1
                continue
            before, after, cmd = state["prev"], state["cur"], state["inp"]
            op = cmd["op"]
            if op == "dispatch":
                counts["grant"] += 1
            if op == "recover" and after["high"] > before["high"]:
                counts["replacement"] += 1
            if op == "loss":
                counts["loss"] += 1
            if op == "reconcile":
                counts[f"reconcile.terminal.{after['terminal']}"] += 1
            if op == "reconcile" and any(before["lost"]):
                counts["reconcile_lost"] += 1
            if op == "reconcile" and 1 in before["phase"] and after["terminal"] == 2:
                counts["reconcile_with_reserved_sibling"] += 1
            if after["joins"] > before["joins"]:
                counts["join"] += 1
    required = {"id.1", "id.2", "budget.2", "budget.3", "budget.4", "grant", "replacement", "loss",
                "pause_on_takeover", "owner_switch", "reconcile.terminal.2", "reconcile_lost",
                "reconcile_with_reserved_sibling", "join"} | STATUSES
    required.update(f"terminal.{i}" for i in (1, 2, 3, 4, 5, 6))
    required.update(f"reconcile.terminal.{i}" for i in (2, 4, 5, 6))
    print("replay coverage", json.dumps(counts, sort_keys=True), flush=True)
    if missing := required.difference(counts):
        raise ValueError(f"no witnesses for {sorted(missing)}")
    if counts["terminal.7"]:
        raise ValueError("version two reached Ambiguous")


def verify():
    faults = fault_controls.wanted("verify:run-reconcile", [
        (name, ROOT / "odin/runstate" / path, old) for name, (path, old, *_) in MUTANTS.items()
    ])
    out = Path(tempfile.mkdtemp(prefix="runstate-reconcile.", dir=ROOT / ".raven"))
    print(out, flush=True)

    def run(name, *args, code=0, env=None):
        result = subprocess.run(args, cwd=ROOT, env=env, timeout=600,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        (out / (name + ".log")).write_bytes(result.stdout)
        if result.returncode != code:
            raise ValueError(f"{name} exit {result.returncode}: {result.stdout[-1200:]}")
        return result.stdout

    proof = HERE / "proofs/Reconcile.lean"
    proof_clean(proof)
    lean = Path(subprocess.check_output(["mise", "where", "github:leanprover/lean4"], cwd=ROOT, text=True).strip()) / "bin/lean"
    run("lean-build", lean, "-DwarningAsError=true", "-o", out / "Reconcile.olean", proof.relative_to(ROOT))

    model = HERE / "reconcile.qnt"
    run("quint-typecheck", "quint", "typecheck", model)
    run("quint", "quint", "test", model, "--match", "_run$", "--backend", "rust",
        "--seed", str(SEED), "--max-samples", "1", "--out-itf", out / "{test}.itf.json")
    traces = {p.name[: -len("_run.itf.json")]: p for p in out.glob("*_run.itf.json")}
    if not DIRECTED.issubset(traces):
        raise ValueError(f"missing directed traces {sorted(DIRECTED.difference(traces))}")

    stage = out / "odin/runstate"
    stage.mkdir(parents=True)
    (out / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    fixture = Path("examples/workflows/fanout.json")
    (out / fixture).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / fixture, out / fixture)
    for p in (ROOT / "odin").iterdir():
        if p.is_dir() and p != HERE:
            (stage.parent / p.name).symlink_to(p, target_is_directory=True)
    for p in HERE.glob("*.odin"):
        shutil.copyfile(p, stage / p.name)
    shutil.copytree(HERE / "reconcile_replay", stage / "reconcile_replay")

    def build(name, mode):
        exe = out / (mode + "-" + name)
        run(exe.name + "-build", "odin", "build", stage / "reconcile_replay", "-vet", "-o:" + mode,
            "-out:" + str(exe))
        return exe

    def baseline(name, mode, selected=None):
        exe = build(name, mode)
        cases = sorted(traces.values()) if selected is None else [selected]
        expected = f"Replayed {len(cases)} traces ({RUNNER}) leaks=0 bad_frees=0\n".encode()
        if run(name, exe, *cases) != expected:
            raise ValueError("incomplete replay " + name)

    for mode in check_modes.select(("none", "speed")):
        baseline("directed-" + mode, mode)
        print(mode, len(traces), "directed traces replayed through production", flush=True)

    regression(out, traces, run, build, baseline)

    for name, (path, old, new, case, step, op, field) in MUTANTS.items() if faults else ():
        trace = traces[case]
        baseline(name + "-pristine", "none", trace)
        source = stage / path
        original = source.read_text()
        if original.count(old) != 1:
            raise ValueError("invalid mutation site " + name)
        source.write_text(original.replace(old, new))
        try:
            exe = build(name, "none")
            output = run(name, exe, trace, code=1).decode().splitlines()
            header = f"{trace} step {step} action {op} kind STATE_MISMATCH"
            if output[:1] != [header]:
                raise ValueError(f"unexpected {name} failure {output}")
            fields = [line.strip() for line in output if line.strip().startswith("field ")]
            if not fields or fields[0] != field:
                raise ValueError(f"unexpected {name} mismatches {fields}")
            print(name, fields, flush=True)
        finally:
            source.write_text(original)
        if source.read_bytes() != (HERE / path).read_bytes():
            raise ValueError("source drift " + path)
        baseline(name + "-restored", "none", trace)

    # Seeded traces through the same production adapter.
    root = ROOT / ".raven"
    existing = set(root.glob("traces.*"))
    seeded = subprocess.run(
        [".raven/raven", "quint", "test", "odin/runstate/reconcile.qnt", "safe", "1000", "60", str(SEED)],
        cwd=ROOT, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=1800,
        env=dict(os.environ, RAVEN_RUNNER="odin/runstate/reconcile_replay", RAVEN_QUINT_KEEP_ALL="1"))
    (out / "seeded.log").write_text(seeded.stdout)
    seeded.check_returncode()
    paths = re.findall(rf"^ITF directory (\.raven/traces\.[0-9]+) \(seed {SEED}\)$", seeded.stdout, re.M)
    if len(paths) != 1 or Path(paths[0]) in existing or Path(paths[0]).is_symlink():
        raise ValueError("expected one fresh replay directory")
    if f"Replayed 1000 traces ({RUNNER}) leaks=0 bad_frees=0" not in seeded.stdout.splitlines():
        raise ValueError("incomplete seeded production replay")
    seeded_dir = ROOT / paths[0]
    coverage(seeded_dir)
    if check_modes.release():
        # The same 1000 seeded traces through the -o:speed production build. The
        # debug build already replayed them inside the Raven run above.
        speed = build("seeded-speed", "speed")
        cases = [str(seeded_dir / f"{i}.itf.json") for i in range(1000)]
        expected = f"Replayed 1000 traces ({RUNNER}) leaks=0 bad_frees=0\n".encode()
        if run("seeded-speed", speed, *cases) != expected:
            raise ValueError("incomplete seeded speed replay")
        print("speed 1000 seeded traces replayed through production", flush=True)
    # A failed check keeps its traces. Move a minimized failing trace under tests
    # as the regression with this seed.


def schedule(trace):
    """Decode the action inputs of one ITF trace into the compact fixture form."""
    rows = []
    for state in json.loads(trace.read_bytes(), object_hook=decode)["states"]:
        inp = state["inp"]
        if inp["op"] == "init":
            rows.append({"op": "init", "id": inp["id"], "budget": inp["budget"]})
        else:
            rows.append({"op": inp["op"], "slot": inp["slot"], "now": inp["now"],
                         "cancel": inp["cancel"], "owner": inp["owner"]})
    return rows


def regression(out, traces, run, build, baseline):
    """Replay the retained timeout regression under both builds and prove the
    committed fixture drives the check. The fixture holds the action schedule
    the model decodes for the observed seeded case, a reconcile that samples
    the time budget while one dispatch is open and a reserved sibling waits."""
    fixture = json.loads(FIXTURE.read_text())
    if fixture["seed"] != SEED or fixture["directed"] != "reconcile_timeout":
        raise ValueError("fixture seed or trace name drifted")
    trace = traces[fixture["directed"]]
    decoded = schedule(trace)
    if decoded != fixture["schedule"]:
        raise ValueError(f"fixture schedule differs from the decoded model trace {decoded}")
    for mode in check_modes.select(("none", "speed")):
        baseline("regression-" + mode, mode, trace)
    # Negative control. A tampered copy of the committed schedule must not match
    # the decoded trace, and the production replay of a trace with the timeout
    # sample removed must fail on the final reconcile.
    tampered = json.loads(json.dumps(fixture["schedule"]))
    tampered[-1]["now"] -= 1
    if tampered == decoded:
        raise ValueError("fixture comparison ignores the sampled time")
    data = json.loads(trace.read_bytes())
    data["states"][-1]["inp"]["now"] = {"#bigint": str(fixture["schedule"][-1]["now"] - 1)}
    copy = out / "regression-tampered.itf.json"
    copy.write_text(json.dumps(data))
    for mode in check_modes.select(("none", "speed")):
        exe = build("regression-tampered-" + mode, mode)
        output = run("regression-tampered-" + mode, exe, copy, code=1).decode().splitlines()
        if not output or not output[0].endswith("action reconcile kind STATE_MISMATCH"):
            raise ValueError(f"tampered regression was not rejected {output[:1]}")
    print("regression", fixture["directed"], f"replayed in {check_modes.describe()} and rejected when tampered", flush=True)


if __name__ == "__main__":
    verify()
