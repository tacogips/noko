"""Offline launch preflight, including negative controls for both inventories."""
from pathlib import Path
import tempfile
import evidence


def check():
    with tempfile.TemporaryDirectory(dir=evidence.ROOT / ".raven") as tmp:
        root = evidence.ROOT / evidence.prepare(Path(tmp))
        # prepare loads the same inventory module before exporting references.
        from migration_inventory import SERVICE, check_replacements, service_checks
        paths = [f"impl-plans/active/{stem}.md" for stem in SERVICE]
        sources = {path: (root / "noko" / path).read_text() for path in paths}
        assert len(list(service_checks(sources))) == 110
        lines = SERVICE["p6-server-http-graphql"]["build"]
        baseline = lines.copy()
        for edit, expected in [(baseline + baseline[:1], "duplicate"),
                               (baseline + [1], "obsolete"), (baseline[1:], "missing")]:
            try:
                lines[:] = edit
                list(service_checks(sources))
            except ValueError as exc:
                assert expected in str(exc)
            else:
                raise AssertionError(expected)
            finally:
                lines[:] = baseline
        directory = Path(tmp)
        rows = [("a", "excluded", "superseded_d25"), ("b", "excluded", "deferred_phase8")]
        (directory / "replacements.md").write_text("| turn | test |\n")
        (directory / "deferred.md").write_text("| shell | test |\n")
        cases = [("replacements", "gate", "a", "turn"), ("deferred", "journey", "b", "shell")]
        for table, field, key, gate in cases:
            (directory / (table + ".tsv")).write_text(f"legacy_id\t{field}\n{key}\t{gate}\n")
        check_replacements(rows, directory)
        for table, field, key, gate in cases:
            path = directory / (table + ".tsv")
            original = path.read_text()
            for body in ("", f"{key}\t{gate}\n" * 2, f"other\t{gate}\n", f"{key}\tunknown\n"):
                path.write_text(f"legacy_id\t{field}\n" + body)
                try:
                    check_replacements(rows, directory)
                except ValueError as exc:
                    assert table in str(exc)
                else:
                    raise AssertionError(f"accepted invalid {table} assignment {body!r}")
            path.write_text(original)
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
