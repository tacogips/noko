"""Required operations of the five verbs that the design does not let stay refused.

Every requirement is tried and all the open ones are reported together. This is
a floor, not the acceptance of rerun, resume or delivery. Those still need the
multi-step journeys with deterministic fake agents.
"""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from check import SCHEMA, add, execution

UNAVAILABLE = b"this request is not yet available"


def requirements(binary, home):
    directory = home
    for part in (".noko", "nokoapp", "sessions"):
        directory = directory / part
        directory.mkdir(mode=0o700)
    database = directory / "runtime-message-log.sqlite"
    with sqlite3.connect(database) as db:
        db.executescript(SCHEMA)
        add(db, "done", "completed", [execution(1, "completed")])
        add(db, "broken", "failed", [execution(1, "failed")])
        add(db, "orphan", "running", [execution(1, "running")])
        add(db, "orphan-json", "running", [execution(1, "running")])
    database.chmod(0o600)
    environment = {"HOME": str(home), "PATH": "/usr/bin:/bin"}

    def run(*args):
        result = subprocess.run([binary, "session", *args], env=environment, cwd=home,
                                capture_output=True, timeout=60)
        return result.returncode, result.stdout, result.stderr

    open_items = []

    def require(holds, what, got):
        if not holds:
            open_items.append(f"{what}: {got}")

    # No definition is registered, so a refusal is allowed but must change nothing.
    for what, args in (
        ("rerun", ["rerun", "done", "work"]),
        ("resume of a failed session", ["resume", "broken"]),
        ("continue of a failed session", ["continue", "broken", "--message-json", '{"a":1}']),
        ("empty input to a finished session", ["continue", "done", "--message-json", "{}"]),
    ):
        before = database.read_bytes()
        got = run(*args)
        require(UNAVAILABLE not in got[2], what, got)
        if got[0] != 0:
            require(database.read_bytes() == before, what + " changed the store on refusal", got)

    (home / "padded.json").write_text('{"a":1}' + " " * (2 * 1024 * 1024))
    got = run("continue", "done", "--message-file", "padded.json")
    require(got[0] == 1 and b'"accepted":false' in got[1], "message limit applies to the serialized object", got)

    for what, args in (
        ("--store form", ["step-runs", "1", "--store", str(home / "native")]),
        ("--profile-dir form", ["step-runs", "1", "--profile-dir", str(home / "profiles"), "--profile", "p"]),
    ):
        got = run(*args)
        require(b"unknown option" not in got[2], what, got)

    got = run("resume", "orphan", "--cancel-interrupted")
    require(got == (0, b"session orphan is cancelled\n", b""), "cancel-interrupted", got)
    got = run("resume", "orphan")
    require(got[0] == 1 and b"is cancelled and cannot be resumed" in got[2], "cancellation persists", got)
    got = run("resume", "orphan-json", "--cancel-interrupted", "--output", "json")
    require(got == (0, b'{"sessionId":"orphan-json","status":"cancelled"}\n', b""), "cancel-interrupted json", got)
    with sqlite3.connect(database) as db:
        rows = db.execute("SELECT header_json FROM workflow_runtime_snapshots WHERE session_id LIKE 'orphan%'").fetchall()
    statuses = [json.loads(row[0])["status"] for row in rows]
    require(statuses == ["cancelled", "cancelled"], "persisted cancellation", statuses)
    return open_items


def main():
    failures = []
    for binary in sys.argv[1:]:
        with tempfile.TemporaryDirectory() as scratch:
            resolved = str(Path(binary).resolve())
            failures += [f"{binary} {item}" for item in requirements(resolved, Path(os.path.realpath(scratch)))]
    if failures:
        sys.exit("session command parity is open\n" + "\n".join(failures))
    print("session command parity floor passed")


if __name__ == "__main__":
    main()
