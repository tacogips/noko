#!/usr/bin/env python3
"""Mutation controls of docs/migration/noko-custom-models.md section 9.

Argument: an absent or empty scratch directory. odin/, tests/ and examples/ are
copied there and vendor/ is linked. The unmutated copy must pass every control
command first. Each mutant replaces one anchor that must occur exactly once,
must still compile and must fail with its labels. The checkout is never edited.
"""
import os
import shutil
import subprocess
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
WORK = Path(sys.argv[1]).resolve()
TREE = WORK / "tree"


def test(package, *names):
    named = [f"-define:ODIN_TEST_NAMES={','.join(f'{package}.{n}' for n in names)}"] if names else []
    return [["odin", "test", f"odin/{package}", *check_modes.plain(), *named, "-define:ODIN_TEST_THREADS=1", f"-out:{WORK}/{package}-tests"]]


def consumer():
    return [["odin", "run", "tests/custom_models/consumer", *check_modes.plain(), "-vet", "-vet-packages:main", f"-out:{WORK}/consumer"]]


def cli(case):
    # A fresh work directory per run: check.py requires an absent one.
    binary = f"{WORK}/noko-{case}"
    return [["odin", "build", "odin/cmd/noko", *check_modes.plain(), f"-out:{binary}"],
            [sys.executable, "-B", "tests/custom_models/check.py", "--only", case, f"{WORK}/{case}-{{run}}", binary]]


# name, labels, file, anchor, replacement, commands
MUTANTS = [
    ("M1 the limit is 128", ["256 bytes"], "odin/profilemodels/models.odin",
     "MAX_BYTES :: 256", "MAX_BYTES :: 128", test("profilemodels")),
    ("M2 a leading dash passes", ["open \"-a\""], "odin/profilemodels/models.odin",
     " || s[0] == '-' {", " {", test("profilemodels")),
    ("M3 provider text length wraps", ["256 bytes round trip"], "odin/providers/types.odin",
     "t.n = u16(len(s))", "t.n = u16(u8(len(s)))", test("providers", "input_bounds_are_enforced")),
    ("M4 sealed model length wraps", ["profile_model_of_256_bytes_round_trips"], "odin/runhost/profile.odin",
     "m.model_lens[i] = u16(len(model))", "m.model_lens[i] = u16(u8(len(model)))",
     test("runhost", "profile_model_of_256_bytes_round_trips")),
    ("M5 a slash is not encoded", ["FAIL: T13"], "odin/providertransport/policy.odin",
     "c == '~' {", "c == '~' || c == '/' {", consumer()),
    ("M6 ACP reads its own word as default", ["FAIL: T4 opencode-acp", "FAIL: T4 muse-acp"],
     "odin/adapter/protocol_darwin.odin", "literal_model = true,", "literal_model = false,", cli("T4")),
    ("M7 no route and rule", ["FAIL: T7"], "odin/cmd/noko/model_defaults_darwin.odin",
     "modelargs.refused(args); bad {", "modelargs.refused(args); bad && false {", cli("T7")),
]

runs = 0


def execute(commands):
    """Every command but the last must succeed: a mutant has to compile."""
    global runs
    runs += 1
    for i, command in enumerate(commands):
        argv = [part.replace("{run}", str(runs)) for part in command]
        done = subprocess.run(argv, cwd=TREE, capture_output=True, text=True, timeout=900)
        output = done.stdout + done.stderr
        if done.returncode != 0 and i < len(commands) - 1:
            raise AssertionError(f"did not build {argv}:\n{output[-3000:]}")
    return done.returncode, output


def check_staged_peer():
    """The discovery submodule must resolve its sibling in this mirror."""
    probe = ("import runpy, sys; "
             "runpy.run_path('tests/custom_models/check.py'); "
             "print(sys.modules['peer'].__file__)")
    argv = [sys.executable, "-B", "-c", probe]
    staged = subprocess.run(argv, cwd=TREE, capture_output=True, text=True, timeout=30)
    assert staged.returncode == 0 and Path(staged.stdout.strip()).resolve() == TREE / "tests/model_discovery/peer.py", (
        staged.returncode, staged.stdout, staged.stderr)
    env = os.environ.copy()
    env.pop("PYTHONPATH", None)
    isolated = subprocess.run(argv, cwd=TREE, env=env, capture_output=True, text=True, timeout=30)
    assert isolated.returncode == 1 and "ModuleNotFoundError: No module named 'peer'" in isolated.stderr, (
        isolated.returncode, isolated.stdout, isolated.stderr)
    print(f"staged peer exit {staged.returncode}: {staged.stdout.strip()}", flush=True)
    print(f"missing peer path exit {isolated.returncode}: {isolated.stderr.strip()}", flush=True)


def main():
    if not fault_controls.wanted("verify:custom-models", [
        (name, file, anchor) for name, _, file, anchor, _, _ in MUTANTS
        ]):
        return
    WORK.mkdir(parents=True, exist_ok=True)
    assert not any(WORK.iterdir()), f"scratch is not empty: {WORK}"
    TREE.mkdir()
    # scripts/ holds the mode helper that the copied checks import.
    for name in ("odin", "tests", "examples", "scripts"):
        shutil.copytree(ROOT / name, TREE / name, symlinks=True)
    (TREE / "vendor").symlink_to(ROOT / "vendor")
    check_staged_peer()
    for name, _, _, _, _, commands in MUTANTS:
        code, output = execute(commands)
        assert code == 0, f"unmutated copy fails for {name}:\n{output[-3000:]}"
    for name, labels, file, anchor, replacement, commands in MUTANTS:
        path = TREE / file
        original = path.read_text()
        assert original.count(anchor) == 1, f"{name}: anchor occurs {original.count(anchor)} times"
        path.write_text(original.replace(anchor, replacement))
        try:
            code, output = execute(commands)
        finally:
            path.write_text(original)
        missing = [label for label in labels if label not in output]
        assert code != 0 and not missing, f"{name} survived or failed elsewhere ({code}, {missing}):\n{output[-3000:]}"
        print(f"killed {name} ({', '.join(labels)})", flush=True)
    print(f"custom_models mutations: {len(MUTANTS)} killed")


main()
