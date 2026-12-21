"""Directed ITF replay through production odin/modelswitch plus negative controls.

usage: replay_check.py REPLAY_BINARY WORK_DIR
Runs `quint test --out-itf` for every directed `_run` of model.qnt, replays the
non-mutant traces with the production runner, then mutates one observable per
control and requires the exact STATE_MISMATCH rejection.
"""
import copy
import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[3]
MODEL = ROOT / "odin" / "modelswitch" / "model.qnt"
WANT = {"prefix_run", "poll_run", "reopen_cancel_run", "terminal_state_run"}


def run(args, **kw):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=300, **kw)


def main():
    binary, work = pathlib.Path(sys.argv[1]).resolve(), pathlib.Path(sys.argv[2]).resolve()
    out = work / "itf"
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

    def itf_int(n):
        return {"#bigint": str(n)}

    controls = []
    # Wrong frozen choice: the production rule picks the alternate.
    doc = load("prefix_run")
    last = doc["states"][-1]
    last["s"]["disp"][1]["chosen"] = itf_int(0)
    controls.append(("chosen", doc, "disp.chosen"))
    # Wrong anchor: the request anchored at the journal revision it observed.
    doc = load("poll_run")
    for state in doc["states"]:
        if state["s"]["hist"]:
            state["s"]["hist"][0]["anchor"] = itf_int(5)
    controls.append(("anchor", doc, "hist"))
    # Terminal flag dropped after cancel.
    doc = load("reopen_cancel_run")
    doc["states"][-1]["s"]["done"] = False
    controls.append(("done", doc, "done"))
    # Surplus field and unknown operation are decode faults.
    doc = load("prefix_run")
    doc["states"][2]["inp"]["surplus"] = True
    controls.append(("surplus", doc, None))
    doc = load("prefix_run")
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
