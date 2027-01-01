"""Run the composed delivery journey with additional checks at the native API boundary."""

from collections import Counter
from contextlib import ExitStack
from dataclasses import dataclass
import filecmp
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import stat
import sys
from time import monotonic
from types import SimpleNamespace
import unittest

ROOT = Path(__file__).resolve().parents[3]
FIXTURES = ROOT / "tests/desktop_delivery"
SERVICES = Path(__file__).resolve().parent


def load(name, source):
    spec = importlib.util.spec_from_file_location(name, FIXTURES / source)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


help_fixture = load("delivery_help", "core/check_help.py")
api = load("delivery_stage", "build_stage/check.py")
command = load("delivery_command", "command/check.py")
observations = load("private_delivery_observations", SERVICES / "delivery_observations.py")
records = load("private_delivery_records", SERVICES / "delivery_records.py")
sys.path.insert(0, str(SERVICES.parent))
from launch_custody import HeldFile, identity, no_extended_acl  # noqa: E402
import launcher_darwin as darwin  # noqa: E402
from launcher_receipt import MAX_RECORD  # noqa: E402
from offline_launcher import SOKO_REVISION  # noqa: E402

FIXTURE_PAIRS = (("1.0.0", 1), ("1.1.0", 2))
VERBS = ("build", "stage", "inspect")
COMPONENTS = (
    (b"vendor/emaki", True),
    (b"vendor/hako/.raven/libhako_sqlite.a", False),
    (b"vendor/odin-http-client/.raven/tls", True),
    (b"vendor/soko", True),
)
PRIVATE_DIR = stat.S_IFDIR | 0o700


def sandbox_script(binary, blocked=None):
    profile = '(version 1) (allow default) (deny network*)'
    if blocked is not None:
        profile += f' (deny file-write-create (literal {json.dumps(str(blocked), ensure_ascii=False)}))'
    args = ["/usr/bin/sandbox-exec", "-p", profile, str(binary)]
    return os.fsencode('#!/bin/sh\nexec ' + shlex.join(args) + ' "$@"\n')


def sandbox_command(path, binary, blocked=None):
    path.write_bytes(sandbox_script(binary, blocked))
    path.chmod(0o700)
    return path


def record_stage_sidecar(path, staged, measured_roles, *, validated_record=None):
    """Keep the bounded decoder input and independent facts in the rehearsal log."""
    pin = staged["bundle_pin"]
    evidence = {
        "bundle_pin": pin,
        "version": staged["version"],
        "build_number": staged["build_number"],
        "tree_digest": staged["tree_digest"],
        "roles": {role: {"name": api.ROLES[role], "length": length, "sha256": digest.hex()}
                  for role, (length, digest) in measured_roles.items()},
    }
    try:
        with open(path, "rb", opener=lambda leaf, flags: os.open(
                leaf, flags | os.O_NOFOLLOW | os.O_NONBLOCK)) as stream:
            info = os.fstat(stream.fileno())
            if (info.st_mode != (stat.S_IFREG | 0o600) or info.st_nlink != 1
                    or info.st_uid != os.geteuid()):
                raise ValueError("bundle record is not a private regular file")
            record = stream.read(MAX_RECORD + 1)
        if validated_record is not None and record != validated_record:
            raise ValueError("prevalidated bundle record changed")
        evidence["record_length"] = len(record)
        if len(record) > MAX_RECORD:
            raise ValueError("bundle record exceeds the read bound")
        evidence["record_hex"] = record.hex()
        if command.bundle_roles(record, pin) != measured_roles:
            raise ValueError("bundle record roles differ from measured staged images")
        if record[-32:].hex() != staged["tree_digest"]:
            raise ValueError("bundle record tree digest differs from the native stage result")
    except (OSError, ValueError) as error:
        if validated_record is None:
            evidence.update(result="refused", error=str(error))
        raise
    else:
        evidence["result"] = "matched"
        return record
    finally:
        if "result" in evidence:
            print("Native stage sidecar " + json.dumps(evidence, sort_keys=True), flush=True)


