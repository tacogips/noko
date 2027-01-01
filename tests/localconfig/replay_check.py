"""Replay directed Quint traces through production odin/localconfig.

usage: replay_check.py REPLAY REPLAY_FAULTS WORK_DIR

REPLAY is the runner built without fault injection, REPLAY_FAULTS the same
runner built with -define:LOCALCONFIG_FAULTS=true. Every directed `_run` of
model.qnt is exported as ITF and replayed; the runner compares disk, active
snapshot, revision and reason after each step against the production API.
Negative controls mutate one expected observable (the revision, and the
value retained after an invalid reload) and must be rejected, as must a
surplus field and an unknown operation. The mutant counterexample runs are
exported but never replayed as passing traces.
"""
import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
MODEL = ROOT / "odin" / "localconfig" / "model.qnt"
PLAIN = {"create_run", "stale_run", "corrupt_run", "rollback_run", "missing_run"}
FAULTY = {"fault_run"}
REFUSAL_WITNESSES = {"unchecked_counterexample_run", "blind_reload_counterexample_run"}


def run(args, cwd=None, **kw):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=600, cwd=cwd, **kw)


def main():
    plain, faults = pathlib.Path(sys.argv[1]).resolve(), pathlib.Path(sys.argv[2]).resolve()
    work = pathlib.Path(sys.argv[3]).resolve()
    (work / ".raven").mkdir(parents=True, exist_ok=True)
    out = work / "itf"
    out.mkdir(exist_ok=True)
    proc = run(["quint", "test", MODEL, "--match", "_run$", "--backend", "rust", "--seed=12345",
                "--out-itf", f"{out}/{{test}}.itf.json"])
    if proc.returncode != 0:
        print(proc.stdout + proc.stderr)
        sys.exit("quint test failed")
    traces = {p.name[: -len(".itf.json")]: p for p in sorted(out.glob("*_run.itf.json"))}
    missing = (PLAIN | FAULTY | REFUSAL_WITNESSES) - set(traces)
    if missing:
        sys.exit(f"missing directed traces {sorted(missing)}")
    failures = 0
    for name, binary in [(n, plain) for n in sorted(PLAIN)] + [(n, faults) for n in sorted(FAULTY)]:
        res = run([binary, traces[name]], cwd=work)
        ok = res.returncode == 0 and "leaks=0 bad_frees=0" in res.stdout
        print(f"{'ok' if ok else 'FAIL'}: replay {name}")
        if not ok:
            print(res.stdout + res.stderr)
            failures += 1
    # Without fault injection compiled in, a fault trace is a refusal, not a pass.
    res = run([plain, traces["fault_run"]], cwd=work)
    refused = res.returncode == 1
    print(f"{'ok' if refused else 'FAIL'}: fault trace refused by the build without injection")
    failures += 0 if refused else 1

    def load(name):
        return json.loads(traces[name].read_text())

    def itf_int(n):
        return {"#bigint": str(n)}

    controls = []
    doc = load("stale_run")
    doc["states"][-1]["s"]["rev"] = itf_int(4)  # expected revision no production run reaches
    controls.append(("revision", doc, "rev", plain))
    doc = load("corrupt_run")
    hit = [st for st in doc["states"] if st["s"]["reason"] == "invalid"]
    if not hit:
        sys.exit("corrupt_run has no invalid reload")
    hit[0]["s"]["mrev"] = itf_int(2)  # claims the invalid reload replaced the snapshot
    controls.append(("retained-value", doc, "mrev", plain))
    doc = load("corrupt_run")
    hit = [st for st in doc["states"] if st["s"]["reason"] == "rollback"]
    hit[0]["s"]["mrs"] = itf_int(2)
    controls.append(("rollback-value", doc, "mrs", plain))
    doc = load("create_run")
    doc["states"][2]["s"]["reason"] = "ok"  # a second create must report "exists"
    controls.append(("reason", doc, "reason", plain))
    doc = load("create_run")
    doc["states"][2]["inp"]["surplus"] = True
    controls.append(("surplus", doc, None, plain))
    doc = load("create_run")
    doc["states"][2]["inp"]["op"] = "frobnicate"
    controls.append(("unknown-op", doc, None, plain))
    # The mutant traces describe behaviour production must not have: replay fails.
    for name in sorted(REFUSAL_WITNESSES):
        controls.append((name, load(name), None, plain))
    for label, doc, field, binary in controls:
        path = out / f"mutant-{label}.itf.json"
        path.write_text(json.dumps(doc))
        res = run([binary, path], cwd=work)
        text = res.stdout + res.stderr
        good = res.returncode == 1 and (field is None or f"field {field}" in text)
        print(f"{'ok' if good else 'FAIL'}: negative control {label} rejected")
        if not good:
            print(text)
            failures += 1
    print(f"checked={len(PLAIN) + len(FAULTY) + len(controls) + 1} failures={failures}")
    sys.exit(1 if failures else 0)


main()
