"""Prove the run family order and budget, replay the independent model against the
public production decisions and run source-level negative controls.

Steps, each fatal on the first failure:
  1. Lean builds RunFamily.lean with warnings as errors, with no hole, axiom or
     native trust, and every required theorem is present.
  2. Quint exports one trace per named directed witness. All names must exist.
  3. A single replay executable per compile mode replays every witness. Every
     state and action is compared with the model after every step. The replay
     also folds each committed record through family_apply on a second head and
     compares that head too.
  4. Corrupted traces are refused with the expected decode errors.
  5. Seven compiling mutants of family.odin change order, identity, charge,
     the debit guard, stop, slot and delivery. Each is built once in a staged copy.
     The pristine build passes the witness, the mutant fails at the predicted
     step and field and the source is restored byte for byte.

Seeded random traces and their coverage are checked by family_coverage.py.
No network, provider or service. Scratch lives under .raven.
"""
import json
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
MODEL = HERE / "family_model.qnt"
PROOF = HERE / "proofs/RunFamily.lean"
NAME = "runstate-family"

RUNS = [
    "success", "cut", "absent", "order", "same", "conflict", "claimant", "duplicate",
    "exhausted", "exhausted_start", "exhausted_child", "stop", "late", "timeout", "clock",
    "deadline_child", "cancel_flag", "failure", "parent_failure", "open_call", "poll",
]
THEOREMS = [
    "initial_inv", "step_inv", "reach_inv", "reach_limit", "start_after_reservation",
    "delivery_after_settle", "start_at_most_once", "publish_at_most_once",
    "start_stamp_stable", "publish_stamp_stable", "stop_freezes", "steps_frozen",
    "stop_blocks_delivery", "stop_is_final", "debit_bound", "exhausted_commits_stop",
]
HOLES = re.compile(r"\b(sorry|admit|axiom|native_decide|unsafe|implemented_by|extern|opaque)\b")
DEBIT = ("p_reserve", "c_reserve", "start")


def decode(obj):
    return int(obj["#bigint"]) if obj.keys() == {"#bigint"} else obj


def states_of(path):
    return json.loads(path.read_bytes(), object_hook=decode)["states"]


def first(states, ok):
    for i in range(1, len(states)):
        if ok(states, i):
            return i
    return None


def quiet(st, i):
    """The step reaches the transition itself. No identity, revision, stop or clock guard fires."""
    a, p = st[i]["inp"], st[i-1]["cur"]
    return (p["term"] == 0 and a["id"] == p["id"] and a["dg"] == 0 and a["rev"] == p["rev"]
            and not a["cancel"] and p["clock"] <= a["now"] < 40)


def op_is(name):
    return lambda st, i: st[i]["inp"]["op"] == name


