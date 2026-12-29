"""Real-binary acceptance of the package store verbs.

Usage: python -B cli.py DEBUG_NOKO SPEED_NOKO

Package fixtures and digests come from the independent encoders of the package
contract checks. Every file lives below a private directory of RAVEN_RUN_DIR.
Agent turns use the existing offline scripted Claude fixture.
"""
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SHARED = ROOT / "tests" / "local_package_contracts" / "cli.py"
SPEC = importlib.util.spec_from_file_location("package_contracts", SHARED)
contracts = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(contracts)
check, compact, write, inventory = contracts.check, contracts.compact, contracts.write, contracts.inventory

ROUTES = (("package",), ("workflow", "package"))
HINT = "package: package store not synced to database; run 'noko package sync'\n"
FORMAT = "noko-pkg-sha256-v1"
URL = "https://github.com/owner/repo"
# Outside the GitHub grammar: the shipped binary must never reach the network here.
BAD_URL = "https://github.com/owner/repo/tree/main"


PROCESS_LIMIT = 1800

def literal(workflow_id, text="go"):
    return {"format": "noko-local-v1", "id": workflow_id, "entryStepId": "s",
            "nodes": [{"id": "n", "kind": "literal", "text": text}],
            "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}


AGENT = {
    "format": "noko-local-v1", "id": "agent", "entryStepId": "start",
    "nodes": [{"id": "askn", "kind": "literal", "text": "ask"}, {"id": "ag", "kind": "agent"}],
    "steps": [{"id": "start", "nodeId": "askn"}, {"id": "a", "nodeId": "ag"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}}],
}


def package(path, name, definition, version="1.0.0", dependencies=()):
    """Write one package directory and return its pinned digest."""
    if path.exists():
        shutil.rmtree(path)
    files = [("workflow.json", 0, compact(definition).encode())]
    manifest = {"name": name, "version": version, "workflowDirectory": "."}
    if dependencies:
        manifest["dependencies"] = list(dependencies)
    digest = contracts.package_digest(manifest, files)
    manifest["integrity"] = {"algorithm": "sha256", "format": FORMAT, "digest": digest}
    write(path / "workflow.json", files[0][2])
    write(path / "noko-package.json", compact(manifest))
    return digest


