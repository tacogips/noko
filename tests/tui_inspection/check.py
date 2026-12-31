#!/usr/bin/env python3
"""Headless native inspection against the coordinator's built executable."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import pty
import sqlite3
import stat
import subprocess
import sys
import tempfile
import termios
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
from package_store.cli import package  # noqa: E402
from terminal_control.pty_check import Screen, Terminal  # noqa: E402

APP = Path(".noko/nokoapp")
SENTINEL = b"ghp_synthetic_inspection_secret"
WAIT = 15
START, END = b"\x1b[200~", b"\x1b[201~"


def private(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    return path


def put(path, data):
    path.write_bytes(data.encode() if isinstance(data, str) else data)
    path.chmod(0o600)


def image(root):
    """Hash durable bytes and metadata, including unexpected new paths."""
    rows = []
    for path in sorted(root.rglob("*")):
        info = path.lstat()
        data = None
        if stat.S_ISREG(info.st_mode):
            data = hashlib.sha256(path.read_bytes()).hexdigest()
        elif stat.S_ISLNK(info.st_mode):
            data = os.readlink(path)
        rows.append((str(path.relative_to(root)), info.st_mode, info.st_ino, info.st_mtime_ns, data))
    return hashlib.sha256(json.dumps(rows).encode()).hexdigest()


class Fixture:
    def __init__(self, binary, base, log):
        self.binary, self.base, self.log = binary, private(base), log
        self.home, self.cwd, self.tmp = (private(base / name) for name in ("home", "cwd", "tmp"))
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"}
        self.env.update(dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(self.tmp)))

    def call(self, *args, code=0, data=None, env=None):
        result = subprocess.run([self.binary, *map(str, args)], cwd=self.cwd,
                                env=dict(self.env, **(env or {})), input=data or b"",
                                capture_output=True, timeout=30)
        # Never include captured bytes in evidence or a raised error.
        assert result.returncode == code, (args[:3], code, result.returncode)
        return result.stdout

    def catalog(self):
        root = self.home / APP / "catalog"
        return {"NOKO_CATALOG_CONFIG": str(root / "config"),
                "NOKO_CATALOG_STORE": str(root / "store")}

    @contextmanager
    def session(self, name, *args, env=None, fd=None, inherit=(), separate=False):
        before = image(self.base)
        terminal = Inspection_Terminal(self, args, env or {}, fd, inherit, separate)
        try:
            yield terminal
            assert terminal.proc.returncode is not None, "session was not finished and reaped"
        finally:
            terminal.close()
            after = image(self.base)
            self.log.write(f"{name} exit {terminal.proc.returncode} durable {before} {after}\n")
            self.log.flush()
            assert (terminal.expected_durable or before) == after, f"{name}: inspection changed durable state"


class Inspection_Terminal(Terminal):
    """Existing deterministic cell interpreter, with an isolated cwd and owned fd 3."""

    def __init__(self, fixture, options, extra, quota_fd, inherit, separate):
        self.master, self.slave = pty.openpty()
        self.output = pty.openpty() if separate else None
        self.saved = termios.tcgetattr(self.slave)
        self.screen = Screen(22, 112)
        self.raw = b""
        self.log = fixture.log
        self.expected_durable = None
        self.reading = self.output[0] if separate else self.master
        out = self.output[1] if separate else self.slave
        self.size(22, 112)
        argv = [str(fixture.binary), "tui", "--inspect", *map(str, options)]
        passing = list(inherit)
        if quota_fd is not None:
            # Copy the explicitly inherited pipe to its protocol descriptor.
            # Exec replaces this shim, so the PTY driver still owns one child.
            shim = ("import os,sys; f=int(sys.argv[1]); os.dup2(f,3,inheritable=True); "
                    "os.close(f) if f!=3 else None; os.execv(sys.argv[2],sys.argv[2:])")
            argv = [sys.executable, "-IBc", shim, str(quota_fd), *argv]
            passing.append(quota_fd)
        try:
            self.proc = subprocess.Popen(argv, stdin=self.slave, stdout=out, stderr=subprocess.PIPE,
                                         env=dict(fixture.env, **extra), cwd=fixture.cwd, pass_fds=tuple(passing))
        except BaseException:
            for handle in [self.master, self.slave, *(self.output or ())]:
                os.close(handle)
            raise

    def rows(self):
        return [self.screen.row(i).rstrip() for i in range(self.screen.rows)]

    def shows(self, word, *, exact_row=False):
        def matches(_):
            if exact_row:
                return any(row[2:] == word for row in self.rows()
                           if row.startswith(("> ", "  ")))
            return any(word in row for row in self.rows())

        try:
            self.until(matches, word, WAIT)
        except AssertionError:
            raise AssertionError(f"missing expected visible text {word!r}") from None
        self.log.write(f"cell matched {word!r}\n")

    def choose(self, word):
        """Select a stable row by the production filter, then open by keyboard."""
        self.send(b"/" + word.encode() + b"\r")
        self.shows("Filter " + word)
        try:
            self.until(lambda _: any(row.startswith("> ") and word in row for row in self.rows()), word, WAIT)
        except AssertionError:
            raise AssertionError(f"could not select expected row {word!r}") from None
        self.send(b"\r")

    def open_pane(self, index, heading):
        self.shows("Noko   Inspection")
        self.send(b"j" * index + b"\r")
        self.shows("Noko   " + heading)

    def finish(self, code=0, seconds=WAIT):
        until = time.monotonic() + seconds
        while self.proc.poll() is None:
            assert time.monotonic() < until, "inspection did not terminate"
            self.drain(0.03)
        self.drain(0.05)
        assert self.proc.returncode == code, ("inspection exit", code, self.proc.returncode)
        diagnostic = self.proc.stderr.read()
        assert diagnostic == (b"" if code == 0 else b"noko tui: inspection terminal or cleanup failed\n")
        assert termios.tcgetattr(self.slave) == self.saved, "terminal attributes were not restored"
        assert SENTINEL not in self.raw and SENTINEL not in diagnostic, "inspection exposed a private payload"
        if code == 0:
            modes = [b"\x1b[?1049h", b"\x1b[?2004h", b"\x1b[?2004l", b"\x1b[?1049l"]
            indices = [self.raw.index(mode) for mode in modes]
            assert indices == sorted(indices) and all(self.raw.count(mode) == 1 for mode in modes)
        self.log.write(f"terminal restored exit={code}\n")

    def quit(self):
        self.send(b"q")
        self.finish()


def plan(name, text):
    return {"format": "noko-plan-1", "id": name, "entryStepId": "seed",
            "nodes": [{"id": "n", "kind": "literal", "text": text}, {"id": "m", "kind": "pass"}],
            "steps": [{"id": "seed", "nodeId": "n"}, {"id": "next", "nodeId": "m"}],
            "transitions": [{"fromStepId": "seed", "target": {"kind": "local", "toStepId": "next"}}]}


def register(f, name, value):
    path = f.cwd / "definition.json"
    put(path, json.dumps(plan(name, value)))
    f.call("workflow", "register", path.name)


def update(f, name, value):
    path = f.cwd / "definition.json"
    put(path, json.dumps(plan(name, value)))
    f.call("workflow", "update", name, path.name)


def workflow_cases(f, other):
    register(f, "history", "first")
    f.call("run", "history")
    for i in range(2, 104):
        update(f, "history", f"version-{i}")
    register(other, "history", "explicit")
    update(other, "history", "second explicit")
    expected = json.loads(f.call("workflow", "versions", "history", "--output", "json", env=f.catalog()))["snapshots"]
    assert len(expected) == 100 and expected[0]["current"] is True
    assert expected[-1]["snapshotId"] == "4"
    older = json.loads(f.call("workflow", "versions", "history", "--before-snapshot", 4,
                              "--output", "json", env=f.catalog()))["snapshots"]
    assert [row["snapshotId"] for row in older] == ["3", "2", "1"]
    for a, b, want in ((103, 103, True), (103, 102, False)):
        result = json.loads(f.call("workflow", "version", "diff", "history", a, b,
                                   "--output", "json", env=f.catalog()))
        assert result["equal"] is want

    with f.session("HOME visibility, history, More, equal and unequal") as ui:
        ui.open_pane(5, "Workflows")
        ui.choose("history")
        ui.shows("Current version 103")
        ui.choose("Versions")
        ui.shows("Version 103  current")
        # Filtering keeps the More row reachable beyond the visible region.
        ui.send(b"/no matching version\r")
        ui.shows("More versions")
        ui.send(b"\r")
        ui.shows("No matching rows")
        ui.shows("Filter no matching version")
        ui.send(b"/\r")
        for row in older:
            ui.shows(f'Version {row["snapshotId"]}', exact_row=True)
        assert all("Filter no matching version" not in row and "More versions" not in row for row in ui.rows())
        ui.send(b"b")
        ui.choose("Compare versions")
        ui.choose("From version 103")
        ui.choose("To version 103")
        ui.shows("Version 103 and version 103  equal")
        ui.send(b"b")
        ui.choose("To version 102")
        ui.shows("Version 103 and version 102  unequal")
        ui.quit()

    with f.session("explicit catalog shadows HOME", env=other.catalog()) as ui:
        ui.open_pane(5, "Workflows")
        ui.choose("history")
        ui.shows("Explicit workflow catalog")
        ui.shows("Current version 2")
        ui.quit()

    config, store = [os.open(path, os.O_RDONLY | os.O_DIRECTORY) for path in other.catalog().values()]
    try:
        desc = {"NOKO_CATALOG_CONFIG_FD": str(config), "NOKO_CATALOG_STORE_FD": str(store)}
        with f.session("inherited catalog descriptors shadow HOME", env=desc, inherit=(config, store)) as ui:
            ui.open_pane(5, "Workflows")
            ui.choose("history")
            ui.shows("Current version 2")
            ui.quit()
        mixed = {"NOKO_CATALOG_CONFIG_FD": str(config), "NOKO_CATALOG_STORE": other.catalog()["NOKO_CATALOG_STORE"]}
        for invalid in (mixed, {"NOKO_CATALOG_CONFIG": ""}, {"NOKO_CATALOG_STORE": str(f.base)}):
            with f.session("invalid explicit selector refuses HOME fallback", env=invalid, inherit=(config,)) as ui:
                ui.open_pane(5, "Workflows")
                ui.shows("Read refused")
                assert all("history" not in row for row in ui.rows())
                ui.quit()
    finally:
        os.close(config)
        os.close(store)


    # A package/project collision shares the same ID but never becomes user
    # history. Expose one otherwise visible package to check its detail.
    source = f.base / "package-only"
    package(source, "local-package", plan("package-only", "local"))
    f.call("package", "install", source, "--scope", "project")
    with f.session("package detail stays in project provenance") as ui:
        ui.open_pane(5, "Workflows")
        ui.choose("package-only")
        ui.shows("Project package")
        ui.shows("User version history unavailable")
        ui.quit()
    source = f.base / "collision"
    package(source, "collision-package", plan("history", "collision"))
    f.call("package", "install", source, "--scope", "project")
    with f.session("workflow collision refuses all detail") as ui:
        ui.open_pane(5, "Workflows")
        ui.shows("Read refused")
        assert all("Current version" not in row for row in ui.rows())
        ui.quit()

    with other.session("workflow revision replaced while a comparison is open") as ui:
        ui.open_pane(5, "Workflows")
        ui.choose("history")
        ui.choose("Compare versions")
        ui.choose("From version 2")
        ui.choose("To version 1")
        ui.shows("Version 2 and version 1  unequal")
        update(other, "history", "version three from a separate writer")
        ui.expected_durable = image(other.base)
        ui.send(b"r")
        ui.shows("Selection changed")
        assert all("unequal" not in row and "Current version" not in row for row in ui.rows())
        ui.send(b"r")
        ui.choose("history")
        ui.shows("Current version 3")
        ui.quit()


def seed_drones(f):
    root = private(f.home / APP / "drones")
    database = root / "drones.db"
    with sqlite3.connect(database) as conn:
        conn.executescript("""
            PRAGMA application_id=1313752132;
            PRAGMA user_version=2;
            CREATE TABLE drones(id TEXT PRIMARY KEY, topic TEXT NOT NULL, working_dir TEXT NOT NULL,
            model TEXT NOT NULL, reason TEXT NOT NULL, detail TEXT NOT NULL, usage TEXT NOT NULL,
            created_at TEXT NOT NULL, updated_at TEXT NOT NULL, agent INTEGER NOT NULL, access_level INTEGER NOT NULL,
            access_source INTEGER NOT NULL, state INTEGER NOT NULL, cancel_requested INTEGER NOT NULL,
            events INTEGER NOT NULL, elapsed_ms INTEGER NOT NULL, answer_total INTEGER NOT NULL,
            started_ms INTEGER NOT NULL, deadline_ms INTEGER NOT NULL, text TEXT NOT NULL, executable TEXT NOT NULL,
            home TEXT NOT NULL, answer BLOB NOT NULL) STRICT;
            CREATE TABLE launch_evidence(id TEXT PRIMARY KEY REFERENCES drones(id), grant BLOB NOT NULL) STRICT;
        """)
        for suffix, state, cancelled in (("100", 2, 0), ("200", 6, 1)):
            ident = "01950000-0000-7000-8000-000000000" + suffix
            conn.execute("INSERT INTO drones VALUES(" + ",".join(["?"] * 23) + ")",
                         (ident, "topic:fixture", str(f.cwd), "", "", SENTINEL.decode(), "",
                          "2026-01-01T00:00:00.000Z", "2026-01-01T00:00:00.000Z", 0, 0, 0,
                          state, cancelled, 7, 10, 0, 100, 300, SENTINEL.decode(), "", "", b""))
    database.chmod(0o600)


def activity_cases(f):
    seed_drones(f)
    with f.session("standalone active and cancelled drones") as ui:
        ui.open_pane(1, "Activity")
        ui.choose("HOME drones")
        ui.shows("Running  events 7")
        ui.shows("Cancelled  events 7")
        ui.choose("Cancelled")
        ui.shows("Cancellation requested true  events 7  deadline 300")
        ui.shows("Step journal unavailable for standalone drone")
        ui.quit()
    with f.session("run graph, phase and allowed event tail") as ui:
        ui.open_pane(1, "Activity")
        ui.choose("HOME run steps")
        ui.choose("Run 1")
        ui.shows("journal revision")
        ui.choose("Step next")
        ui.shows("Depends on seed")
        ui.shows("phase Done")
        ui.shows("Event")
        ui.quit()

    # A directory-only reservation cannot invent a graph or consult the catalog.
    private(f.home / APP / "runs" / "9")
    with f.session("unrecorded run") as ui:
        ui.open_pane(1, "Activity")
        ui.choose("HOME run steps")
        ui.choose("Run 9")
        ui.shows("Journal and dependencies unavailable")
        ui.quit()
    frozen = f.home / APP / "runs/1/h-0000000000000001/source"
    hidden = frozen.with_name("source-away")
    frozen.rename(hidden)
    try:
        with f.session("missing frozen graph does not fall through to current catalog") as ui:
            ui.open_pane(1, "Activity")
            ui.choose("HOME run steps")
            ui.choose("Run 1")
            ui.shows("Frozen plan unavailable; dependencies unavailable")
            ui.quit()
    finally:
        hidden.rename(frozen)
    receipt = f.home / APP / "runs/1/h-0000000000000001/receipt"
    assert receipt.is_file()
    put(receipt, SENTINEL)
    with f.session("malformed run receipt refuses step detail") as ui:
        ui.open_pane(1, "Activity")
        ui.choose("HOME run steps")
        ui.choose("Run 1")
        ui.shows("Read refused")
        assert all("Depends on" not in row for row in ui.rows())
        ui.quit()


def mesh_quota_cases(f):
    root = private(f.base / "mesh-root")
    env = {"NOKO_MESH_ROOT": str(root)}
    f.call("mesh", "init", "--env-id", "local", "--role", "main",
           "--tailscale-socket", "/synthetic/tailscaled.sock", env=env)
    f.call("mesh", "peer", "add", "remote", "--peer-id", "nodekey:fixture",
           "--role", "sub", "--addr", "100.64.0.2:4444", env=env)
    data = {"node_id": "remote", "role": "sub", "cpu_utilization": 0.5, "memory_free_mib": 256,
            "disk_free_mib": 1024, "active_drones": 3, "max_drones": 8, "delegatable_tags": [],
            "capability_tags": [], "toolchains": [], "ai_quotas": [], "workflow_catalog_digest": "synthetic",
            "active_tasks": [], "epoch": 7}
    with sqlite3.connect(root / "mesh" / "mesh.sqlite") as conn:
        conn.execute("INSERT INTO telemetry_cache VALUES(?,?,?)",
                     ("remote", json.dumps(data), time.time_ns() // 1_000_000))
    oracle = json.loads(f.call("mesh", "telemetry", "remote", "--output", "json", env=env))
    assert oracle["telemetry"][0]["telemetry"]["memory_free_mib"] == 256
    with f.session("mesh typed telemetry", env=env) as ui:
        ui.open_pane(0, "Agents and mesh")
        ui.choose("remote")
        ui.shows("memory free 256 MiB")
        ui.shows("Drone slots 3/8")
        ui.quit()
    alias = f.base / "unsafe-mesh-alias"
    alias.symlink_to(root, target_is_directory=True)
    with f.session("mesh refuses an unsafe alternate root", env={"NOKO_MESH_ROOT": str(alias)}) as ui:
        ui.open_pane(0, "Agents and mesh")
        ui.shows("Mesh read refused")
        assert all("remote" not in row for row in ui.rows())
        ui.quit()
    past = time.time_ns() // 1_000_000 - 360_000
    stale = json.dumps({"observed_ms": past, "primary": {"used_percent": 25, "window_minutes": 300}}).encode()
    for label, route, source, data, expected in (
        ("quota zero", "claude", "oauth", b'{"five_hour":{"utilization":0}}', "used 0"),
        ("quota stale", "codex", "session", stale, "session  stale"),
        ("quota oversize", "claude", "oauth", b"x" * 65537, "oversize"),
        ("quit while quota pipe is blocked", "claude", "oauth", None, None),
    ):
        read, write = os.pipe()
        try:
            os.set_blocking(write, False)
            with f.session(label, "--quota-fd", "3", "--route", route, "--source", source,
                           env=env, fd=read) as ui:
                os.close(read)
                read = None
                ui.open_pane(0, "Agents and mesh")
                ui.choose("Quota sample")
                if data is not None:
                    until = time.monotonic() + WAIT
                    rest = memoryview(data)
                    while rest:
                        assert time.monotonic() < until, "quota write did not complete"
                        try:
                            rest = rest[os.write(write, rest):]
                        except BlockingIOError:
                            ui.drain(0.02)
                    os.close(write)
                    write = None
                    ui.shows(expected)
                else:
                    ui.shows("Reading")
                ui.quit()
        finally:
            for fd in (read, write):
                if fd is not None:
                    os.close(fd)


def plugins_settings_work(f):
    for name in ("enabled-fixture", "denied-fixture"):
        source = private(f.base / name)
        put(source / "noko-plugin.toml", f"id='{name}'\nname='Fixture'\nversion='1.0.0'\n[[actions]]\nname='read'\n")
        f.call("plugin", "install", source, "--scope", "user")
    f.call("plugin", "disable", "denied-fixture", "--scope", "user")
    log = private(f.home / ".noko/plugins/logs/enabled-fixture") / "plugin.jsonl"
    put(log, (json.dumps({"payload": SENTINEL.decode()}) + "\n") * 58)
    oracle = f.call("plugin", "log", "enabled-fixture", "--scope", "user")
    assert oracle.splitlines() == [b"[redacted]"] * 58
    with f.session("plugin manifest and bounded scrubbed log") as ui:
        ui.open_pane(2, "Plugins")
        ui.choose("HOME plugins")
        ui.shows("denied-fixture  1.0.0  disabled")
        ui.choose("enabled-fixture")
        ui.shows("Action  read")
        ui.shows("Validated log  58 lines")
        ui.shows("Truncated")
        ui.quit()

    for malformed in (False, True):
        if malformed:
            denied_log = private(log.parent.parent / "denied-fixture") / "plugin.jsonl"
            put(denied_log, b"not a JSON object " + SENTINEL + b"\n")
        with f.session("plugin withheld malformed log" if malformed else "plugin log absent") as ui:
            ui.open_pane(2, "Plugins")
            ui.choose("HOME plugins")
            ui.choose("denied-fixture")
            ui.shows("Log withheld")
            ui.quit()

    profiles = private(f.base / "profiles")
    f.call("config", "init", "--profile-dir", profiles, "--profile", "default")
    generation = private(profiles / ".g-0000000000000002")
    member = private(generation / "second")
    put(member / "settings", "format=1\nrevision=1\n")
    put(profiles / ".profiles", "format=noko-profiles-1\nrevision=3\nactive=second\n"
                                "profile=default 0000000000000000\nprofile=second 0000000000000002\n")
    with f.session("switched settings catalog", "--profile-dir", profiles) as ui:
        ui.open_pane(3, "Settings")
        ui.shows("Active profile second  selection revision 3")
        ui.choose("second  generation")
        ui.shows("settings revision 1")
        ui.shows("Observed server status  unavailable")
        ui.quit()

    board = private(f.base / "board")
    topic = ("--store", board, "--topic", "topic:fixture")
    def edit(revision, verb, *fields):
        return json.loads(f.call("work", verb, *topic, "--profile", "local", "--target", "local",
                                 "--operation", f"noko.work.{verb}", "--write", "--expected", revision, "--json", *fields))

    edit(0, "register")
    parent = edit(1, "create", "project", "Parent fixture")["task"]
    edit(2, "create", "task", "Child fixture", parent)
    # Published Work CLI is the independent hierarchy oracle.
    found = json.loads(f.call("work", "tree", *topic, "--json", parent, "8"))
    assert [row["title"] for row in found["view"]["nodes"]] == ["Parent fixture", "Child fixture"]
    with f.session("explicit task hierarchy", "--board", board, "--topic", "topic:fixture") as ui:
        ui.open_pane(4, "Tasks and knowledge")
        ui.choose("Explicit board")
        ui.shows("Child fixture")
        ui.choose("Child fixture")
        ui.shows(f"Primary parent {parent}")
        ui.quit()

    f.call("knowledge", "add", "--library", "local", "--notebook", "fixture", "--topic", "separate", "--stdin",
           data=b"# Wide \xe6\x9d\xb1\xe4\xba\xac e\xcc\x81\n\nvisible note " + SENTINEL + b"\n")
    with f.session("HOME note, wide cells and paste filter", "--board", board, "--topic", "topic:fixture") as ui:
        ui.open_pane(4, "Tasks and knowledge")
        ui.choose("HOME notes")
        ui.shows("Wide 東京")
        ui.send(b"/" + START + "東京".encode() + END + b"\r")
        ui.shows("Filter 東京")
        ui.resize(16, 76)
        ui.send(b"\r")
        ui.shows("visible note [REDACTED]")
        ui.quit()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--noko", type=Path, required=True)
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()
    binary = args.noko.resolve(strict=True)
    build_root = subprocess.run([sys.executable, "-B", ROOT / "scripts/odin_paths.py"],
                                cwd=ROOT, capture_output=True, text=True, check=True, timeout=10)
    parent = Path(build_root.stdout.strip())
    evidence = args.evidence.resolve() if args.evidence else Path(tempfile.mkdtemp(prefix="tui-inspect-evidence.", dir=parent))
    private(evidence)
    report = evidence / "offline.log"
    print(f"inspection evidence {report}", flush=True)
    with report.open("x", encoding="utf-8") as log:
        commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True, timeout=10).strip()
        log.write(f"commit {commit}\nexecutable sha256 {hashlib.sha256(binary.read_bytes()).hexdigest()}\n")
        status = 1
        try:
            with tempfile.TemporaryDirectory(prefix="run.", dir=parent) as work:
                root = Path(work)
                f, other, empty = (Fixture(binary, root / name, log) for name in ("main", "explicit", "empty"))
                assert b"noko tui --inspect" in empty.call("tui", "--inspect", "--help")
                empty.call("tui", "--inspect", code=1)
                for invalid in (("--board", "/unopened"), ("--quota-fd", "0"), ("--write", "yes")):
                    empty.call("tui", "--inspect", *invalid, code=2)
                with empty.session("absent catalog read creates nothing") as ui:
                    ui.open_pane(5, "Workflows")
                    ui.shows("Empty")
                    ui.quit()
                incomplete = Fixture(binary, root / "incomplete", log)
                app = private(private(incomplete.home / APP.parent) / APP.name)
                partial = private(private(app / "catalog") / "store")
                put(partial / "catalog.sqlite", b"partial synthetic catalog")
                with incomplete.session("incomplete default catalog") as ui:
                    ui.open_pane(5, "Workflows")
                    ui.shows("Read refused")
                    ui.quit()
                workflow_cases(f, other)
                with empty.session("output hangup restores independent input", separate=True) as ui:
                    ui.shows("Noko   Inspection")
                    os.close(ui.reading)
                    ui.reading = None
                    ui.send(b"j")
                    ui.finish(1)
                activity_cases(f)
                mesh_quota_cases(f)
                plugins_settings_work(f)
            status = 0
        finally:
            log.write(f"exit {status}\n")
    return status


if __name__ == "__main__":
    raise SystemExit(main())
