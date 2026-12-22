#!/usr/bin/env python3
"""Real `noko doctor storage` processes over synthetic private trees.

usage: check.py WORK NOKO...

Every HOME, XDG, PATH and working directory lives below WORK, which this script
creates and which must not exist. Each executable is checked against the same
independent expectations and every run must leave the tree unchanged.
"""
import json
import os
from pathlib import Path
import subprocess
import sys

KEYS = ["app_root", "bubblewrap_version", "config", "containers", "diagnostics", "home",
        "legacy_riela_present", "legacy_riela_symlink", "package_sync", "sandbox_backends",
        "storage", "tools", "working_dir"]
CANARY = "SYNTHETIC-DOCTOR-CANARY"


def put(path, size=0, data=None, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    path.write_bytes(data if data is not None else b"x" * size)
    path.chmod(mode)


def snapshot(root):
    out = []
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            if os.path.islink(path):
                body = os.readlink(path)
            elif os.path.isfile(path) and st.st_mode & 0o400:
                body = Path(path).read_bytes()
            else:
                body = None
            out.append((path, st.st_mode, st.st_size, st.st_mtime_ns, body))
    return sorted(out, key=lambda row: row[0])


class Fixture:
    def __init__(self, work, binary):
        self.work, self.binary = work, binary
        self.home = work / "home"
        self.app = self.home / ".noko" / "nokoapp"
        self.project = work / "project with space"
        self.bin = work / "bin"
        for d in (self.home, self.project, self.bin):
            d.mkdir(parents=True, mode=0o700)

    def run(self, *args, env=None, cwd=None, unchanged=True):
        environment = {"HOME": str(self.home), "PATH": str(self.bin), "CANARY": CANARY}
        environment.update(env or {})
        before = snapshot(self.work)
        p = subprocess.run([str(self.binary), "doctor", "storage", *args], env=environment,
                           cwd=cwd or self.project, capture_output=True, stdin=subprocess.DEVNULL, timeout=60)
        if unchanged:
            assert snapshot(self.work) == before, f"tree changed by {args}"
        assert CANARY.encode() not in p.stdout + p.stderr, f"environment leaked by {args}"
        return p

    def report(self, *args, **kw):
        p = self.run(*args, "--output", "json", **kw)
        assert p.returncode == 0 and p.stderr == b"", (args, p.returncode, p.stderr)
        assert p.stdout.endswith(b"\n") and p.stdout.count(b"\n") == 1, p.stdout
        value = json.loads(p.stdout)
        assert list(value) == KEYS, list(value)
        text = self.run(*args, "--output", "text", **kw)
        assert text.returncode == 0 and text.stderr == b"", text.stderr
        lines = text.stdout.decode().split("\n")
        assert lines[-1] == "" and len(lines) == len(KEYS) + 1, lines
        parsed = {}
        for line in lines[:-1]:
            key, _, body = line.partition(": ")
            parsed[key] = json.loads(body)
        assert list(parsed) == KEYS and parsed == value, "text and json differ"
        return value


def rows(value):
    return [(row["path"], row["bytes"]) for row in value["storage"]["stores"]]


def check(work, binary):
    f = Fixture(work, binary)

    # Missing and empty roots yield no rows and create nothing.
    value = f.report("--scope", "all")
    assert value["storage"] == {"bytes": 0, "scope": "all", "stores": []}, value["storage"]
    assert value["diagnostics"]["storage"] == {"reasons": {"absent": 2}, "status": "complete"}
    assert value["config"]["state"] == "absent_defaults" and value["config"]["valid"] is True
    assert value["config"]["path"] == f"{f.home}/.config/noko/config.toml"
    assert value["legacy_riela_present"] is False and value["package_sync"] == []
    assert value["containers"] == [] and not any(value["tools"].values())
    assert not any(value["sandbox_backends"].values())
    assert value["bubblewrap_version"]["detected"] is None and value["bubblewrap_version"]["satisfied"] is False
    assert value["app_root"] == str(f.app) and value["home"] == str(f.home)
    assert value["working_dir"] == str(f.project)
    f.app.mkdir(parents=True, mode=0o700)
    assert f.report()["storage"] == {"bytes": 0, "scope": "user", "stores": []}

    # The historical project sizes, then changed names and sizes.
    store = f.project / ".noko"
    put(store / "small" / "file", 3)
    put(store / "large" / "file", 20)
    value = f.report("--scope", "project", "--working-dir", str(f.project), "--top", "1")
    assert value["storage"]["bytes"] == 23 and rows(value) == [(f"{store}/large", 20)], value["storage"]
    put(store / "small" / "file", 41)
    (store / "large").rename(store / "other name")
    value = f.report("--scope=project", "--top=1")
    assert value["storage"]["bytes"] == 61 and rows(value) == [(f"{store}/small", 41)], value["storage"]

    # A full independent oracle: ties, escapes, files, empty entries and both scopes.
    put(f.app / "tie-b", 7)
    put(f.app / "tie-a", 7)
    put(f.app / 'quote"back\\slash', 5)
    put(f.app / "line\nbreak", 2)
    (f.app / "empty").mkdir(mode=0o700)
    for n in range(20):
        put(f.app / f"n{n:02d}", 1)
    os.link(f.app / "tie-a", f.app / "hard")

    def size(path):
        if path.is_symlink():
            return 0
        if path.is_dir():
            return sum(size(child) for child in path.iterdir())
        return path.stat().st_size

    def oracle(roots):
        found = [(str(child), size(child)) for root in roots for child in root.iterdir()]
        return sorted(found, key=lambda row: (-row[1], row[0].split("/")))

    for scope, roots in (("user", [f.app]), ("project", [store]), ("all", [f.app, store])):
        expected = oracle(roots)
        total = sum(row[1] for row in expected)
        for top, count in ((None, 20), ("0", 0), ("+003", 3), ("18446744073709551615", len(expected))):
            extra = [] if top is None else ["--top", top]
            value = f.report("--scope", scope, *extra)
            assert value["storage"]["bytes"] == total, (scope, top, value["storage"]["bytes"], total)
            assert rows(value) == expected[:count], (scope, top, rows(value))

    # A relative working directory keeps its spelling.
    value = f.report("--scope", "project", "--working-dir", "project with space", cwd=work)
    assert value["working_dir"] == "project with space"
    assert rows(value)[0] == ("project with space/.noko/small", 41), rows(value)

    # Overlapping roots stay separate rows.
    value = f.report("--scope", "all", "--working-dir", str(f.home), "--top", "100")
    assert any(path == f"{f.home}/.noko/nokoapp" for path, _ in rows(value))

    # The last occurrence of each option wins.
    p = f.run("--output", "json", "--output", "text")
    assert p.returncode == 0 and p.stdout.startswith(b"app_root: ")
    p = f.run("--output=text", "--output=json", "--top", "bad", "--top", "0", "--scope", "no", "--scope", "user")
    assert p.returncode == 0 and json.loads(p.stdout)["storage"]["stores"] == [], p.stderr

    # Refused forms print bounded usage and observe nothing.
    secret = "REJECTED-VALUE"
    bad = [["--top", "-1"], ["--top=-1"], ["--top="], ["--top"], ["--top", ""], ["--top", "18446744073709551616"],
           ["--top", secret], ["--scope", secret], ["--output", "yaml"], ["--working-dir"], ["--working-dir="],
           ["--unknown"], ["--unknown=1"], ["extra"], ["--help=1"], ["--top", "--output", "json"], ["-x"]]
    for args in bad:
        p = f.run(*args)
        assert p.returncode == 2 and p.stdout == b"", (args, p.returncode, p.stdout)
        assert p.stderr.startswith(b"noko: error: usage: ") and len(p.stderr) < 200, p.stderr
        assert secret.encode() not in p.stderr
    for flag in ("-h", "--help"):
        p = f.run(flag, env={"HOME": "relative"})
        assert p.returncode == 0 and p.stderr == b"" and p.stdout.startswith(b"Usage: noko doctor storage "), p
    p = f.run(env={"HOME": "relative"})
    assert p.returncode == 1 and p.stdout == b"" and b"unsafe base path" in p.stderr, p

    # Output that cannot be written fails cleanly. The read end is closed before
    # the process starts, so the first write fails deterministically.
    for output in ("text", "json"):
        read_end, write_end = os.pipe()
        os.close(read_end)
        try:
            p = subprocess.run([str(f.binary), "doctor", "storage", "--output", output],
                               env={"HOME": str(f.home), "PATH": str(f.bin)}, cwd=f.project, stdin=subprocess.DEVNULL,
                               stdout=write_end, stderr=subprocess.PIPE, timeout=60)
        finally:
            os.close(write_end)
        assert p.returncode == 1, (output, p.returncode, p.stderr)
        assert p.stderr == b"noko: error: doctor storage: writing the result failed\n", p.stderr

    # The profile doctor keeps its own grammar and help.
    for args in (["doctor", "--help"], ["doctor", "--output", "json"]):
        p = subprocess.run([str(f.binary), *args], env={"HOME": str(f.home)}, cwd=f.project,
                           capture_output=True, timeout=60)
        assert not p.stdout.startswith(b"Usage: noko doctor storage") and b"legacy_riela" not in p.stdout, p.stdout

    # Links are never followed and legacy data is never entered.
    outside = work / "outside"
    put(outside / "big", 50)
    put(f.home / ".riela" / "private-data", data=b"must-not-appear")
    put(f.home / ".riela" / "nest" / ".noko" / "hidden", 9)
    linked = work / "linked-project"
    (linked / ".noko" / "sub").mkdir(parents=True, mode=0o700)
    os.symlink(outside, linked / ".noko" / "live")
    os.symlink(work / "missing", linked / ".noko" / "dangling")
    os.symlink(outside, linked / ".noko" / "sub" / "deeper")
    value = f.report("--scope", "project", "--working-dir", str(linked))
    assert value["storage"]["bytes"] == 0 and len(rows(value)) == 3, value["storage"]
    assert value["legacy_riela_present"] is True and value["legacy_riela_symlink"] is False
    value = f.report("--scope", "project", "--working-dir", str(f.home / ".riela" / "nest"))
    assert value["storage"]["stores"] == [], value["storage"]
    assert "legacy_excluded" in value["diagnostics"]["storage"]["reasons"]
    assert value["diagnostics"]["storage"]["status"] == "refused"
    os.symlink(linked, work / "alias")
    value = f.report("--scope", "project", "--working-dir", str(work / "alias"))
    assert value["storage"]["stores"] == [] and "refused_link" in value["diagnostics"]["storage"]["reasons"]
    (f.home / ".riela").rename(work / "legacy-kept")
    os.symlink(work / "missing", f.home / ".riela")
    value = f.report()
    assert value["legacy_riela_present"] is True and value["legacy_riela_symlink"] is True

    # Unreadable entries stay listed at zero and recover after restoration.
    locked = linked / ".noko" / "sub"
    put(locked / "data", 8)
    locked.chmod(0o000)
    try:
        value = f.report("--scope", "project", "--working-dir", str(linked))
        assert value["storage"]["bytes"] == 0 and (f"{linked}/.noko/sub", 0) in rows(value), value["storage"]
        assert value["diagnostics"]["storage"]["status"] == "partial", value["diagnostics"]
    finally:
        locked.chmod(0o700)
    assert f.report("--scope", "project", "--working-dir", str(linked))["storage"]["bytes"] == 8

    # Config is never called valid without admission.
    config = f.home / ".config" / "noko" / "config.toml"
    put(config, data=b"not = [valid")
    value = f.report()
    assert value["config"]["state"] == "unavailable" and value["config"]["valid"] is False
    assert b"not = [valid" not in f.run().stdout
    value = f.report(env={"XDG_CONFIG_HOME": "relative"})
    assert value["config"]["state"] == "invalid" and value["config"]["valid"] is False
    value = f.report(env={"XDG_CONFIG_HOME": str(work / "nothing")})
    assert value["config"]["state"] == "absent_defaults"
    config.unlink()
    config.mkdir()
    assert f.report()["config"]["state"] == "invalid"

    # Tools are found by metadata only and are never executed.
    marker = work / "executed"
    for name in ("git", "bwrap"):
        put(f.bin / name, data=f"#!/bin/sh\n: > '{marker}'\n".encode(), mode=0o700)
    value = f.report()
    assert value["tools"]["git"] and value["tools"]["bwrap"] and not value["tools"]["docker"]
    assert value["sandbox_backends"] == {"bubblewrap": False, "container": False, "sandbox_exec": False}
    assert not marker.exists()
    assert not any(f.report(env={"PATH": "relative"}, cwd=f.bin)["tools"].values())

    # Package evidence never claims synchronization and no database appears.
    user = f.home / ".noko"
    (user / "packages").mkdir(mode=0o700)
    assert f.report()["package_sync"] == []

    def evidence(*args):
        found = f.report(*args)
        assert all(s["synced"] is False and "noko package sync" in s["hint"] for s in found["package_sync"])
        return [(s["scope"], s["store_root"], s["error"]) for s in found["package_sync"]], found

    put(user / "packages.lock.json", data=b'{"version":1,"packages":{}}')
    found, value = evidence()
    assert found == [("user", str(user), "lockfile is not recognized")], found
    valid = b'{"lockfileVersion":1,"generatedBy":"noko","packages":{}}'
    put(user / "riela-lock.json", data=valid)
    found, value = evidence()
    assert found == [("user", str(user), "synchronization state is unavailable")], found
    for data in (b"{", valid + b" x", b'{"a":1,"a":2}', b"[" * 100):
        put(user / "noko-lock.json", data=data)
        assert evidence()[0][0][2] == "lockfile is corrupt", data
    put(user / "noko-lock.json", data=b'{"lockfileVersion":2,"generatedBy":"noko","packages":{}}')
    assert evidence()[0][0][2] == "lockfile is not recognized"
    with open(user / "noko-lock.json", "wb") as handle:
        handle.truncate((16 << 20) + 1)
    assert evidence()[0][0][2] == "lockfile exceeds the size limit"
    (user / "noko-lock.json").unlink()
    os.symlink(work / "missing", user / "noko-lock.json")
    assert evidence()[0][0][2] == "package state is a dangling link"
    (f.project / ".noko" / "packages").mkdir(mode=0o700)
    put(f.project / "noko-lock.json", data=valid)
    found, _ = evidence("--scope", "project")
    assert found == [("project", str(f.project / ".noko"), "synchronization state is unavailable")], found

    # A registry is never reported as an admitted empty list.
    assert f.report()["diagnostics"]["containers"]["reasons"] == {"absent": 1}
    put(f.app / "containers.toml", data=b"")
    assert f.report()["diagnostics"]["containers"]["status"] == "unavailable"
    (f.app / "containers.toml").chmod(0o644)
    value = f.report()
    assert value["containers"] == [] and value["diagnostics"]["containers"]["reasons"] == {"unsafe": 1}

    assert not list(work.rglob("*.sqlite*")) and not marker.exists()


def main():
    work = Path(sys.argv[1]).resolve()
    work.mkdir(mode=0o700)
    for index, binary in enumerate(sys.argv[2:]):
        check(work / f"case-{index}", Path(binary).resolve())
        print(f"ok: doctor storage CLI {binary}")


if __name__ == "__main__":
    main()