def scan_deadline():
    deadline = monotonic() + 180

    def tick():
        if monotonic() >= deadline:
            raise ValueError("delivery custody read timed out")

    return tick


@dataclass(frozen=True, slots=True, repr=False)
class Executable:
    file: HeldFile
    digest: bytes

    @classmethod
    def hold(cls, stack, path, script=None):
        file = HeldFile.open(stack, path, executable=True)
        info = file.info
        assert info.st_uid == os.geteuid() and info.st_nlink == 1 and not info.st_mode & 0o7022
        no_extended_acl(file.fd)
        digest = darwin.image_digest(file.fd, info.st_size, scan_deadline())
        if script is not None:
            assert info.st_mode == stat.S_IFREG | 0o700
            assert info.st_size == len(script) and os.pread(file.fd, len(script) + 1, 0) == script
            assert digest == hashlib.sha256(script).digest()
        pinned = cls(file, digest)
        pinned.recheck()
        return pinned

    def recheck(self):
        self.file.recheck()
        no_extended_acl(self.file.fd)
        assert darwin.fd_path(self.file.fd) == os.fsencode(self.file.path)
        assert darwin.image_digest(self.file.fd, self.file.info.st_size, scan_deadline()) == self.digest
        self.file.recheck()

    def evidence(self):
        return (os.fsencode(self.file.path), identity(self.file.info), self.digest)


@dataclass(frozen=True, slots=True, repr=False)
class InputNode:
    parent: int
    leaf: bytes
    fd: int
    path: bytes
    mode: int
    device: int
    stable: bytes
    size: int

    @classmethod
    def hold(cls, stack, parent, leaf, path, mode, device):
        fd, held = darwin.open_node(stack, parent, leaf, mode, device)
        return cls(parent, leaf, fd, path, mode, device, held.stable(), held.size)

    def recheck(self):
        assert darwin.fd_path(self.fd) == self.path
        darwin.checked_node(self.parent, self.leaf, self.fd, self.mode, self.device, self.stable)