class Host:
    def __init__(self, binary, route, base):
        self.binary, self.route = binary, route
        self.home, self.project, self.sources, self.temporary = (
            base / n for n in ("home", "project", "sources", "tmp"))
        for directory in (self.home, self.project, self.sources, self.temporary):
            directory.mkdir(parents=True)
        self.base = base
        self.database = self.home / ".noko" / "noko.db"
        self.store = self.project / ".noko" / "packages"
        self.lockfile = self.project / "noko-lock.json"

    def run(self, *args, cwd=None, **extra_env):
        env = {"HOME": str(self.home), "TMPDIR": str(self.temporary), "TMP": str(self.temporary),
               "TEMP": str(self.temporary), "PATH": "/usr/bin:/bin"}
        env.update(extra_env)
        done = subprocess.run([self.binary, *self.route, *args], cwd=cwd or self.project, env=env,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        return done.returncode, done.stdout.decode(), done.stderr.decode()

    def ok(self, *args, out=None):
        code, stdout, stderr = self.run(*args)
        check(code == 0 and stderr == "", f"{self.route} {args}: exit {code} {stderr!r}")
        if out is not None:
            check(stdout == out, f"{self.route} {args}: stdout {stdout!r} != {out!r}")
        return stdout

    def refused(self, message, *args):
        """A refusal leaves the store, lockfile and database exactly as before."""
        before = self.state()
        code, stdout, stderr = self.run(*args)
        check((code, stdout, stderr) == (1, "", f"package: {message}\n"),
              f"{self.route} {args}: exit {code} {stdout!r} {stderr!r}, wanted {message!r}")
        check(self.state() == before, f"{args}: a refusal wrote something")

    def state(self):
        lock = self.lockfile.read_bytes() if self.lockfile.exists() else None
        legacy = self.project / "riela-lock.json"
        return lock, legacy.read_bytes() if legacy.exists() else None, inventory(self.store) if self.store.exists() else None, self.rows()

    def rows(self):
        if not self.database.exists():
            return None
        db = sqlite3.connect(f"file:{self.database}?mode=ro", uri=True)
        try:
            return (db.execute("select * from package_sync_state order by 1, 2").fetchall(),
                    db.execute("select * from package_workflows order by 1, 2, 3, 5").fetchall())
        finally:
            db.close()

    def workflows(self):
        rows = self.rows()
        return sorted((r[2], r[4]) for r in rows[1]) if rows else []

    def locked(self):
        return json.loads(self.lockfile.read_text())["packages"]


def usage(host):
    for args in (("install",), ("remove",), ("sync", "extra"), ("run",), ("ci", "--bogus"),
                 ("update", "a", "--output", "table"), ("sync", "--authorize-registry"),
                 ("install", "demo", "--authorize-registry=true"),
                 ("ci", "demo", "--authorize-registry", "--authorize-registry")):
        code, stdout, stderr = host.run(*args)
        check(code == 2 and stdout == "" and stderr.startswith("package: "), f"usage {args}: {code} {stderr!r}")
    for args in (("install", "demo"), ("ci",), ("install", "https://github.com/owner/repo"),
                 ("update", "demo", "--local-path", "other")):
        host.refused("registry acquisition requires a named package and an authorized registry",
                     *args, "--authorize-registry")
    for grant in ("--authorize-registry", "--authorize-registry=true"):
        check(host.ok("ci", grant, "--bad", "--help").startswith("Usage: noko package install"),
              "release grant help wins")
    host.ok("sync", out="no package stores found to sync\n")
    host.ok("sync", "--output", "json", out='{"ok":true,"scopes":[]}\n')
    host.refused("scope must be user, project, or all", "sync", "--scope", "global")
    check(not host.database.exists() and not host.store.exists(), "nothing was created")


def install(host):
    """Registry, dependency, overwrite, archive and no-dependency installs."""
    registry = host.sources / "registry"
    app = package(registry / "app", "app", literal("app"), dependencies=("lib",))
    lib = package(registry / "lib", "lib", literal("lib-flow"))
    write(registry / "registry-index.json", compact(
        {"packages": [{"name": "app", "directory": "app"}, {"name": "lib", "directory": "lib"}]}))
    host.refused("missing dependency: lib", "install", str(registry / "app"))
    host.refused("invalid GitHub package URL", "install", BAD_URL)
    host.ok("install", "app", "--registry-local-path", str(registry),
            out=f"installed lib 1.0.0 {lib}\ninstalled app 1.0.0 {app}\n")
    # The existing list verb admits the lockfile, receipts and trees.
    host.ok("list", out="app\t1.0.0\nlib\t1.0.0\n")
    check(host.workflows() == [("app", "app"), ("lib", "lib-flow")], "installed workflows are synced")
    check(host.locked()["app"]["integrity"]["digest"] == app, "locked pin")
    for name in ("app", "lib"):
        receipt = host.store / ".pkg-admissions" / f"{name}.json"
        check(receipt.stat().st_mode & 0o777 == 0o600, "private receipt")
    check(not (host.store / ".pkg-txn.json").exists(), "journal cleared")

    host.refused("package app is already installed; use --overwrite",
                 "install", "app", "--registry-local-path", str(registry))
    untouched = inventory(host.store / "lib")
    host.ok("install", "app", "--registry-local-path", str(registry), "--overwrite",
            out=f"installed app 1.0.0 {app}\n")
    check(inventory(host.store / "lib") == untouched, "a satisfied dependency is not rewritten")

    journal = host.store / ".pkg-txn.json"
    write(journal, b"{}", 0o600)
    for args in (("install", str(registry / "lib"), "--overwrite"), ("remove", "app"), ("ci",),
                 ("sync",), ("run", "app"), ("update", "app")):
        host.refused("package store has an interrupted transaction", *args)
    journal.unlink()
    return registry, app, lib


def unregistered_collisions(host):
    """A new root or dependency must not replace an unrelated object."""
    seed = host.sources / "seed"
    package(seed, "seed", literal("seed"))
    host.ok("install", str(seed))
    registry = host.sources / "collision-registry"
    package(registry / "app", "app", literal("app"), dependencies=("lib",))
    package(registry / "lib", "lib", literal("lib"))
    write(registry / "registry-index.json", compact(
        {"packages": [{"name": n, "directory": n} for n in ("app", "lib")]}))
    args = ("install", "app", "--registry-local-path", str(registry), "--overwrite")
    for key, receipt in (("app", False), ("lib", False), ("lib", True)):
        path = host.store / ".pkg-admissions" / "lib.json" if receipt else host.store / key / "nested" / "sentinel"
        write(path, b"foreign sentinel")
        identity = path.stat().st_ino
        host.refused("package destination is already occupied", *args)
        check(path.read_bytes() == b"foreign sentinel" and path.stat().st_ino == identity,
              f"collision at {path} changed")
        if receipt:
            path.unlink()
        else:
            shutil.rmtree(host.store / key)


def pins(host, registry):
    """ci replays exact pins and refuses anything else."""
    saved = host.lockfile.read_bytes()
    shutil.rmtree(host.store / "lib")
    code, stdout, stderr = host.run("install", "--locked")
    check(code == 0 and stderr == "" and "replayed lib 1.0.0" in stdout, f"locked install: {code} {stderr!r}")
    check(host.lockfile.read_bytes() == saved, "replay keeps the exact pins")
    host.ok("list", out="app\t1.0.0\nlib\t1.0.0\n")

    host.refused("package ci lock mismatch for app", "ci", "app", "--source", str(registry / "lib"))
    host.refused("package ci lock mismatch for app", "ci", "app", "--local-path", str(host.sources / "other"))
    package(registry / "lib", "lib", literal("lib-flow", "changed"))
    host.refused("package ci lock mismatch for lib", "ci")
    package(registry / "lib", "lib", literal("lib-flow"))

    write(host.lockfile, saved[:-7])
    for args in (("ci",), ("remove", "app"), ("sync", "--scope", "project"), ("run", "app"), ("update", "app")):
        host.refused("malformed lockfile", *args)
    write(host.lockfile, saved)


def changes(host, registry, app):
    """update, sync and installed run."""
    newer = package(registry / "app", "app", literal("app", "newer"), version="1.1.0", dependencies=("lib",))
    before = host.state()
    host.ok("update", "app", "--dry-run", out=f"would update app 1.1.0 {newer}\n")
    check(host.state() == before, "dry run writes nothing")
    planned = json.loads(host.ok("update", "app", "--dry-run", "--output", "json"))
    check(planned == {"command": "update", "dryRun": True,
                      "packages": [{"name": "app", "version": "1.1.0", "digest": newer}]}, f"json plan: {planned}")
    host.ok("update", "app", out=f"updated app 1.1.0 {newer}\n")
    check(host.locked()["app"]["version"] == "1.1.0" and newer != app, "updated pin")
    host.refused("package ghost is not installed", "update", "ghost")

    text = host.ok("sync", "--scope", "project")
    check(text == f"synced project ({host.store}): packages=2 inserted=0 updated=0 unchanged=2 pruned=0\n",
          f"sync after update is already current: {text!r}")
    host.database.unlink()
    host.refused(HINT[len("package: "):-1], "run", "app")
    report = json.loads(host.ok("sync", "--output", "json"))
    check(report["ok"] and [(s["scope"], s["inserted"]) for s in report["scopes"]] == [("project", 2)],
          f"rebuild from the verified store: {report}")
    first = host.rows()
    host.ok("sync")
    check(host.rows() == first and first[0][0][3] == 1, "a repeated sync rewrites nothing")

    definition = compact(literal("app", "newer")).encode()
    done = json.loads(host.ok("run", "app"))
    check(done["terminal"]["cause"] == "succeeded", f"installed run: {done['terminal']}")
    check(done["definition"] == hashlib.sha256(definition).hexdigest(), "the synced bytes ran")
    chosen = host.base / "chosen-runs"
    host.ok("run", "app", "--store", str(chosen))
    check(chosen.is_dir() and any(chosen.iterdir()), "the named run store holds the run")

    locked = json.loads(host.lockfile.read_text())
    locked["generatedBy"] = "another-writer"
    saved = host.lockfile.read_bytes()
    write(host.lockfile, compact(locked))
    host.refused(HINT[len("package: "):-1], "run", "app")
    write(host.lockfile, saved)

    installed = host.store / "lib" / "workflow.json"
    original = installed.read_bytes()
    write(installed, compact(literal("lib-flow", "tampered")))
    host.refused("package digest mismatch", "sync", "--scope", "project")
    code, stdout, stderr = host.run("sync", "--scope", "project", "--output", "json")
    failure = {"ok": False, "error": {"scope": "project", "reason": "package digest mismatch"}}
    check(code == 1 and stderr == "" and json.loads(stdout) == failure, f"json failure: {code} {stdout!r}")
    host.refused("package digest mismatch", "checkout", "lib")
    check(not (host.project / "lib").exists(), "a damaged package is not copied")
    write(installed, original)


def contents(root):
    """Names, modes and bytes. A restored tree may have new times and inodes."""
    return [(entry[0], entry[1], entry[5]) for entry in inventory(root)]


def busy_and_rollback(host, registry):
    """A held guard refuses, and a failed commit restores the previous store."""
    with open(host.store / ".packages.lock", "rb+") as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        for args in (("install", str(registry / "lib"), "--overwrite"), ("remove", "app"), ("ci",),
                     ("update", "app"), ("sync",), ("run", "app")):
            host.refused("package store is busy", *args)

    package(registry / "app", "app", literal("app", "latest"), version="1.2.0", dependencies=("lib",))
    saved, rows, tree = host.lockfile.read_bytes(), host.rows(), contents(host.store)
    # A read-only lock root lets the trees be replaced and then fails the lockfile.
    host.project.chmod(0o500)
    try:
        for args in (("update", "app"), ("remove", "app")):
            code, stdout, stderr = host.run(*args)
            check((code, stdout, stderr) == (1, "", "package: writing the lockfile failed\n"),
                  f"failed commit {args}: {code} {stdout!r} {stderr!r}")
            check(contents(host.store) == tree, f"{args}: trees and receipts are restored")
            check(host.lockfile.read_bytes() == saved and host.rows() == rows, f"{args}: pins and rows kept")
    finally:
        host.project.chmod(0o755)
    host.ok("list", out="app\t1.1.0\nlib\t1.0.0\n")
    host.ok("run", "app")


def copies_and_removal(host):
    before = host.state()
    copy = host.project / "app"
    host.ok("checkout", "app", out=f"checked out app to {copy}\n")
    check((copy / "workflow.json").read_bytes() == (host.store / "app" / "workflow.json").read_bytes(), "copied")
    host.refused("destination exists; use --overwrite", "checkout", "app")
    write(copy / "local.txt", b"edit")
    host.ok("checkout", "app", "--overwrite", out=f"checked out app to {copy}\n")
    check(not (copy / "local.txt").exists(), "overwrite replaces the destination")
    check(host.state() == before, "checkout does not touch the store")
    host.refused("unsafe checkout destination", "checkout", "app", "--destination", str(host.store / "x"))
    host.refused("invalid GitHub package URL", "checkout", BAD_URL)
    shutil.rmtree(copy)

    host.refused("package lib is required by another installed package", "remove", "lib")
    host.refused("package ghost is not installed", "remove", "ghost")
    host.ok("remove", "app")
    check(host.workflows() == [("lib", "lib-flow")] and not (host.store / "app").exists(), "pruned")
    check(not (host.store / ".pkg-admissions" / "app.json").exists(), "receipt removed")
    host.ok("list", out="lib\t1.0.0\n")


def archives_and_ephemeral(host):
    source = host.sources / "single"
    digest = package(source, "single", literal("single"))
    archive = host.sources / "single.nokopkg"
    code, _, stderr = host.run("pack", str(source), "--destination", str(archive))
    check(code == 0, f"pack fixture: {stderr!r}")

    before = host.state()
    for target in (("temp-run", str(source)), ("temp-run", str(archive)), ("run", str(source))):
        done = json.loads(host.ok(*target))
        check(done["terminal"]["cause"] == "succeeded", f"ephemeral {target}: {done['terminal']}")
    check(host.state() == before, "ephemeral runs touch neither store nor database")
    missing = host.sources / "absent"
    host.refused(f"package path not found: {missing}", "temp-run", str(missing))
    check(list(host.temporary.glob("noko-package.*")) == [], "staging removed")

    host.ok("install", str(archive), out=f"installed single 1.0.0 {digest}\n")
    check(host.locked()["single"]["source"]["kind"] == "Archive", "archive source")

    # Imported Noko lockfiles can carry wire pins for local archives.
    wire = archive.read_bytes()
    lock = json.loads(host.lockfile.read_bytes())
    lock["packages"]["single"]["source"].update(
        archiveDigestAlgorithm="sha256", archiveDigest="sha256:" + hashlib.sha256(wire).hexdigest())
    legacy = compact(lock).encode()
    write(host.lockfile, legacy)
    host.ok("ci", "single", out=f"replayed single 1.0.0 {digest}\n")
    check(host.lockfile.read_bytes() == legacy, "local archive replay preserves raw pin")
    write(archive, wire + b"changed")
    host.refused("package archive digest mismatch", "ci", "single")
    write(archive, wire)

    host.ok("install", str(source), "--scope", "user", out=f"installed single 1.0.0 {digest}\n")
    check((host.home / ".noko" / "noko-lock.json").exists(), "user lockfile")
    report = json.loads(host.ok("sync", "--output", "json"))
    check([s["scope"] for s in report["scopes"]] == ["user", "project"], f"user syncs first: {report}")
    done = json.loads(host.ok("run", "single", "--scope", "user"))
    check(done["terminal"]["cause"] == "succeeded", f"user scope run: {done['terminal']}")
    check((host.home / ".noko" / "package-runs").is_dir(), "user run store")


def agent(host):
    """An agent node runs through Miko against the offline scripted fixture."""
    source = host.sources / "agent"
    package(source, "agent", AGENT)
    home, work = host.base / "agent-home", host.base / "agent-work"
    home.mkdir()
    work.mkdir()
    claude = host.base / "claude"
    fixture = (ROOT / "odin" / "flowrun" / "tests" / "claude_fixture.py").read_text()
    claude.write_text(f"#!{sys.executable}\n" + fixture)
    claude.chmod(0o755)
    write(home / "script.json", compact({"rules": [{"prompt": "ask", "action": "reply", "text": "green"}]}))
    done = json.loads(host.ok("temp-run", str(source), "--authorize-launch", "--claude", str(claude),
                              "--workdir", str(work), "--home", str(home)))
    check(done["terminal"]["cause"] == "succeeded", f"agent run: {done['terminal']}")
    check(len((home / "launches.log").read_text().splitlines()) == 1, "one fixture launch")


def configured_registry(host):
    """--registry and --registry-url select a configured row. Cycles are refused."""
    root = host.sources / "configured"
    digest = package(root / "configured", "configured", literal("configured"))
    write(root / "registry-index.json", compact(
        {"packages": [{"name": "configured", "directory": "configured"}]}))
    row = {"id": "one", "url": f"{URL}-one", "defaultBranch": "main", "localPath": "../sources/configured"}
    write(host.project / ".noko" / "workflow-packages" / "registries.json", compact({"registries": [row]}))
    for selector in (("--registry", "two"), ("--registry-url", f"{URL}-two")):
        host.refused("package registry not found offline", "install", "configured", *selector)
    host.ok("install", "configured", "--registry", "one", out=f"installed configured 1.0.0 {digest}\n")
    entry = host.locked()["configured"]
    check((entry["registry"], entry["source"]["kind"]) == ("one", "Registry"), f"registry pin: {entry}")
    host.ok("install", "configured", "--registry-url", f"{URL}-one", "--overwrite",
            out=f"installed configured 1.0.0 {digest}\n")
    for selector in (("--registry", "two"), ("--registry-url", f"{URL}-two")):
        host.refused("package ci lock mismatch for configured", "ci", "configured", *selector)
    host.ok("ci", "configured", "--registry", "one", "--registry-url", f"{URL}-one",
            out=f"replayed configured 1.0.0 {digest}\n")

    cycle = host.sources / "cycle"
    package(cycle / "first", "first", literal("first"), dependencies=("second",))
    package(cycle / "second", "second", literal("second"), dependencies=("first",))
    write(cycle / "registry-index.json", compact(
        {"packages": [{"name": n, "directory": n} for n in ("first", "second")]}))
    host.refused("package dependency cycle", "install", "first", "--local-path", str(cycle))


def several(path, ids, texts=None):
    """One package named multi that declares a workflow directory per ID."""
    if path.exists():
        shutil.rmtree(path)
    texts = texts or {}
    files = [(f"{i}/workflow.json", 0, compact(literal(i, texts.get(i, i))).encode()) for i in ids]
    manifest = {"name": "multi", "version": "1.0.0", "workflowDirectory": ".", "workflows": list(ids)}
    digest = contracts.package_digest(manifest, files)
    manifest["integrity"] = {"algorithm": "sha256", "format": FORMAT, "digest": digest}
    for name, _, content in files:
        write(path / name, content)
    write(path / "noko-package.json", compact(manifest))


def workflow_choice(host):
    """Several workflows run only when one is named like the package."""
    source = host.sources / "multi"
    several(source, ("alpha", "beta"))
    ambiguous = ("installed package 'multi' contains multiple workflows (alpha, beta); "
                 "run one directly with 'noko run <workflow-id>'")
    host.refused(ambiguous, "temp-run", str(source))
    host.ok("install", str(source))
    check(host.workflows() == [("multi", "alpha"), ("multi", "beta")], "every declared workflow is synced")
    host.refused(ambiguous, "run", "multi")
    host.ok("sync", "--scope", "project")
    visible_workflow_choice(host)

    several(source, ("alpha", "multi"))
    host.ok("install", str(source), "--overwrite")
    check(host.workflows() == [("multi", "alpha"), ("multi", "multi")], "the replaced workflow is pruned")
    done = json.loads(host.ok("run", "multi"))
    definition = compact(literal("multi", "multi")).encode()
    check(done["definition"] == hashlib.sha256(definition).hexdigest(), "the package-named workflow ran")


def visible_workflow_choice(host):
    """Each CLI call restarts the process with the same synced installation."""
    route = host.route
    host.route = ()
    try:
        for control in (False, True):
            if control:
                write(host.project / "control.json", compact(literal("control", "ok")))
                host.ok("workflow", "register", "control.json", out="control\n")
                check(json.loads(host.ok("workflow", "show", "control")) == literal("control", "ok"),
                      "the user catalog control stays visible")
                run_named_literal(host, "control", "ok")
            listed = json.loads(host.ok("workflow", "list", "--scope", "project", "--source", "package",
                                        "--output", "json"))["workflows"]
            check([row["id"] for row in listed] == ["alpha", "beta"], f"synced IDs: {listed}")
            for row in listed:
                ident = row["id"]
                definition = literal(ident, ident)
                digest = hashlib.sha256(compact(definition).encode()).hexdigest()
                check((row["sourceKind"], row["sourceScope"], row["sourcePackage"], row["digest"],
                       row["sourceStoreRoot"], row["updatedAt"]) ==
                      ("package", "project", "multi", digest, str(host.store), None), row)
                shown = json.loads(host.ok("workflow", "show", ident, "--scope", "project", "--output", "json"))
                check(shown["definition"] == definition and shown["digest"] == digest, shown)
                inspected = json.loads(host.ok("workflow", "inspect", ident, "--scope", "project", "--output", "json"))
                check(inspected == dict(definition, defaults={}), inspected)
                done = run_named_literal(host, ident, ident)
                check(done["definition"] == digest and done["planRevision"] == digest, done)
    finally:
        host.route = route


def run_named_literal(host, ident, value):
    code, stdout, stderr = host.run("run", ident)
    check(code == 0, f"run {ident}: {code} {stderr!r}")
    done = json.loads(stdout)
    sink = {"hash": hashlib.sha256(value.encode()).hexdigest(), "size": str(len(value.encode()))}
    check(done["terminal"]["cause"] == "succeeded" and done["terminal"]["sink"] == sink and
          [receipt["output"] for receipt in done["receipts"]] == [sink], done)
    return done


def visible_damage(host):
    source = host.sources / "multi"
    several(source, ("alpha", "beta"))
    host.ok("install", str(source))
    host.route = ()
    write(host.project / "control.json", compact(literal("control")))
    host.ok("workflow", "register", "control.json")
    before_db = host.database.read_bytes()
    target = " WHERE workflow_id='alpha'"
    patched = compact(literal("alpha", "forged")).encode()
    mutations = (
        ("DELETE FROM package_sync_state", ()),
        ("UPDATE package_sync_state SET lock_digest=?", ("1" * 64,)),
        ("UPDATE package_sync_state SET store_root='/foreign'", ()),
        ("UPDATE package_workflows SET definition_json=?, content_digest=?" + target,
         (patched, hashlib.sha256(patched).hexdigest())),
        ("UPDATE package_workflows SET package_name='other'" + target, ()),
        ("UPDATE package_workflows SET relative_path='other/workflow.json'" + target, ()),
        ("DELETE FROM package_workflows WHERE workflow_id='beta'", ()),
        ("INSERT INTO package_workflows SELECT store_scope,store_root,package_name,package_version,'extra',"
         "relative_path,definition_json,content_digest,active FROM package_workflows" + target, ()),
    )
    runs = host.home / ".noko/nokoapp/runs"

    def evidence():
        return host.state(), host.database.read_bytes() if host.database.exists() else None

    def refuses():
        before = evidence()
        for args in (("run", "alpha"), ("workflow", "show", "alpha"), ("workflow", "inspect", "alpha")):
            result = host.run(*args)
            check(result[0] == 1 and result[1] == "" and str(host.base) not in result[2], (args, result))
        result = host.run("workflow", "list", "--output", "json")
        check(result[0] == 1 and result[1] == "", result)
        check(evidence() == before and not runs.exists(), "a refusal repaired storage or reserved a run")

    for sql, values in mutations:
        with sqlite3.connect(host.database) as db:
            db.execute(sql, values)
        refuses()
        host.database.write_bytes(before_db)

    saved_db = host.database.with_suffix(".saved")
    host.database.rename(saved_db)
    refuses()
    check(not host.database.exists(), "lookup recreated the package database")
    saved_db.rename(host.database)

    guard = host.store / ".packages.lock"
    saved = guard.with_suffix(".saved")
    guard.rename(saved)
    refuses()
    check(not guard.exists(), "lookup recreated the store guard")
    saved.rename(guard)
    with guard.open("rb") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        refuses()
    journal = host.store / ".pkg-txn.json"
    write(journal, b"{}", 0o600)
    refuses()
    check(json.loads(host.ok("workflow", "show", "control")) == literal("control"),
          "an unrelated journal hid a valid user head")
    run_named_literal(host, "control", "go")
    journal.unlink()
    run_named_literal(host, "alpha", "alpha")


def commit_without_sync(host):
    """A committed store that cannot sync warns, and installed run refuses."""
    app = package(host.sources / "app", "app", literal("app"), dependencies=("lib",))
    lib = package(host.sources / "lib", "lib", literal("lib-flow"))
    source = str(host.sources / "app")
    host.refused("missing dependency: lib", "install", source)
    reason = "unresolved package dependencies: app"
    actual = host.run("install", source, "--no-dependencies")
    check(actual == (0, f"installed app 1.0.0 {app}\n",
                     f"package: store committed; database not synced: {reason}\n"), f"unsynced commit: {actual}")
    host.refused(reason, "sync")
    host.refused(HINT[len("package: "):-1], "run", "app")
    host.ok("install", str(host.sources / "lib"), out=f"installed lib 1.0.0 {lib}\n")
    done = json.loads(host.ok("run", "app"))
    check(done["terminal"]["cause"] == "succeeded", f"run after recovery: {done['terminal']}")


def update_cycle(host):
    """An update must not close a cycle through what is installed."""
    first, second = host.sources / "first", host.sources / "second"
    package(first, "first", literal("first"))
    dependent = package(second, "second", literal("second"), dependencies=("first",))
    host.ok("install", str(first))
    host.ok("install", str(second))

    package(first, "first", literal("first"), version="1.1.0", dependencies=("second",))
    # A refusal leaves trees, receipts, lockfile, generation and database rows.
    for args in (("update", "first", "--dry-run"), ("update", "first")):
        host.refused("package dependency cycle", *args)
    check(not (host.store / ".pkg-txn.json").exists(), "no journal was written")

    newer = package(first, "first", literal("first", "newer"), version="1.2.0")
    host.ok("update", "first", out=f"updated first 1.2.0 {newer}\n")
    saved = host.lockfile.read_bytes()
    shutil.rmtree(host.store / "second")
    host.ok("install", str(second), "--locked",
            out=f"replayed first 1.2.0 {newer}\nreplayed second 1.0.0 {dependent}\n")
    check(host.lockfile.read_bytes() == saved, "the replay keeps the pins")


def main():
    if len(sys.argv) not in (2, 3) or not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("usage: cli.py DEBUG SPEED through .raven/raven builds run")
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
    for binary in (str(Path(p).resolve()) for p in sys.argv[1:]):
        for route in ROUTES:
            base = Path(tempfile.mkdtemp(prefix="pkg-store.", dir=run_dir)).resolve()
            try:
                host = Host(binary, route, base)
                usage(host)
                registry, app, _ = install(host)
                pins(host, registry)
                changes(host, registry, app)
                busy_and_rollback(host, registry)
                copies_and_removal(host)
                archives_and_ephemeral(host)
                agent(host)
                for scenario in (configured_registry, workflow_choice, commit_without_sync, unregistered_collisions,
                                 update_cycle, visible_damage):
                    scenario(Host(binary, route, base / scenario.__name__))
            finally:
                shutil.rmtree(base)
    print(f"package store checks passed: {contracts.CHECKS}")


if __name__ == "__main__":
    main()
