"""Directed ITF replay of profile.qnt through production odin/modelswitch,
plus negative controls.

usage: profile_replay_check.py REPLAY_BINARY WORK_DIR
Runs `quint test --out-itf` for every directed `_run` of profile.qnt, replays the
non-mutant traces with the production runner, then mutates one observable per
control and requires the exact STATE_MISMATCH rejection. The controls include a
mutated expected choice at an equal anchor and a partial-mask update.
"""
import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[3]
MODEL = ROOT / "odin" / "modelswitch" / "profile.qnt"
WANT = {"atomic_run", "equal_anchor_run", "race_run", "stop_run", "reject_run"}


def run(args, **kw):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=300, **kw)


def itf_int(n):
    return {"#bigint": str(n)}


def main():
    binary, work = pathlib.Path(sys.argv[1]).resolve(), pathlib.Path(sys.argv[2]).resolve()
    out = work / "profile-itf"
    out.mkdir(exist_ok=True)
    proc = run(["quint", "test", MODEL, "--match", "_run$", "--backend", "rust",
                "--seed=12345", "--out-itf", f"{out}/{{test}}.itf.json"])
    if proc.returncode != 0:
        print(proc.stdout + proc.stderr)
        sys.exit("quint test failed")
    traces = {p.name[: -len(".itf.json")]: p for p in sorted(out.glob("*_run.itf.json"))}
    missing = WANT - set(traces)
    if missing:
        sys.exit(f"missing directed traces {sorted(missing)}")
    failures = 0
    for name in sorted(WANT):
        res = run([binary, traces[name]])
        ok = res.returncode == 0 and "leaks=0 bad_frees=0" in res.stdout
        print(f"{'ok' if ok else 'FAIL'}: replay {name}")
        if not ok:
            print(res.stdout + res.stderr)
            failures += 1

    def load(name):
        return json.loads(traces[name].read_text())

    controls = []
    # Mutated expected choice at an equal anchor: the production rule takes the
    # later of two rows sharing an anchor for the next dispatch.
    doc = load("equal_anchor_run")
    doc["states"][-2]["s"]["disp"][1]["chosen"] = itf_int(1)
    doc["states"][-1]["s"]["disp"][1]["chosen"] = itf_int(1)
    controls.append(("equal-anchor-choice", doc, "disp.chosen"))
    # Partial-mask update: the expected history records only step 1 of {1, 2}.
    doc = load("atomic_run")
    for state in doc["states"]:
        for key in ("hist", "audit"):
            for row in state["s"][key]:
                row["steps"]["#set"] = [x for x in row["steps"]["#set"] if x["#bigint"] == "1"]
    controls.append(("partial-mask", doc, "hist"))
    # The default dropped: the first dispatch expects a non-default choice.
    doc = load("atomic_run")
    for state in doc["states"]:
        if state["s"]["disp"]:
            state["s"]["disp"][0]["chosen"] = itf_int(0)
    controls.append(("default-choice", doc, "disp.chosen"))
    # Lost winner: the raced history is expected empty.
    doc = load("race_run")
    doc["states"][-1]["s"]["hist"] = []
    controls.append(("lost-update", doc, "hist"))
    # Terminal flag dropped after stop.
    doc = load("stop_run")
    doc["states"][-1]["s"]["done"] = False
    controls.append(("done", doc, "done"))
    # Surplus field and unknown operation are decode faults.
    doc = load("atomic_run")
    doc["states"][2]["inp"]["surplus"] = True
    controls.append(("surplus", doc, None))
    doc = load("atomic_run")
    doc["states"][2]["inp"]["op"] = "frobnicate"
    controls.append(("unknown-op", doc, None))
    for label, doc, field in controls:
        path = out / f"mutant-{label}.itf.json"
        path.write_text(json.dumps(doc))
        res = run([binary, path])
        text = res.stdout + res.stderr
        good = res.returncode == 1 and (field is None or f"field {field}" in text)
        print(f"{'ok' if good else 'FAIL'}: negative control {label} rejected")
        if not good:
            print(text)
            failures += 1
    print(f"checked={len(WANT) + len(controls)} failures={failures}")
    sys.exit(1 if failures else 0)


main()