class CheckedRun(command.OfflineRun):
    """Attach readback and refusal checks to the two real product generations."""

    def __init__(self, setup):
        super().__init__(setup.command, setup.work)
        try:
            self.setup = setup
            self.generations = {}
            self.staged = set()
            self.pairs = ()
            self._rows = ()
            self._capture_failed = False
            self._packaging = False
            self._build = self._stage = self._workspace = None
            self._build_pin = self._bundle_pin = None
            self._inputs = None
            self._parent, self._group = os.getpid(), os.getpgrp()
            self.api_work = self.path / "api-workspace"
            self.api_work.mkdir(mode=0o700)
            self.verify_inputs()
        except BaseException:
            self.handles.close()
            raise

    def driver(self, verb, *args, **options):
        return api.run([self.setup.stage_driver, verb, *args], self.env, **options)

    def verify_inputs(self):
        setup = self.setup
        self.driver("wrong-root", self.api_work)
        for directory, pin in ((setup.source, setup.source_digest), (setup.toolchain, setup.toolchain_digest)):
            assert self.driver("snapshot", directory).stdout == pin.encode("ascii") + b"\n"
        args = [setup.source, setup.toolchain, setup.revision, setup.source_digest,
                setup.toolchain_digest, "1.0.0", "1"]
        refused = self.driver("build-ungranted", self.api_work, *args, expected=1)
        assert b"Authority" in refused.stderr.split()
        args[3] = ("a" if setup.source_digest[0] != "a" else "b") + setup.source_digest[1:]
        refused = self.driver("build", self.api_work, *args, expected=1)
        assert b"Stale" in refused.stderr.split() and not list(self.api_work.iterdir())

    def invoke(self, args, **options):
        verb = args[0] if args else None
        if verb in ("build", "stage") and options.get("authorize"):
            return self._capture(args, options)
        if verb == "inspect" and not self._packaging:
            return self._capture(args, options)
        if verb == "package":
            assert not self._capture_failed and len(self.pairs) == len(FIXTURE_PAIRS) and not self._rows
            self._packaging = True
        return super().invoke(args, **options)

    def _capture(self, args, options):
        progress = self.setup.progress
        fixture, step = len(self.pairs), len(self._rows)
        progress.slot = ("fixture-1", "fixture-2", "after-pair")[fixture]
        progress.reason = "unexpected selected invocation"
        assert not self._capture_failed
        self._capture_failed = True
        assert fixture < len(FIXTURE_PAIRS)
        version, number = FIXTURE_PAIRS[fixture]
        verb = VERBS[step]
        tail = (
            ("build", "--version", version, "--build-number", str(number)),
            ("stage", "--build", self._build_pin),
            ("inspect", "--bundle", self._bundle_pin),
        )[step]
        authorize = verb != "inspect"
        assert type(args) in (list, tuple) and all(type(word) is str for word in args)
        assert tuple(args) == tail
        assert (len(options) == 1 and options.get("authorize") is True
                if authorize else not options)

        progress.reason = "pre-invocation custody"
        assert self.command == self.setup.command
        if self._inputs is None:
            self._prepare_inputs()
            self._custody()
            self._workspace = observations.workspace_start(self.workspace_fd, icon_digest=self._icon_digest)
        self._custody()
        observations.recheck(self.workspace_fd, self._workspace)
        self._custody()

        progress.reason = "observed " + verb
        image = os.fsencode(self.setup.product)
        argv = (os.fsencode(self.setup.command), *(os.fsencode(word) for word in tail))
        before = (self._issued, self._consumed)
        waited = self._invoke_observed(tail, authorize=authorize, image=image)
        self._custody()
        assert observations.waited_matches(waited, argv=argv, authorize=authorize, image=image,
                                           parent=self._parent, group=self._group)
        assert (waited.issued_before, waited.consumed_before) == before
        assert (waited.issued_after, waited.consumed_after) == (self._issued, self._consumed)
        prior_waits = tuple(row for _, _, rows in self.pairs for row in rows) + self._rows
        assert all((row.pid, row.birth_us) != (waited.pid, waited.birth_us) for row in prior_waits)
        if prior_waits:
            assert before[0] >= prior_waits[-1].issued_after and before[1] >= prior_waits[-1].consumed_after

        progress.reason = verb + " publication and result"
        result = waited.result
        rows = (*self._rows, waited)
        if verb == "build":
            build = observations.observe_build(self.workspace_fd, self._workspace, version=version,
                                               floor=1, number=number, inputs=self._inputs)
            pin = observations.checked_build_pin(version, 1, number, build=build, result=result)
            self._build, self._build_pin, self._workspace = build, pin, build.workspace
            self._rows = rows
            self._custody()
            progress.reason = "original build controls"
            self.verify_build(tail, pin)
        elif verb == "stage":
            stage = observations.observe_stage(self.workspace_fd, self._build, version=version,
                                               floor=1, number=number)
            pin = observations.checked_bundle_pin(stage.expected, result)
            self._stage, self._bundle_pin, self._workspace = stage, pin, stage.workspace
            self._rows = rows
            self._custody()
            progress.reason = "original stage controls"
            self.verify_stage(self._build_pin, json.loads(result[1]), stage.publication.record)
        else:
            expected = self._stage.expected
            observations.recheck(self.workspace_fd, self._workspace)
            assert observations.row_matches(expected, verb, result)
            assert observations.compare(expected, build=rows[0], stage=rows[1], inspect=rows[2])
            self.pairs += ((self._build, self._stage, rows),)
            self._build = self._stage = self._build_pin = self._bundle_pin = None
            self._rows = ()
        progress.reason = "post-invocation custody"
        self._custody()
        observations.recheck(self.workspace_fd, self._workspace)
        self._custody()
        self._capture_failed = False
        progress.reason = "original delivery journey"
        return result

    def _prepare_inputs(self):
        setup = self.setup
        source_pin, toolchain_pin = bytes.fromhex(setup.source_digest), bytes.fromhex(setup.toolchain_digest)
        source, toolchain = self.build_fds
        roots = tuple(darwin.sample(fd) for fd in (source, toolchain))
        ids = tuple(info.identity() for info in roots)
        expected_frame = (b"".join(ids) + source_pin + toolchain_pin + setup.revision.encode("ascii")
                          + SOKO_REVISION + (1).to_bytes(8, "big") + b"\x01\x01")
        assert self.build_frame == expected_frame
        self._input_binding = (self.build_fds, expected_frame, self.caller, self.run)
        self._icon_digest = hashlib.sha256(command.fixture_icon()).digest()
        self._input_nodes = tuple(
            InputNode(fd, os.fsencode(path), fd, os.fsencode(path),
                      PRIVATE_DIR, info.device, info.stable(), info.size)
            for fd, path, info in zip((source, toolchain), (setup.source, setup.toolchain), roots)
        )
        compiler = InputNode.hold(self.handles, toolchain, b"odin", os.fsencode(setup.toolchain / "odin"),
                                  stat.S_IFREG | 0o755, roots[1].device)
        nodes = {}
        components = []
        for relative, directory in COMPONENTS:
            parts = relative.split(b"/")
            parent = source
            for index, leaf in enumerate(parts, 1):
                name = b"/".join(parts[:index])
                if name not in nodes:
                    mode = PRIVATE_DIR if directory or index < len(parts) else stat.S_IFREG | 0o600
                    nodes[name] = InputNode.hold(self.handles, parent, leaf,
                                                 os.fsencode(setup.source) + b"/" + name,
                                                 mode, roots[0].device)
                parent = nodes[name].fd
            components.append((nodes[relative], directory))
        self._input_nodes += (compiler, *nodes.values())

        pins = []
        for node, directory in components:
            self._custody()
            if directory:
                raw = self.driver("snapshot", os.fsdecode(node.path), timeout=180).stdout
                assert re.fullmatch(rb"[0-9a-f]{64}\n", raw)
                pin = bytes.fromhex(raw[:-1].decode("ascii"))
            else:
                assert 0 < node.size <= 2 * 1024**3
                digest = hashlib.sha256(node.size.to_bytes(8, "big"))
                tick = scan_deadline()
                for block in darwin.read_file(node.fd, node.size, tick):
                    digest.update(block)
                tick()
                pin = digest.digest()
            assert any(pin)
            pins.append(pin)
            self._custody()
        self._check_snapshots()
        self._inputs = observations.BuildInputs(setup.revision, source_pin, toolchain_pin,
                                                 os.fsencode(setup.toolchain), tuple(pins))
        self._correlation = records.correlation(
            self.caller, self.run, *(self._root_ids[name] for name in ("run", "workspace", "install")), *ids
        )

    def _custody(self):
        self._roots_current()
        assert (os.getpid(), os.getpgrp()) == (self._parent, self._group)
        assert (self.build_fds, self.build_frame, self.caller, self.run) == self._input_binding
        assert self.icon_digest == self._icon_digest and self.command == self.setup.command
        for path in (self.setup.source, self.setup.toolchain):
            assert path.resolve(strict=True) == path
        for node in self._input_nodes:
            node.recheck()
        for executable in self.setup.executables:
            executable.recheck()

    def _check_snapshots(self):
        for path, pin in ((self.setup.source, self.setup.source_digest),
                          (self.setup.toolchain, self.setup.toolchain_digest)):
            self._custody()
            assert self.driver("snapshot", path, timeout=180).stdout == pin.encode("ascii") + b"\n"
            self._custody()

    def finish_observations(self):
        assert not self._capture_failed and self._packaging and self._inputs is not None
        assert len(self.pairs) == len(FIXTURE_PAIRS) and not self._rows
        self._check_snapshots()
        return self._correlation, self._inputs, self.pairs

    def verify_build(self, args, pin):
        version, number = args[2], int(args[4])
        generation, digest = pin.split(":")
        assert pin not in self.generations
        box = self.path / "workspace" / ("build-" + generation)
        assert {entry.name for entry in box.iterdir()} == {*api.ROLES, "build.record"}
        assert api.digest((box / "build.record").read_bytes()) == digest
        self.generations[pin] = (version, number, box)
        if number == 1:
            copy = self.api_work / box.name
            shutil.copytree(box, copy)
            icon = self.api_work / "icon.icns"
            icon.write_bytes((self.path / "workspace/NokoAppIcon.icns").read_bytes())
            api.stage_controls(self.setup.stage_driver, self.env, self.api_work, copy,
                               [generation, digest, icon, api.digest(icon.read_bytes())])

    def verify_stage(self, build_pin, staged, validated_record):
        version, number, build = self.generations[build_pin]
        bundle_pin = staged["bundle_pin"]
        generation, digest = bundle_pin.split(":")
        workspace = self.path / "workspace"
        box = workspace / ("stage-" + generation)
        app = box / "Noko.app"
        assert {entry.name for entry in box.iterdir()} == {"Noko.app", "bundle.record"}
        assert stat.S_IMODE(app.lstat().st_mode) == 0o755
        assert all(member.lstat().st_nlink == 1 for member in app.rglob("*") if member.is_file())
        measured_roles = {}
        for role, name in enumerate(api.ROLES):
            member = app / "Contents/MacOS" / name
            assert filecmp.cmp(build / name, member, shallow=False), name
            image = member.read_bytes()
            api.inspect_image(image)
            measured_roles[role] = (len(image), hashlib.sha256(image).digest())
            del image
        icon = app / "Contents/Resources/NokoAppIcon.icns"
        api.inspect_icon(icon.read_bytes())
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        purposes = {info[f"NS{name}UsageDescription"] for name in api.PURPOSES}
        assert len(purposes) == 8 and all(isinstance(text, str) and "Noko" in text for text in purposes)
        assert info["LSUIElement"] is info["NSHighResolutionCapable"] is True
        refused = self.driver("inspect-deny-allocation", workspace, generation, digest, expected=1)
        assert b"Allocation" in refused.stderr.split()
        inspected = self.driver("inspect", workspace, generation, digest)
        assert inspected.stdout == f"{version} {number}\n".encode("ascii")
        assert (staged["version"], staged["build_number"]) == (version, number)
        sidecar = box / "bundle.record"
        record = record_stage_sidecar(sidecar, staged, measured_roles, validated_record=validated_record)
        if number == 1:
            inspect_root = self.path / "api-install"
            inspect_root.mkdir(mode=0o700)
            relocated = inspect_root / "Noko.app"
            shutil.copytree(app, relocated)
            relocated_record = inspect_root / ("bundle-" + generation)
            relocated_record.write_bytes(record)
            shutil.copystat(sidecar, relocated_record)
            api.inspect_controls(self.setup.stage_driver, self.env, workspace, inspect_root,
                                 (generation, digest), relocated)
        assert build_pin not in self.staged
        self.staged.add(build_pin)
        if number == 1:
            self.recover_failed_copy(bundle_pin)

    def recover_failed_copy(self, pin):
        empty = command.status(self)
        target = self.path / "install"
        candidate = target / ".delivery-candidate"
        args = ["install", "--bundle", pin, "--expect", empty["state"]]
        preview, _ = command.observed(self, args)
        assert preview["status"] == "preview" and preview["review"]
        apply = [*args, "--apply", preview["review"]]

        # The fault blocks creation of the first member only. The real adapter
        # has already synced the intent and recorded the candidate directory.
        regular = self.command
        fault = sandbox_command(self.path / "scratch/fail-create", self.setup.product, candidate / "Contents")
        try:
            self.command = fault
            stopped, _ = command.observed(self, apply, exit_code=1, authorize=True)
        finally:
            self.command = regular
        assert stopped["primary"] == "IO" and stopped["cleanup"] == "None", stopped
        assert stopped["recovery_required"] and stopped["remaining"] == ["Candidate"], stopped
        assert stopped["state"] == empty["state"] and stopped["transaction"], stopped
        assert (target / ".delivery-control/state").is_file()
        assert candidate.is_dir() and not list(candidate.iterdir())
        assert not (target / "Noko.app").exists()

        args = ["recover", "--transaction", stopped["transaction"], "--expect", stopped["state"]]
        recovered, reviewed, _ = command.grant_apply(self, args)
        assert recovered["state"] == empty["state"] and recovered["sequence"] == empty["sequence"]
        assert not recovered["recovery_required"] and not recovered["remaining"]
        assert not candidate.exists() and not (target / "Noko.app").exists()
        assert command.status(self)["state"] == empty["state"]
        # Replaying the observed transaction is idempotent only with its
        # recorded transaction and original state; this is a fresh process.
        repeated, _ = command.observed(self, reviewed[:-2])
        assert repeated["state"] == recovered["state"]
        print("Recovered a journaled, incomplete copy of the first real bundle.", flush=True)


