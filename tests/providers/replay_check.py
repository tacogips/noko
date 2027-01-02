"""Replay Quint traces of odin/providers through the production decisions.

usage: replay_check.py REPLAY MODEL WORK_DIR

Exports every directed run and seeded samples, replays all of them, then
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
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
WITNESSES = {"ordered_run", "update_run", "denial_run", "refresh_run", "remove_run", "exhaust_run", "private_run"}
SEED = "12345"

# (name, file, old, new, witness). The old text occurs exactly once.
MUTANTS = [
    ("sorting", "transition.odin", " && text_of(&cur.regs[at].id) < id {at += 1}", " {at += 1}", "ordered_run"),
    ("dropped_declarations", "transition.odin",
     "if cmd.has_custom {reg.custom = cmd.custom}\n\t\tnext.reg_count += 1", "next.reg_count += 1", "ordered_run"),
    ("sibling_leak", "catalog.odin", "v.id = text_of(&v.reg.id)\n", "v.id = text_of(&v.reg.id)\n\t\tv.reg = &s.regs[0]\n", "ordered_run"),
    ("ignored_scope", "transition.odin", "if cmd.op not_in cmd.grant {return .Forbidden}", "", "denial_run"),
    ("ignored_revision", "transition.odin", "check_write_revision(cur, cmd.expected)", "check_write_revision(cur, cur.revision)", "denial_run"),
    ("overwritten_duplicate", "transition.odin", "if find_registration(cur, id) >= 0 {return .Exists}", "", "denial_run"),
    ("removable_builtin", "transition.odin",
     "if reserved_id(id) {return .Reserved}\n\t\tif find_registration(cur, id) < 0 {return .Missing}\n\t}",
     "if find_registration(cur, id) < 0 {return .Missing}\n\t}", "denial_run"),
    ("promoted_unknown", "transition.odin", "next.obs[next.obs_count] = r\n",
     "next.obs[next.obs_count] = r\n\t\t\tif r.state == .Unknown {next.obs[next.obs_count].state = .Configured}\n", "refresh_run"),
]


def run(args, cwd=None):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=600, cwd=cwd)


def require(result, what):
    if result.returncode != 0:
        sys.exit(f"{what} failed\n{result.stdout[-4000:]}{result.stderr[-4000:]}")


def replay(binary, traces, what):
    for trace in traces:
        result = run([binary, trace])
        require(result, f"{what}: replay {trace.name}")


def main():
    faults = fault_controls.wanted("verify:providers", [
        (name, ROOT / "odin/providers" / leaf, old) for name, leaf, old, *_ in MUTANTS
    ])
    binary, model, work = (pathlib.Path(a).resolve() for a in sys.argv[1:4])
    out = work / "itf"
    out.mkdir(parents=True)
    require(run(["quint", "test", model, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                 "--out-itf", f"{out}/{{test}}.itf.json"]), "quint test")
    require(run(["quint", "run", model, "--invariant=inv", "--max-samples=200", "--max-steps=20",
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

    for name, leaf, old, new, witness in MUTANTS if faults else ():
        tree = work / "mutant" / name
        (tree / "odin").mkdir(parents=True)
        shutil.copytree(ROOT / "odin" / "providers", tree / "odin" / "providers")
        os.symlink(ROOT / "odin" / "modelswitch", tree / "odin" / "modelswitch")
        os.symlink(ROOT / "odin" / "profilemodels", tree / "odin" / "profilemodels")
        os.symlink(ROOT / "vendor", tree / "vendor")
        path = tree / "odin" / "providers" / leaf
        text = path.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name}: edit target not found exactly once")
        path.write_text(text.replace(old, new))
        mutant = tree / "replay-bin"
        require(run(["odin", "build", tree / "odin" / "providers" / "replay", *check_modes.plain(), "-vet", f"-out:{mutant}"]), f"mutant {name} build")
        result = run([mutant, directed[witness]])
        output = result.stdout + result.stderr
        if result.returncode != 1 or "field " not in output:
            sys.exit(f"mutant {name} was not rejected by a field mismatch\n{output[-4000:]}")
        print(f"ok: mutant {name} rejected by {witness}")

    if faults:
        replay(binary, traces, "clean after mutants")
        print(f"ok: clean replay again, mutants={len(MUTANTS)}")


main()
