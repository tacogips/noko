"""Offline launch preflight, including negative controls for both inventories."""
from pathlib import Path
import tempfile
import evidence


def check():
    with tempfile.TemporaryDirectory(dir=evidence.ROOT / ".raven") as tmp:
        root = evidence.ROOT / evidence.prepare(Path(tmp))
        for name, table in [("noko", "references.tsv"), ("riela", "riela.tsv")]:
            tree = root / name
            path = tree / "design-docs/references/README.md"
            original = path.read_bytes()
            path.write_bytes(b"changed")
            for expected in ("reference mismatch", "missing reference"):
                try:
                    evidence.check_tree(tree, table)
                except ValueError as exc:
                    assert str(exc) == f"{expected} {path}"
                else:
                    raise AssertionError(f"{name} accepted {expected}")
                path.unlink(missing_ok=True)
            path.write_bytes(original)
            evidence.check_tree(tree, table)


if __name__ == "__main__":
    check()