# Each case changes one decision of family.odin. `pick` finds the first step of the
# named witness at which the unmutated model and the mutant must differ.
CASES = [
    ("order", "family.odin",
     "cur.link.phase != .Settled || cmd.key != cur.link.key",
     "cur.link.phase < .Started || cmd.key != cur.link.key",
     "order",
     lambda st, i: op_is("publish")(st, i) and st[i-1]["cur"]["link"] == 2 and
     st[i]["inp"]["key"] == "live" and quiet(st, i),
     "status"),
    ("identity", "family.odin",
     "if root.identity != expected {return {status = .Rejected_Identity}}",
     "if root.identity.run_id != expected.run_id {return {status = .Rejected_Identity}}",
     "claimant",
     lambda st, i: st[i]["inp"]["dg"] == 1,
     "status"),
    ("charge", "family.odin",
     "scratch.charged += 1",
     "scratch.charged += 0",
     "success",
     lambda st, i: op_is("start")(st, i) and st[i]["status"] == "Prepared",
     "cur.charged"),
    ("guard", "family.odin",
     "if debit && cur.charged >= root.limit {",
     "if debit && cur.charged > root.limit {",
     "exhausted",
     lambda st, i: st[i]["status"] == "Prepared" and st[i]["inp"]["op"] in DEBIT and
     st[i-1]["cur"]["charged"] == st[i-1]["cur"]["limit"],
     "cur.term"),
    ("stop", "family.odin",
     "if cur.link.phase == .Started && cur.child.terminal.cause == .None {\n\t\t\t\tcd :=",
     "if false && cur.link.phase == .Started && cur.child.terminal.cause == .None {\n\t\t\t\tcd :=",
     "late",
     lambda st, i: st[i]["status"] == "Prepared" and st[i-1]["cur"]["link"] == 2 and
     st[i-1]["cur"]["term"] == 0 and st[i]["cur"]["term"] in (4, 5),
     "cur.cterm"),
    ("slot", "family.odin",
     "cmd.key != cur.link.key || p.active_n != 1 ||\n\t\t   p.active[0].key != cmd.key || p.active[0].phase != .Dispatched {return {status = .Stale}}\n\t\tch :=",
     "cmd.key.ticket != cur.link.key.ticket || p.active_n != 1 ||\n\t\t   p.active[0].key.ticket != cmd.key.ticket || p.active[0].phase != .Dispatched {return {status = .Stale}}\n\t\tch :=",
     "conflict",
     lambda st, i: op_is("start")(st, i) and st[i]["inp"]["key"] == "stale" and
     st[i-1]["cur"]["link"] == 1 and quiet(st, i),
     "status"),
    ("delivery", "family.odin",
     "scratch.link.phase = .Consumed",
     "scratch.link.phase = .Settled",
     "success",
     lambda st, i: op_is("publish")(st, i) and st[i]["status"] == "Prepared",
     "cur.link"),
]


