"""Replay directed Quint traces through production odin/configtoml.

usage: replay_check.py REPLAY WORK_DIR

Every directed `_run` of configtoml.qnt is exported as ITF with a fixed seed and
replayed against a real private home. The two mutant traces (init --force
writing through a symlink, admission accepting 0644) and tampered observables
must be rejected.
"""
import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
MODEL = ROOT / "odin" / "configtoml" / "configtoml.qnt"
PASSING = {"create_run", "absent_set_run", "absent_clear_run", "absent_force_run",
           "corrupt_run", "loose_run", "link_run"}
REFUSAL_WITNESSES = {"link_mutant_counterexample_run": "target", "loose_mutant_counterexample_run": "code"}
OPERATIONS = {"start", "path", "validate", "show", "init_no_force", "init_force", "set_valid",
              "set_clear_optional", "set_clear_required", "set_invalid", "ext_corrupt",
              "ext_chmod_loose", "ext_symlink", "ext_remove"}
FILE_STATES = {"absent", "valid", "corrupt", "loose", "symlink"}


def run(args, cwd=None):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=600, cwd=cwd)


def main():
    replay = pathlib.Path(sys.argv[1]).resolve()
    work = pathlib.Path(sys.argv[2]).resolve()
    (work / ".raven").mkdir(parents=True, exist_ok=True)
    out = work / "itf"
    out.mkdir(exist_ok=True)
    proc = run(["quint", "test", MODEL, "--match", "_run$", "--backend", "rust", "--seed=12345",
                "--out-itf", f"{out}/{{test}}.itf.json"])
    if proc.returncode != 0:
        print(proc.stdout + proc.stderr)
        sys.exit("quint test failed")
    traces = {p.name[: -len(".itf.json")]: p for p in sorted(out.glob("*_run.itf.json"))}
    expected = PASSING | set(REFUSAL_WITNESSES)
    if set(traces) != expected:
        sys.exit(f"directed traces differ {sorted(set(traces) ^ expected)}")

    def load(name):
        return json.loads(traces[name].read_text())

    states = [st for name in PASSING for st in load(name)["states"]]
    missing = OPERATIONS - {st["inp"]["op"] for st in states}
    unreached = FILE_STATES - {st["s"]["file"] for st in states}
    if missing or unreached:
        sys.exit(f"unreached operations {sorted(missing)} or file states {sorted(unreached)}")

    failures = 0

    def report(ok, label, res):
        nonlocal failures
        print(f"{'ok' if ok else 'FAIL'}: {label}")
        if not ok:
            print(res.stdout + res.stderr)
            failures += 1

    for name in sorted(PASSING):
        res = run([replay, traces[name]], cwd=work)
        report(res.returncode == 0 and "leaks=0 bad_frees=0" in res.stdout, f"replay {name}", res)

    controls = [(name, load(name), field) for name, field in sorted(REFUSAL_WITNESSES.items())]
    doc = load("create_run")
    doc["states"][-1]["s"]["git"] = {"#bigint": "1"}
    controls.append(("tampered-git", doc, "git"))
    doc = load("create_run")
    doc["states"][1]["inp"]["op"] = "frobnicate"
    controls.append(("unknown-op", doc, None))
    for label, doc, field in controls:
        path = out / f"control-{label}.itf.json"
        path.write_text(json.dumps(doc))
        res = run([replay, path], cwd=work)
        text = res.stdout + res.stderr
        report(res.returncode == 1 and (field is None or f"field {field}" in text),
               f"negative control {label} rejected", res)
    print(f"checked={len(PASSING) + len(controls)} failures={failures}")
    sys.exit(1 if failures else 0)


main()
