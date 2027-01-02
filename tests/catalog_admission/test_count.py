"""Check that a native Odin test run executed every declared test of its package.

usage: test_count.py PACKAGE_DIR LOG_FILE

LOG_FILE holds the complete output of `odin test PACKAGE_DIR` with no name filter.
The check fails when the number of tests the runner finished differs from the
number of `@(test)` procedures declared in the package test files, so a filter,
a disabled `when` block or a commented attribute cannot skip a test silently.
It also fails when a required admission or negative test is not declared, or when
the runner did not report success. Standard library only.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]

# Tests that carry the exact catalog inputs and the active negative cases.
REQUIRED = {
    "odin/catalog": ("inputs_register_reopen_and_read",),
    "odin/planhost": (
        "inputs_open_binds_and_authorizes",
        "inputs_open_refusals_return_no_plan",
        "inputs_profiles_never_carry_permissions",
        "inputs_bounds_are_checked_before_copying",
    ),
    "odin/flowapi": (
        "catalog_params_decode_test",
        "catalog_params_reject_shape_test",
        "catalog_dependencies_decode_test",
        "catalog_reject_implicit_list_test",
    ),
}

TEST = re.compile(r"^[ \t]*@\(test\)[ \t]*\n[ \t]*([A-Za-z_]\w*)[ \t]*::[ \t]*proc", re.M)
LINE_COMMENT = re.compile(r"^[ \t]*//[^\n]*$", re.M)
IGNORED = re.compile(r"^#\+build[^\n]*\bignore\b", re.M)
FINISHED = re.compile(r"Finished (\d+) tests?\b")


def declared(package):
    names = []
    for path in sorted(package.glob("*_test.odin")):
        text = path.read_text()
        if IGNORED.search(text):
            continue
        names += TEST.findall(LINE_COMMENT.sub("", text))
    return names


def main(argv):
    if len(argv) != 3:
        raise SystemExit(__doc__)
    rel = pathlib.Path(argv[1])
    package = (ROOT / rel).resolve()
    log = pathlib.Path(argv[2]).read_text(errors="replace")
    key = package.relative_to(ROOT).as_posix()
    names = declared(package)
    problems = []
    if not names:
        problems.append("no declared tests")
    if len(set(names)) != len(names):
        problems.append("duplicate test names")
    for need in REQUIRED.get(key, ()):
        if need not in names:
            problems.append(f"required test {need} is not declared")
    finished = FINISHED.findall(log)
    if len(finished) != 1:
        problems.append(f"expected one Finished line, found {len(finished)}")
    elif int(finished[0]) != len(names):
        problems.append(f"runner finished {finished[0]} tests but {len(names)} are declared")
    if "All tests were successful" not in log:
        problems.append("the runner did not report success")
    if problems:
        for p in problems:
            print(f"FAIL {key}: {p}", file=sys.stderr)
        raise SystemExit(1)
    print(f"ok {key}: {len(names)} declared tests all finished")


main(sys.argv)
