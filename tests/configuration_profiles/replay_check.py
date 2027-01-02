"""Replay directed Quint traces through the production catalog decision.

usage: replay_check.py REPLAY MUTANT_DIR WORK_DIR

REPLAY is the unmodified runner. MUTANT_DIR holds one runner per production
mutant, named after its LOCALCONFIG_CATALOG_MUTANT value. Every directed test
of profiles.qnt must replay cleanly. Each mutant and each tampered trace must
be rejected with the named mismatch.
"""
import json
import pathlib
import subprocess
import sys

sys.path.append(str(pathlib.Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
MODEL = ROOT / "odin" / "localconfig" / "profiles.qnt"
TRACES = {"rulesTest", "staleRevisionTest", "staleProfileTest", "sameNameTest", "activeRemovalTest",
          "competingWritesTest", "capacityTest", "exhaustionTest", "staleSelectionTest"}
MUTANTS = {
    "drop_revision_fence": ("staleRevisionTest", "status"),
    "drop_profile_fence": ("staleProfileTest", "status"),
    "skip_same_name_increment": ("sameNameTest", "rev"),
    "accept_active_removal": ("activeRemovalTest", "status"),
    "exceed_capacity": ("capacityTest", "status"),
    "drop_generation_fence": ("staleSelectionTest", "status"),
}


def run(args, cwd=None):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=600, cwd=cwd)


def main():
    faults = fault_controls.wanted("verify:configuration-profiles", fault_controls.defines(
        "LOCALCONFIG_CATALOG_MUTANT", MUTANTS, "odin/localconfig"))
    replay = pathlib.Path(sys.argv[1]).resolve()
    mutants = pathlib.Path(sys.argv[2]).resolve()
    work = pathlib.Path(sys.argv[3]).resolve()
    out = work / "itf"
    out.mkdir(parents=True, exist_ok=True)
    proc = run(["quint", "test", MODEL, "--match", "Test$", "--backend", "rust", "--seed=12345",
                "--out-itf", f"{out}/{{test}}.itf.json"])
    if proc.returncode != 0:
        print(proc.stdout + proc.stderr)
        sys.exit("quint test failed")
    traces = {name: out / f"{name}.itf.json" for name in TRACES}
    missing = sorted(name for name, path in traces.items() if not path.is_file())
    if missing:
        sys.exit(f"missing directed traces {missing}")
    failures = 0
    checked = 0

    def report(good, label, res):
        nonlocal failures, checked
        checked += 1
        print(f"{'ok' if good else 'FAIL'}: {label}")
        if not good:
            print(res.stdout + res.stderr)
            failures += 1

    for name in sorted(TRACES):
        res = run([replay, traces[name]], cwd=work)
        report(res.returncode == 0 and "leaks=0 bad_frees=0" in res.stdout, f"replay {name}", res)
    for mutant, (trace, field) in sorted(MUTANTS.items()) if faults else ():
        res = run([mutants / mutant, traces[trace]], cwd=work)
        text = res.stdout + res.stderr
        report(res.returncode == 1 and f"field {field}" in text, f"mutant {mutant} rejected", res)

    def tampered(label, trace, edit, field):
        doc = json.loads(traces[trace].read_text())
        edit(doc)
        path = out / f"tampered-{label}.itf.json"
        path.write_text(json.dumps(doc))
        res = run([replay, path], cwd=work)
        text = res.stdout + res.stderr
        report(res.returncode == 1 and (field is None or f"field {field}" in text), f"tampered {label}", res)

    def last_members(doc):
        doc["states"][-1]["s"]["members"][-1] = {"#bigint": "9"}

    def surplus(doc):
        doc["states"][1]["inp"]["surplus"] = True

    def unknown(doc):
        doc["states"][1]["inp"]["op"] = "frobnicate"

    tampered("membership", "competingWritesTest", last_members, "members")
    tampered("surplus", "sameNameTest", surplus, None)
    tampered("unknown-op", "sameNameTest", unknown, None)
    print(f"checked={checked} failures={failures}")
    sys.exit(1 if failures else 0)


main()