def verify():
    faults = fault_controls.wanted("verify:run-family", [
        (name, ROOT / "odin/runstate" / path, old) for name, path, old, *_ in CASES
    ])
    scratch = ROOT / ".raven"
    scratch.mkdir(exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="runfamily-proof.", dir=scratch))
    print(out, flush=True)

    def run(name, *args, code=0, env=None):
        result = subprocess.run([str(a) for a in args], cwd=ROOT, env=env, timeout=900,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        (out / (name + ".log")).write_bytes(result.stdout)
        if result.returncode != code:
            raise ValueError(f"{name} exit {result.returncode}: {result.stdout[-1500:]}")
        return result.stdout

    # 1. Proof.
    source = PROOF.read_text()
    code_only = re.sub(r"/-.*?-/", "", source, flags=re.S)
    code_only = re.sub(r"--[^\n]*", "", code_only)
    if HOLES.search(code_only):
        raise ValueError("proof uses a hole, axiom or native trust: " + HOLES.search(code_only).group(0))
    missing = [t for t in THEOREMS if not re.search(r"^theorem " + t + r"\b", source, re.M)]
    if missing:
        raise ValueError(f"missing theorems {missing}")
    lean = Path(subprocess.check_output(["mise", "where", "github:leanprover/lean4"], cwd=ROOT, text=True).strip()) / "bin/lean"
    run("lean", lean, "-DwarningAsError=true", "-o", out / "RunFamily.olean", PROOF.relative_to(ROOT))
    print("lean", len(THEOREMS), "theorems checked", flush=True)

    # 2. Directed witnesses.
    run("quint", "quint", "test", MODEL, "--match", "_run$", "--backend", "rust",
        "--seed", "12345", "--max-samples", "1", "--out-itf", out / "{test}.itf.json")
    traces = {name: out / f"{name}_run.itf.json" for name in RUNS}
    absent = [n for n, p in traces.items() if not p.is_file()]
    if absent:
        raise ValueError(f"missing directed traces {absent}")
    statuses, causes, links = set(), set(), set()
    for path in traces.values():
        for state in states_of(path):
            statuses.add(state["status"])
            causes.add(state["cur"]["term"])
            links.add(state["cur"]["link"])
    needed = {"Created", "Prepared", "Stale", "Idle", "Frozen", "Rejected_Identity", "Rejected_Revision"}
    if not needed <= statuses or not {0, 1, 2, 3, 4, 5} <= causes or not {0, 1, 2, 3, 4} <= links:
        raise ValueError(f"directed witnesses are incomplete {sorted(statuses)} {sorted(causes)} {sorted(links)}")
    print("witnesses", len(traces), sorted(statuses), flush=True)

    # 3. Staged copy of runstate so a mutant never touches the real tree.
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
    shutil.copytree(HERE / "family_replay", stage / "family_replay")

    def build(mode, name):
        exe = out / f"{mode}-{name}"
        run(exe.name + "-build", "odin", "build", stage / "family_replay", "-vet", "-o:" + mode, "-out:" + str(exe))
        return exe

    paths = [str(p) for p in traces.values()]
    clean = {}
    for mode in check_modes.select(("none", "speed")):
        exe = build(mode, "clean")
        clean[mode] = exe
        expected = f"Replayed {len(paths)} traces ({NAME}) leaks=0 bad_frees=0\n".encode()
        if run(exe.name, exe, *paths) != expected:
            raise ValueError("incomplete replay " + mode)
        print(mode, "replayed", len(paths), "witnesses against production", flush=True)

    # 4. Refused traces.
    base = json.loads(traces["success"].read_bytes())
    for label, expected in [
        ("empty", "kind BAD_TRACE"), ("extra", "Unexpected_Field"),
        ("missing", "action: Missing_Field: cancel"),
        ("bad_bool", "action: Type_Mismatch: expected bool"),
        ("bad_key", "action: Type_Mismatch: input outside model"),
        ("bad_limit", "action: Type_Mismatch: input outside model"),
        ("negative", "action: Overflow: -1"),
        ("short_state", "state:"),
    ]:
        obj = json.loads(json.dumps(base))
        row = obj["states"][1]
        action = row["inp"]
        if label == "empty":
            obj["states"] = []
        elif label == "extra":
            action["unknown"] = True
        elif label == "missing":
            del action["cancel"]
        elif label == "bad_bool":
            action["cancel"] = "false"
        elif label == "bad_key":
            action["key"] = "other"
        elif label == "bad_limit":
            action["limit"] = {"#bigint": "9"}
        elif label == "negative":
            action["now"] = {"#bigint": "-1"}
        elif label == "short_state":
            del row["cur"]["rsettle"]
        probe = out / (label + ".json")
        probe.write_text(json.dumps(obj))
        if expected not in run(label, clean["none"], probe, code=1).decode():
            raise ValueError("wrong rejection " + label)

    # 5. Mutants. One build each, reusing the pristine executable for the clean pass.
    for name, path, old, new, witness, pick, field in CASES if faults else ():
        trace = traces[witness]
        st = states_of(trace)
        step = first(st, pick)
        if step is None:
            raise ValueError(f"no step of {witness} exercises the {name} mutation")
        op = st[step]["inp"]["op"]
        if run(name + "-pristine", clean["none"], trace) != f"Replayed 1 traces ({NAME}) leaks=0 bad_frees=0\n".encode():
            raise ValueError("pristine failure " + name)
        target = stage / path
        original = target.read_text()
        if original.count(old) != 1:
            raise ValueError("invalid mutation site " + name)
        target.write_text(original.replace(old, new))
        try:
            exe = build("none", name)
            output = run(name, exe, trace, code=1).decode().splitlines()
            header = f"{trace} step {step} action {op} kind STATE_MISMATCH"
            if output[:1] != [header]:
                raise ValueError(f"unexpected {name} failure {output[:6]}")
            fields = [line.strip().split(":")[0][len("field "):] for line in output if line.strip().startswith("field ")]
            if field not in fields or (field == "status" and fields[0] != "status"):
                raise ValueError(f"{name} did not change {field}: {fields}")
            print(name, "step", step, op, fields, flush=True)
        finally:
            target.write_text(original)
        if target.read_bytes() != (HERE / path).read_bytes():
            raise ValueError("source drift " + path)
    if faults:
        print("run family proof, witnesses and", len(CASES), "mutants passed", flush=True)
    else:
        print("run family proof and witnesses passed", flush=True)


if __name__ == "__main__":
    verify()
