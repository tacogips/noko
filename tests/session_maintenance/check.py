#!/usr/bin/env python3
"""Public CLI acceptance of `noko session reconcile` and `noko session prune`.

Usage: python check.py ORDINARY_NOKO DRIVER_NOKO

Both binaries are odin/cmd/noko. The driver is built with
-define:RUNHOST_DRIVER=true and is used only to stop a producer right after it
created a run. Every profile is new, synthetic and below TMPDIR.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ORDINARY_NOKO DRIVER_NOKO")
BIN, DRIVER = sys.argv[1], sys.argv[2]
if not os.environ.get("TMPDIR"):
    sys.exit("TMPDIR must name a private run directory")
WORK = Path(os.path.realpath(tempfile.mkdtemp(prefix="session-maintenance-", dir=os.environ["TMPDIR"])))
CRASH_EXIT = 42
DEADLINE_MS = 200
MARKER = ".noko-artifact-owner.json"
SCOPE_ERROR = ("noko session: error: session prune does not accept --scope. "
               "Remove --scope to process only the configured database store.\n")
LITERAL = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": "go"}],
    "steps": [{"id": "start", "nodeId": "seed"}], "transitions": [],
}


def private(path):
    path.mkdir()
    path.chmod(0o700)
    return path


HOME = private(WORK / "home")
ROOT = private(WORK / "root")
FILE = WORK / "literal.json"
FILE.write_text(json.dumps(LITERAL))
LOC = ["--profile-dir", str(ROOT), "--profile", "main"]


def run(args, binary=BIN, extra=None):
    env = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), **(extra or {})}
    return subprocess.run([binary, *args], cwd=HOME, env=env, capture_output=True, text=True, timeout=60)


def expect(args, code, out=None, err=None):
    r = run(args)
    got = (r.returncode, r.stdout, r.stderr)
    assert r.returncode == code, (args, got)
    assert out is None or r.stdout == out, (args, got)
    assert err is None or r.stderr == err, (args, got)
    return r


def report(args, code=0):
    return json.loads(expect(["session", *args[:1], *LOC, *args[1:]], code).stdout)


def rows(applied, reason):
    return {"sessions": [{"sessionId": "1", "applied": applied, "reason": reason},
                         {"sessionId": "2", "applied": False, "reason": "protected"}]}


def status(run_id):
    r = expect(["session", "status", run_id, "--store", str(STORE), "--output", "json"], 0)
    return json.loads(r.stdout)["session"]


def reserved(run_id):
    """Every byte of the journal, binding, source and result files of a run."""
    found = {}
    for name in (f"{run_id:016x}", f"h-{run_id:016x}"):
        for path in sorted((STORE / name).rglob("*")):
            if path.is_file():
                found[str(path.relative_to(STORE))] = path.read_bytes()
    assert found
    return found


expect(["config", "init", *LOC], 0)
STORE = ROOT / "main" / "runs"
ARTS = ROOT / "main" / "artifacts"
for path in (STORE, ARTS):
    if not path.exists():
        private(path)

# Help and refusals need no profile and leave stdout empty.
help_text = expect(["session", "prune", "--help"], 0).stdout
assert "--scope is not accepted" in help_text and "skippedArtifacts" in help_text
assert "--apply" in expect(["session", "reconcile", "--help"], 0).stdout
for scope in (["--scope", "user"], ["--scope=project"]):
    expect(["session", "prune", *scope], 2, "", SCOPE_ERROR)
for flag in ("--session-store", "--artifact-root"):
    assert flag in expect(["session", "prune", flag, "elsewhere"], 2, "").stderr

# Run 1 stops after creation and never dispatches. Run 2 completes.
crashed = run(["workflow", "run", "--store", str(STORE), "--run-id", "1", "--deadline-ms", str(DEADLINE_MS),
               str(FILE)], DRIVER, {"RH_CRASH_POINT": "after_create"})
assert crashed.returncode == CRASH_EXIT, (crashed.returncode, crashed.stdout, crashed.stderr)
done = run(["workflow", "run", "--store", str(STORE), "--run-id", "2", str(FILE)])
assert done.returncode == 0, (done.stdout, done.stderr)
time.sleep(2 * DEADLINE_MS / 1000)
assert status("1")["revision"] == "1" and status("1")["terminal"] is None

zero = ["reconcile", "--abandoned-after-hours", "0"]
assert report(["reconcile", "--apply"]) == rows(False, "protected")
assert report(zero) == rows(False, "candidate")
assert status("1")["revision"] == "1"
completed = reserved(2)
assert report([*zero, "--apply"]) == rows(True, "reconciled")
settled = status("1")
assert settled["revision"] == "2" and settled["terminal"] is not None
journal = reserved(1)
for _ in range(2):
    assert report([*zero, "--apply"]) == rows(False, "protected")
    assert status("1") == settled and reserved(1) == journal
assert reserved(2) == completed
listed = expect(["session", "list", "--store", str(STORE)], 0).stdout
assert "failed" in listed, listed
text = expect(["session", "reconcile", *LOC, "--session", "2", "--output", "text"], 0).stdout
assert text == '{"sessionId":"2","applied":false,"reason":"protected"}\n', text

# Prune removes owned artifacts only and keeps every history byte.
sentinel = ARTS / "unrelated"
sentinel.write_bytes(b"\x00sentinel\xff")
for name, owner in (("1", "/another/store"), ("2", str(STORE))):
    private(ARTS / name)
    (ARTS / name / "payload").write_bytes(b"keep")
    marker = ARTS / name / MARKER
    marker.write_text(json.dumps({"version": 1, "sessionId": name, "sessionStore": owner}))
    marker.chmod(0o600)
skipped = [{"sessionId": "1", "path": str(ARTS / "1"), "reason": "artifactOwnedByAnotherStore"}]
prune = ["prune", "--retention-hours", "0", "--max-families", "1"]


def summary(dry, selected, removed):
    return {"dryRun": dry, "deletedFamilies": 0, "selectedArtifacts": selected,
            "removedArtifacts": removed, "pendingCleanup": 1, "skippedArtifacts": skipped}


assert report([*prune, "--dry-run"]) == summary(True, 1, 0)
assert (ARTS / "2" / "payload").read_bytes() == b"keep"
assert report(prune) == summary(False, 1, 1)
assert not (ARTS / "2").exists()
assert report(prune) == summary(False, 0, 0)
assert (ARTS / "1" / "payload").read_bytes() == b"keep"
assert sentinel.read_bytes() == b"\x00sentinel\xff"
assert reserved(1) == journal and reserved(2) == completed
assert status("1") == settled
print("session maintenance CLI acceptance passed")
