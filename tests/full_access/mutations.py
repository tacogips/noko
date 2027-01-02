#!/usr/bin/env python3
"""Mutation controls of docs/migration/noko-full-access.md section 11.

Argument: an absent or empty scratch directory. odin/, tests/ and examples/ are
copied there and vendor/ is linked. The unmutated copy must pass every control
command first. Each mutant replaces one anchor that must occur exactly once,
must still compile and must fail with its label. The checkout is never edited.
"""
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
WORK = Path(sys.argv[1]).resolve()
TREE = WORK / "tree"


def consumer():
    return ["run", "tests/full_access/consumer", "-vet", "-vet-packages:main",
            f"-out:{WORK}/consumer", "--", str(ROOT / "tests/full_access/expected.tsv")]


def test(package, name):
    return ["test", f"odin/{package}", f"-define:ODIN_TEST_NAMES={package}.{name}",
            "-define:ODIN_TEST_THREADS=1", f"-out:{WORK}/{package}-tests"]


# name, label, file, anchor, replacement, command
MUTANTS = [
    ("M1 default is read-only", "T1-default", "odin/agentaccess/agentaccess.odin",
     "return Access{.Danger_Full_Access, .Default}, true", "return Access{.Read_Only, .Default}, true",
     consumer()),
    ("M2 legacy plans are not locked", "T15-legacy-locked", "odin/runhost/access_rule.odin",
     "\t\tfr.plan_lock_access(plan)\n", "\t\t_ = fr.plan_lock_access\n",
     test("runhost", "the_applied_plan_carries_the_record_level")),
    ("M3 tool failures stay retry safe", "T7-unknown", "odin/adapter/run.odin",
     "o.unknown_outcome, o.retry_safe = true, false", "",
     test("adapter", "test_tools_then_failure_is_unknown")),
    ("M4 ACP accepts read-only", "T2-route", "odin/adapter/access.odin",
     "return level == .DangerFullAccess\n", "return level == .DangerFullAccess || level == .ReadOnly\n",
     consumer()),
    ("M5 inheritance is ignored", "T5-inherit", "odin/flowplan/plan.odin",
     "k >= 0 && stated == 0; k -= 1", "k >= 0 && stated == 0 && false; k -= 1",
     test("flowplan", "test_access_inheritance")),
]


def odin(command):
    done = subprocess.run(["odin", *command], cwd=TREE, capture_output=True, text=True, timeout=900)
    return done.returncode, done.stdout + done.stderr


def main():
    if not fault_controls.wanted("verify:full-access", [
        (name, file, anchor) for name, _, file, anchor, _, _ in MUTANTS
        ]):
        return
    WORK.mkdir(parents=True, exist_ok=True)
    assert not any(WORK.iterdir()), f"scratch is not empty: {WORK}"
    TREE.mkdir()
    for name in ("odin", "tests", "examples"):
        shutil.copytree(ROOT / name, TREE / name, symlinks=True)
    (TREE / "vendor").symlink_to(ROOT / "vendor")
    for command in {tuple(m[5]) for m in MUTANTS}:
        code, output = odin(command)
        assert code == 0, f"unmutated copy fails {command}:\n{output[-3000:]}"
    for name, label, file, anchor, replacement, command in MUTANTS:
        path = TREE / file
        original = path.read_text()
        assert original.count(anchor) == 1, f"{name}: anchor occurs {original.count(anchor)} times"
        path.write_text(original.replace(anchor, replacement))
        try:
            code, output = odin(command)
        finally:
            path.write_text(original)
        # A label printed by a run proves that the mutant compiled.
        assert code != 0 and label in output, f"{name} survived or did not compile ({code}):\n{output[-3000:]}"
        print(f"killed {name} ({label})", flush=True)
    print(f"full_access mutations: {len(MUTANTS)} killed")


main()
