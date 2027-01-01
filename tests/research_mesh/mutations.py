#!/usr/bin/env python3
"""Mutation controls of docs/migration/noko-research-mesh.md section 11.

usage: mutations.py SCRATCH SEED [SUITE]

SUITE holds the test binaries that the task kept; the clean controls run
them and compile nothing. Without it each package is compiled once.

For each mutant odin/ is copied to SCRATCH, vendor/ is linked and
each anchor, which must occur exactly once, is replaced. A mutant must still
compile; the named test selected alone from its binary must be recorded as
Failed, and a CLI case must fail with its label. The checkout is never edited.
At most two mutants run at once.
"""
import os
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import clean_tests  # noqa: E402
import mutant_tests  # noqa: E402
import verdicts  # noqa: E402
import policy_checks  # noqa: E402
from private_scratch import private_scratch  # noqa: E402
verdicts.refuse_optimized()
WORK = Path(sys.argv[1]).resolve()
SEED = Path(sys.argv[2]).resolve()
SUITE = Path(sys.argv[3]).resolve() if len(sys.argv) > 3 else None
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


def one(mutant):
    name, edits, controls = mutant
    base = WORK / name.split()[0]
    tree = base / "tree"
    tree.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    (tree / "examples").symlink_to(ROOT / "examples")
    code, output = run(["odin", "build", "odin/cmd/noko", *check_modes.plain(), f"-out:{base / 'clean-noko'}"], tree)
    verdicts.succeeded(f"{name} clean mirror build", code, output)
    for file, anchor, replacement in edits:
        verdicts.replace_once(tree / file, anchor, replacement, name)
    binary = None
    mutants = mutant_tests.Mutants(run)
    for i, control in enumerate(controls):
        if control[0] == "unit":
            mutants.kill(name, tree, control[1], f"{PACKAGES[control[1]]}.{control[2]}", base / f"test-{i}")
        else:
            if binary is None:
                binary = base / "noko"
                code, output = run(["odin", "build", "odin/cmd/noko", *check_modes.plain(), f"-out:{binary}"], tree)
                verdicts.succeeded(f"{name} build", code, output)
            code, output = run([sys.executable, "-B", str(CHECK), str(base / f"cli-{i}"), str(SEED), str(binary)],
                               ROOT, {"NOKO_RESEARCH_MESH_CASES": control[1]})
            verdicts.killed(name, code, output, f"FAIL: {control[1]}")
    print(f"killed {name}", flush=True)


def main():
    global WORK
    faults = fault_controls.wanted("verify:research-mesh", [
        *((f"{name} edit {index}", file, old)
          for name, edits, _ in MUTANTS for index, (file, old, _) in enumerate(edits, 1)),
        *((name, file, old) for name, file, old, *_ in policy_checks.POLICY_MUTANTS),
    ])
    broken = mutant_tests.controls()
    if broken:
        sys.exit(f"mutant verdict controls: {broken}")
    WORK.mkdir(parents=True, exist_ok=True)
    if any(WORK.iterdir()):
        sys.exit(f"scratch is not empty: {WORK}")
    WORK = private_scratch(WORK)
    # The unmutated tests pass first; the unmutated CLI cases ran in check.py.
    policy = WORK / "policy"
    policy.mkdir()
    # The native executable is the offline logging fixture. Its configured
    # model is unique to this private run.
    env = {"NOKO_RESEARCH_TEST_MODEL": WORK.name}
    clean = clean_tests.CleanTests(ROOT, WORK / "control", lambda argv, cwd: run(argv, cwd, env), SUITE)
    clean_cases = {
        "research": ["research.rounds_stop_at_three_turns_and_two_drones"],
        "researchcli": ["researchcli.drone_output_is_redacted_before_it_is_cut",
                        "researchcli.source_ownership_is_exact_at_each_allocation",
                        "researchcli.a_zero_byte_cut_adds_no_topic",
                        "researchcli.a_revoked_capture_cannot_launch_the_first_answer",
                        "researchcli.partial_policy_and_a_mismatched_descriptor_cannot_admit"],
        "meshserve": ["meshserve.a_crash_between_the_stores_never_launches_twice",
                      "meshserve.bearer_is_required_once_and_exact",
                      "meshserve.capacity_refuses_without_a_row"],
    }
    for package, names in clean_cases.items():
        for name in names:
            clean.single(package, name)
    clean.expect(clean_cases)
    witness = policy_checks.proof_and_replay(ROOT, policy, run)
    policy_checks.native_checks(ROOT, policy, run, env)
    if faults:
        for _, _, cases in MUTANTS:
            for kind, package, *name in cases:
                if kind == "unit" and f"{PACKAGES[package]}.{name[0]}" not in clean_cases[package]:
                    raise ValueError(f"no clean test for {package}.{name[0]}")
        policy_checks.policy_mutations(ROOT, policy, run, SEED, CHECK, witness, env)
        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(one, MUTANTS))
        print(f"research_mesh mutations: {len(MUTANTS)} killed")


main()
