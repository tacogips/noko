"""Integrity preconditions for the service records gate.

usage:
  integrity.py sqlite
  integrity.py record WORK LABEL FILE...
  integrity.py verify WORK LABEL

`sqlite` checks the pinned Hako SQLite amalgamation and archive against the
build stamp that vendor/hako/scripts/sqlite.py wrote. `record` stores the
SHA-256 of each FILE under WORK/LABEL.json and `verify` hashes them again, so
binaries and fixtures cannot change between the checks that use them. WORK
must be a run directory under .raven. Nothing is executed, written elsewhere
or fetched. Every failure prints a fixed message and exits 1. Standard library
only.
"""
import hashlib
import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HAKO = ROOT / "vendor" / "hako" / ".raven"
PIN = "65ceee7c97b1ec3db2c2e76a78f3c254abc1d473"
STAMPED = (
    ("sqlite3.c", HAKO / "amalgamation" / "sqlite3.c"),
    ("sqlite3.h", HAKO / "amalgamation" / "sqlite3.h"),
    ("libhako_sqlite.a", HAKO / "libhako_sqlite.a"),
)


def fail(message):
    print("integrity failed: " + message)
    sys.exit(1)


def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def plain_file(path):
    return path.is_file() and not path.is_symlink() and path.stat().st_size > 0


def check_sqlite():
    stamp = HAKO / "sqlite-build.json"
    if not plain_file(stamp):
        fail("the SQLite build stamp is missing, run build:hako-sqlite")
    try:
        info = json.loads(stamp.read_text(encoding="utf-8"))
        inputs = info["inputs"]
        hashes = info["sha256"]
    except (ValueError, KeyError, TypeError):
        fail("the SQLite build stamp is unreadable")
    if inputs.get("sqlite") != PIN:
        fail("the SQLite revision differs from the reviewed pin")
    if "-DSQLITE_OMIT_LOAD_EXTENSION" not in inputs.get("flags", []):
        fail("the SQLite archive allows extension loading")
    for name, path in STAMPED:
        if not plain_file(path):
            fail("a SQLite build output is missing: " + name)
        if not re.fullmatch(r"[0-9a-f]{64}", str(hashes.get(name, ""))):
            fail("the SQLite stamp has no hash for " + name)
        if digest(path) != hashes[name]:
            fail("a SQLite build output differs from its stamp: " + name)
    print("sqlite ok: pin %s" % PIN[:12])


def run_dir(argument):
    work = Path(argument).resolve()
    raven = (ROOT / ".raven").resolve()
    if work == raven or raven not in work.parents or not work.is_dir():
        fail("the work directory is not a run directory under .raven")
    return work


def manifest_path(work, label):
    if not re.fullmatch(r"[a-z0-9-]{1,32}", label):
        fail("bad label")
    return work / (label + ".integrity.json")


def record(work, label, files):
    if not files:
        fail("no files to record")
    entries = {}
    for name in files:
        path = Path(name)
        if not plain_file(path) or path.is_symlink():
            fail("not a plain nonempty file: " + path.name)
        resolved = path.resolve()
        entries[str(resolved)] = digest(resolved)
    target = manifest_path(work, label)
    if target.exists():
        fail("the manifest exists already: " + label)
    target.write_text(json.dumps(entries, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print("recorded %d files as %s" % (len(entries), label))


def verify(work, label):
    target = manifest_path(work, label)
    if not plain_file(target):
        fail("the manifest is missing: " + label)
    entries = json.loads(target.read_text(encoding="utf-8"))
    for name, want in sorted(entries.items()):
        path = Path(name)
        if not plain_file(path):
            fail("a recorded file is gone: " + path.name)
        if digest(path) != want:
            fail("a recorded file changed: " + path.name)
    print("verified %d files as %s" % (len(entries), label))


def main(argv):
    if len(argv) == 2 and argv[1] == "sqlite":
        check_sqlite()
    elif len(argv) >= 5 and argv[1] == "record":
        record(run_dir(argv[2]), argv[3], argv[4:])
    elif len(argv) == 4 and argv[1] == "verify":
        verify(run_dir(argv[2]), argv[3])
    else:
        print("usage: integrity.py sqlite | record WORK LABEL FILE... | verify WORK LABEL", file=sys.stderr)
        sys.exit(2)


main(sys.argv)
