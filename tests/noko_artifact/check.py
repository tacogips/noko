#!/usr/bin/env python3
"""Gate for scripts/noko_artifact.py.

Synthetic fixtures use a fake compiler to force ownership failures. The last
part compiles the real Noko once and delivers it to two isolated consumers.
Contract: docs/migration/noko-speed-build-ownership.md.
"""

import ast
import contextlib
import dataclasses
import errno
import fcntl
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import tomllib
from collections import Counter
from pathlib import Path
from textwrap import dedent

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import noko_artifact as artifact  # noqa: E402
from odin_paths import build_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

SCRIPT = ROOT / "scripts" / "noko_artifact.py"
VET = "-vet-packages:main"
RELEASE_VET = "-vet-packages:main,storagecli"
SESSION_VARIABLES = (artifact.STATE_VARIABLE, artifact.CAPABILITY_VARIABLE)
BUILD_EVENTS = ["build", "check", "copy"]
ROLLOUT_PATTERNS = ("check.py", "gate.py", "run.py", "host_check.py", "snapshot_check.py", "gate.sh")
# The inventory is written out here so that a removed, moved or added site is a reviewed change.
# The manager pilot and every rollout script below `tests/`.
ROLLOUT_SCRIPTS = (
    "agenthook/gate.py", "auth_users/gate.py", "boardlinks/check.py", "cache_maintenance/check.py",
    "connectorhost/check.py", "containerregistry/check.py", "default_root/check.py",
    "definition_edits/check.py", "definition_retention/check.py", "derived_finalize/check.py",
    "documentcli/check.py", "git_finalize/check.py", "gmail/check.py", "graphql_admin_configuration/gate.py",
    "graphql_answer_task/check.py", "graphql_console_inventory/check.py",
    "graphql_definition_contracts/check.py", "graphql_dispatch/check.py", "graphql_document/check.py",
    "graphql_manager/check.py", "graphql_public_console/check.py", "graphql_web_host/check.py",
    "httpgrant/host_check.py", "instance_execution/check.py", "instruction/gate.py", "knowledgecli/check.py",
    "local_package_contracts/gate.sh", "loop_baseline/check.py", "loop_cli/check.py", "memory/check.py",
    "memory/snapshot_check.py", "memory_defaults/check.py", "memory_records/check.py",
    "memory_retention/check.py", "memory_versions/check.py", "meshlocal/check.py", "monitor_usage/check.py",
    "operator_gaps/check.py", "package_lifecycle/gate.sh", "plugin_owner_policy/check.py",
    "provider_transport/gate/run.py", "quotacli/check.py", "rerun_blocker/check.py", "research/gate.py",
    "run_defaults/check.py", "sessionhandover/check.py", "specialist_catalog/check.py",
    "task_attempts/check.py", "task_reconcile/check.py", "terminal_control/check.py", "terminal_input/check.py",
    "topic_policy/check.py", "topiccli/check.py", "topicdelegation/gate.py", "tui_list/check.py",
    "tui_topics/check.py", "usage_route/check.py", "voice/check.py", "web_actions/check.py",
    "web_editor/check.py", "web_reads/check.py", "workdeliverables/processes/check.py",
    "worker_settings/check.py", "workflow_cli/check.py", "workflow_description/check.py",
    "workflow_manifest/gate.sh", "workhandover/processes/check.py", "workoperator/check.py",
    "worktree/check.py",
)
# The `verify:` tasks with a mise line that names the helper's build mode, once per line.
ROLLOUT_MISE_SITES = (
    "answer-cross", "calendar", "catalog-admission", "catalog-lifecycle", "configuration-owner",
    "configuration-profiles", "console-observation", "custom-models", "delegate-agents", "full-access",
    "gdocs-read", "gdocs-write", "gmail-read", "gmail-write", "google-auth", "graphql-catalog-roots",
    "graphql-configuration", "graphql-control", "graphql-diff", "graphql-events", "graphql-launch",
    "graphql-loop-views", "graphql-models", "graphql-operations", "graphql-rerun", "graphql-runtime",
    "graphql-runtime-catalog", "graphql-session-mutations", "graphql-session-snapshot", "graphql-session-views",
    "graphql-work", "graphql-work-control", "graphql-work-detail", "http-turns", "instance-agents",
    "legacy-profile", "legacy-sessioncli", "local-cursor", "local-plugin-lifecycle", "localconfig",
    "manager-control", "model-discovery", "model-list", "node-catalog", "pdf-inspection", "pdf-write",
    "plugin-exec-acquire", "progress-cuts", "prompt-stress", "prompt-turns", "protocol-routes", "providers",
    "rerun-evidence", "research-mesh", "review-joint", "review-persist", "review-targets", "root-result",
    "routines", "run-family", "run-identity", "run-reconcile", "s3-live", "service-generation", "service-keys",
    "service-manifest", "service-records", "session-activity", "session-activity-delivery", "session-directory",
    "session-events", "session-maintenance", "session-reports", "single-node-execution", "standalone-profiles",
    "task-handover-packets", "worker-placement", "workflow-activation", "workflow-consolidation",
    "workflow-usage",
)
# Bounds a broken child lifetime control. Healthy runs finish far sooner.
CHILD_DEADLINE = 60

SLEEPER = """import os, sys, time
with open(sys.argv[1] + ".tmp", "w") as out:
    out.write(str(os.getpid()))
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
time.sleep(600)
"""

SUPERVISOR = """import json, sys
sys.path.insert(0, sys.argv[1])
import noko_artifact as artifact
sys.exit(artifact.mirror_status(artifact.supervise(json.loads(sys.argv[2]))[0]))
"""

FAKE_COMPILER = """#!{python}
import hashlib, json, os, sys, time
from pathlib import Path
here = Path(__file__).resolve().parent
if sys.argv[1] == "root":
    print(here / "odinroot")
    sys.exit(0)
if sys.argv[1] == "version":
    print("fake version")
    sys.exit(0)
with open(here / "calls", "a") as log:
    log.write(sys.argv[1] + "\\n")
with open(here / "argv", "a") as log:
    log.write(json.dumps(sys.argv[1:]) + "\\n")
if (here / ("stall-" + sys.argv[1])).exists():
    time.sleep(600)
if (here / ("fail-" + sys.argv[1])).exists():
    sys.exit(7)
if sys.argv[1] == "build" and (here / "no-output").exists():
    sys.exit(0)
if sys.argv[1] == "build":
    out = Path(next(a[5:] for a in sys.argv if a.startswith("-out:")))
    out.write_bytes(hashlib.sha256(Path("odin/cmd/noko/main.odin").read_bytes()).digest())
    out.chmod(0o755)
    if (here / "linger-build").exists():
        time.sleep(600)
    if (here / "drift").exists():
        Path("odin/cmd/noko/main.odin").write_text("package drifted\\n")
"""


def require(condition, what):
    if not condition:
        raise SystemExit(f"noko artifact gate FAILED: {what}")


def raises(kind, action, what):
    try:
        action()
    except kind as error:
        return str(error)
    raise SystemExit(f"noko artifact gate FAILED: {what} was accepted")


class Fixture:
    """One private checkout with a fake compiler and one live session."""

    def __init__(self, scratch, name):
        self.base = scratch / name
        self.root = self.base / "checkout with spaces"
        source = self.root / "odin" / "cmd" / "noko"
        source.mkdir(parents=True)
        (self.root / ".raven").mkdir()
        (self.root / "vendor").mkdir()
        self.main = source / "main.odin"
        self.main.write_text("package main\n")
        self.tools = self.base / "tools"
        self.tools.mkdir()
        compiler = self.tools / "odin"
        compiler.write_text(FAKE_COMPILER.format(python=sys.executable))
        compiler.chmod(0o700)
        self.toolchain = "toolchain"
        self.pins = "pins"
        self.config = artifact.Config(
            root=self.root,
            compiler=str(compiler),
            gitlinks=lambda root: self.pins,
            toolchain=lambda config, environ: self.toolchain,
        )
        self.parent = self.base / artifact.session_parent_name(self.root)
        self.parent.mkdir()

    def session(self):
        return artifact.session(self.config, self.parent)

    def calls(self):
        log = self.tools / "calls"
        return log.read_text().split() if log.exists() else []

    def argv(self, output, *flags):
        flags = flags or ("-vet", VET, "-o:speed")
        return ["odin", "build", artifact.SOURCE, *flags, f"-out:{output}"]

    def acquire(self, environment, output, *flags):
        environ = dict(os.environ, **environment)
        return artifact.acquire(self.config, self.argv(output, *flags), environ, self.root)


def reuse_and_isolation(scratch):
    fixture = Fixture(scratch, "reuse")
    with fixture.session() as (state, environment, errors):
        first, second, third = (fixture.base / name for name in ("first", "second", "third"))
        require(fixture.acquire(environment, first) == 0, "producer")
        require(fixture.acquire(environment, second) == 0, "delivery")
        require(fixture.calls() == ["build", "check"], f"compiler calls {fixture.calls()}")
        require(first.read_bytes() == second.read_bytes(), "delivered bytes differ")
        require(first.stat().st_ino != second.stat().st_ino, "shared inode")
        second.write_bytes(b"consumer change")
        require(fixture.acquire(environment, third) == 0, "delivery after a consumer change")
        require(third.read_bytes() == first.read_bytes(), "a consumer changed the master")
        found = [entry["event"] for entry in artifact.events(state)]
        require(found == [*BUILD_EVENTS, "check", "copy"], f"ledger {found}")
        raises(artifact.Rejected, lambda: fixture.acquire(environment, third), "an existing output")
        planted, elsewhere = fixture.base / "planted", fixture.base / "elsewhere"
        planted.symlink_to(elsewhere)
        raises(artifact.Rejected, lambda: fixture.acquire(environment, planted), "a planted output link")
        require(not elsewhere.exists(), "delivery followed an output link")
    require(not errors and not state.exists(), "session residue")
    require(not list((fixture.root / ".raven").glob("noko-artifact.*")), "sealed residue")


def unsupported_recipes(scratch):
    fixture = Fixture(scratch, "unsupported")
    plain = ("-vet", VET, "-o:speed")
    with fixture.session() as (_, environment, _):
        for extra in ("-define:RUNHOST_DRIVER=true", "-debug", "-o:none", "-thread-count:1",
                      "-custom-attribute:raven_checked", "-target:linux_amd64", "-vet"):
            raises(artifact.Fallback, lambda: fixture.acquire(environment, fixture.base / "out", *plain, extra),
                   extra)
        raises(artifact.Fallback, lambda: fixture.acquire(environment, fixture.base / "out", "-vet", "-o:none"),
               "a debug mode build")
    require(fixture.calls() == [], "a fallback reached the reuse compiler")


def forged_sessions(scratch):
    fixture = Fixture(scratch, "forged")
    other = Fixture(scratch, "other")
    output = fixture.base / "out"
    with fixture.session() as (state, environment, _):
        forged = dict(environment, **{artifact.CAPABILITY_VARIABLE: "0" * 64})
        raises(artifact.Rejected, lambda: fixture.acquire(forged, output), "a forged capability")
        foreign = artifact.acquire
        raises(artifact.Rejected,
               lambda: foreign(other.config, other.argv(other.base / "out"), dict(os.environ, **environment),
                               other.root),
               "a session of another checkout")
        stale = state.parent / "run.stale"
        shutil.copytree(state, stale)
        replaced = dict(environment, **{artifact.STATE_VARIABLE: str(stale)})
        raises(artifact.Rejected, lambda: fixture.acquire(replaced, output), "a copied session")
    raises(artifact.Rejected, lambda: fixture.acquire(environment, output), "an ended session")
    require(not output.exists() and fixture.calls() == [], "a forged session delivered")


