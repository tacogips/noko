#!/usr/bin/env python3
"""Mutation controls of docs/migration/noko-research-mesh.md section 11.

usage: mutations.py SCRATCH SEED

For each mutant odin/ is copied to SCRATCH, vendor/ is linked and
each anchor, which must occur exactly once, is replaced. A mutant must still
compile and must fail with its label. The checkout is never edited. At most two
mutants run at once.
"""
import os
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
WORK = Path(sys.argv[1]).resolve()
SEED = Path(sys.argv[2]).resolve()
CHECK = ROOT / "tests" / "research_mesh" / "check.py"


def unit(package, test):
    return ("unit", package, test)


def cli(case):
    return ("cli", case)


PACKAGES = {"research": "research", "researchcli": "researchcli", "meshserve": "meshserve"}

ROUNDS = "odin/researchcli/rounds_darwin.odin"
RUN = "odin/meshserve/run.odin"
LOOP = "odin/meshserve/agent_loop_darwin.odin"

# name, [(file, anchor, replacement)], controls
MUTANTS = [
    ("X1 a third drone and a fourth turn",
     [("odin/research/decide.odin", "if round >= MAX_ROUNDS - 1 || drones >= MAX_DRONES {return .Limit}",
       "if round >= MAX_ROUNDS || drones > MAX_DRONES {return .Limit}")],
     [unit("research", "rounds_stop_at_three_turns_and_two_drones"), cli("R2")]),
    ("X2 the drone gets full access",
     [(ROUNDS, "access      = {.Read_Only, .Stated},", "access      = {.Danger_Full_Access, .Stated},")],
     [cli("R1")]),
    ("X3 the output is cut before it is redacted",
     [(ROUNDS, "clean, ok := redacted(answer)",
       "raw, _ := delegate.cut_answer(answer, rs.MAX_DRONE_BYTES)\n\tclean, ok := redacted(raw)")],
     [unit("researchcli", "drone_output_is_redacted_before_it_is_cut")]),
    ("X4 a live drone counts as absent",
     [(LOOP, "\t\t\tcase .Absent:\n", "\t\t\tcase .Absent, .Live:\n"),
      (LOOP, "\t\t\tcase .Live:\n\t\t\t\tif task.cancelling {s.runner.cancel(s.runner.ctx, task.drone_id)}\n", "")],
     [unit("meshserve", "a_crash_between_the_stores_never_launches_twice")]),
    ("X5 the token check returns true",
     [(RUN, "bearer_ok :: proc(header, token: string) -> bool {\n",
       "bearer_ok :: proc(header, token: string) -> bool {\n\tif len(header) >= 0 {return true}\n")],
     [unit("meshserve", "bearer_is_required_once_and_exact"), cli("M2")]),
    ("X6 one task more than the limit",
     [(RUN, "return not_terminal < i64(max_drones)", "return not_terminal <= i64(max_drones)")],
     [unit("meshserve", "capacity_refuses_without_a_row")]),
]


def run(argv, cwd, env=None):
    done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=1800,
                          env={**os.environ, **(env or {})})
    return done.returncode, done.stdout + done.stderr


def test_argv(package, test, out):
    return ["odin", "test", f"odin/{package}", *check_modes.plain(), f"-define:ODIN_TEST_NAMES={PACKAGES[package]}.{test}",
            "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{out}"]


def one(mutant):
    name, edits, controls = mutant
    base = WORK / name.split()[0]
    tree = base / "tree"
    tree.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    for file, anchor, replacement in edits:
        path = tree / file
        text = path.read_text()
        assert text.count(anchor) == 1, f"{name}: anchor occurs {text.count(anchor)} times in {file}"
        path.write_text(text.replace(anchor, replacement))
    binary = None
    for i, control in enumerate(controls):
        if control[0] == "unit":
            code, output = run(test_argv(control[1], control[2], base / f"test-{i}"), tree)
            # "Finished" proves that the mutant compiled and the test ran.
            assert code != 0 and "Finished 1 test" in output and control[2] in output, \
                f"{name} survived or did not compile ({code}):\n{output[-3000:]}"
        else:
            if binary is None:
                binary = base / "noko"
                code, output = run(["odin", "build", "odin/cmd/noko", *check_modes.plain(), f"-out:{binary}"], tree)
                assert code == 0, f"{name} does not compile:\n{output[-3000:]}"
            code, output = run([sys.executable, "-B", str(CHECK), str(base / f"cli-{i}"), str(SEED), str(binary)],
                               ROOT, {"NOKO_RESEARCH_MESH_CASES": control[1]})
            assert code != 0 and f"FAIL: {control[1]}" in output, f"{name} survived ({code}):\n{output[-3000:]}"
    print(f"killed {name}", flush=True)


def main():
    WORK.mkdir(parents=True, exist_ok=True)
    assert not any(WORK.iterdir()), f"scratch is not empty: {WORK}"
    # The unmutated tests pass first; the unmutated CLI cases ran in check.py.
    for _, _, controls in MUTANTS:
        for control in controls:
            if control[0] != "unit":
                continue
            code, output = run(test_argv(control[1], control[2], WORK / "control"), ROOT)
            assert code == 0 and "Finished 1 test" in output, f"unmutated {control[2]} fails:\n{output[-3000:]}"
    (WORK / "control").unlink(missing_ok=True)
    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(one, MUTANTS))
    print(f"research_mesh mutations: {len(MUTANTS)} killed")


main()