def _run(progress):
    work, binary, sibling, stage_driver = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    settings = {}
    for name in ("source", "toolchain"):
        value = Path(os.environ[f"NOKO_DELIVERY_{name.upper()}"])
        assert value.is_absolute(), f"{name} must be absolute"
        settings[name] = value.resolve(strict=True)
    for name, pattern in (("source_digest", r"[0-9a-f]{64}"), ("toolchain_digest", r"[0-9a-f]{64}"),
                          ("revision", r"[0-9a-f]{40}")):
        value = os.environ[f"NOKO_DELIVERY_{name.upper()}"]
        assert re.fullmatch(pattern, value) and int(value, 16), name
        settings[name] = value
    gated_command = sandbox_command(work / "offline-command", binary)
    gated_stage = sandbox_command(work / "offline-stage", stage_driver)
    with ExitStack() as files:
        product = Executable.hold(files, binary)
        script = Executable.hold(files, gated_command, sandbox_script(binary))
        driver = Executable.hold(files, stage_driver)
        driver_script = Executable.hold(files, gated_stage, sandbox_script(stage_driver))
        setup = SimpleNamespace(work=work, command=gated_command, product=binary,
                                sibling_consumer=sibling, stage_driver=gated_stage, progress=progress,
                                executables=(product, script, driver, driver_script), **settings)

        progress.reason = "original help and usage controls"
        help_fixture.BINARY = str(gated_command)
        test = help_fixture.DeliveryCommand("test_help_and_usage_before_workspace_access")
        # Unittest formats assertion details itself. Keep them out of the
        # exporter log while retaining the original assertions and tallies.
        with open(os.devnull, "w") as discarded:
            result = unittest.TextTestRunner(stream=discarded, verbosity=2).run(unittest.TestSuite([test]))
        assert result.wasSuccessful() and result.testsRun == 1 and not result.skipped
        assert not result.expectedFailures and not result.unexpectedSuccesses
        product.recheck()
        script.recheck()

        progress.reason = "original input controls"
        with CheckedRun(setup) as run:
            print(f"Private delivery run: {run.path}", flush=True)
            progress.reason = "original delivery journey"
            command.full_run(run, setup)
            progress.slot, progress.reason = "journey", "final generation and custody checks"
            built = Counter((version, number) for version, number, _ in run.generations.values())
            assert built == {("1.0.0", 1): 1, ("1.1.0", 2): 1}
            assert run.staged == run.generations.keys()
            correlation, inputs, pairs = run.finish_observations()
            progress.reason = "custody close"
        product_facts, script_facts = product.evidence(), script.evidence()

    progress.slot, progress.reason = "retention", "evidence output"
    print("Matched two complete native generations and the private installation lifecycle.", flush=True)
    records.emit(sys.stdout.buffer.raw, pairs, inputs=inputs, run_correlation=correlation,
                 command=product_facts, script=script_facts)


def main():
    if len(sys.argv) != 5:
        raise SystemExit("usage: delivery.py WORK COMMAND SIBLING STAGE_DRIVER")
    if not __debug__:
        raise SystemExit("Private delivery requires enabled assertions")
    progress = SimpleNamespace(slot="setup", reason="input and executable custody")
    try:
        _run(progress)
    except KeyboardInterrupt:
        status = 130
        progress.reason = "interrupted"
    except (Exception, SystemExit):
        status = 1
    else:
        return
    # Do not render any exception, including context-manager failures and
    # assertion messages produced by the original native controls.
    try:
        print(f"Private delivery refused ({progress.slot}): {progress.reason}", file=sys.stderr, flush=True)
    except OSError:
        pass
    raise SystemExit(status)


if __name__ == "__main__":
    main()
