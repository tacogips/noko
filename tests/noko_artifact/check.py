#!/usr/bin/env python3
"""Gate for scripts/noko_artifact.py.

Synthetic fixtures use a fake compiler to force ownership failures. The last
part compiles the real Noko once and delivers it to two isolated consumers.
Contract: docs/migration/noko-speed-build-ownership.md.
"""

import contextlib
import errno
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
from pathlib import Path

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
# The manager pilot and every rollout script listed in the design.
ROLLOUT_SCRIPTS = 64
# Every mise line that names the helper's build mode, each in the exact wrapped form.
ROLLOUT_MISE_SITES = 66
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
import hashlib, json, os, sys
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
if (here / ("fail-" + sys.argv[1])).exists():
    sys.exit(7)
if sys.argv[1] == "build" and (here / "no-output").exists():
    sys.exit(0)
if sys.argv[1] == "build":
    out = Path(next(a[5:] for a in sys.argv if a.startswith("-out:")))
    out.write_bytes(hashlib.sha256(Path("odin/cmd/noko/main.odin").read_bytes()).digest())
    out.chmod(0o755)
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

    tls_tree, sqlite_tree = "vendor/odin-http-client/.raven/tls", "vendor/hako/.raven"
    require({tls_tree, sqlite_tree} <= set(artifact.PREPARED_TREES), "a prepared tree is not fingerprinted")
    for name, damage in (("master", rewrite_master), ("hardlink", link_master),
                         ("symlink", swapped_master), ("source", same_size_source),
                         ("embedded", embedded_data), ("tls", prepared(tls_tree, "patched.odin")),
                         ("sqlite", prepared(sqlite_tree, "libhako_sqlite.a")), ("pin", moved_pin)):
        fixture = Fixture(scratch, f"tamper-{name}")
        with fixture.session() as (state, environment, errors):
            require(fixture.acquire(environment, fixture.base / "first") == 0, "producer")
            damage(fixture, state)
            output = fixture.base / "second"
            raises(artifact.Rejected, lambda: fixture.acquire(environment, output), name)
            require(not output.exists(), f"{name} delivered")
            require(fixture.calls().count("build") == 1, f"{name} rebuilt as a hit")
        require(not errors and not state.exists(), f"{name} residue")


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
        indirect = state.parent / state.name / ".." / state.name
        replaced = dict(environment, **{artifact.STATE_VARIABLE: str(indirect)})
        raises(artifact.Rejected, lambda: fixture.acquire(replaced, output), "a traversing session path")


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


def wired_sites():
    """Every eligible mise build and the pilot go through the helper."""
    prefix = "python -IB scripts/noko_artifact.py build -- "
    excluded = ("-define:", "-thread-count", "-custom-attribute", "-debug", "-o:none")
    plain, wrapped = [], 0
    lines = (ROOT / "mise.toml").read_text().splitlines()
    helper_sites = [line.strip() for line in lines if "noko_artifact.py build" in line]
    malformed = [text for text in helper_sites if not text.startswith(prefix + "odin build odin/cmd/noko ")]
    require(not malformed, f"malformed wrapped mise sites: {[text[:120] for text in malformed]}")
    require(len(helper_sites) == ROLLOUT_MISE_SITES,
            f"{len(helper_sites)} mise sites use the helper, expected {ROLLOUT_MISE_SITES}")
    for line in lines:
        text = line.strip()
        start = text.find("odin build odin/cmd/noko ")
        if start < 0 or any(word in text for word in excluded) or "-o:" not in text:
            continue
        if text.startswith(prefix):
            wrapped += 1
        elif start == 0:
            plain.append(text)
        require(text.count("noko_artifact.py") <= 1, "a site is wrapped twice")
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
    pilot = (ROOT / "tests" / "graphql_manager" / "check.py").read_text()
    require('noko_artifact.command(["odin", "build", "odin/cmd/noko"' in pilot, "the pilot is not wired")
    scripts = [path for pattern in ROLLOUT_PATTERNS for path in (ROOT / "tests").rglob(pattern)
               if path.parent.name != "noko_artifact"]
    routed = [path for path in scripts
              if any(word in path.read_text() for word in ("noko_artifact.py", "noko_artifact.command("))]
    require(len(routed) == ROLLOUT_SCRIPTS, f"{len(routed)} scripts route builds, expected {ROLLOUT_SCRIPTS}")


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
        for case in (reuse_and_isolation, unsupported_recipes, forged_sessions, tampering, loaded_data,
                     independent_owners, failures, standalone, owner_status, cleanup_failure, child_lifetime,
                     acquisition_failures, exact_compiler_argv, missing_product, toolchain_binding, gitlink_binding,
                     routed_commands, release_dispatch, relocated_root):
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
