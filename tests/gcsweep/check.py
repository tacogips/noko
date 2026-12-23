#!/usr/bin/env python3
"""Real `noko gc` processes over synthetic private trees.

usage: check.py WORK NOKO...

Every HOME, XDG base and working directory lives below WORK, which this script
creates and which must not exist. Each executable is checked against the same
independent expectations. Every run must leave the whole tree unchanged.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

DAY = 86_400
CANARY = "SYNTHETIC-GC-CANARY"
TOP_KEYS = ["dryRun", "dry_run", "logs", "messages", "removed", "results", "skipped", "targets",
            "trigger", "would_delete"]
DATABASE = ".noko/nokoapp/sessions/runtime-message-log.sqlite"


def directory(path):
    missing = []
    probe = path
    while not probe.exists():
        missing.append(probe)
        probe = probe.parent
    for part in reversed(missing):
        part.mkdir(mode=0o700)
        part.chmod(0o700)


def put(path, size=0, days=0.0, data=None):
    directory(path.parent)
    path.write_bytes(data if data is not None else b"x" * size)
    path.chmod(0o600)
    age(path, days)


def age(path, days):
    stamp = time.time() - days * DAY
    os.utime(path, (stamp, stamp), follow_symlinks=False)


def snapshot(root):
    out = []
    for base, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(base, name)
            st = os.lstat(path)
            if os.path.islink(path):
                body = os.readlink(path)
            elif os.path.isfile(path):
                body = Path(path).read_bytes()
            else:
                body = None
            out.append((path, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns, body))
    return sorted(out, key=lambda row: row[0])


class Fixture:
    def __init__(self, work, binary):
        directory(work)
        self.work, self.binary = work, binary
        self.home = work / "home"
        self.project = self.home / "work" / "project with space"
        directory(self.project)
        self.app = self.home / ".noko" / "nokoapp"

    def run(self, *args, env=None, cwd=None):
        environment = {"HOME": str(self.home), "CANARY": CANARY}
        environment.update(env or {})
        before = snapshot(self.work)
        p = subprocess.run([str(self.binary), "gc", *args], env=environment, cwd=cwd or self.project,
                           capture_output=True, stdin=subprocess.DEVNULL, timeout=120)
        assert snapshot(self.work) == before, f"tree changed by {args}"
        assert CANARY.encode() not in p.stdout + p.stderr, f"environment leaked by {args}"
        return p

    def both(self, *args, code=0, warnings=(), **kw):
        """Preview and apply must agree except for the mode and reclamation."""
        reports = []
        for extra in (["--dry-run"], []):
            p = self.run(*args, *extra, **kw)
            stderr = "".join(f"noko: error: gc: {w}\n" for w in warnings).encode()
            assert p.returncode == code and p.stderr == stderr, (args, extra, p.returncode, p.stderr, p.stdout)
            assert p.stdout.endswith(b"\n") and p.stdout.count(b"\n") == 1, p.stdout
            value = json.loads(p.stdout)
            assert list(value) == TOP_KEYS, list(value)
            dry = bool(extra)
            assert value["dry_run"] is dry and value["dryRun"] is dry and value["trigger"] == "manual"
            assert value["removed"] == [] and value["would_delete"] == []
            for target in value["targets"]:
                assert target["generated"] == {"removedBytes": 0, "removedEntryCount": 0}
                assert "skippedArtifacts" not in target
                for name in ("results", "messages", "logs"):
                    category = target[name]
                    for counter in ("selectedCount", "removedCount", "selectedBytes", "removedBytes"):
                        assert category[counter] == 0, (name, counter, category)
                    assert category["workLimitReached"] is False and category["protectedFamilies"] == []
            reports.append(value)
        preview, applied = reports
        assert all(t["reclamation"] == [] for t in preview["targets"])
        for a, b in zip(preview["targets"], applied["targets"], strict=True):
            assert {k: v for k, v in a.items() if k != "reclamation"} == \
                {k: v for k, v in b.items() if k != "reclamation"}, (a, b)
        for key in ("logs", "messages", "results", "skipped"):
            assert preview[key] == applied[key], key
        again = self.run(*args, **kw)
        assert again.stdout == (json.dumps(applied, separators=(",", ":"), ensure_ascii=False) + "\n").encode()
        return applied


def kinds(value):
    return [t["kind"] for t in value["targets"]]


def usage_and_help(f):
    for flag in ("--help", "-h"):
        p = f.run(flag, env={"HOME": "relative"})
        assert p.returncode == 0 and p.stderr == b"" and p.stdout.startswith(b"Usage: noko gc "), p
    bad = [["sweep"], ["--unknown"], ["--scope"], ["--scope="], ["--scope", "both"], ["--output", "yaml"],
           ["--session-store", ""], ["--session-store=x", "--scope", "all"], ["--working-dir", "--dry-run"],
           ["--dry-run=1"]]
    for category in ("results", "messages", "logs"):
        for suffix, top in (("max-age-days", 36_500), ("max-total-bytes", 2 ** 50)):
            for value in ("0", str(top + 1), "-1", "+1", "1.5", "bad"):
                bad.append([f"--{category}-{suffix}", value])
    for args in bad:
        p = f.run(*args)
        assert p.returncode == 2 and p.stdout == b"" and p.stderr.startswith(b"noko: error: gc: "), (args, p)
        assert len(p.stderr) < 600, p.stderr
    for category in ("results", "messages", "logs"):
        for suffix, top in (("max-age-days", 36_500), ("max-total-bytes", 2 ** 50)):
            for value in ("1", str(top)):
                assert f.run(f"--{category}-{suffix}={value}").returncode == 0
    # The last value of a repeated option wins.
    assert f.run("--scope", "both", "--scope", "user").returncode == 0
    for env in ({"HOME": "relative"}, {"XDG_CONFIG_HOME": "relative"}, {"NOKO_GC_RETENTION_DAYS": "3"},
                {"NOKO_RETENTION": "{"}, {"NOKO_RETENTION": '{"results":{"maxAgeDays":0}}'},
                {"NOKO_RETENTION_AUTOMATIC": "yes"}):
        p = f.run("--scope", "user", env=env)
        assert p.returncode == 2 and p.stdout == b"", (env, p)
    # A prefix lookalike of the current directory is outside it.
    outside = f.project.parent / (f.project.name + " other")
    directory(outside)
    for escape in (str(outside), ".."):
        p = f.run("--working-dir", escape)
        assert p.returncode == 2 and p.stdout == b"", (escape, p)


def neighbors(f):
    help_text = subprocess.run([str(f.binary), "--help"], env={"HOME": str(f.home)}, capture_output=True)
    assert help_text.returncode == 0 and b"noko gc" not in help_text.stdout, help_text
    doctor = subprocess.run([str(f.binary), "doctor", "storage", "--help"], env={"HOME": str(f.home)},
                            capture_output=True)
    assert doctor.returncode == 0 and b"doctor storage" in doctor.stdout, doctor


def check(work, binary):
    f = Fixture(work / "base", binary)
    usage_and_help(f)
    neighbors(f)

    # No target keeps the scope default policy and ignores a conflicting override.
    value = f.both()
    assert value["targets"] == [] and value["skipped"] == []
    assert value["results"] == {"beforeBytes": 0, "capAchieved": True, "deletedFamilies": 0,
                                "protectedFamilies": 0, "remainingBytes": 0, "selectedFamilies": 0,
                                "state": "active"}
    assert value["messages"]["state"] == "followsResults"
    value = f.both("--results-max-age-days", "1", env={"NOKO_RETENTION": '{"results":{"keepForever":true}}'})
    assert value["results"]["state"] == "keepForever"

    # Store table with an absent database.
    directory(f.app)
    value = f.both("--scope", "user")
    target = value["targets"][0]
    assert target["kind"] == "user" and target["root"] == str(f.home / ".noko")
    assert target["status"] == "completed" and target["warnings"] == []
    assert target["orphanLocks"] == {"removedCount": 0, "selectedCount": 0, "skippedBusy": 0}
    assert target["results"]["policy"] == {"maxAgeDays": 30} and "policy" not in target["messages"]
    assert target["results"]["policySource"] == "default" and "capAchieved" not in target["results"]
    assert target["reclamation"] == [{
        "action": "none", "autoVacuum": "unknown", "database": str(f.home / DATABASE),
        "fileBytesAfter": 0, "fileBytesBefore": 0, "reclaimedBytes": 0, "reusableFreeBytes": 0}]

    # A present database is never opened and fails only a pruning run.
    put(f.home / DATABASE, data=b"not a database")
    value = f.both("--scope", "user", code=1, warnings=["sessionStoreUnsupported"])
    target = value["targets"][0]
    assert target["status"] == "failed" and "orphanLocks" not in target and target["reclamation"] == []
    assert value["results"]["capAchieved"] is False and value["messages"]["capAchieved"] is False
    keep = {"NOKO_RETENTION": '{"results":{"keepForever":true}}'}
    value = f.both("--scope", "user", env=keep)
    assert value["targets"][0]["status"] == "completed" and "orphanLocks" not in value["targets"][0]

    # Both configuration locations leave the binding unresolved, and XDG wins.
    (f.home / DATABASE).unlink()
    put(f.home / ".config/noko/config.toml", data=b"[paths]\n")
    f.both("--scope", "user", code=1, warnings=["configurationUnsupported"])
    f.both("--scope", "user", env=keep)
    xdg = f.work / "xdg"
    directory(xdg)
    value = f.both("--scope", "user", env={"XDG_CONFIG_HOME": str(xdg)})
    assert value["targets"][0]["status"] == "completed"
    put(xdg / "noko/config.toml")
    (f.home / ".config/noko/config.toml").unlink()
    f.both("--scope", "user", env={"XDG_CONFIG_HOME": str(xdg)}, code=1, warnings=["configurationUnsupported"])

    # One shared store, owned by the first selected target.
    put(f.home / DATABASE)
    directory(f.project / ".noko")
    value = f.both("--scope", "all", code=1, warnings=["sessionStoreUnsupported"])
    assert kinds(value) == ["user", "project"]
    other = value["targets"][1]
    assert other["status"] == "completed" and "policy" not in other["results"] and other["reclamation"] == []
    value = f.both("--scope", "project", code=1, warnings=["sessionStoreUnsupported"])
    assert kinds(value) == ["project"]
    assert kinds(f.both("--scope", "user", code=1, warnings=["sessionStoreUnsupported"])) == ["user"]
    (f.home / DATABASE).unlink()
    assert kinds(f.both("--working-dir", ".")) == ["user", "project"]

    # An independent messages policy alone requests pruning of the shared store.
    put(f.home / DATABASE)
    value = f.both("--scope", "user", "--messages-max-age-days", "1", env=keep, code=1,
                   warnings=["sessionStoreUnsupported"])
    assert value["results"]["state"] == "keepForever" and value["messages"]["state"] == "active"
    (f.home / DATABASE).unlink()

    # A link on the way to the database leaves its absence unestablished.
    sessions = (f.home / DATABASE).parent
    sessions.rmdir()
    os.symlink(f.work / "nowhere", sessions)
    f.both("--scope", "user", code=1, warnings=["sessionStoreUnsupported"])
    sessions.unlink()

    # A linked runtime configuration entry is never followed and leaves the binding unresolved.
    linked = f.home / ".config/noko/config.toml"
    os.symlink("missing", linked)
    f.both("--scope", "user", code=1, warnings=["configurationUnsupported"])
    linked.unlink()

    # Different user and project policies, and flag replacement precedence.
    put(f.home / ".noko/config.json", data=b'{"retention":{"logs":{"maxAgeDays":7}},"other":1}')
    put(f.project / ".noko/config.json", data=b'{"retention":{"logs":{"maxTotalBytes":500}}}')
    value = f.both()
    user, project = value["targets"]
    assert user["logs"]["policy"] == {"maxAgeDays": 7} and project["logs"]["policy"] == {"maxTotalBytes": 500}
    assert value["logs"]["state"] == "active"
    value = f.both("--logs-max-age-days", "9")
    user, project = value["targets"]
    assert user["logs"]["policy"] == {"maxAgeDays": 9}
    assert project["logs"]["policy"] == {"maxAgeDays": 9, "maxTotalBytes": 500}
    assert project["logs"]["policySource"] == "override"
    put(f.project / ".noko/config.json", data=b'{"gc":{}}')
    p = f.run("--scope", "user")
    assert p.returncode == 2 and p.stdout == b"", p
    (f.project / ".noko/config.json").unlink()
    (f.home / ".noko/config.json").unlink()


def check_logs(work, binary):
    f = Fixture(work / "logs", binary)
    user, project = f.app / "logs", f.project / ".noko" / "logs"
    for root, names in ((user, ("b", "a")), (project, ("z", "y"))):
        put(root / names[0], 60, days=40)
        put(root / names[1], 60, days=40)
    value = f.both("--logs-max-total-bytes", "100")
    assert kinds(value) == ["user", "project"]
    for target in value["targets"]:
        logs = target["logs"]
        assert logs["beforeBytes"] == 120 and logs["remainingBytes"] == 120, logs
        assert logs["capAchieved"] is False and target["status"] == "completed"
        assert logs["protected"] == {"ownershipUnverified": 2}, logs
    assert value["logs"] == {"beforeBytes": 240, "capAchieved": False, "remainingBytes": 240, "removed": 0,
                             "selected": 0, "state": "active"}

    put(user / ".hidden", 9, days=40)
    put(user / "new", 11, days=1 - 0.01)
    put(user / "past-grace", 13, days=1.01)
    directory(user / "dir")
    os.symlink("a", user / "link")
    value = f.both("--scope", "user", "--logs-max-age-days", "1")
    logs = value["targets"][0]["logs"]
    assert logs["beforeBytes"] == 144, logs
    assert logs["protected"] == {"hidden": 1, "notRegularFile": 1, "ownershipUnverified": 3, "symlink": 1,
                                 "withinGraceWindow": 1}, logs
    assert "capAchieved" not in logs
    value = f.both("--scope", "user", "--logs-max-total-bytes", "144")
    assert value["targets"][0]["logs"]["capAchieved"] is True and value["logs"]["capAchieved"] is True

    user.chmod(0o755)
    value = f.both("--scope", "all", code=1, warnings=["logsUnavailable"])
    logs = value["targets"][0]["logs"]
    assert logs["beforeBytes"] == 0 and "capAchieved" not in logs and value["logs"]["capAchieved"] is False
    assert value["targets"][1]["status"] == "completed", "a failure must not stop other targets"
    user.chmod(0o700)

    text = f.run("--scope", "project", "--output", "text", "--dry-run")
    assert text.returncode == 0 and text.stderr == b"", text
    families = " selectedFamilies=0 deletedFamilies=0 protectedFamilies=0 beforeBytes=0 remainingBytes=0"
    assert text.stdout.decode() == (
        "gc (dry run)\n  removed: 0\n  would delete: 0\n  skipped: 0\n"
        f"  results: state=active{families} capAchieved=true\n"
        f"  messages: state=followsResults{families} capAchieved=true\n"
        "  logs: state=active selected=0 removed=0 beforeBytes=120 remainingBytes=120 capAchieved=true\n"
        f"  target: {f.project / '.noko'}\n"), text.stdout


def check_generated(work, binary):
    f = Fixture(work / "generated", binary)
    receipts = f.app / "events" / "receipts"
    snapshots = f.app / "workflow-history" / "flow one" / "snapshots"
    put(receipts / "old", 1, days=31)
    put(receipts / "young", 1, days=29)
    put(receipts / "mixed" / "leaf", 1, days=29)
    put(snapshots / "s1" / "leaf", 1, days=45)
    directory(receipts / "linked")
    os.symlink("../old", receipts / "linked" / "link")
    for path in (receipts / "linked" / "link", receipts / "linked", receipts / "mixed", snapshots / "s1"):
        age(path, 45)
    put(f.project / ".noko" / "events" / "receipts" / 'quote"name', 1, days=90)
    value = f.both()
    assert value["skipped"] == ["events/receipts/old", "workflow-history/flow one/snapshots/s1",
                                'events/receipts/quote"name'], value["skipped"]
    assert all(t["status"] == "completed" for t in value["targets"])
    receipts.chmod(0o755)
    value = f.both(code=1, warnings=["generatedUnavailable"])
    assert value["skipped"] == ['events/receipts/quote"name'], value["skipped"]
    receipts.chmod(0o700)


def check_roots(work, binary):
    f = Fixture(work / "roots", binary)
    real = f.work / "elsewhere"
    put(real / "logs" / "a", 5, days=40)
    os.symlink(real, f.project / ".noko")
    value = f.both("--scope", "project", code=1, warnings=["storeRootUnsafe"])
    target = value["targets"][0]
    assert target["status"] == "failed" and target["logs"]["beforeBytes"] == 0 and value["skipped"] == []
    assert value["logs"]["capAchieved"] is False and value["results"]["capAchieved"] is False
    (f.project / ".noko").unlink()
    directory(f.project / ".noko")
    (f.project / ".noko").chmod(0o755)
    f.both("--scope", "project", code=1, warnings=["storeRootUnsafe"])
    (f.project / ".noko").chmod(0o700)
    f.both("--scope", "project")
    # A project equal to HOME is not listed twice.
    directory(f.home / ".noko")
    assert kinds(f.both(cwd=f.home)) == ["user"]


def main(argv):
    work = Path(argv[0]).resolve()
    directory(work)
    for index, binary in enumerate(argv[1:]):
        base = work / str(index)
        directory(base)
        for scenario in (check, check_logs, check_generated, check_roots):
            scenario(base, Path(binary).resolve())
    print(f"gcsweep cli ok: {len(argv) - 1} executables")


if __name__ == "__main__":
    main(sys.argv[1:])