def tampering(scratch):
    def sealed(state):
        return Path(json.loads((state / artifact.PUBLISHED).read_text())["directory"])

    def rewrite_master(fixture, state):
        directory = sealed(state)
        directory.chmod(0o700)
        master = directory / artifact.MASTER
        master.chmod(0o700)
        master.write_bytes(b"tampered")
        master.chmod(artifact.MASTER_MODE)
        directory.chmod(artifact.SEALED_MODE)

    def link_master(fixture, state):
        os.link(sealed(state) / artifact.MASTER, fixture.base / "alias")

    def same_size_source(fixture, state):
        before = fixture.main.stat()
        fixture.main.write_text("package mine\n")
        os.utime(fixture.main, ns=(before.st_atime_ns, before.st_mtime_ns))

    def embedded_data(fixture, state):
        (fixture.root / "vendor" / "data.lock").write_text("changed")

    def swapped_master(fixture, state):
        directory = sealed(state)
        master = directory / artifact.MASTER
        copy = fixture.base / "master-copy"
        shutil.copy2(master, copy)
        directory.chmod(0o700)
        master.unlink()
        master.symlink_to(copy)
        directory.chmod(artifact.SEALED_MODE)

    def prepared(tree, name):
        def damage(fixture, state):
            folder = fixture.root / tree
            folder.mkdir(parents=True)
            (folder / name).write_text("changed")
        return damage

    def moved_pin(fixture, state):
        fixture.pins = "moved pins"

    def changed_sqlite_stamp(fixture, state):
        (fixture.root / sqlite_tree / "sqlite-build.json").write_text('{"stamp": "changed"}')

    tls_tree, sqlite_tree = "vendor/odin-http-client/odin/tls", "vendor/hako/lib"
    require({tls_tree, sqlite_tree} <= set(artifact.PREPARED_TREES), "a prepared tree is not fingerprinted")
    for name, damage in (("master", rewrite_master), ("hardlink", link_master),
                         ("symlink", swapped_master), ("source", same_size_source),
                         ("embedded", embedded_data), ("tls", prepared(tls_tree, "patched.odin")),
                         ("sqlite", prepared(sqlite_tree, "libhako_sqlite.a")),
                         ("sqlite-stamp", changed_sqlite_stamp), ("pin", moved_pin)):
        fixture = Fixture(scratch, f"tamper-{name}")
        if name == "sqlite-stamp":
            folder = fixture.root / sqlite_tree
            folder.mkdir(parents=True)
            (folder / "sqlite-build.json").write_text('{"stamp": "initial"}')
        with fixture.session() as (state, environment, errors):
            require(fixture.acquire(environment, fixture.base / "first") == 0, "producer")
            damage(fixture, state)
            output = fixture.base / "second"
            raises(artifact.Rejected, lambda: fixture.acquire(environment, output), name)
            require(not output.exists(), f"{name} delivered")
            require(fixture.calls().count("build") == 1, f"{name} rebuilt as a hit")
        require(not errors and not state.exists(), f"{name} residue")


def retired_hako_fingerprint(scratch):
    fixture = Fixture(scratch, "retired-hako")
    current = fixture.root / "vendor/hako/lib/libhako_sqlite.a"
    retired = fixture.root / "vendor/hako/.raven/libhako_sqlite.a"
    for archive in (current, retired):
        archive.parent.mkdir(parents=True)
        archive.write_bytes(b"initial archive")
    original = artifact.tree_identity(fixture.root)
    retired.write_bytes(b"changed archive")
    require(artifact.tree_identity(fixture.root) == original, "retired Hako archive affected identity")
    current.write_bytes(b"changed archive")
    require(artifact.tree_identity(fixture.root) != original, "prepared Hako archive did not affect identity")


def retired_tls_fingerprint(scratch):
    fixture = Fixture(scratch, "retired-tls")
    current = fixture.root / "vendor/odin-http-client/odin/tls/fixture.odin"
    retired = fixture.root / "vendor/odin-http-client/.raven/tls/fixture.odin"
    for source in (current, retired):
        source.parent.mkdir(parents=True)
        source.write_bytes(b"package tls\n// initial\n")
    original = artifact.tree_identity(fixture.root)
    retired.write_bytes(b"package tls\n// changed\n")
    require(artifact.tree_identity(fixture.root) == original, "retired TLS source affected identity")
    current.write_bytes(b"package tls\n// changed\n")
    require(artifact.tree_identity(fixture.root) != original, "prepared TLS source did not affect identity")


def failures(scratch):
    fixture = Fixture(scratch, "failures")
    output = fixture.base / "out"
    with fixture.session() as (state, environment, _):
        (fixture.tools / "fail-build").touch()
        require(fixture.acquire(environment, output) == 7, "producer status")
        require(not (state / artifact.PUBLISHED).exists() and not output.exists(), "a failed build published")
        (fixture.tools / "fail-build").unlink()
        require(fixture.acquire(environment, output) == 0, "a later fresh attempt")
        (fixture.tools / "fail-check").touch()
        second = fixture.base / "second"
        require(fixture.acquire(environment, second) == 7, "vet status")
        require(not second.exists(), "a failed vet delivered")
        (fixture.tools / "fail-check").unlink()
        fixture.toolchain = "another toolchain"
        raises(artifact.Fallback, lambda: fixture.acquire(environment, second), "a changed toolchain")
    drifted = Fixture(scratch, "drift")
    (drifted.tools / "drift").touch()
    with drifted.session() as (state, environment, _):
        target = drifted.base / "out"
        raises(artifact.Rejected, lambda: drifted.acquire(environment, target), "drift during the build")
        require(not target.exists() and (state / artifact.INVALID).exists(), "drift stayed reusable")


def standalone(scratch):
    """Without a session the helper is the original compiler command."""
    fixture = Fixture(scratch, "standalone")
    environment = {k: v for k, v in os.environ.items() if k not in SESSION_VARIABLES}
    environment["PATH"] = f"{fixture.tools}{os.pathsep}{environment['PATH']}"
    output = fixture.base / "out"
    command = [sys.executable, "-IB", str(SCRIPT), "build", "--", *fixture.argv(output)]
    done = subprocess.run(command, cwd=fixture.root, env=environment)
    require(done.returncode == 0 and output.exists() and fixture.calls() == ["build"], "standalone build")
    argv = fixture.argv(output)
    saved = os.environ.pop(artifact.STATE_VARIABLE, None)
    try:
        require(artifact.command(argv) == argv, "standalone argv changed")
    finally:
        if saved is not None:
            os.environ[artifact.STATE_VARIABLE] = saved


def owner_status(scratch):
    """The owner keeps the command's status, signal and launch failures."""
    fixture = Fixture(scratch, "owner")
    for argv, expected in ((["sh", "-c", "exit 0"], 0), (["sh", "-c", "exit 5"], 5),
                           (["sh", "-c", "kill -TERM $$"], 143), ([str(fixture.base / "absent")], 127)):
        status = artifact.run(argv, fixture.config, fixture.parent)
        require(status == expected, f"owner status {status} for {argv}")
        require(not list(fixture.parent.iterdir()), "owner left a session")
    os.environ[artifact.STATE_VARIABLE] = str(fixture.parent)
    try:
        require(artifact.run(["sh", "-c", "exit 0"], fixture.config, fixture.parent) == artifact.REJECTED,
                "a nested owner")
    finally:
        del os.environ[artifact.STATE_VARIABLE]


def loaded_data(scratch):
    """A compile-time load outside the source suffixes is still an input."""
    fixture = Fixture(scratch, "loaded")
    resource = fixture.root / "odin" / "resource.txt"
    resource.write_text("first")
    fixture.main.write_text('package main\nDATA := #load("../../resource.txt")\n')
    with fixture.session() as (_, environment, _):
        require(fixture.acquire(environment, fixture.base / "first") == 0, "producer")
        resource.write_text("other")
        output = fixture.base / "second"
        raises(artifact.Rejected, lambda: fixture.acquire(environment, output), "changed loaded data")
        require(not output.exists(), "changed loaded data delivered")


def independent_owners(scratch):
    """Simultaneous owners never share a master."""
    fixture = Fixture(scratch, "owners")
    with fixture.session() as (first, one, _), fixture.session() as (second, two, _):
        require(first != second, "owners share a session")
        require(fixture.acquire(one, fixture.base / "one") == 0, "first owner")
        require(fixture.acquire(two, fixture.base / "two") == 0, "second owner")
        require(fixture.calls() == ["build", "build"], f"owners shared a build {fixture.calls()}")
    require(not list(fixture.parent.iterdir()), "owners left a session")


def cleanup_failure(scratch):
    """Cleanup alone fails the run and never replaces the first failure."""
    fixture = Fixture(scratch, "cleanup")
    original = artifact.remove_session

    def refuse(state):
        original(state)
        raise OSError(errno.EACCES, "forced cleanup failure")

    artifact.remove_session = refuse
    try:
        for script, expected in (("exit 0", 1), ("exit 5", 5)):
            status = artifact.run(["sh", "-c", script], fixture.config, fixture.parent)
            require(status == expected, f"cleanup failure status {status} for {script}")
    finally:
        artifact.remove_session = original


class LateFailure:
    """A listing that reports every entry and then fails."""

    def __init__(self, listing):
        self.listing = listing

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.listing.close()

    def __iter__(self):
        yield from self.listing
        raise OSError(errno.EIO, "forced late listing failure")


@contextlib.contextmanager
def failed_listing(target, late=False):
    """Make every listing of one directory fail, at once or after its entries."""
    original = os.scandir
    hits = []

    def scan(path="."):
        if isinstance(path, int) or os.fspath(path) != str(target):
            return original(path)
        hits.append(path)
        if late:
            return LateFailure(original(path))
        raise PermissionError(errno.EACCES, "forced listing failure")

    os.scandir = scan
    try:
        yield hits
    finally:
        os.scandir = original


