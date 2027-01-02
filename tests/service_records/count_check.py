"""Count check for one native test run of the service records packages.

usage: count_check.py LOG PACKAGE_DIR [FILE_GLOB]

LOG holds the complete output of `odin test` for PACKAGE_DIR. The number of
`@(test)` procedures declared by the *_test.odin files in PACKAGE_DIR (only
those matching FILE_GLOB when given, not recursive) must equal the number the
runner finished. The runner must report success and no failure, bad memory or
leak. A missing, renamed or filtered test fails the gate. Standard library only.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def fail(message):
    print("count check failed: " + message)
    sys.exit(1)


def declared(package, pattern):
    names = []
    for path in sorted(package.glob(pattern)):
        text = path.read_text(encoding="utf-8")
        names += re.findall(r"@\(test\)\s*\n\s*([A-Za-z0-9_]+)\s*::", text)
    return names


def main(argv):
    if len(argv) not in (3, 4):
        print("usage: count_check.py LOG PACKAGE_DIR [FILE_GLOB]", file=sys.stderr)
        sys.exit(2)
    package = (ROOT / argv[2]).resolve()
    if ROOT not in package.parents or not package.is_dir():
        fail("the package is not inside the checkout")
    names = declared(package, argv[3] if len(argv) == 4 else "*_test.odin")
    if not names or len(set(names)) != len(names):
        fail("no tests or duplicate tests are declared in " + argv[2])
    log = Path(argv[1]).read_text(encoding="utf-8", errors="replace")
    m = re.search(r"Finished (\d+) tests?", log)
    if not m:
        fail("the runner did not finish " + argv[2])
    if int(m.group(1)) != len(names):
        fail("finished %s tests but %d are declared in %s" % (m.group(1), len(names), argv[2]))
    if "All tests were successful" not in log:
        fail("the runner did not report success for " + argv[2])
    if re.search(r"\bfailed\b|\[ERROR\]|bad memory|leaked", log, re.I):
        fail("the log reports a failure or a memory fault for " + argv[2])
    print("count ok: %d tests in %s" % (len(names), argv[2]))


main(sys.argv)
