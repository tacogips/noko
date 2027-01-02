"""Replay Quint traces of odin/modelconfig through the production transitions.

usage: replay_check.py REPLAY MODEL WORK_DIR

Exports every directed run and seeded samples and replays all of them, then
requires targeted production mutants to fail with a field mismatch on their
named witness. The clean replay runs before and after the mutants. A mutant
that does not build or does not diverge stops the run. The real tree is never
written.
"""
import os
import pathlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes
import fault_controls  # noqa: E402
WITNESSES = {
    "refresh_keeps_user_run", "user_over_fetched_run", "explicit_wins_run", "failure_run",
    "concurrent_set_run", "concurrent_clear_run", "previous_run", "bad_default_run",
    "restart_run", "exhausted_run", "empty_run",
}
SEED = "12345"

# (name, old, new, witness). The old text occurs exactly once in modelconfig.odin.
MUTANTS = [
    ("refresh_drops_user", "e.models = l.models\n\treturn next, .None",
     "e.models = l.models\n\te.user = \"\"\n\treturn next, .None", "refresh_keeps_user_run"),
    ("fetched_before_user",
     "if e.user != \"\" {\n\t\treturn {e.user, .User, c.revision}\n\t}\n\tif e.fetched != \"\" {\n\t\treturn {e.fetched, .Fetched, c.revision}\n\t}",
     "if e.fetched != \"\" {\n\t\treturn {e.fetched, .Fetched, c.revision}\n\t}\n\tif e.user != \"\" {\n\t\treturn {e.user, .User, c.revision}\n\t}",
     "user_over_fetched_run"),
    ("previous_always_moves", "if l.declared != e.fetched && e.fetched != \"\" {", "if e.fetched != \"\" {",
     "previous_run"),
]


def run(args):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=1800)


def require(result, what):
    if result.returncode != 0:
        sys.exit(f"{what} failed\n{result.stdout[-4000:]}{result.stderr[-4000:]}")


def replay(binary, traces, what):
    for trace in traces:
        require(run([binary, trace]), f"{what}: replay {trace.name}")


def main():
    faults = fault_controls.wanted("verify:model-discovery", [
        (name, "odin/modelconfig/modelconfig.odin", old) for name, old, _, _ in MUTANTS
    ])
    binary, model, work = (pathlib.Path(a).resolve() for a in sys.argv[1:4])
    out = work / "itf"
    out.mkdir(parents=True)
    require(run(["quint", "test", model, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                 "--out-itf", f"{out}/{{test}}.itf.json"]), "quint test")
    require(run(["quint", "run", model, "--invariant=inv", "--max-samples=300", "--max-steps=20",
                 f"--seed={SEED}", "--backend", "rust", "--verbosity=1", "--n-traces=40",
                 "--out-itf", f"{out}/seeded-{{seq}}.itf.json"]), "quint run")
    directed = {p.name[: -len(".itf.json")]: p for p in out.glob("*_run.itf.json")}
    if set(directed) != WITNESSES:
        sys.exit(f"directed witnesses differ: {sorted(directed)}")
    seeded = sorted(out.glob("seeded-*.itf.json"))
    if len(seeded) < 40:
        sys.exit(f"expected 40 seeded traces, found {len(seeded)}")
    traces = sorted(directed.values()) + seeded
    replay(binary, traces, "clean")
    print(f"ok: clean replay of {len(traces)} traces")

    for name, old, new, witness in MUTANTS if faults else ():
        tree = work / "mutant" / name
        (tree / "odin").mkdir(parents=True)
        shutil.copytree(ROOT / "odin" / "modelconfig", tree / "odin" / "modelconfig")
        os.symlink(ROOT / "odin" / "profilemodels", tree / "odin" / "profilemodels")
        os.symlink(ROOT / "vendor", tree / "vendor")
        path = tree / "odin" / "modelconfig" / "modelconfig.odin"
        text = path.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name}: edit target not found exactly once")
        path.write_text(text.replace(old, new))
        mutant = tree / "replay-bin"
        require(run(["odin", "build", tree / "odin" / "modelconfig" / "replay", "-vet", *check_modes.plain(), f"-out:{mutant}"]),
                f"mutant {name} build")
        result = run([mutant, directed[witness]])
        output = result.stdout + result.stderr
        if result.returncode != 1 or "field " not in output:
            sys.exit(f"mutant {name} was not rejected by a field mismatch\n{output[-4000:]}")
        print(f"ok: mutant {name} rejected by {witness}")

    if faults:
        replay(binary, traces, "clean after mutants")
        print(f"ok: clean replay again, mutants={len(MUTANTS)}")


if __name__ == "__main__":
    main()