def unreadable_inputs(scratch):
    """A tree that cannot be listed completely has no identity."""
    for late in (False, True):
        fixture = Fixture(scratch, f"unreadable-{late}")
        prepared = fixture.root / "vendor" / "hako" / "lib"
        prepared.mkdir(parents=True)
        library = prepared / "libhako_sqlite.a"
        library.write_text("first")
        with fixture.session() as (state, environment, _):
            # Both samples fail alike, so dropping the subtree would compare equal.
            with failed_listing(prepared, late) as hits:
                for name, content in (("first", "first"), ("second", "changed")):
                    library.write_text(content)
                    output = fixture.base / name
                    raises(artifact.Rejected, lambda: fixture.acquire(environment, output), "an unlisted tree")
                    require(not output.exists(), "an unlisted tree delivered")
            require(len(hits) == 2 and not (state / artifact.PUBLISHED).exists(), "an unlisted tree published")
            require(fixture.calls() == [], "an unlisted tree reached the compiler")
            require(fixture.acquire(environment, fixture.base / "healthy") == 0, "producer after the failure")
            library.write_text("hidden change")
            output = fixture.base / "reused"
            with failed_listing(prepared, late):
                raises(artifact.Rejected, lambda: fixture.acquire(environment, output), "reuse of an unlisted tree")
            require(not output.exists(), "an unlisted tree was reused")

    fixture = Fixture(scratch, "linked-trees")
    absent = artifact.tree_identity(fixture.root)
    require(list(artifact.walk_files(fixture.root / "vendor" / "absent")) == [], "an absent top")
    outside = fixture.base / "outside"
    outside.mkdir()
    (outside / "linked.odin").write_text("package linked\n")
    (fixture.root / "odin" / "linked").symlink_to(outside)
    linked = artifact.tree_identity(fixture.root)
    (outside / "linked.odin").write_text("package changed\n")
    require(len({absent, linked, artifact.tree_identity(fixture.root)}) == 3, "a valid link is not followed")
    loop = fixture.root / "odin" / "loop"
    for target in (fixture.root / "odin", fixture.root):
        loop.symlink_to(target)
        said = raises(artifact.Rejected, lambda: artifact.tree_identity(fixture.root), "an ancestor cycle")
        require("cycle" in said, f"cycle reported as {said}")
        loop.unlink()
    placed = fixture.root / "vendor" / "hako" / "lib"
    placed.parent.mkdir(parents=True)
    placed.symlink_to(fixture.base / "nowhere")
    raises(artifact.Rejected, lambda: artifact.tree_identity(fixture.root), "a dangling placed tree")


def run_build(fixture, config, environment, output):
    """The CLI build path in this process. Returns (status, commands it would exec)."""
    executed = []
    original = artifact.execute_original

    def record(argv):
        executed.append(argv)
        return 0

    saved = {name: os.environ.get(name) for name in environment}
    artifact.execute_original = record
    os.environ.update(environment)
    try:
        with contextlib.chdir(fixture.root):
            status = artifact.build(fixture.argv(output), config)
    finally:
        artifact.execute_original = original
        for name, value in saved.items():
            if value is None:
                del os.environ[name]
            else:
                os.environ[name] = value
    return status, executed


def unconfirmed_delivery(scratch):
    """A second sample that fails ends the acquisition without a rerun or a residue."""
    failures = (artifact.Fallback("unproven-git"), OSError(errno.EIO, "forced sample failure"))
    for delivering in (False, True):
        for number, failure in enumerate(failures):
            for substituted in (False, True):
                fixture = Fixture(scratch, f"unconfirmed-{delivering}-{number}-{substituted}")
                output = fixture.base / "out"
                substitute = fixture.base / "substitute"
                samples = []

                def pins(root):
                    samples.append(root)
                    if len(samples) == 2:
                        require(output.exists(), "the second sample ran before the output")
                        if substituted:
                            substitute.write_bytes(b"not ours")
                            os.replace(substitute, output)
                        raise failure
                    return "pins"

                with fixture.session() as (state, environment, _):
                    if delivering:
                        require(fixture.acquire(environment, fixture.base / "first") == 0, "producer")
                    before = len(artifact.events(state))
                    config = dataclasses.replace(fixture.config, gitlinks=pins)
                    status, executed = run_build(fixture, config, environment, output)
                    require(status == artifact.REJECTED and not executed, f"unconfirmed: {status} {executed}")
                    require(fixture.calls() == (["build", "check"] if delivering else ["build"]),
                            f"unconfirmed attempts {fixture.calls()}")
                    found = [entry["event"] for entry in artifact.events(state)[before:]]
                    require(found == ["check" if delivering else "build", "failure"], f"unconfirmed ledger {found}")
                    require((state / artifact.PUBLISHED).exists() == delivering, "an unconfirmed result published")
                    if substituted:
                        require(output.read_bytes() == b"not ours", "a substituted file was removed")
                    else:
                        require(not output.exists(), "an unconfirmed output was left")
                    later = fixture.base / "later"
                    raises(artifact.Rejected, lambda: fixture.acquire(environment, later), "reuse after a failure")


def output_replaced_at_first_observation(scratch):
    """Cleanup owns the file that was validated, not a later one under its name."""
    fixture = Fixture(scratch, "unconfirmed-first-observation")
    output = fixture.base / "out"
    substitute = fixture.base / "substitute"
    original = os.lstat
    samples, swaps = [], []

    def observing(lstat):
        def look(path, *rest, **options):
            # The preflight lookup raises for the absent output and passes through.
            info = lstat(path, *rest, **options)
            if not swaps and os.fspath(path) == str(output):
                substitute.write_bytes(b"not ours")
                swaps.append((info, original(substitute)))
                os.replace(substitute, output)
            return info
        return look

    def pins(root):
        samples.append(root)
        if len(samples) == 2:
            require(len(swaps) == 1, "the output was not replaced before the second sample")
            require(artifact.file_identity(original(output)) == artifact.file_identity(swaps[0][1]),
                    "the substitute is not in place")
            raise OSError(errno.EIO, "forced sample failure")
        return "pins"

    with fixture.session() as (state, environment, _):
        config = dataclasses.replace(fixture.config, gitlinks=pins)
        with replaced(os, "lstat", observing):
            status, executed = run_build(fixture, config, environment, output)
        require(status == artifact.REJECTED and not executed, f"replaced: {status} {executed}")
        require(len(samples) == 2 and len(swaps) == 1, f"replaced: {len(samples)} samples, {len(swaps)} swaps")
        validated, other = map(artifact.file_identity, swaps[0])
        require(validated != other, "the substitute shares the validated identity")
        require(fixture.calls() == ["build"], f"replaced attempts {fixture.calls()}")
        ledger = artifact.events(state)
        require([entry["event"] for entry in ledger] == ["build", "failure"], f"replaced ledger {ledger}")
        require("forced sample failure" in ledger[1]["reason"], f"replaced reason {ledger[1]['reason']}")
        require(output.exists() and artifact.file_identity(original(output)) == other,
                "the substituted file was removed")
        require(output.read_bytes() == b"not ours", "the substituted file changed")
        require((state / artifact.INVALID).exists(), "a replaced output left reuse open")
        require(not (state / artifact.PUBLISHED).exists(), "a replaced output was published")
        later = fixture.base / "later"
        raises(artifact.Rejected, lambda: fixture.acquire(environment, later), "reuse after a replaced output")
        require(fixture.calls() == ["build"] and not later.exists(), "a later acquisition built or delivered")


def replaced_during_final_sample(scratch):
    """A sample that succeeds cannot credit a file that took the name during it."""
    # (name, a hit, a Raven output root exists, the swap happens in publish)
    rows = (
        ("producer", False, True, False),
        ("hit", True, True, False),
        ("producer-no-root", False, False, False),
        ("no-root-decision", False, False, True),
    )
    for name, delivering, rooted, in_publish in rows:
        fixture = Fixture(scratch, f"sampled-{name}")
        output = fixture.base / "out"
        substitute = fixture.base / "substitute"
        samples, swaps = [], []

        def swap():
            substitute.write_bytes(b"not ours")
            swaps.append(artifact.file_identity(os.lstat(substitute)))
            os.replace(substitute, output)

        def pins(root):
            samples.append(root)
            if len(samples) == 2 and not in_publish:
                swap()
            return "pins"

        def publishing(original):
            def stage(*arguments):
                if not in_publish:
                    return original(*arguments)
                swap()
                return None
            return stage

        with fixture.session() as (state, environment, _):
            if delivering:
                require(fixture.acquire(environment, fixture.base / "first") == 0, "producer")
            if not rooted:
                (fixture.root / ".raven").rmdir()
            publication = (state / artifact.PUBLISHED).read_bytes() if delivering else None
            before = len(artifact.events(state))
            config = dataclasses.replace(fixture.config, gitlinks=pins)
            with replaced(artifact, "stage_publication", publishing):
                status, executed = run_build(fixture, config, environment, output)
            require(status == artifact.REJECTED and not executed, f"{name}: {status} {executed}")
            require(len(swaps) == 1, f"{name}: swapped {len(swaps)} times")
            require(output.read_bytes() == b"not ours", f"{name}: the replacement changed")
            require(artifact.file_identity(os.lstat(output)) == swaps[0], f"{name}: the replacement moved")
            require((state / artifact.INVALID).exists(), f"{name}: the session stayed valid")
            found = [entry["event"] for entry in artifact.events(state)[before:]]
            require(found == ["check" if delivering else "build", "failure"], f"{name}: ledger {found}")
            if delivering:
                require((state / artifact.PUBLISHED).read_bytes() == publication, f"{name}: publication changed")
            else:
                require(not (state / artifact.PUBLISHED).exists(), f"{name}: published")
            calls = ["build", "check"] if delivering else ["build"]
            require(fixture.calls() == calls, f"{name}: compiler calls {fixture.calls()}")
            later = fixture.base / "later"
            raises(artifact.Rejected, lambda: fixture.acquire(environment, later), f"{name}: reuse")
            require(fixture.calls() == calls and not later.exists(), f"{name}: built after the failure")


@contextlib.contextmanager
def producer_close(output, fired, closing):
    """Run `closing` once, right after the real close of the producer's descriptor."""
    product = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    held = []

    def opened(original):
        def open_file(path, flags, *rest, **options):
            descriptor = original(path, flags, *rest, **options)
            if not fired and flags == product and os.fspath(path) == str(output):
                held.append(descriptor)
            return descriptor
        return open_file

    def closed(original):
        def close(descriptor):
            original(descriptor)
            # The number may name another file afterwards, so this fires once.
            if not fired and descriptor in held:
                held.clear()
                fired.append(True)
                closing()
        return close

    with replaced(os, "open", opened), replaced(os, "close", closed):
        yield


def producer_close_decides(scratch):
    """The producer's close is finished, and judged, before anything is credited."""
    # (name, a Raven output root exists, the second sample fails, the substitute
    #  arrives in that sample, what the close does, words of the one reason)
    rows = (
        ("refused", True, False, False, "raise", "forced product close failure"),
        ("refused-no-root", False, False, False, "raise", "forced product close failure"),
        ("sample-first", True, True, False, "raise", "forced sample failure"),
        ("sample-first-substituted", True, True, True, "raise", "forced sample failure"),
        ("swapped", True, False, False, "swap", "the output was replaced"),
        ("swapped-no-root", False, False, False, "swap", "the output was replaced"),
        ("expired", True, False, False, "expire", "deadline"),
        ("expired-no-root", False, False, False, "expire", "deadline"),
    )
    for name, rooted, sample_fails, in_sample, action, words in rows:
        fixture = Fixture(scratch, f"closing-{name}")
        output = fixture.base / "out"
        substitute = fixture.base / "substitute"
        samples, swaps, fired, written = [], [], [], []
        clock = SteppedClock()

        def swap():
            substitute.write_bytes(b"not ours")
            swaps.append(artifact.file_identity(os.lstat(substitute)))
            os.replace(substitute, output)

        def pins(root):
            samples.append(root)
            if sample_fails and len(samples) == 2:
                if in_sample:
                    swap()
                raise OSError(errno.EIO, "forced sample failure")
            return "pins"

        def closing():
            if action == "raise":
                raise OSError(errno.EIO, "forced product close failure")
            if action == "swap":
                swap()
            else:
                clock.expire()

        def recording(original):
            def write(path, *rest):
                written.append(path.name)
                return original(path, *rest)
            return write

        with fixture.session() as (state, environment, _):
            if not rooted:
                (fixture.root / ".raven").rmdir()
            config = dataclasses.replace(fixture.config, gitlinks=pins, clock=clock)
            with replaced(artifact, "write_private", recording), producer_close(output, fired, closing):
                status, executed = run_build(fixture, config, environment, output)
            require(len(fired) == 1, f"{name}: the close fault fired {len(fired)} times")
            require(status == artifact.REJECTED and not executed, f"{name}: {status} {executed}")
            require(fixture.calls() == ["build"], f"{name}: compiler calls {fixture.calls()}")
            ledger = artifact.events(state)
            require([entry["event"] for entry in ledger] == ["build", "failure"], f"{name}: ledger {ledger}")
            require(words in ledger[1]["reason"], f"{name}: reason {ledger[1]['reason']}")
            require((state / artifact.INVALID).exists(), f"{name}: the session stayed valid")
            require(artifact.PUBLISHED not in written and not (state / artifact.PUBLISHED).exists(),
                    f"{name}: published")
            if swaps:
                require(output.read_bytes() == b"not ours", f"{name}: the substitute changed")
                require(artifact.file_identity(os.lstat(output)) == swaps[0], f"{name}: the substitute moved")
            else:
                require(not os.path.lexists(output), f"{name}: the owned output was left")
            later = fixture.base / "later"
            raises(artifact.Rejected, lambda: fixture.acquire(environment, later), f"{name}: reuse")
            require(fixture.calls() == ["build"] and not later.exists(), f"{name}: built after the failure")


