"""Replay Quint traces of odin/modelcatalog through the production decisions.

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

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes
import fault_controls  # noqa: E402
WITNESSES = {"precedence_run", "show_run", "filter_run", "private_run", "stale_run", "lifecycle_run", "typed_run"}
SEED = "12345"

# (name, file under odin/, old, new, witness). The old text occurs exactly once.
MUTANTS = [
    ("reversed_precedence", "modelcatalog/select.odin", "c.layer > win.layer ||", "c.layer < win.layer ||",
     "precedence_run"),
    ("wrong_sort", "modelcatalog/select.odin", "return a_id < b_id ? -1 : 1", "return a_id > b_id ? -1 : 1", "show_run"),
    ("last_match", "modelcatalog/select.odin",
     "for i in 0 ..< len(entries) {\n\t\tif entries[i].id == id {return i}\n\t}",
     "for k in 0 ..< len(entries) {\n\t\ti := len(entries) - 1 - k\n\t\tif entries[i].id == id {return i}\n\t}",
     "show_run"),
    ("sibling_leak", "providers/catalog.odin", "v.id = text_of(&v.reg.id)\n",
     "v.id = text_of(&v.reg.id)\n\t\tv.reg = &s.regs[0]\n", "show_run"),
    ("empty_as_absent", "modelcatalog/select.odin", "if !f.present {return .None}\n",
     "if !f.present || len(f.value) == 0 {return .None}\n", "filter_run"),
    ("stale_acceptance", "providers/transition.odin", "check_write_revision(cur, cmd.expected)", "check_write_revision(cur, cur.revision)",
     "stale_run"),
    ("capability_promotion", "modelcatalog/select.odin",
     "return d == .Codex || d == .OpenAI || d == .Antigravity",
     "return d == .Codex || d == .OpenAI || d == .Antigravity || d == .Claude_Code", "precedence_run"),
    ("reset_on_omission", "providers/transition.odin",
     "if cmd.has_label {reg.label = cmd.label}\n\t\tif cmd.has_custom {reg.custom = cmd.custom}\n\t\tif reg^",
     "reg.label = cmd.label\n\t\tif cmd.has_custom {reg.custom = cmd.custom}\n\t\tif reg^", "typed_run"),
    ("add_overwrite", "providers/transition.odin", "if find_registration(cur, id) >= 0 {return .Exists}", "",
     "typed_run"),
    ("write_before_validation", "providers/transition.odin",
     "next^ = cur^\n\tif r := precheck(cur, cmd); r != .None {return r}",
     "next^ = cur^\n\tif cmd.has_label {\n\t\tif k := find_registration(cur, text_of(&cmd.id)); k >= 0 {next.regs[k].label = cmd.label}\n\t}\n\tif r := precheck(cur, cmd); r != .None {return r}",
     "typed_run"),
]


def run(args):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=600)


def require(result, what):
    if result.returncode != 0:
        sys.exit(f"{what} failed\n{result.stdout[-4000:]}{result.stderr[-4000:]}")


def replay(binary, traces, what):
    for trace in traces:
        require(run([binary, trace]), f"{what}: replay {trace.name}")


def main():
    faults = fault_controls.wanted("verify:model-list", [
        (name, ROOT / "odin" / leaf, old) for name, leaf, old, *_ in MUTANTS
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
        for package in ("providers", "modelcatalog"):
            shutil.copytree(ROOT / "odin" / package, tree / "odin" / package)
        os.symlink(ROOT / "odin" / "modelswitch", tree / "odin" / "modelswitch")
        os.symlink(ROOT / "odin" / "profilemodels", tree / "odin" / "profilemodels")
        os.symlink(ROOT / "vendor", tree / "vendor")
        path = tree / "odin" / leaf
        text = path.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name}: edit target not found exactly once")
        path.write_text(text.replace(old, new))
        mutant = tree / "replay-bin"
        require(run(["odin", "build", tree / "odin" / "modelcatalog" / "replay", "-vet", *check_modes.plain(), f"-out:{mutant}"]),
                f"mutant {name} build")
        result = run([mutant, directed[witness]])
        output = result.stdout + result.stderr
        if result.returncode != 1 or "field " not in output:
            sys.exit(f"mutant {name} was not rejected by a field mismatch\n{output[-4000:]}")
        print(f"ok: mutant {name} rejected by {witness}")

    if faults:
        replay(binary, traces, "clean after mutants")
        print(f"ok: clean replay again, mutants={len(MUTANTS)}")


main()
