"""Export independent, audited reference trees for a Noko queue invocation."""
import csv
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "docs/migration"


def check_tree(tree, table):
    with (OUT / table).open(newline="") as source:
        entries = list(csv.DictReader(source, delimiter="\t"))
    if not entries:
        raise ValueError(f"empty migration inventory {table}")
    for entry in entries:
        path = tree / entry["path"]
        if not path.resolve().is_relative_to(tree.resolve()) or not path.is_file():
            raise ValueError(f"missing reference {path}")
        if hashlib.sha256(path.read_bytes()).hexdigest() != entry["sha256"]:
            raise ValueError(f"reference mismatch {path}")
    return len(entries)


def check_assignments(directory):
    def records(name):
        with (directory / (name + ".tsv")).open(newline="") as source:
            yield from csv.DictReader(source, delimiter="\t")

    pending = set()
    for name, key in (("capabilities", "legacy_id"), ("issues", "id"),
                      ("cli-differences", "command"), ("references", "path"),
                      ("riela", "path")):
        for row in records(name):
            if row["routes"] == "triage":
                identity = name, row[key]
                if identity in pending:
                    raise ValueError(f"ambiguous reference {identity}")
                pending.add(identity)
    checks = {line.split("|")[1].strip()
              for line in (directory / "assignments.md").read_text().splitlines()
              if line.startswith("| ") and line[2:3].islower() and line.count("|") == 3
              and line.split("|")[2].strip()}
    for row in records("assignments"):
        identity = row["source"], row["key"]
        if identity not in pending or row["journey"] not in checks:
            raise ValueError(f"invalid assignment {row}")
        pending.remove(identity)
    if pending:
        raise ValueError(f"missing assignments {sorted(pending)}")


def prepare(base):
    check_assignments(OUT)
    # verify.py also imports the lane descriptions under system Python.
    # Only the mise-managed launcher needs the inventory's TOML reader.
    sys.path.insert(0, str(ROOT / "scripts"))
    try:
        from migration_inventory import NOKO, RIELA, SERVICE, check_replacements, output, service_checks
    finally:
        sys.path.pop(0)
    with (OUT / "capabilities.tsv").open(newline="") as source:
        rows = csv.reader(source, delimiter="\t")
        next(rows)
        check_replacements(rows, OUT)
    ref = Path(tempfile.mkdtemp(prefix="evidence.", dir=base))
    riela = Path(os.environ.get("RIELA_SOURCE", ROOT.parent / "riela"))
    for name, repo, revision, table, paths in [
        ("noko", ROOT, NOKO, "references.tsv", ["docs", "src", "crates", "testdata"]),
        ("riela", riela, RIELA, "riela.tsv", ["Sources"]),
    ]:
        dest = ref / name
        dest.mkdir()
        with tempfile.TemporaryDirectory() as scratch:
            archive = Path(scratch) / "source.tar"
            subprocess.run(["git", "archive", "--output=" + str(archive), revision,
                            "design-docs", "impl-plans", *paths], cwd=repo, check=True)
            subprocess.run(["tar", "-xf", str(archive), "-C", str(dest)], check=True)
        count = check_tree(dest, table)
        print("reference", name, revision, count, dest, flush=True)
    paths = [f"impl-plans/active/{stem}.md" for stem in SERVICE]
    sources = {path: (ref / "noko" / path).read_text() for path in paths}
    output("service", "path line gate", list(service_checks(sources)), False)
    return ref.relative_to(ROOT).as_posix()
