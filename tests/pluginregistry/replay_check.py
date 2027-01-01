"""Replay directed Quint traces through production odin/pluginregistry.

usage: replay_check.py WORK_DIR REPLAY NAME=MUTANT_REPLAY...

Every directed `_run` must replay through REPLAY. Each mutant build must
diverge on its own trace, and altered or unknown rows must be rejected.
"""
import json
import pathlib
import subprocess
import sys

sys.path.append(str(pathlib.Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
MODEL = ROOT / "odin" / "pluginregistry" / "model.qnt"
RUNS = {"list_run", "toggle_run", "repeat_run", "scope_run", "hidden_run", "absent_run",
        "mismatch_run", "stale_run", "log_run", "journal_run"}
MUTANTS = {"cross_scope": "scope_run", "drop_peers": "toggle_run", "leak_hidden": "hidden_run",
           "ignore_mismatch": "mismatch_run", "rewrite_repeat": "repeat_run"}


def run(args, cwd=None):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=600, cwd=cwd)


def main():
    faults = fault_controls.wanted("verify:local-plugin-lifecycle", fault_controls.defines(
        "PLUGINREGISTRY_MUTANT", MUTANTS, "odin/pluginregistry"))
    work = pathlib.Path(sys.argv[1]).resolve()
    replay = pathlib.Path(sys.argv[2]).resolve()
    mutants = dict(item.split("=", 1) for item in sys.argv[3:])
    if faults and set(mutants) != set(MUTANTS):
        sys.exit(f"expected mutant builds {sorted(MUTANTS)}")
    out = work / "plugin-itf"
    out.mkdir(parents=True, exist_ok=True)
    proc = run(["quint", "test", MODEL, "--match", "_run$", "--backend", "rust", "--seed=12345",
                "--out-itf", f"{out}/{{test}}.itf.json"])
    if proc.returncode != 0:
        print(proc.stdout + proc.stderr)
        sys.exit("quint test failed")
    traces = {p.name[: -len(".itf.json")]: p for p in sorted(out.glob("*_run.itf.json"))}
    if set(traces) != RUNS:
        sys.exit(f"directed traces differ {sorted(set(traces) ^ RUNS)}")
    failures = 0
    checked = 0

    def report(good, label, text):
        nonlocal failures, checked
        checked += 1
        print(f"{'ok' if good else 'FAIL'}: {label}")
        if not good:
            print(text)
            failures += 1

    for name in sorted(RUNS):
        res = run([replay, traces[name]], cwd=work)
        report(res.returncode == 0 and "leaks=0 bad_frees=0" in res.stdout, f"replay {name}",
               res.stdout + res.stderr)
    for mutant, name in sorted(MUTANTS.items()) if faults else ():
        res = run([pathlib.Path(mutants[mutant]).resolve(), traces[name]], cwd=work)
        text = res.stdout + res.stderr
        report(res.returncode == 1 and "field " in text, f"mutant {mutant} diverges on {name}", text)

    def load(name):
        return json.loads(traces[name].read_text())

    controls = []
    doc = load("toggle_run")
    doc["states"][-1]["s"]["writes"] = {"#bigint": "7"}
    controls.append(("writes", doc, "writes"))
    doc = load("list_run")
    doc["states"][1]["s"]["rows"].reverse()
    controls.append(("order", doc, "rows"))
    doc = load("hidden_run")
    doc["states"][-1]["s"]["hidden"] = False
    controls.append(("visibility", doc, "hidden"))
    doc = load("toggle_run")
    doc["states"][1]["inp"]["surplus"] = True
    controls.append(("surplus", doc, None))
    doc = load("toggle_run")
    doc["states"][1]["inp"]["op"] = "frobnicate"
    controls.append(("unknown-op", doc, None))
    for label, doc, field in controls:
        path = out / f"control-{label}.itf.json"
        path.write_text(json.dumps(doc))
        res = run([replay, path], cwd=work)
        text = res.stdout + res.stderr
        report(res.returncode == 1 and (field is None or f"field {field}" in text),
               f"control {label} rejected", text)
    print(f"checked={checked} failures={failures}")
    sys.exit(1 if failures else 0)


main()
