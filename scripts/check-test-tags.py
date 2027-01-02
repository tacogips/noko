"""Every test source under odin/ must carry #+test.

Odin compiles a file named *_test.odin into each build that imports its package
unless the file says `#+test`. Its test procedures and their imports then ship
in the product and widen the package's dependency closure. A source counts as a
test source when its name ends in _test (before any target suffix) or it
imports core:testing.

usage: python -B scripts/check-test-tags.py
"""
from pathlib import Path
import re
import sys
import tempfile

TEST_NAME = re.compile(r"_test(_(darwin|linux|windows|amd64|arm64))*\.odin\Z")
TESTING = re.compile(r'(?m)^\s*import\s+(\w+\s+)?"core:testing"')
PACKAGE = re.compile(r"(?m)^package\s")
TAG = re.compile(r"(?m)^#\+test[ \t]*$")


def untagged(root):
    found = []
    for path in sorted(root.rglob("*.odin")):
        text = path.read_text()
        if not (TEST_NAME.search(path.name) or TESTING.search(text)):
            continue
        # A build tag only counts above the package clause.
        package = PACKAGE.search(text)
        if not (package and TAG.search(text, 0, package.start())):
            found.append(path)
    return found


def control():
    """The rule must see each untagged form and accept a tagged file."""
    cases = {
        "a_test.odin": ("package p\n", True),
        "b_test_darwin.odin": ("package p\n", True),
        "helper.odin": ('package p\nimport tt "core:testing"\n', True),
        "late_test.odin": ("package p\n#+test\n", True),
        "c_test.odin": ('#+build darwin\n#+test\npackage p\nimport "core:testing"\n', False),
        "plain.odin": ("package p\n", False),
    }
    with tempfile.TemporaryDirectory() as tmp:
        for name, (text, _) in cases.items():
            (Path(tmp) / name).write_text(text)
        seen = {path.name for path in untagged(Path(tmp))}
    want = {name for name, (_, bad) in cases.items() if bad}
    if seen != want:
        sys.exit(f"check-test-tags: control failed, reported {sorted(seen)}, want {sorted(want)}")


def main():
    control()
    root = Path(__file__).resolve().parents[1]
    found = untagged(root / "odin")
    for path in found:
        print("test source without #+test", path.relative_to(root))
    return int(bool(found))


if __name__ == "__main__":
    sys.exit(main())
