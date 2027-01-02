#!/usr/bin/env python3
"""Mutation controls of docs/migration/noko-cli-package.md section 8.

Argument: an absent or empty scratch directory. A clean private copy of odin/,
tests/, scripts/ and packaging/ (vendor/ linked) must pass every control first
and again at the end. Each mutant gets its own copy, replaces one anchor that
must occur exactly once, must still compile and must fail every one of its
controls with that control's labels. The checkout is never edited.
"""
import concurrent.futures
import itertools
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
from private_scratch import private_scratch  # noqa: E402
TIMEOUT = 1800
RUNS = itertools.count(1)


def unit(package, test):
    """A control: one unit test. The test name is its label."""
    name = "main" if package == "cmd/noko-release" else package
    return ("test", package, f"{name}.{test}", [test])


def installed(case, *labels):
    """A control: one package case with a freshly built tool."""
    return ("case", case, None, [f"FAIL {case}", *labels])


FORMULA = "odin/packaging/formula.odin"
# name, file, anchor, replacement, controls
MUTANTS = [
    ("M1 companions are not installed", FORMULA,
     "for list in ([2][]string{u.binaries, u.companions}) {",
     "for list in ([1][]string{u.binaries}) {",
     [unit("packaging", "formula_text"), installed("companion_fixture", "no companion")]),
    ("M2 the keg_only line is left out", FORMULA,
     'strings.write_string(&b, "  keg_only :versioned_formula\\n")',
     'strings.write_string(&b, "")',
     [unit("packaging", "formula_text"), installed("companion_fixture", "still 0.2.0")]),
    ("M3 every library is a system library", "odin/packaging/image.odin",
     'if !strings.has_prefix(path, "/usr/lib/") && !strings.has_prefix(path, "/System/Library/") {',
     "if false {",
     [unit("packaging", "image_refuses")]),
    ("M4 the URL has no v", FORMULA,
     'c.release_url, "/v", version', 'c.release_url, "/", version',
     [unit("packaging", "formula_text"), installed("companion_fixture", "install noko 0.1.0")]),
    ("M5 publish renames instead of linking", "odin/cmd/noko-release/files.odin",
     "linked := posix.linkat(staging.fd, STAGED_NAME, staging.parent, leaf, {})",
     "linked := posix.renameat(staging.fd, STAGED_NAME, staging.parent, leaf)",
     [unit("cmd/noko-release", "publish_never_replaces"), installed("archive_repeat")]),
    ("M6 the version run result is ignored", "odin/cmd/noko-release/main.odin",
     "fault := run_version(&stage, launched, u.version_command, expected, allocator, captured)",
     "_ = run_version(&stage, launched, u.version_command, expected, allocator, captured)\n\t\tfault := Fault.None",
     [installed("version_run")]),
    ("M7 the input name is probed instead of the captured bytes", "odin/cmd/noko-release/main.odin",
     'join_path({"./", program}, allocator)', 'join_path({args.values[.Bin_Dir], "/", program}, allocator)',
     [unit("cmd/noko-release", "swap_after_capture_probes_the_captured_bytes")]),
]


def copy_tree(work):
    tree = work / "tree"
    work.mkdir()
    tree.mkdir()
    for name in ("odin", "tests", "scripts", "packaging"):
        shutil.copytree(ROOT / name, tree / name, symlinks=True)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    return tree


def run(tree, argv):
    done = subprocess.run(argv, cwd=tree, capture_output=True, text=True, errors="replace", timeout=TIMEOUT)
    return done.returncode, done.stdout + done.stderr


def control(tree, work, fixtures, item):
    """Runs one control. A failing build raises: a mutant has to compile."""
    kind, first, test, _ = item
    number = next(RUNS)
    if kind == "test":
        binary = f"{work}/test-{number}"
        build = ["odin", "build", f"odin/{first}", "-build-mode:test", *check_modes.plain(),
                 f"-define:ODIN_TEST_NAMES={test}", "-define:ODIN_TEST_THREADS=1", f"-out:{binary}"]
        if first == "cmd/noko-release":
            build.append(f"-define:RELEASE_FIXTURES={fixtures}")
        code, output = run(tree, build)
        assert code == 0, f"did not build {build}:\n{output[-3000:]}"
        return run(tree, [binary])
    tool = f"{work}/noko-release-{number}"
    build = ["odin", "build", "odin/cmd/noko-release", *check_modes.plain(), f"-out:{tool}"]
    code, output = run(tree, build)
    assert code == 0, f"did not build {build}:\n{output[-3000:]}"
    return run(tree, [sys.executable, "-B", "tests/cli_package/check.py", "--only", first, tool,
                      str(fixtures), "-", f"{work}/case-{number}"])


CLEAN_CASES = (
    unit("packaging", "formula_text"),
    installed("companion_fixture"),
    unit("packaging", "image_refuses"),
    unit("cmd/noko-release", "publish_never_replaces"),
    installed("archive_repeat"),
    installed("version_run"),
    unit("cmd/noko-release", "swap_after_capture_probes_the_captured_bytes"),
)


def clean(tree, work, fixtures):
    for item in CLEAN_CASES:
        code, output = control(tree, work, fixtures, item)
        assert code == 0, f"unmutated copy fails for {item[:3]}:\n{output[-3000:]}"


def mutant(index, fixtures, scratch):
    name, file, anchor, replacement, controls = MUTANTS[index]
    work = scratch / f"m{index + 1}"
    tree = copy_tree(work)
    path = tree / file
    original = path.read_text()
    assert original.count(anchor) == 1, f"{name}: anchor occurs {original.count(anchor)} times"
    path.write_text(original.replace(anchor, replacement))
    for item in controls:
        code, output = control(tree, work, fixtures, item)
        missing = [label for label in item[3] if label not in output]
        assert code != 0 and not missing, \
            f"{name} survived or failed elsewhere ({code}, {missing}):\n{output[-3000:]}"
    return f"killed {name}"


def main():
    faults = fault_controls.wanted("verify:cli-package", [
        (name, file, old) for name, file, old, _, _ in MUTANTS
    ])
    scratch = Path(sys.argv[1]).resolve()
    scratch.mkdir(parents=True, exist_ok=True)
    assert not any(scratch.iterdir()), f"scratch is not empty: {scratch}"
    scratch = private_scratch(scratch, plain=True)
    clean_work = scratch / "clean"
    tree = copy_tree(clean_work)
    fixtures = scratch / "fixtures"
    fixtures.mkdir()
    code, output = run(tree, [sys.executable, "-B", "tests/cli_package/fixtures.py", str(fixtures)])
    assert code == 0, f"fixtures:\n{output[-3000:]}"
    clean(tree, clean_work, fixtures)
    if faults:
        expected = {item[:3] for item in CLEAN_CASES}
        assert {item[:3] for _, _, _, _, cases in MUTANTS for item in cases} == expected
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            for line in pool.map(lambda i: mutant(i, fixtures, scratch), range(len(MUTANTS))):
                print(line, flush=True)
        clean(tree, clean_work, fixtures)
        print(f"cli_package mutations: {len(MUTANTS)} killed")


main()