class FaultyHandle:
    """A buffered destination whose write or close fails after `fire` has run."""

    def __init__(self, handle, fault, fire):
        self.handle, self.fault, self.fire = handle, fault, fire

    def __enter__(self):
        return self

    def write(self, data):
        if self.fault == "write":
            self.handle.write(data[: len(data) // 2])
            self.handle.flush()
            self.fire()
            raise OSError(errno.ENOSPC, "forced write failure")
        return self.handle.write(data)

    def __exit__(self, *_):
        self.handle.close()
        if self.fault == "close":
            self.fire()
            raise OSError(errno.EIO, "forced close failure")
        return False


@contextlib.contextmanager
def faulted_destination(output, fault, replace):
    """Fail one operation on the descriptor that exclusively created `output`.

    With `replace` another file takes the name just before the failure.
    """
    real = (os.open, os.fdopen, os.fstat, os.fchmod, os.pread, os.close)
    create, wrap, status, chmod, read, close = real
    seen = {"descriptor": None, "fired": 0, "closed": False}

    def mine(descriptor):
        return descriptor == seen["descriptor"] and not seen["closed"]

    def fire():
        seen["fired"] += 1
        if replace:
            other = output.with_name("substitute")
            other.write_bytes(b"not ours")
            os.replace(other, output)

    def opened(path, flags, *rest, **options):
        descriptor = create(path, flags, *rest, **options)
        if flags & os.O_CREAT and os.fspath(path) == str(output):
            seen["descriptor"] = descriptor
        return descriptor

    def buffered(descriptor, *rest, **options):
        handle = wrap(descriptor, *rest, **options)
        if mine(descriptor) and fault in ("write", "close"):
            return FaultyHandle(handle, fault, fire)
        return handle

    def identify(descriptor):
        if fault == "identity" and mine(descriptor) and not seen["fired"]:
            fire()
            raise OSError(errno.EIO, "forced identity failure")
        return status(descriptor)

    def seal(descriptor, mode):
        if fault == "mode" and mine(descriptor):
            fire()
            raise OSError(errno.EPERM, "forced mode failure")
        return chmod(descriptor, mode)

    def verify(descriptor, size, offset):
        if fault == "verify" and mine(descriptor):
            fire()
            return b""
        return read(descriptor, size, offset)

    def closed(descriptor):
        if mine(descriptor):
            seen["closed"] = True
        return close(descriptor)

    os.open, os.fdopen, os.fstat, os.fchmod, os.pread, os.close = (
        opened, buffered, identify, seal, verify, closed)
    try:
        yield seen
    finally:
        os.open, os.fdopen, os.fstat, os.fchmod, os.pread, os.close = real


def destination_faults(scratch):
    """From creation on, a failed copy is final and only a proven partial is removed."""
    # (fault, name replaced, expected ledger reason, what the name holds afterwards)
    rows = (
        ("write", False, "copy: OSError", None),
        ("write", True, "copy: OSError", b"not ours"),
        ("close", True, "copy: OSError", b"not ours"),
        ("identity", False, "copy: OSError", b""),
        ("verify", False, "delivered bytes differ", None),
        ("mode", False, "copy: PermissionError", None),
    )
    for fault, replace, reason, left in rows:
        what = f"{fault}-{replace}"
        fixture = Fixture(scratch, f"destination-{what}")
        output = fixture.base / "out"
        with fixture.session() as (state, environment, _):
            require(fixture.acquire(environment, fixture.base / "first") == 0, "producer")
            publication = (state / artifact.PUBLISHED).read_bytes()
            before = len(artifact.events(state))
            with faulted_destination(output, fault, replace) as seen:
                status, executed = run_build(fixture, fixture.config, environment, output)
            require(seen["fired"] == 1, f"{what}: injection fired {seen['fired']} times")
            require(seen["closed"], f"{what}: the descriptor stayed open")
            # A verification refusal is Rejected. An operating system failure keeps its own status.
            expected = artifact.REJECTED if fault == "verify" else 126
            require(status == expected and not executed, f"{what}: {status} {executed}")
            found = artifact.events(state)[before:]
            require([entry["event"] for entry in found] == ["check", "failure"], f"{what}: ledger {found}")
            require(found[-1]["reason"] == reason, f"{what}: reason {found[-1]['reason']}")
            if left is None:
                require(not os.path.lexists(output), f"{what}: a proven partial was left")
            else:
                require(output.read_bytes() == left, f"{what}: the name was touched")
            require((state / artifact.INVALID).exists(), f"{what}: the session stayed valid")
            require((state / artifact.PUBLISHED).read_bytes() == publication, f"{what}: publication changed")
            artifact.sealed_master(state)
            later = fixture.base / "later"
            raises(artifact.Rejected, lambda: fixture.acquire(environment, later), f"{what}: reuse")
            require(fixture.calls() == ["build", "check"], f"{what}: compiler calls {fixture.calls()}")


class SteppedClock:
    """Stands still until a test moves it to the exact deadline."""

    def __init__(self):
        self.now = 0.0
        self.reached = 0

    def __call__(self):
        return self.now

    def expire(self):
        self.now = float(artifact.ACQUIRE_SECONDS)
        self.reached += 1


@contextlib.contextmanager
def replaced(owner, name, make):
    """Replace owner.name by make(original) for the block."""
    original = getattr(owner, name)
    setattr(owner, name, make(original))
    try:
        yield
    finally:
        setattr(owner, name, original)


def expiring(boundary, clock, held):
    """A patch that moves the clock to the deadline at one decision boundary."""
    contended = []

    def lock(original):
        def flock(handle, operation):
            if operation != fcntl.LOCK_EX | fcntl.LOCK_NB:
                return original(handle, operation)
            try:
                result = original(handle, operation)
            except BlockingIOError:
                contended.append(True)
                original(held, fcntl.LOCK_UN)
                raise
            if contended:
                clock.expire()
            return result
        return flock

    def event(name):
        def make(original):
            def record(state, environ, kind, *rest, **options):
                original(state, environ, kind, *rest, **options)
                if kind == name:
                    clock.expire()
            return record
        return make

    def preflight(original):
        def parse(config, argv):
            clock.expire()
            raise artifact.Fallback("forced-preflight")
        return parse

    def after(original):
        def call(*arguments):
            result = original(*arguments)
            clock.expire()
            return result
        return call

    def written(name):
        def make(original):
            def write(path, *rest):
                made = original(path, *rest)
                if path.name == name:
                    clock.expire()
                return made
            return write
        return make

    if boundary == "lock":
        return replaced(fcntl, "flock", lock)
    target, make = {
        "before-build": ("record_event", event("build")),
        "before-check": ("record_event", event("check")),
        "fallback": ("parse_recipe", preflight),
        "after-check": ("check_diagnostics", after),
        "staging": ("write_private", written(artifact.RECEIPT)),
        "commit": ("write_private", written(artifact.PUBLISHED)),
        "no-root": ("stage_publication", after),
    }.get(boundary, (None, None))
    return replaced(artifact, target, make) if target else contextlib.nullcontext()


def expired_decisions(scratch):
    """The one deadline is enforced where an acquisition decides, not only while it waits."""
    # (boundary, a hit, the compiler calls, an output existed before the refusal)
    rows = (
        ("lock", False, [], False),
        ("before-build", False, [], False),
        ("before-check", True, ["build"], False),
        ("fallback", False, [], False),
        ("after-check", True, ["build", "check"], False),
        ("sample", False, ["build"], True),
        ("sample", True, ["build", "check"], True),
        ("staging", False, ["build"], True),
        ("commit", False, ["build"], True),
        ("no-root", False, ["build"], True),
    )
    for boundary, hit, calls, produced in rows:
        what = f"{boundary}-{'hit' if hit else 'producer'}"
        fixture = Fixture(scratch, f"expired-{what}")
        output = fixture.base / "out"
        with fixture.session() as (state, environment, _):
            if hit:
                require(fixture.acquire(environment, fixture.base / "first") == 0, "producer")
            if boundary == "no-root":
                (fixture.root / ".raven").rmdir()
            publication = (state / artifact.PUBLISHED).read_bytes() if hit else None
            before = len(artifact.events(state))
            clock = SteppedClock()
            samples = []

            def toolchain(config, environ):
                samples.append(True)
                if boundary == "sample" and len(samples) == 2:
                    clock.expire()
                return fixture.toolchain

            config = dataclasses.replace(fixture.config, clock=clock, toolchain=toolchain)
            with open(state / artifact.PUBLISH_LOCK, "ab") as held:
                if boundary == "lock":
                    fcntl.flock(held, fcntl.LOCK_EX)
                with expiring(boundary, clock, held):
                    status, executed = run_build(fixture, config, environment, output)
            require(clock.reached == 1, f"{what}: the boundary was reached {clock.reached} times")
            require(status == artifact.REJECTED and not executed, f"{what}: {status} {executed}")
            found = artifact.events(state)[before:]
            require(found[-1]["event"] == "failure" and "deadline" in found[-1]["reason"], f"{what}: {found}")
            require(not any(entry["event"] == "copy" for entry in found), f"{what}: copied")
            require(fixture.calls() == calls, f"{what}: compiler calls {fixture.calls()}")
            require(not os.path.lexists(output), f"{what}: an output was left")
            if hit:
                require((state / artifact.PUBLISHED).read_bytes() == publication, f"{what}: publication")
            else:
                require(not (state / artifact.PUBLISHED).exists(), f"{what}: published")
            with open(state / artifact.PUBLISH_LOCK, "ab") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            require((state / artifact.INVALID).exists() == produced, f"{what}: invalidation")
            later = fixture.base / "later"
            if produced:
                raises(artifact.Rejected, lambda: fixture.acquire(environment, later), f"{what}: reuse")
                require(fixture.calls() == calls, f"{what}: compiled after the failure")
            else:
                require(fixture.acquire(environment, later) == 0, f"{what}: healthy reuse")


@contextlib.contextmanager
def watchdog_signals():
    """Record group signals sent by a forked watchdog, which only a pipe can report."""
    reader, writer = os.pipe()
    killpg, owner = os.killpg, os.getpid()
    found = []

    def record(group, number):
        if os.getpid() != owner:
            os.write(writer, b"k")
        return killpg(group, number)

    os.killpg = record
    try:
        yield found
    finally:
        os.killpg = killpg
        os.close(writer)
        # The caller has reaped every watchdog, so the pipe holds all of it.
        while part := os.read(reader, 64):
            found.append(part)
        os.close(reader)


def probe_streams():
    """Only a probe's standard output can enter an identity."""
    noisy = [sys.executable, "-IB", "-c", "import sys; sys.stdout.write('out\\n'); sys.stderr.write('err\\n')"]
    require(artifact.command_output(noisy) == b"out", "diagnostics entered the probe output")
    done = artifact.probe(noisy)
    require((done.returncode, done.stdout, done.stderr) == (0, b"out\n", b"err\n"), f"probe streams {done}")


class ShortClock:
    """The first reading starts the acquisition. Later ones leave only `margin` real seconds."""

    def __init__(self, margin=5.0):
        self.margin = margin
        self.start = None

    def __call__(self):
        if self.start is None:
            self.start = time.monotonic()
            return 0.0
        return time.monotonic() - self.start + artifact.ACQUIRE_SECONDS - self.margin


@contextlib.contextmanager
def watched_children():
    """Record every child and watchdog, and any signal sent to a collected group."""
    popen, fork, killpg = subprocess.Popen, os.fork, os.killpg
    seen = {"children": [], "watchdogs": [], "late": []}

    def spawn(*arguments, **options):
        seen["children"].append(popen(*arguments, **options))
        return seen["children"][-1]

    def split():
        pid = fork()
        if pid:
            seen["watchdogs"].append(pid)
        return pid

    def kill(group, number):
        if any(child.pid == group and child.returncode is not None for child in seen["children"]):
            seen["late"].append((group, number))
        return killpg(group, number)

    subprocess.Popen, os.fork, os.killpg = spawn, split, kill
    try:
        yield seen
    finally:
        subprocess.Popen, os.fork, os.killpg = popen, fork, killpg


def bounded_acquisition(scratch):
    """A stalled lock, probe or compiler is refused at the deadline and leaves nothing."""
    require(artifact.ACQUIRE_SECONDS >= 1800, "the acquisition deadline is too short")
    probe_streams()
    ready = scratch / "probe-helper"
    # A probe that waits on a helper of its own, in the same process group.
    wrapper = [sys.executable, "-IB", "-c",
               "import subprocess, sys; "
               "subprocess.Popen([sys.executable, '-IB', '-c', sys.argv[1], sys.argv[2]]).wait()",
               SLEEPER, str(ready)]
    handled = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    for stall in ("lock", "metadata", "check", "build"):
        fixture = Fixture(scratch, f"stalled-{stall}")
        output = fixture.base / "out"
        with fixture.session() as (state, environment, _):
            if stall == "check":
                require(fixture.acquire(environment, fixture.base / "first") == 0, "producer")
            published = (state / artifact.PUBLISHED).exists()
            # The metadata row also starts two interpreters before the deadline.
            config = dataclasses.replace(fixture.config, clock=ShortClock(20.0 if stall == "metadata" else 5.0))
            if stall == "metadata":
                config = dataclasses.replace(config, gitlinks=lambda root: artifact.command_output(wrapper))
            marker = fixture.tools / f"stall-{stall}"
            if stall in ("check", "build"):
                marker.touch()
            with open(state / artifact.PUBLISH_LOCK, "ab") as held:
                if stall == "lock":
                    fcntl.flock(held, fcntl.LOCK_EX)
                descriptors = sorted(os.listdir("/dev/fd"))
                handlers = [signal.getsignal(number) for number in handled]
                started = time.monotonic()
                with watchdog_signals() as signalled, watched_children() as seen:
                    status, executed = run_build(fixture, config, environment, output)
                require(sorted(os.listdir("/dev/fd")) == descriptors, f"{stall}: descriptors are not balanced")
                require([signal.getsignal(number) for number in handled] == handlers, f"{stall}: handlers")
                require(not signalled, f"{stall}: a stood down watchdog signalled {signalled}")
                require(time.monotonic() - started < CHILD_DEADLINE, f"{stall}: the refusal was not bounded")
            require(status == artifact.REJECTED and not executed, f"{stall}: {status} {executed}")
            require("deadline" in artifact.events(state)[-1]["reason"], f"{stall}: another refusal")
            require(not output.exists(), f"{stall}: delivered")
            require((state / artifact.PUBLISHED).exists() == published, f"{stall}: published")
            require(bool(seen["children"]) == (stall != "lock"), f"{stall}: children {seen['children']}")
            require(not seen["late"], f"{stall}: a collected group was signalled {seen['late']}")
            if stall == "metadata":
                require(len(seen["children"]) == 1 and len(seen["watchdogs"]) == 1, f"metadata: {seen}")
                require(ready.exists(), "metadata: the helper never started")
                helper = int(ready.read_text())
                try:
                    wait_until(lambda: not alive(helper), "metadata: the probe's helper outlived it")
                finally:
                    if alive(helper):
                        os.kill(helper, signal.SIGKILL)
            for pid in [child.pid for child in seen["children"]] + seen["watchdogs"]:
                raises(ChildProcessError, lambda: os.waitpid(pid, os.WNOHANG), f"{stall}: child {pid} left")
            with open(state / artifact.PUBLISH_LOCK, "ab") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            marker.unlink(missing_ok=True)
            require(fixture.acquire(environment, fixture.base / "healthy") == 0, f"{stall}: healthy reuse")


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def wait_until(condition, what):
    end = time.monotonic() + CHILD_DEADLINE
    while not condition():
        require(time.monotonic() < end, what)
        time.sleep(0.02)


def child_lifetime(scratch):
    """A terminated or killed adapter leaves no compiler child behind."""
    for number in (signal.SIGTERM, signal.SIGKILL):
        ready = scratch / f"child-{number.name}"
        child = [sys.executable, "-IB", "-c", SLEEPER, str(ready)]
        owner = subprocess.Popen([sys.executable, "-IB", "-c", SUPERVISOR, str(SCRIPT.parent), json.dumps(child)])
        try:
            wait_until(ready.exists, f"{number.name} child never started")
            pid = int(ready.read_text())
            owner.send_signal(number)
            status = owner.wait(timeout=CHILD_DEADLINE)
            require(status == -number, f"{number.name} adapter status {status}")
            wait_until(lambda: not alive(pid), f"{number.name} stranded the compiler child")
        finally:
            owner.kill()
            owner.wait()
            if ready.exists() and alive(int(ready.read_text())):
                os.kill(int(ready.read_text()), signal.SIGKILL)


def acquisition_failures(scratch):
    """A failed acquisition leaves no descriptor, child, watchdog or handler behind."""
    sleeper = [sys.executable, "-IB", "-c", "import time; time.sleep(600)"]
    numbers = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    real = (subprocess.Popen, os.fork, os.killpg, os.write, signal.signal)
    popen, fork, killpg, write, install = real
    handlers = [signal.getsignal(n) for n in numbers]
    artifact.supervise(["/usr/bin/true"], capture=True)

    def attempt(argv, fail):
        """One supervision with spies. `fail` names the acquisition that is refused."""
        seen = {"children": [], "watchdogs": [], "killed": [], "written": [], "installed": []}
        refusal = OSError(errno.EAGAIN, f"forced {fail} failure")

        def spawn(*arguments, **options):
            if fail == "popen":
                raise refusal
            seen["children"].append(popen(*arguments, **options))
            return seen["children"][-1]

        def split():
            if fail == "fork":
                raise refusal
            pid = fork()
            if pid:
                seen["watchdogs"].append(pid)
            return pid

        def kill(group, number):
            seen["killed"].append((group, number))
            return killpg(group, number)

        def record(descriptor, data):
            seen["written"].append(data)
            return write(descriptor, data)

        def handle(number, handler):
            # The second new handler is refused; restoring the first still works.
            if fail == "handler" and number == signal.SIGTERM and not seen["installed"][1:]:
                seen["installed"].append(handler)
                raise refusal
            seen["installed"].append(handler)
            return install(number, handler)

        descriptors = sorted(os.listdir("/dev/fd"))
        subprocess.Popen, os.fork, os.killpg, os.write, signal.signal = spawn, split, kill, record, handle
        try:
            seen["result"] = artifact.supervise(argv, capture=True)
            raised = None
        except OSError as error:
            raised = error
        finally:
            subprocess.Popen, os.fork, os.killpg, os.write, signal.signal = real
        require(raised is (refusal if fail else None), f"{fail}: the first failure was replaced by {raised!r}")
        require(sorted(os.listdir("/dev/fd")) == descriptors, f"{fail}: descriptors are not balanced")
        require([signal.getsignal(n) for n in numbers] == handlers, f"{fail}: handlers are not restored")
        for pid in [child.pid for child in seen["children"]] + seen["watchdogs"]:
            try:
                os.waitpid(pid, os.WNOHANG)
            except ChildProcessError:
                continue
            require(False, f"{fail}: process {pid} was not reaped")
        return seen

    seen = attempt(sleeper, "popen")
    require(not seen["children"] and not seen["watchdogs"] and not seen["killed"], "popen: something ran")
    for fail, watchdogs in (("fork", 0), ("handler", 1)):
        seen = attempt(sleeper, fail)
        child = seen["children"][0]
        require(seen["killed"] == [(child.pid, signal.SIGKILL)], f"{fail}: signals {seen['killed']}")
        require(child.returncode == -signal.SIGKILL, f"{fail}: child status {child.returncode}")
        require(len(seen["watchdogs"]) == watchdogs, f"{fail}: watchdogs {seen['watchdogs']}")
        require(seen["written"] == [b"."] * watchdogs, f"{fail}: the watchdog was not stood down")

    seen = attempt(["sh", "-c", "exit 7"], None)
    require(seen["result"] == (7, b""), f"status {seen['result']}")
    require(not seen["killed"], f"a finished child was signalled {seen['killed']}")
    # The handler that was installed signals nothing once the child is reaped.
    forward = seen["installed"][0]
    signalled = []
    os.killpg = lambda group, number: signalled.append((group, number))
    try:
        forward(signal.SIGTERM, None)
    finally:
        os.killpg = killpg
    require(not signalled, f"a reaped identity was signalled {signalled}")
    watchdog_failures(scratch)


@contextlib.contextmanager
def broken_watchdog(mode):
    """Make every watchdog fail one way and record what the owner did about it.

    early   the watchdog leaves before it can be stood down
    status  it is stood down and then exits nonzero
    write   the stand-down itself is refused
    """
    real = (os.fork, os.write, os.waitpid, os.killpg, os._exit)
    fork, write, waitpid, killpg, leave = real
    seen = {"watchdogs": [], "waited": [], "groups": []}

    def split():
        gate, held = os.pipe()
        pid = fork()
        if pid == 0:
            if mode == "early":
                # Every descriptor closes in ascending order, the sync pipe last.
                os.closerange(3, held + 1)
                leave(0)
            if mode == "status":
                os._exit = lambda _status: leave(3)
            os.close(gate)
            os.close(held)
            return 0
        os.close(held)
        if mode == "early":
            os.read(gate, 1)
        os.close(gate)
        seen["watchdogs"].append(pid)
        return pid

    def refuse(descriptor, data):
        if mode == "write" and data == b".":
            raise OSError(errno.EIO, "forced stand-down failure")
        return write(descriptor, data)

    def wait(pid, options):
        found = waitpid(pid, options)
        if pid in seen["watchdogs"]:
            seen["waited"].append(pid)
        return found

    def group(number, value):
        seen["groups"].append((number, value))
        return killpg(number, value)

    os.fork, os.write, os.waitpid, os.killpg = split, refuse, wait, group
    try:
        yield seen
    finally:
        os.fork, os.write, os.waitpid, os.killpg = fork, write, waitpid, killpg


def reaped_identity_is_not_signalled():
    """After the compiler is reaped, neither the owner nor the watchdog signals its group.

    The group signal is only recorded, never sent. The owner records in a list; the
    watchdog is another process and records through a pipe it inherits.
    """
    fork, write, waitpid, leave = os.fork, os.write, os.waitpid, os._exit
    owner = os.getpid()
    owned, waits = [], []
    descriptors = sorted(os.listdir("/dev/fd"))
    reader, recorded = os.pipe()

    def record(number, value):
        if os.getpid() == owner:
            owned.append((number, value))
        else:
            write(recorded, b"k")

    def drain():
        found = b""
        with contextlib.suppress(BlockingIOError):
            while True:
                part = os.read(reader, 64)
                if not part:
                    break
                found += part
        return found

    try:
        os.set_blocking(reader, False)
        # The recorder can see a call made by a forked child.
        with broken_watchdog("write"):
            os.killpg = record
            pid = fork()
            if pid == 0:
                os.killpg(os.getpid(), signal.SIGKILL)
                leave(0)
            waitpid(pid, 0)
        require(drain() == b"k" and not owned, "the recorder missed a call in a child")

        with broken_watchdog("write") as seen:
            os.killpg = record
            counted = os.waitpid

            def count(pid, options):
                waits.append(pid)
                return counted(pid, options)

            os.waitpid = count
            said = raises(OSError, lambda: artifact.supervise(["/usr/bin/true"]), "reaped: watchdog")
        require("not stood down" in said, f"reaped: {said}")
        require(len(seen["watchdogs"]) == 1 and seen["waited"] == seen["watchdogs"], f"reaped: waits {seen}")
        require(len(waits) == 2 and len(set(waits)) == 2, f"reaped: each owned child is waited once {waits}")
        # The watchdog is reaped, so everything it recorded is in the pipe.
        os.close(recorded)
        recorded = None
        require(not owned, f"the owner signalled a reaped identity {owned}")
        require(drain() == b"", "the watchdog signalled a reaped identity")
    finally:
        os.close(reader)
        if recorded is not None:
            os.close(recorded)
    require(sorted(os.listdir("/dev/fd")) == descriptors, "reaped: descriptors are not balanced")


def watchdog_failures(scratch):
    """A watchdog that fails fails the run, is reaped once and publishes nothing."""
    numbers = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    handlers = [signal.getsignal(n) for n in numbers]
    expected = {"early": "not stood down", "status": "watchdog failed", "write": "not stood down"}
    for mode, words in expected.items():
        descriptors = sorted(os.listdir("/dev/fd"))
        with broken_watchdog(mode) as seen:
            said = raises(OSError, lambda: artifact.supervise(["/usr/bin/true"]), f"{mode}: watchdog")
        require(words in said, f"{mode}: {said}")
        require(len(seen["watchdogs"]) == 1 and seen["waited"] == seen["watchdogs"], f"{mode}: waits {seen}")
        require(sorted(os.listdir("/dev/fd")) == descriptors, f"{mode}: descriptors are not balanced")
        require([signal.getsignal(n) for n in numbers] == handlers, f"{mode}: handlers are not restored")

        fixture = Fixture(scratch, f"watchdog-{mode}")
        output = fixture.base / "out"
        with fixture.session() as (state, environment, _):
            with broken_watchdog(mode):
                raises(OSError, lambda: fixture.acquire(environment, output), f"{mode}: a build")
            require(not (state / artifact.PUBLISHED).exists(), f"{mode}: a failed watchdog published")

    reaped_identity_is_not_signalled()

    # A setup refusal together with a failed stand-down: the refusal is the one raised.
    refusal = OSError(errno.EAGAIN, "forced handler failure")
    install = signal.signal
    refused = []

    def handle(number, handler):
        if number == signal.SIGTERM and not refused:
            refused.append(number)
            raise refusal
        return install(number, handler)

    sleeper = [sys.executable, "-IB", "-c", "import time; time.sleep(600)"]
    with broken_watchdog("write") as seen:
        signal.signal = handle
        try:
            artifact.supervise(sleeper)
            raised = None
        except OSError as error:
            raised = error
        finally:
            signal.signal = install
    require(raised is refusal, f"the setup refusal was replaced by {raised!r}")
    require(seen["waited"] == seen["watchdogs"] and len(seen["waited"]) == 1, f"both: waits {seen}")
    require([value for _, value in seen["groups"]] == [signal.SIGKILL], f"both: signals {seen['groups']}")
    require([signal.getsignal(n) for n in numbers] == handlers, "both: handlers are not restored")

    require(artifact.supervise(["sh", "-c", "exit 0"]) == (0, b""), "a healthy run after the failures")


def unconfirmed_supervision(scratch):
    """A supervision failure ends reuse when it may have left an executable."""
    # (row, watchdog mode, the fake compiler's flag, what is raised, its words)
    rows = (
        ("watch", "status", None, OSError, "watchdog failed"),
        # The lookup of the written output fails once, which proves no absence.
        ("unreadable", "status", None, OSError, "watchdog failed"),
        ("stalled", None, "linger-build", artifact.Rejected, "deadline"),
        ("no-output", "status", "no-output", OSError, "watchdog failed"),
    )
    for row, mode, flag, kind, words in rows:
        for substituted in (False,) if row == "no-output" else (False, True):
            what = f"{row}-{substituted}"
            fixture = Fixture(scratch, f"supervision-{what}")
            output = fixture.base / "out"
            substitute = fixture.base / "substitute"
            made, armed, injected = [], [], []
            if flag:
                (fixture.tools / flag).touch()

            def supervising(original):
                def supervise(*arguments, **options):
                    try:
                        return original(*arguments, **options)
                    except BaseException:
                        made.append(output.exists())
                        if substituted:
                            substitute.write_bytes(b"not ours")
                            os.replace(substitute, output)
                        if row == "unreadable":
                            armed.append(True)
                        raise
                return supervise

            def looking(original):
                def lstat(path, *rest, **options):
                    if armed and os.fspath(path) == str(output):
                        armed.clear()
                        injected.append(True)
                        raise OSError(errno.EIO, "forced lookup failure")
                    return original(path, *rest, **options)
                return lstat

            with fixture.session() as (state, environment, _):
                # Room for the fake compiler to start and write before it stalls.
                clock = ShortClock(15.0) if row == "stalled" else time.monotonic
                config = dataclasses.replace(fixture.config, clock=clock)
                environ = dict(os.environ, **environment)
                broken = broken_watchdog(mode) if mode else contextlib.nullcontext({"watchdogs": []})
                supervised = replaced(artifact, "supervise", supervising)
                with watched_children() as seen, broken as watched, supervised, replaced(os, "lstat", looking):
                    said = raises(kind, lambda: artifact.acquire(
                        config, fixture.argv(output), environ, fixture.root), what)
                require(words in said, f"{what}: {said}")
                require(made == [row != "no-output"], f"{what}: the output at the failure {made}")
                require(len(injected) == (row == "unreadable"), f"{what}: lookup faults {len(injected)}")
                pids = [child.pid for child in seen["children"]] + seen["watchdogs"] + watched["watchdogs"]
                require(seen["children"] and (seen["watchdogs"] or watched["watchdogs"]), f"{what}: {seen}")
                for pid in set(pids):
                    raises(ChildProcessError, lambda: os.waitpid(pid, os.WNOHANG), f"{what}: child {pid} left")
                require(not (state / artifact.PUBLISHED).exists(), f"{what}: published")
                require(fixture.calls() == ["build"], f"{what}: compiler calls {fixture.calls()}")
                found = [entry["event"] for entry in artifact.events(state)]
                later = fixture.base / "later"
                if flag:
                    (fixture.tools / flag).unlink()
                if row == "no-output":
                    require(found == ["build"] and not (state / artifact.INVALID).exists(), f"{what}: {found}")
                    require(fixture.acquire(environment, later) == 0, f"{what}: healthy recovery")
                    continue
                require(found == ["build", "failure"], f"{what}: ledger {found}")
                require((state / artifact.INVALID).exists(), f"{what}: the session stayed valid")
                if substituted:
                    require(output.read_bytes() == b"not ours", f"{what}: the substituted file")
                else:
                    require(output.exists(), f"{what}: an unproven file was removed")
                raises(artifact.Rejected, lambda: fixture.acquire(environment, later), f"{what}: reuse")
                require(fixture.calls() == ["build"] and not later.exists(), f"{what}: a later build")


def exact_compiler_argv(scratch):
    """The producer runs the caller's argv and each hit checks with the caller's own vet list."""
    fixture = Fixture(scratch, "argv")
    other_vet = "-vet-packages:main,other"
    first, second = fixture.base / "first", fixture.base / "second"
    with fixture.session() as (_, environment, _):
        require(fixture.acquire(environment, first) == 0, "producer")
        require(fixture.acquire(environment, second, "-vet", other_vet, "-o:speed") == 0, "delivery")
    found = [json.loads(line) for line in (fixture.tools / "argv").read_text().splitlines()]
    expected = [fixture.argv(first)[1:], ["check", artifact.SOURCE, "-vet", other_vet, "-o:speed"]]
    require(found == expected, f"compiler argv {found}")


def missing_product(scratch):
    """A compiler that succeeds without a product publishes nothing."""
    fixture = Fixture(scratch, "missing-product")
    (fixture.tools / "no-output").touch()
    output = fixture.base / "out"
    with fixture.session() as (state, environment, _):
        raises(artifact.Rejected, lambda: fixture.acquire(environment, output), "a missing product")
        require(not (state / artifact.PUBLISHED).exists(), "a missing product was published")
        require((state / artifact.INVALID).exists(), "a missing product left reuse open")
        found = [entry["event"] for entry in artifact.events(state)]
        require(found == ["build", "failure"], f"missing product ledger {found}")


def traversing_session(scratch):
    """Only the canonical session path is a member, judged apart from any build."""
    fixture = Fixture(scratch, "traversing")
    with fixture.session() as (state, environment, _):
        def member(path):
            chosen = dict(environment, **{artifact.STATE_VARIABLE: str(path)})
            return artifact.member_state(fixture.config, chosen)

        require(member(state) == state, "the canonical session path")
        # The same directory and capability. Only the second keeps the parent's name,
        # so nothing but the canonical comparison can refuse it.
        aliases = fixture.base / "aliases"
        aliases.mkdir()
        (aliases / state.parent.name).symlink_to(state.parent, target_is_directory=True)
        indirect = (state.parent / state.name / ".." / state.name, aliases / state.parent.name / state.name)
        for path in indirect:
            require(os.path.samefile(path, state), f"not the same session: {path}")
            said = raises(artifact.Rejected, lambda: member(path), f"an indirect session path {path}")
            require(said == "session path does not belong to this checkout", f"another refusal: {said}")
        require(artifact.events(state) == [] and fixture.calls() == [], "a membership check built or recorded")


def copy_failure(scratch):
    """A delivery that fails while writing leaves no partial output behind."""
    fixture = Fixture(scratch, "copy-failure")
    output = fixture.base / "second"
    original = os.fchmod

    def refuse(descriptor, mode):
        raise OSError(errno.ENOSPC, "forced copy failure")

    with fixture.session() as (_, environment, _):
        require(fixture.acquire(environment, fixture.base / "first") == 0, "producer")
        os.fchmod = refuse
        try:
            raises(OSError, lambda: fixture.acquire(environment, output), "a failed copy")
        finally:
            os.fchmod = original
        require(not output.exists(), "a failed copy left partial output (noko_artifact.copy_out)")


def toolchain_binding(scratch):
    """The real toolchain identity follows compile inputs and ignores scratch placement."""
    fixture = Fixture(scratch, "toolchain")
    library = fixture.tools / "odinroot" / "base" / "runtime.odin"
    library.parent.mkdir(parents=True)
    library.write_text("package runtime\n")
    path = os.environ["PATH"]

    def identity(**extra):
        return artifact.toolchain_identity(fixture.config, {"PATH": path, **extra})

    before = identity()
    scratch_only = identity(TMPDIR="elsewhere", ODIN_BUILD_ROOT="elsewhere", ODIN_TEST_NAMES="a")
    require(scratch_only == before, "scratch placement changed the toolchain")
    for name in ("MACOSX_DEPLOYMENT_TARGET", "ODIN_ROOT", "SDKROOT", "ZERO_AR_DATE"):
        require(identity(**{name: "changed"}) != before, f"{name} is not bound")
    library.write_text("package changed\n")
    require(identity() != before, "a toolchain library change is not bound")
    library.write_text("package runtime\n")
    with open(fixture.tools / "odin", "a") as compiler:
        compiler.write("# changed\n")
    require(identity() != before, "changed compiler bytes are not bound")


def gitlink_binding(scratch):
    """The real submodule identity rejects missing, moved and modified pins."""
    outer, inner = "vendor/outer", "vendor/outer/vendor/inner"
    good = [f" {'a' * 40} {outer} (v1)", f" {'b' * 40} {inner} (v1)"]
    state = {}

    def answer(directory, *args):
        if args[0] == "config":
            return f"submodule.outer.path {outer}\n"
        if args[0] == "submodule":
            return "".join(f"{line}\n" for line in state["lines"])
        return " M source\n" if str(directory).endswith(state["dirty"]) else ""

    def identity(lines=good, dirty="no such path"):
        state.update(lines=lines, dirty=dirty)
        return artifact.gitlink_identity(scratch)

    original = artifact.git_output
    artifact.git_output = answer
    try:
        before = identity()
        moved = [good[0], f" {'c' * 40} {inner} (v2)"]
        require(identity(moved) != before, "a recursive pin is not bound")
        raises(artifact.Rejected, lambda: identity([]), "a missing submodule")
        raises(artifact.Rejected, lambda: identity([good[0], "+" + good[1][1:]]), "a differing pin")
        raises(artifact.Rejected, lambda: identity(dirty=inner), "a modified submodule")
    finally:
        artifact.git_output = original


def routed_commands(scratch):
    """Inside a session the CLI routes scripts, falls back unchanged and rejects forgeries."""
    fixture = Fixture(scratch, "routed")
    output = fixture.base / "out"
    argv = fixture.argv(output, "-vet", VET, "-o:speed", "-define:RUNHOST_DRIVER=true")
    with artifact.session(artifact.Config(), build_dir(ROOT)) as (state, environment, errors):
        inside = dict(os.environ, **environment)
        inside["PATH"] = f"{fixture.tools}{os.pathsep}{inside['PATH']}"
        os.environ[artifact.STATE_VARIABLE] = str(state)
        try:
            routed = artifact.command([*argv[:-1], Path(argv[-1])])
        finally:
            del os.environ[artifact.STATE_VARIABLE]
        require(routed == [sys.executable, "-IB", str(SCRIPT), "build", "--", *argv],
                f"routed argv {routed}")

        (fixture.tools / "fail-build").touch()
        # The fallback keeps the compiler's own status.
        require(subprocess.run(routed, cwd=ROOT, env=inside).returncode == 7, "fallback status")
        launched = [json.loads(line) for line in (fixture.tools / "argv").read_text().splitlines()]
        require(launched == [argv[1:]], f"fallback argv {launched}")
        found = [(entry["event"], entry["reason"]) for entry in artifact.events(state)]
        require(found == [("fallback", "unsupported-flag")], f"fallback ledger {found}")

        forged = dict(inside, **{artifact.CAPABILITY_VARIABLE: "0" * 64})
        done = subprocess.run(routed, cwd=ROOT, env=forged, capture_output=True)
        require(done.returncode == artifact.REJECTED, f"forged CLI status {done.returncode}")
        require(fixture.calls() == ["build"] and not output.exists(), "a forged CLI call launched a build")
    require(not errors and not state.exists(), "routed session residue")


def release_dispatch(scratch):
    """`release OUTPUT` runs the build:noko recipe itself."""
    fixture = Fixture(scratch, "release-dispatch")
    environment = {k: v for k, v in os.environ.items() if k not in SESSION_VARIABLES}
    environment["PATH"] = f"{fixture.tools}{os.pathsep}{environment['PATH']}"
    output = fixture.base / "noko"
    command = [sys.executable, "-IB", str(SCRIPT), "release", str(output)]
    require(subprocess.run(command, cwd=ROOT, env=environment).returncode == 0, "release status")
    launched = [json.loads(line) for line in (fixture.tools / "argv").read_text().splitlines()]
    require(launched == [artifact.release_recipe(ROOT, output)[1:]], f"release argv {launched}")


def relocated_root(scratch):
    """The owner's session follows a relocated, linked build root and leaves nothing."""
    fixture = Fixture(scratch, "relocated")
    physical, linked = fixture.base / "physical", fixture.base / "linked"
    physical.mkdir()
    linked.symlink_to(physical)
    seen = fixture.base / "seen"
    record = (
        "import os, sys; from pathlib import Path; "
        "Path(sys.argv[1]).write_text("
        "os.environ['NOKO_ARTIFACT_STATE'] + chr(10) + os.environ['TMPDIR'])"
    )
    saved = os.environ.get("ODIN_BUILD_ROOT")
    os.environ["ODIN_BUILD_ROOT"] = str(linked)
    try:
        status = artifact.run([sys.executable, "-IB", "-c", record, str(seen)], fixture.config)
    finally:
        if saved is None:
            del os.environ["ODIN_BUILD_ROOT"]
        else:
            os.environ["ODIN_BUILD_ROOT"] = saved
    require(status == 0, "relocated owner status")
    state, temporary = map(Path, seen.read_text().splitlines())
    require(state.parent == physical / artifact.session_parent_name(fixture.root),
            f"session outside the relocated root {state}")
    require(temporary == state and not state.exists(), "relocated session scratch or residue")


def mise_inventory(text):
    """Every way the mise file differs from the pinned wrapper inventory."""
    prefix = "python -IB scripts/noko_artifact.py build -- "
    helper_sites = [line.strip() for line in text.splitlines() if "noko_artifact.py build" in line]
    errors = [f"malformed wrapped mise site: {site[:120]}" for site in helper_sites
              if not site.startswith(prefix + "odin build odin/cmd/noko ") or site.count("noko_artifact.py") != 1]
    found = Counter()
    for name, task in tomllib.loads(text)["tasks"].items():
        run = task.get("run", "")
        for script in run if isinstance(run, list) else [run]:
            found[name] += sum("noko_artifact.py build" in line for line in script.splitlines())
    expected = Counter(f"verify:{name}" for name in ROLLOUT_MISE_SITES)
    errors += [f"missing wrapped site in {name}" for name in sorted(expected - +found)]
    errors += [f"unlisted wrapped site in {name}" for name in sorted(+found - expected)]
    if len(helper_sites) != len(ROLLOUT_MISE_SITES):
        errors.append(f"{len(helper_sites)} mise lines use the helper, expected {len(ROLLOUT_MISE_SITES)}")
    return errors


def inventory_controls(text):
    """The inventory refuses a removed, duplicated, broken and substituted site."""
    wrapper = "python -IB scripts/noko_artifact.py build -- "
    lines = text.splitlines(keepends=True)
    sites = [at for at, line in enumerate(lines) if line.lstrip().startswith(wrapper)]
    first, second = sites[0], sites[1]

    def edited(changes):
        return "".join(changes.get(at, line) for at, line in enumerate(lines))

    unwrapped = lines[first].replace(wrapper, "")
    broken = lines[first].replace("python -IB ", "python ")
    for name, changed in (
        ("a removed site", edited({first: unwrapped})),
        ("a duplicate site", edited({first: lines[first] * 2})),
        ("a broken prefix", edited({first: broken})),
        # The total stays the same, so only the task names can tell.
        ("an equal-count substitution", edited({first: unwrapped, second: lines[second] * 2})),
    ):
        require(changed != text and mise_inventory(changed), f"the inventory accepted {name}")


SHELL_FIXTURE = "test_completion/check.py"
MOCK_DISPATCH = (
    '    if script == "scripts/noko_artifact.py" and args[:6] == ["-IB", script, "build", "--", "odin", "build"]:\n'
    '        os.execv(str(tree / "bin/odin"), args[4:])\n'
)


def mock_dispatch_error(source):
    """Check that the one credited helper reference is the fake Odin dispatch."""
    try:
        outer = ast.parse(source)
    except SyntaxError:
        return "invalid fixture Python"
    assignments = []
    for statement in outer.body:
        if isinstance(statement, ast.Assign):
            targets = statement.targets
        elif isinstance(statement, (ast.AnnAssign, ast.AugAssign)):
            targets = [statement.target]
        else:
            continue
        if any(isinstance(node, ast.Name) and isinstance(node.ctx, ast.Store) and node.id == "SHELL_DOUBLE"
               for target in targets for node in ast.walk(target)):
            assignments.append(statement)
    if len(assignments) != 1:
        return "expected one top-level SHELL_DOUBLE assignment"
    statement = assignments[0]
    if (not isinstance(statement, ast.Assign) or len(statement.targets) != 1
            or not isinstance(statement.targets[0], ast.Name)
            or not isinstance(statement.value, ast.Constant) or not isinstance(statement.value.value, str)):
        return "expected a literal SHELL_DOUBLE string"
    embedded = statement.value.value
    try:
        inner = ast.parse(embedded)
    except SyntaxError:
        return "invalid embedded Python"
    literal = ast.get_source_segment(source, statement.value)
    if (source.count(MOCK_DISPATCH) != 1 or literal.count(MOCK_DISPATCH) != 1
            or embedded.count(MOCK_DISPATCH) != 1):
        return "expected one exact dispatch guard in the fixture and in SHELL_DOUBLE"
    expected = ast.dump(ast.parse(dedent(MOCK_DISPATCH)).body[0])
    lines = embedded.splitlines(keepends=True)
    if not any(isinstance(node, ast.If) and ast.dump(node) == expected
               and "".join(lines[node.lineno - 1:node.end_lineno]) == MOCK_DISPATCH
               for node in ast.walk(inner)):
        return "dispatch guard must be an if with a single fake Odin exec"
    return None


def script_inventory(sources):
    """Return the first mismatch in the routed source inventory, if any."""
    error = (mock_dispatch_error(sources[SHELL_FIXTURE]) if SHELL_FIXTURE in sources
             else "missing fixture")
    if error:
        return f"mock dispatch in {SHELL_FIXTURE}: {error}"
    found = sorted(path for path, source in sources.items()
                   if source.count("noko_artifact.py") > int(path == SHELL_FIXTURE)
                   or source.count("noko_artifact.command("))
    if found != sorted(ROLLOUT_SCRIPTS):
        difference = ", ".join(map(repr, sorted(set(found) ^ set(ROLLOUT_SCRIPTS))))
        return f"routed scripts differ: {{{difference}}}"
    return None


def script_inventory_controls(sources):
    fixture = sources[SHELL_FIXTURE]
    manifest_path = "workflow_manifest/gate.sh"
    manifest = sources[manifest_path]
    new_python, new_shell = "inventory_control/check.py", "inventory_control/gate.sh"
    require(new_python not in sources and new_shell not in sources, "script inventory control paths already exist")
    argv = ('subprocess.run(["python", "-IB", "scripts/noko_artifact.py", '
            '"build", "--", "odin", "build", "odin/cmd/noko"], check=True)\n')
    factory = ('import noko_artifact\n'
               'subprocess.run(noko_artifact.command(["odin", "build", "odin/cmd/noko"]), check=True)\n')
    prefix = "python -IB scripts/noko_artifact.py build -- "
    unwrapped = edited_source(manifest, prefix, "")
    wrapped = next(line for line in manifest.splitlines() if line.lstrip().startswith(prefix))
    for changes, paths in (
        ({new_python: argv}, [new_python]),
        ({new_shell: wrapped + "\n"}, [new_shell]),
        ({SHELL_FIXTURE: edited_source(fixture, 'SHELL_DOUBLE = r"""', argv + 'SHELL_DOUBLE = r"""')},
         [SHELL_FIXTURE]),
        ({SHELL_FIXTURE: edited_source(fixture, 'if __name__ == "__main__":\n',
                                      factory + 'if __name__ == "__main__":\n')}, [SHELL_FIXTURE]),
        ({SHELL_FIXTURE: edited_source(fixture, 'tree = Path(os.environ["SHELL_TEST_TREE"])\n',
                                      argv + 'tree = Path(os.environ["SHELL_TEST_TREE"])\n')}, [SHELL_FIXTURE]),
        ({manifest_path: unwrapped}, [manifest_path]),
        ({manifest_path: unwrapped, new_python: argv}, [new_python, manifest_path]),
    ):
        expected = "routed scripts differ: {" + ", ".join(map(repr, paths)) + "}"
        actual = script_inventory({**sources, **changes})
        require(actual == expected, f"script inventory control for {paths}: expected {expected}, found {actual}")

    exact_guard = "expected one exact dispatch guard in the fixture and in SHELL_DOUBLE"
    for name, changed, diagnosis in (
        ("removed guard", edited_source(fixture, MOCK_DISPATCH, ""), exact_guard),
        ("duplicate guard", edited_source(fixture, MOCK_DISPATCH, MOCK_DISPATCH * 2), exact_guard),
        ("changed prefix", edited_source(fixture, '["-IB", script, "build", "--", "odin", "build"]',
                                        '["-IB", script, "build", "--bad", "odin", "build"]'), exact_guard),
        ("changed fake target", edited_source(fixture, 'str(tree / "bin/odin"), args[4:]',
                                             'str(tree / "bin/python"), args[4:]'), exact_guard),
        ("changed argv slice", edited_source(fixture, 'str(tree / "bin/odin"), args[4:]',
                                            'str(tree / "bin/odin"), args[5:]'), exact_guard),
        ("extra guard statement", edited_source(fixture, MOCK_DISPATCH, MOCK_DISPATCH + "        pass\n"),
         "dispatch guard must be an if with a single fake Odin exec"),
        ("guard inside a string", edited_source(fixture, MOCK_DISPATCH,
                                                "    '''\n" + MOCK_DISPATCH + "    '''\n"),
         "dispatch guard must be an if with a single fake Odin exec"),
        ("duplicate assignment", fixture + '\nSHELL_DOUBLE = ""\n',
         "expected one top-level SHELL_DOUBLE assignment"),
    ):
        expected = f"mock dispatch in {SHELL_FIXTURE}: {diagnosis}"
        actual = script_inventory({**sources, SHELL_FIXTURE: changed})
        require(actual == expected, f"script inventory control for {name}: expected {expected}, found {actual}")


def edited_source(source, anchor, replacement):
    require(source.count(anchor) == 1 and anchor != replacement, f"invalid script inventory control anchor {anchor!r}")
    return source.replace(anchor, replacement, 1)


def wired_sites():
    """Every eligible mise build and the pilot go through the helper."""
    prefix = "python -IB scripts/noko_artifact.py build -- "
    excluded = ("-define:", "-thread-count", "-custom-attribute", "-debug", "-o:none")
    plain, wrapped = [], 0
    text = (ROOT / "mise.toml").read_text()
    lines = text.splitlines()
    errors = mise_inventory(text)
    require(not errors, f"mise inventory: {errors}")
    inventory_controls(text)
    for line in lines:
        text = line.strip()
        start = text.find("odin build odin/cmd/noko ")
        if start < 0 or any(word in text for word in excluded) or "-o:" not in text:
            continue
        if text.startswith(prefix):
            wrapped += 1
        elif start == 0:
            plain.append(text)
    require(wrapped > 1, "no wrapped mise sites")
    require(len(plain) == 1 and "storagecli -o:speed" in plain[0],
            f"only the build:noko fallback stays direct, found {len(plain)}")
    release = artifact.release_recipe(ROOT, "somewhere/noko")
    require([*release[:-1], '-out:"$work/noko"'] == plain[0].split(), "release recipe differs from build:noko")
    opted_in = [
        'if [ -n "${NOKO_ARTIFACT_STATE:-}" ]; then',
        'python -IB scripts/noko_artifact.py release "$work/noko"',
        "else",
        plain[0],
        "fi",
    ]
    with (ROOT / "mise.toml").open("rb") as handle:
        script = [line.strip() for line in tomllib.load(handle)["tasks"]["build:noko"]["run"].splitlines()]
    require(any(script[at:at + len(opted_in)] == opted_in for at in range(len(script))),
            "build:noko does not elect the session build")
    tests = ROOT / "tests"
    sources = {str(path.relative_to(tests)): path.read_text()
               for pattern in ROLLOUT_PATTERNS for path in tests.rglob(pattern)
               if path.parent.name != "noko_artifact"}
    pilot = sources.get("graphql_manager/check.py", "")
    require('noko_artifact.command(["odin", "build", "odin/cmd/noko"' in pilot, "the pilot is not wired")
    error = script_inventory(sources)
    require(error is None, error)
    script_inventory_controls(sources)


def real_consumers(scratch):
    """Two isolated processes share one real build and each owns its copy."""
    def deliver(environment, name):
        folder = scratch / name
        folder.mkdir()
        binary = folder / "noko"
        command = [sys.executable, "-IB", str(SCRIPT), "build", "--", "odin", "build", artifact.SOURCE,
                   "-vet", RELEASE_VET, "-o:speed", f"-out:{binary}"]
        subprocess.run(command, cwd=ROOT, env=environment, check=True, timeout=1800)
        return binary

    def help_of(binary):
        done = subprocess.run([binary, "storage", "--help"], cwd=binary.parent, capture_output=True, timeout=60)
        return done.returncode, done.stdout, done.stderr

    def consume(state, environment):
        before = len(artifact.events(state))
        published = (state / artifact.PUBLISHED).exists()
        first, second = deliver(environment, "consumer-a"), deliver(environment, "consumer-b")
        found = [entry["event"] for entry in artifact.events(state)[before:]]
        expected = ["check", "copy"] * 2 if published else BUILD_EVENTS
        require(found == expected, f"real ledger {found}")
        return first, second

    if os.environ.get(artifact.STATE_VARIABLE):
        first, second = consume(Path(os.environ[artifact.STATE_VARIABLE]), dict(os.environ))
    else:
        with artifact.session(artifact.Config(), build_dir(ROOT)) as (state, environment, errors):
            first, second = consume(state, dict(os.environ, **environment))
        require(not errors and not state.exists(), "real session residue")

    digest = hashlib.sha256(first.read_bytes()).digest()
    require(hashlib.sha256(second.read_bytes()).digest() == digest, "real bytes differ")
    require(first.stat().st_ino != second.stat().st_ino, "real consumers share an inode")

    reference = scratch / "release" / "noko"
    reference.parent.mkdir()
    shutil.copy2(ROOT / ".raven" / "bin" / "noko", reference)
    missing = help_of(reference)
    require(help_of(first) == missing and help_of(second) == missing, "missing sibling behavior differs")
    for binary in (first, second, reference):
        shutil.copy2(ROOT / ".raven" / "bin" / "noko-storage", binary.parent / "noko-storage")
    status, out, err = help_of(reference)
    require(status == 0 and out.startswith(b"Usage: noko storage <command>") and not err, "release help")
    # Help starts no worker, so the sibling must not change a single byte.
    require(missing == (status, out, err), "storage help depends on the sibling")
    require(help_of(first) == (status, out, err) == help_of(second), "delivered help differs")
    first.write_bytes(b"")
    require(help_of(second) == (status, out, err), "a consumer change reached its peer")


def main():
    saved = {name: os.environ.pop(name) for name in SESSION_VARIABLES if name in os.environ}
    with tempfile.TemporaryDirectory(dir=build_dir(ROOT), prefix="run.") as temporary:
        scratch = Path(temporary).resolve()
        for case in (reuse_and_isolation, unsupported_recipes, forged_sessions, tampering,
                     retired_hako_fingerprint, retired_tls_fingerprint, loaded_data,
                     independent_owners, failures, standalone, owner_status, cleanup_failure, child_lifetime,
                     acquisition_failures, exact_compiler_argv, missing_product, traversing_session, producer_close_decides, toolchain_binding, gitlink_binding,
                     routed_commands, release_dispatch, relocated_root, unreadable_inputs, unconfirmed_delivery,
                     output_replaced_at_first_observation, replaced_during_final_sample,
                     unconfirmed_supervision,
                     bounded_acquisition, destination_faults, expired_decisions):
            case(scratch)
            print(f"ok   {case.__name__}", flush=True)
        wired_sites()
        print("ok   wired_sites", flush=True)
        os.environ.update(saved)
        if check_modes.release():
            real_consumers(scratch)
            print("ok   real_consumers", flush=True)
        else:
            print("real consumers: release run only", flush=True)
        # Last, so a failure here does not hide the evidence of the cases above.
        copy_failure(scratch)
        print("ok   copy_failure", flush=True)
    print("noko artifact gate ok")


if __name__ == "__main__":
    main()
