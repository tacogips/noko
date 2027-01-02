#!/usr/bin/env python3
"""Mutation controls of docs/migration/noko-instance-agents.md section 9.3.

Arguments: an absent or empty scratch directory and, optionally, the folder of
the test binaries that the task kept, which the clean controls run. For each mutant odin/ is copied
there, vendor/ is linked, and each anchor, which must occur exactly once, is
replaced. A mutant must still compile and must fail with its label. The
checkout is never edited. At most two mutants run at once. The fifth control,
IE_MUTANT=authored, is run by the mise task against the retained trace.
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
import verdicts  # noqa: E402
verdicts.refuse_optimized()
WORK = Path(sys.argv[1]).resolve()
SUITE = Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else None
CHECK = ROOT / "tests" / "instance_agents" / "check.py"
ACCESS = "odin/instancepatch/access.odin"
RESOLVE = "odin/instancepatch/resolve.odin"
EXECUTION = "odin/cmd/noko/instance_execution_darwin.odin"
AGENTS = "odin/cmd/noko/instance_agents_darwin.odin"


def unit(package, prefix, test):
    return ("unit", package, f"{prefix}.{test}", test)


def cli(case):
    return ("cli", case, f"FAIL {case}")


# name, [(file, anchor, replacement)], controls
MUTANTS = [
    ("M1 the walker ignores bases",
     [(ACCESS, 'case key == "bases" && root:', 'case key == "bases" && root && false:')],
     [unit("instancepatch", "instancepatch", "access_reaches_every_layer")]),
    ("M2 the models are not compared",
     [(RESOLVE, 'if need != model || (offer.model != "" && need != offer.model) { return {}, .Model_Conflict }',
       '_ = need\n\t\tmodel = offer.model')],
     [cli("A3"), unit("instancepatch", "instancepatch", "resolve_needs_one_answer_for_every_agent")]),
    ("M3 a stale selection is not compared",
     [(EXECUTION, "case string(applied.source) != string(p.source):",
       "case false && string(applied.source) != string(p.source):")],
     [cli("A10")]),
    ("M4 consent is not required",
     [(AGENTS, 'if !has_launch { return "LaunchNotAuthorized" }', "_ = has_launch")],
     [unit("cmd/noko", "main", "instance_agents_need_consent")]),
]


def run(argv, cwd, env=None):
    done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=1800,
                          env={**os.environ, **(env or {})})
    return done.returncode, done.stdout + done.stderr


def test_argv(package, name, out):
    return ["odin", "test", f"odin/{package}", *check_modes.plain(), f"-define:ODIN_TEST_NAMES={name}",
            "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{out}"]


def one(mutant):
    name, edits, controls = mutant
    base = WORK / name.split()[0]
    tree = base / "tree"
    tree.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    (tree / "examples").symlink_to(ROOT / "examples")
    shutil.copytree(ROOT / "tests", tree / "tests")
    for file, anchor, replacement in edits:
        verdicts.replace_once(tree / file, anchor, replacement, name)
    for i, control in enumerate(controls):
        if control[0] == "unit":
            _, package, full, label = control
            code, output = run(test_argv(package, full, base / f"test-{i}"), tree)
        else:
            _, case, label = control
            binary = base / "noko"
            code, output = run(["odin", "build", "odin/cmd/noko", "-o:none", f"-out:{binary}"], tree)
            verdicts.succeeded(f"{name} build", code, output)
            code, output = run([sys.executable, "-B", str(CHECK), str(base / f"cli-{i}"), str(binary)], ROOT,
                               {"NOKO_INSTANCE_CASES": case})
        # A label printed by a run proves that the mutant compiled.
        verdicts.killed(name, code, output, label)
    print(f"killed {name}", flush=True)


def main():
    if not fault_controls.wanted("verify:instance-agents", [
        (f"{label} {index}", file, old) for label, edits, _ in MUTANTS
        for index, (file, old, _) in enumerate(edits)
        ]):
        return
    WORK.mkdir(parents=True, exist_ok=True)
    if any(WORK.iterdir()):
        sys.exit(f"scratch is not empty: {WORK}")
    # The unmutated unit tests pass first; the unmutated CLI cases ran in check.py.
    clean = clean_tests.CleanTests(ROOT, WORK / "control", run, SUITE)
    for _, _, controls in MUTANTS:
        for control in controls:
            if control[0] == "unit":
                clean.single(control[1], control[2])
    clean.expect({
        "instancepatch": ["instancepatch.access_reaches_every_layer",
                          "instancepatch.resolve_needs_one_answer_for_every_agent"],
        "cmd/noko": ["main.instance_agents_need_consent"],
    })
    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(one, MUTANTS))
    print(f"instance_agents mutations: {len(MUTANTS)} killed")


main()
