"""Compose the private delivery selection and logging paths without launching children."""

from contextlib import redirect_stderr, redirect_stdout
from dataclasses import replace
import errno
from hashlib import sha256
from io import BytesIO, StringIO
import json
import os
from pathlib import Path
import plistlib
import struct
from subprocess import CompletedProcess
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import delivery
from offline_launcher import _Waited
from test_delivery_observations import FIXED_FLAGS, LAYOUT, NAMES, VET, field, member, put, row


RECORD_PREFIX = b"Native delivery observation "
SIDECAR_PREFIX = "Native stage sidecar "
SENTINEL = b"synthetic-input-bearing-diagnostic"
STALE_PIN = "ef" * 16 + ":" + "ab" * 32
PAIRS = (("1.0.0", 1), ("1.1.0", 2))
DEPENDENCIES = (b"emaki", b"hako-sqlite", b"http-tls", b"soko")
REVIEW = "ab" * 32
SIGNING_INPUT = "plain.toml"
SIGNING_DATA = b'mode = "unprovisioned"\n'
TRANSACTION_AT = 8 + 3 * 16 + 3 * 16
ARGV_HASH_AT = TRANSACTION_AT + 16 + 8


def macho(name):
    build = struct.pack("<6I", 0x32, 24, 1, 0x000E0000, 0, 0)
    linker = struct.pack("<3I", 0x0E, 32, 12) + b"/usr/lib/dyld".ljust(20, b"\0")
    signature = struct.pack("<4I", 0x1D, 16, 32 + len(build) + len(linker) + 16, len(name))
    commands = build + linker + signature
    return struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 3, len(commands), 0, 0) + commands + name


def pin(box, record):
    return box.name.split("-", 1)[1] + ":" + sha256(record).hexdigest()


class Sink(BytesIO):
    def __init__(self, rig, fault):
        super().__init__()
        self.rig = rig
        self.fault = fault
        self.events = []

    def write(self, data):
        self.rig.check_closed()
        self.events.append("write")
        if self.fault == "write":
            raise OSError(SENTINEL)
        if self.fault == "short-second" and self.events.count("write") == 2:
            return super().write(data[:12])
        return super().write(data)

    def flush(self):
        self.events.append("flush")
        if self.fault == "flush":
            raise OSError(SENTINEL)
        super().flush()


class SyntheticRun(delivery.CheckedRun):
    """Only replace the delivery process boundary. Keep launcher receipt transitions."""

    def __init__(self, setup, rig):
        self.rig = rig
        super().__init__(setup)
        rig.run = self
        rig.fds = (self.run_fd, self.workspace_fd, self.install_fd)

    def _spawn(self, args, env, frame, nonce, deadline, strict_status=False, *, observation=None):
        return self.rig.exchange(self, tuple(args), frame, nonce, observation, strict_status)


class Fixture:
    def __init__(self, root):
        self.root = root
        self.work = root / "private work"
        self.source = root / "source"
        self.toolchain = root / "compiler's tools"
        for path in (self.work, self.source, self.toolchain):
            put(path, None, 0o700)
        self.product = root / "delivery product"
        self.driver = root / "stage driver"
        self.sibling = root / "unused sibling"
        for path in (self.product, self.driver, self.sibling, self.toolchain / "odin"):
            put(path, b"synthetic file " + os.fsencode(path.name), 0o755)
        self.archive = b"synthetic SQLite archive"
        self.snapshots = {self.source: b"s" * 32, self.toolchain: b"t" * 32}
        for relative, directory, digest in (
            ("vendor/emaki", True, b"e" * 32),
            ("vendor/hako/.raven/libhako_sqlite.a", False,
             sha256(struct.pack(">Q", len(self.archive)) + self.archive).digest()),
            ("vendor/odin-http-client/.raven/tls", True, b"h" * 32),
            ("vendor/soko", True, b"k" * 32),
        ):
            path = self.source / relative
            for parent in reversed(path.parents):
                if parent.is_relative_to(self.source) and not parent.exists():
                    put(parent, None, 0o700)
            put(path, None if directory else self.archive, 0o700 if directory else 0o600)
            if directory:
                self.snapshots[path] = digest
            self.snapshots[relative] = digest
        self.dep_pins = tuple(self.snapshots[key] for key in (
            "vendor/emaki", "vendor/hako/.raven/libhako_sqlite.a", "vendor/odin-http-client/.raven/tls",
            "vendor/soko",
        ))
        self.revision = "12" * 20
        self.icon = delivery.command.fixture_icon()
        self.images = {name: macho(name) for name in NAMES}
        self.calls = []
        self.driver_calls = []
        self.waits = []
        self.published = {}
        self.closed_fds = ()
        self.mutate_wait = None
        self.failed_close = False

    def check_closed(self):
        if not self.run._closed:
            raise AssertionError("evidence emitted before CheckedRun closed")
        for fd in self.fds:
            try:
                os.fstat(fd)
            except OSError as error:
                if error.errno != errno.EBADF:
                    raise
            else:
                raise AssertionError("evidence emitted with a run descriptor open")

    def open_run(self, setup):
        run = SyntheticRun(setup, self)
        self.correlation = sha256(b"".join((run.caller, run.run, *(
            run._root_ids[name] for name in ("run", "workspace", "install")
        ), *(struct.pack(">QQ", node.stat().st_dev & 0xFFFFFFFF, node.stat().st_ino)
             for node in (self.source, self.toolchain))))).hexdigest()
        if self.failed_close:
            def fail_close():
                self.closed_fds = self.fds
                raise OSError(SENTINEL)
            run.handles.callback(fail_close)
        return run

    def build(self, workspace, index):
        version = PAIRS[index - 1][0].encode("ascii")
        generation = bytes([index]) * 16
        box = workspace / ("build-" + generation.hex())
        put(box, None, 0o700)
        record = (field(b"noko-desktop-build/v1") + generation + field(version)
                  + struct.pack(">Q", index) + field(self.revision.encode())
                  + self.snapshots[self.source] + self.snapshots[self.toolchain] + struct.pack(">I", 1)
                  + field(b"darwin_arm64") + struct.pack(">I", len(DEPENDENCIES)))
        record += b"".join(field(name) + digest for name, digest in zip(DEPENDENCIES, self.dep_pins))
        for role, name in enumerate(NAMES):
            data = self.images[name]
            put(box / os.fsdecode(name), data, 0o755)
            output = os.fsencode(workspace / ("." + box.name) / os.fsdecode(name))
            argv = (os.fsencode(self.toolchain / "odin"), b"build", b"odin/cmd/" + name,
                    *FIXED_FLAGS, b"-vet-packages:" + VET[role], b"-o:none", b"-out:" + output)
            if role == 1:
                argv += (b"-define:NOKO_VERSION=" + version,)
            record += struct.pack(">I", len(argv)) + b"".join(field(word) for word in argv)
            record += member(name, 2, role, 0o755, data)
        put(box / "build.record", record, 0o600)
        self.published[index] = {"build": (box, record)}
        return pin(box, record)

    def stage(self, workspace, index):
        version = PAIRS[index - 1][0]
        generation = bytes([index + 2]) * 16
        box = workspace / ("stage-" + generation.hex())
        put(box, None, 0o700)
        app = box / "Noko.app"
        put(app, None, 0o755)
        plist = dict(CFBundleShortVersionString=version, CFBundleVersion=str(index),
                     CFBundleIdentifier="com.tacogips.noko.app", LSMinimumSystemVersion="14.0",
                     LSUIElement=True, NSHighResolutionCapable=True)
        plist.update({f"NS{name}UsageDescription": f"Noko synthetic {name}" for name in delivery.api.PURPOSES})
        payloads = {
            b"Contents/Info.plist": plistlib.dumps(plist),
            b"Contents/Resources/NokoAppIcon.icns": self.icon,
            **{b"Contents/MacOS/" + name: data for name, data in self.images.items()},
        }
        section = struct.pack(">I", len(LAYOUT))
        for name, kind, role, mode in LAYOUT:
            data = payloads.get(name)
            put(app / os.fsdecode(name), data, mode)
            section += member(name, kind, role, mode, data)
        tree = sha256(field(b"noko-desktop-tree/v1") + section).digest()
        build = self.published[index]["build"]
        record = (field(b"noko-desktop-bundle/v1") + generation + sha256(build[1]).digest()
                  + field(version.encode()) + struct.pack(">Q", index) + section + tree)
        put(box / "bundle.record", record, 0o600)
        self.published[index].update(stage=(box, record), tree=tree, payloads=payloads)
        return pin(box, record), tree.hex()

    def selected(self, run, args, frame, nonce, observation):
        verb = args[0]
        index = int(args[-1]) if verb == "build" else max(self.published)
        workspace = run.path / "workspace"
        build_pin = self.build(workspace, index) if verb == "build" else pin(*self.published[index]["build"])
        bundle_pin = tree = ""
        if verb == "stage":
            bundle_pin, tree = self.stage(workspace, index)
        if verb == "inspect":
            bundle_pin = pin(*self.published[index]["stage"])
            tree = self.published[index]["tree"].hex()
        expected = SimpleNamespace(version=PAIRS[index - 1][0], build_number=index, build_pin=build_pin,
                                   bundle_pin=bundle_pin, tree_digest=tree)
        result = row(expected, verb)
        # Preserve noncanonical whitespace to detect accidental result re-encoding.
        result = (result[0], b"{  " + result[1][1:], result[2])
        image, before_issued, before_consumed = observation
        authorized = any(nonce)
        if authorized:
            run._consumed = run._issued
        child = 2_000_000_000 + len(self.calls)
        waited = _Waited(
            argv=(os.fsencode(run.command), *map(os.fsencode, args)),
            argv_sha256=frame[ARGV_HASH_AT:ARGV_HASH_AT + 32], parent=os.getpid(), pid=child, group=os.getpgrp(),
            birth_us=1000 + len(self.calls), image=image, waited_pid=child, wait_status=0,
            issued_before=before_issued, issued_after=run._issued,
            consumed_before=before_consumed, consumed_after=run._consumed,
            challenge_accepted=authorized, channel_eof=True, result=result,
        )
        if self.mutate_wait:
            waited = self.mutate_wait(index, verb, waited)
        self.waits.append(waited)
        if os.waitstatus_to_exitcode(waited.wait_status) != 0:
            raise ValueError("unclean observation wait or result", waited.result)
        return waited

    def exchange(self, run, args, frame, nonce, observation, strict_status):
        verb = args[0]
        authorized = any(nonce)
        self.calls.append((args, authorized, observation is not None, strict_status))
        if observation is not None:
            return self.selected(run, args, frame, nonce, observation)

        empty_state = run._receipt.state.wire().hex()
        common = dict(verb=verb, status="ok", state=empty_state, sequence=0, current="", previous="",
                      transaction="", provisioning="unprovisioned", decision="Allow",
                      primary="None", cleanup="None", review="", passkeys_available=False,
                      recovery_required=False, remaining=[], changes=[], phase="Unchanged")
        code = 0
        transaction = frame[TRANSACTION_AT:TRANSACTION_AT + 16].hex()
        if verb in ("build", "stage", "inspect"):
            if verb == "inspect":
                assert args[:2] == ("inspect", "--bundle")
                box, record = next(publication["stage"] for publication in self.published.values()
                                   if pin(*publication["stage"]) == args[2])
                assert (box / "bundle.record").read_bytes() == record
                assert (box / "Noko.app/Contents/extra").is_file()
            common["primary"] = "Authority" if verb != "inspect" else "Membership"
            code = 1
        elif verb in ("install", "recover"):
            options = dict(zip(args[1::2], args[2::2]))
            if "--apply" not in options:
                common.update(status="preview", review=REVIEW, changes=["Candidate"])
            elif not authorized:
                common["primary"] = "Authority"
                code = 1
            else:
                run._consumed = run._issued
                if verb == "install":
                    assert run.command.name == "fail-create"
                    assert strict_status is False
                    candidate = run.path / "install/.delivery-candidate"
                    put(candidate, None, 0o700)
                    control = run.path / "install/.delivery-control"
                    put(control, None, 0o700)
                    put(control / "state", b"synthetic interrupted copy", 0o600)
                    common.update(primary="IO", recovery_required=True, remaining=["Candidate"],
                                  transaction=transaction)
                    code = 1
                else:
                    assert options["--transaction"] == transaction
                    (run.path / "install/.delivery-candidate").rmdir()
                    (run.path / "install/.delivery-control/state").unlink()
                    common["transaction"] = options["--transaction"]
        elif verb == "package":
            assert args == ("package", "--bundle", pin(*self.published[1]["stage"]),
                            "--dry-run", "--signing", SIGNING_INPUT)
            assert (run.path / "workspace" / SIGNING_INPUT).read_bytes() == SIGNING_DATA
        elif verb != "status":
            raise AssertionError("unplanned synthetic process request")
        return code, json.dumps(common).encode() + b"\n", b""

    def driver_process(self, argv, env, expected=0, timeout=1800, cwd=None):
        _, verb, *args = argv
        self.driver_calls.append((verb, expected))
        stdout = stderr = b""
        if verb == "snapshot":
            assert expected == 0 and len(args) == 1
            stdout = self.snapshots[Path(args[0])].hex().encode() + b"\n"
        elif verb in ("inspect", "inspect-deny-allocation"):
            workspace, generation, digest, *roots = args
            assert workspace == self.run.path / "workspace"
            index, box, record = next(
                (index, box, record) for index, publication in self.published.items()
                for box, record in (publication["stage"],) if box.name == "stage-" + generation
            )
            assert digest == sha256(record).hexdigest()
            if verb == "inspect-deny-allocation":
                assert expected == 1 and not roots
                stderr = b"Allocation\n"
            else:
                if roots:
                    root, = roots
                    if root == workspace:
                        assert expected == 1
                        return CompletedProcess(argv, 1, b"", b"Identity\n")
                    assert root == self.run.path / "api-install"
                    assert (root / ("bundle-" + generation)).read_bytes() == record
                    app = root / "Noko.app"
                    cli = app / "Contents/MacOS/noko"
                    info = cli.stat()
                    mutated = ((app / "Contents/Resources/a-new-resource").is_file()
                               or info.st_nlink != 1 or (info.st_mode & 0o777) != 0o755)
                    assert expected == int(mutated)
                else:
                    assert expected == 0 and (box / "bundle.record").read_bytes() == record
                if expected == 0:
                    version, number = PAIRS[index - 1]
                    stdout = f"{version} {number}\n".encode("ascii")
        elif verb == "stage":
            # The API fixture applies each mutation itself. Supply the process's
            # expected diagnostic in its fixed order without running a driver.
            assert expected == 1 and len(args) == 5
            stage_cases = (b"Pin", b"Pin", b"Pin", b"Identity", b"Identity", b"Bounds",
                           b"Icon", b"Icon", b"Image", b"Pin", b"Record")
            index = self.driver_calls.count(("stage", 1)) - 1
            stderr = stage_cases[index] + b"\n"
        elif verb == "wrong-root":
            assert expected == 0 and len(args) == 1
        else:
            diagnostics = {"build-ungranted": b"Authority", "build": b"Stale", "stage-ungranted": b"Authority"}
            assert expected == 1
            stderr = diagnostics[verb] + b"\n"
        return CompletedProcess(argv, expected, stdout, stderr)

    @staticmethod
    def help_process(argv, *, cwd, env, stdin, capture_output, close_fds, timeout, check):
        if argv[1:] == ["--help"]:
            return CompletedProcess(argv, 0, (
                b"build --version stage --build inspect --bundle status package --bundle install --bundle "
                b"rollback --previous uninstall --expect recover --transaction --apply NOKO_PACKAGING_DRY_RUN"
            ), b"")
        return CompletedProcess(argv, 2, b"", b"Invalid delivery arguments. Use --help.\n")

    def initialize(self, run, setup):
        run.configure_build(setup.source, setup.toolchain, setup.source_digest, setup.toolchain_digest,
                            setup.revision, fixture_versions=True)
        run.review_icon(self.icon, sha256(self.icon).hexdigest())

    def journey(self, run, setup):
        self.initialize(run, setup)
        for version, number in PAIRS:
            delivery.command.stage(run, version, number, self.icon)
        first = pin(*self.published[1]["stage"])
        run.put_input(SIGNING_INPUT, SIGNING_DATA)
        delivery.command.observed(run, ["package", "--bundle", first, "--dry-run", "--signing", SIGNING_INPUT])
        extra = self.published[1]["stage"][0] / "Noko.app/Contents/extra"
        put(extra, b"synthetic unowned entry", 0o600)
        try:
            refused, _ = delivery.command.observed(run, ["inspect", "--bundle", first], exit_code=1)
            assert refused["primary"] == "Membership"
        finally:
            extra.unlink()

    def main(self, *, journey=None, output_fault=None):
        argv = ["delivery.py", *map(str, (self.work, self.product, self.sibling, self.driver))]
        environment = {
            "NOKO_DELIVERY_SOURCE": str(self.source),
            "NOKO_DELIVERY_TOOLCHAIN": str(self.toolchain),
            "NOKO_DELIVERY_SOURCE_DIGEST": self.snapshots[self.source].hex(),
            "NOKO_DELIVERY_TOOLCHAIN_DIGEST": self.snapshots[self.toolchain].hex(),
            "NOKO_DELIVERY_REVISION": self.revision,
        }
        output, errors = StringIO(), StringIO()
        sink = Sink(self, output_fault)
        output.buffer = SimpleNamespace(raw=sink)
        help_subprocess = SimpleNamespace(run=self.help_process, DEVNULL=-3)
        with (
            patch.object(sys, "argv", argv),
            patch.dict(os.environ, environment),
            patch.object(delivery, "CheckedRun", self.open_run),
            patch.object(delivery.command, "full_run", journey or self.journey),
            patch.object(delivery.api, "run", self.driver_process),
            patch.object(delivery.help_fixture, "subprocess", help_subprocess),
            redirect_stdout(output),
            redirect_stderr(errors),
        ):
            try:
                delivery.main()
            except SystemExit as failure:
                status = failure.code
            else:
                status = 0
        return status, output.getvalue(), errors.getvalue(), sink


class DeliverySelectionTests(unittest.TestCase):
    def fixture(self):
        return Fixture(Path(self.enterContext(TemporaryDirectory(prefix="delivery selection "))).resolve())

    def refuse(self, fixture, *, reason, journey=None, output_fault=None, slot="fixture-1"):
        status, output, errors, sink = fixture.main(journey=journey, output_fault=output_fault)
        self.assertEqual(status, 1)
        self.assertEqual(errors, f"Private delivery refused ({slot}): {reason}\n")
        for data in (output.encode(), errors.encode(), sink.getvalue()):
            self.assertNotIn(SENTINEL, data)
            self.assertNotIn(SENTINEL.hex().encode(), data)
            self.assertNotIn(b"Traceback", data)
        fixture.check_closed()
        return sink

    def blob(self, value, raw):
        self.assertEqual(value, {"length": len(raw), "sha256": sha256(raw).hexdigest(), "hex": raw.hex()})

    def test_two_ordered_triples_recovery_and_late_refusal(self):
        fixture = self.fixture()
        status, output, errors, sink = fixture.main()
        self.assertEqual((status, errors), (0, ""))
        self.assertEqual(sink.events, ["write", "flush", "write", "flush"])
        self.assertEqual(len(fixture.waits), 6)
        calls = fixture.calls
        selected = [i for i, call in enumerate(calls) if call[2]]
        self.assertEqual(len(selected), 6)
        for offset, (version, index) in zip((0, 3), PAIRS):
            build, stage, inspect = (calls[i] for i in selected[offset:offset + 3])
            publications = fixture.published[index]
            self.assertEqual(build[:2], (("build", "--version", version, "--build-number", str(index)), True))
            self.assertEqual(stage[:2], (("stage", "--build", pin(*publications["build"])), True))
            self.assertEqual(inspect[:2], (("inspect", "--bundle", pin(*publications["stage"])), False))
            self.assertEqual(calls[selected[offset] - 1], (build[0], False, False, False))
        interposed = calls[selected[1] + 1:selected[2]]
        self.assertEqual([args[0] for args, authorize, _, _ in interposed if authorize], ["install", "recover"])
        self.assertTrue(any(strict and args == ("status",) for args, _, _, strict in interposed))
        self.assertIsNone(fixture.run._pending)
        self.assertGreater(fixture.waits[2].issued_before, fixture.waits[1].issued_after)
        self.assertGreater(fixture.waits[2].consumed_before, fixture.waits[1].consumed_after)
        self.assertEqual([(args[0], observed) for args, _, observed, _ in calls[selected[-1] + 1:]],
                         [("package", False), ("inspect", False)])
        self.assertEqual(fixture.driver_calls.count(("inspect-deny-allocation", 1)), 2)

        lines = sink.getvalue().splitlines(keepends=True)
        sidecars = [json.loads(line[len(SIDECAR_PREFIX):]) for line in output.splitlines()
                    if line.startswith(SIDECAR_PREFIX)]
        self.assertEqual(len(lines), 2)
        self.assertEqual(len(sidecars), 2)
        self.assertIn("Recovered a journaled, incomplete copy of the first real bundle.", output)
        for index, (line, sidecar) in enumerate(zip(lines, sidecars), 1):
            with self.subTest(index=index):
                self.check_line(fixture, index, line, sidecar)

    def check_line(self, fixture, index, line, sidecar):
        self.assertTrue(line.startswith(RECORD_PREFIX))
        self.assertRegex(line, rb"^[\x20-\x7e]+\n\Z")
        self.assertLessEqual(len(line), 4 * 1024 * 1024)
        body = json.loads(line[len(RECORD_PREFIX):])
        self.assertEqual(body.keys(), {
            "schema", "revision", "source_digest", "toolchain_digest", "toolchain_path_hex",
            "dependency_digests", "run_correlation", "command", "script", "close", "fixture_index",
            "expected", "workspace_path_hex", "waited", "build", "stage", "members",
        })
        self.assertEqual(body["schema"], "noko-private-delivery-checked-pair/v1")
        self.assertEqual(body["close"], "closed")
        self.assertEqual(body["fixture_index"], index)
        self.assertEqual(body["run_correlation"], fixture.correlation)
        self.assertEqual(body["revision"], fixture.revision)
        self.assertEqual(body["source_digest"], fixture.snapshots[fixture.source].hex())
        self.assertEqual(body["toolchain_digest"], fixture.snapshots[fixture.toolchain].hex())
        self.assertEqual(bytes.fromhex(body["toolchain_path_hex"]), os.fsencode(fixture.toolchain))
        self.assertEqual(body["dependency_digests"], {
            name.decode(): digest.hex() for name, digest in zip(DEPENDENCIES, fixture.dep_pins)
        })
        for label, path in (("command", fixture.product), ("script", fixture.work / "offline-command")):
            self.assertEqual(body[label], {
                "path_hex": os.fsencode(path).hex(), "identity": list(delivery.identity(path.stat())),
                "sha256": sha256(path.read_bytes()).hexdigest(),
            })
        self.assertNotIn(fixture.run.caller.hex().encode(), line)
        self.assertNotIn(fixture.run.run.hex().encode(), line)

        publications = fixture.published[index]
        self.assertEqual(body["workspace_path_hex"], os.fsencode(fixture.run.path / "workspace").hex())
        self.assertEqual(body["expected"], {
            "version": PAIRS[index - 1][0], "minimum_build_number": 1, "build_number": index,
            "build_pin": pin(*publications["build"]), "bundle_pin": pin(*publications["stage"]),
            "tree_digest": publications["tree"].hex(),
        })
        for verb in ("build", "stage"):
            box, raw = publications[verb]
            facts = body[verb]
            self.assertEqual(facts.keys(), {"leaf", "directory_id", "record_id", "record"})
            record = box / ("build.record" if verb == "build" else "bundle.record")
            self.assertEqual(facts["leaf"], box.name)
            for key, path in (("directory_id", box), ("record_id", record)):
                info = path.stat()
                self.assertEqual(facts[key], struct.pack(">QQ", info.st_dev & 0xFFFFFFFF, info.st_ino).hex())
            self.blob(facts["record"], raw)
        self.assertEqual(sidecar["result"], "matched")
        self.assertEqual(sidecar["record_hex"], publications["stage"][1].hex())
        self.assertEqual(sidecar["bundle_pin"], body["expected"]["bundle_pin"])
        self.assertEqual(sidecar["tree_digest"], body["expected"]["tree_digest"])
        self.assertEqual(sidecar["record_length"], len(publications["stage"][1]))
        self.assertEqual((sidecar["version"], sidecar["build_number"]), PAIRS[index - 1])
        roles = {}
        for role, name in enumerate(NAMES):
            data = publications["payloads"][b"Contents/MacOS/" + name]
            roles[str(role)] = {"name": name.decode(), "length": len(data), "sha256": sha256(data).hexdigest()}
        self.assertEqual(sidecar["roles"], roles)
        rows = fixture.waits[(index - 1) * 3:index * 3]
        self.assertEqual(body["waited"].keys(), {"build", "stage", "inspect"})
        for verb, waited in zip(("build", "stage", "inspect"), rows):
            facts = body["waited"][verb]
            self.assertEqual(facts["spawn_argv_hex"], [word.hex() for word in waited.argv])
            self.assertEqual(facts["command_argv_hex"], [waited.image.hex(), *facts["spawn_argv_hex"][1:]])
            self.assertEqual(facts["argv_sha256"], sha256(b"\0".join(waited.argv[1:]) + b"\0").hexdigest())
            self.assertEqual(facts["image_hex"], waited.image.hex())
            fields = ("pid", "parent", "group", "birth_us", "waited_pid", "wait_status",
                      "issued_before", "issued_after", "consumed_before", "consumed_after",
                      "challenge_accepted", "channel_eof")
            self.assertEqual(facts.keys(), {*fields, "spawn_argv_hex", "command_argv_hex",
                                           "argv_sha256", "image_hex", "result"})
            for key in fields:
                self.assertEqual(facts[key], getattr(waited, key))
            self.assertEqual(facts["result"].keys(), {"exit", "stdout", "stderr"})
            self.assertIs(type(facts["result"]["exit"]), int)
            self.assertEqual(facts["result"]["exit"], 0)
            self.blob(facts["result"]["stdout"], waited.result[1])
            self.blob(facts["result"]["stderr"], b"")
        self.assertEqual(len(body["members"]), len(LAYOUT))
        for facts, (name, kind, role, mode) in zip(body["members"], LAYOUT):
            data = publications["payloads"].get(name)
            self.assertEqual(facts, {
                "name": name.decode(), "kind": kind, "role": role, "mode": mode,
                "length": len(data or b""), "sha256": (bytes(32) if data is None else sha256(data).digest()).hex(),
            })

    def test_switched_duplicate_and_missing_invocations(self):
        build = ("build", "--version", "1.0.0", "--build-number", "1")
        for label, first, call, options, count, slot, reason in (
            ("stage before build", None, ("stage", "--build", STALE_PIN), {"authorize": True},
             0, "fixture-1", "unexpected selected invocation"),
            ("fixture B first", None, ("build", "--version", "1.1.0", "--build-number", "2"),
             {"authorize": True}, 0, "fixture-1", "unexpected selected invocation"),
            ("build twice", "build", build, {"authorize": True}, 1, "fixture-1", "unexpected selected invocation"),
            ("switched pin", "build", ("stage", "--build", STALE_PIN), {"authorize": True},
             1, "fixture-1", "unexpected selected invocation"),
            ("skip inspect", "stage", ("package", "--bundle", STALE_PIN), {},
             2, "fixture-1", "original delivery journey"),
            ("skip second triple", "inspect", ("package", "--bundle", STALE_PIN), {},
             3, "fixture-1", "original delivery journey"),
            ("extra option", None, build, {"authorize": True, "compatible": None},
             0, "fixture-1", "unexpected selected invocation"),
        ):
            with self.subTest(label=label):
                fixture = self.fixture()

                def journey(run, setup):
                    fixture.initialize(run, setup)
                    if first == "inspect":
                        delivery.command.stage(run, *PAIRS[0], fixture.icon)
                    elif first is not None:
                        built, _ = delivery.command.observed(run, build, authorize=True)
                        if first == "stage":
                            delivery.command.observed(run, ["stage", "--build", built["build_pin"]],
                                                      authorize=True)
                    run.invoke(call, **options)

                sink = self.refuse(fixture, slot=slot, reason=reason, journey=journey)
                self.assertEqual(len(fixture.waits), count)
                self.assertFalse(any(args == call and authorized == options.get("authorize", False)
                                     for args, authorized, selected, _ in fixture.calls
                                     if not selected))
                self.assertEqual(sink.events, [])

    def test_success_rows_have_to_match_each_publication(self):
        for index, verb, key, wrong in (
            (1, "build", "build_pin", STALE_PIN),
            (1, "stage", "bundle_pin", STALE_PIN),
            (1, "inspect", "tree_digest", "99" * 32),
            (2, "build", "build_pin", "previous build"),
            (2, "stage", "bundle_pin", "previous stage"),
            (2, "inspect", "version", "1.0.0"),
        ):
            with self.subTest(index=index, verb=verb):
                fixture = self.fixture()

                def mutate(actual_index, actual_verb, waited):
                    if (actual_index, actual_verb) != (index, verb):
                        return waited
                    value = pin(*fixture.published[1][wrong.split()[1]]) if wrong.startswith("previous ") else wrong
                    body = json.loads(waited.result[1])
                    body[key] = value
                    return replace(waited, result=(0, json.dumps(body).encode() + b"\n", b""))

                fixture.mutate_wait = mutate
                sink = self.refuse(fixture, reason=f"{verb} publication and result", slot=f"fixture-{index}")
                self.assertEqual(sink.events, [])
                self.assertEqual(len(fixture.waits), (index - 1) * 3 + ("build", "stage", "inspect").index(verb) + 1)

    def test_exact_wait_bindings_include_earlier_generations(self):
        for label in ("switched executable", "switched image", "duplicate child", "detached serials"):
            with self.subTest(label=label):
                fixture = self.fixture()

                def mutate(index, verb, waited):
                    if (index, verb) != (2, "build"):
                        return waited
                    if label == "switched executable":
                        return replace(waited, argv=(os.fsencode(fixture.sibling), *waited.argv[1:]))
                    if label == "switched image":
                        return replace(waited, image=os.fsencode(fixture.sibling))
                    if label == "duplicate child":
                        first = fixture.waits[0]
                        return replace(waited, pid=first.pid, waited_pid=first.pid, birth_us=first.birth_us)
                    return replace(waited, issued_before=0, consumed_before=0, issued_after=1, consumed_after=1)

                fixture.mutate_wait = mutate
                sink = self.refuse(fixture, slot="fixture-2", reason="observed build")
                self.assertEqual(len(fixture.waits), 4)
                self.assertEqual(sink.events, [])

    def test_failed_selected_inspect_cannot_be_filled_by_a_retry(self):
        fixture = self.fixture()

        def mutate(index, verb, waited):
            if (index, verb) == (1, "inspect"):
                return replace(waited, wait_status=1 << 8, result=(1, SENTINEL + b"\n", SENTINEL))
            return waited

        def journey(run, setup):
            try:
                fixture.journey(run, setup)
            except ValueError:
                bundle = pin(*fixture.published[1]["stage"])
                delivery.command.observed(run, ["inspect", "--bundle", bundle])

        fixture.mutate_wait = mutate
        sink = self.refuse(fixture, reason="unexpected selected invocation", journey=journey)
        self.assertEqual(len(fixture.waits), 3)
        self.assertEqual(sink.events, [])

    def test_rechecks_stage_members_on_both_sides_of_selected_inspect(self):
        for when in ("before", "after"):
            with self.subTest(when=when):
                fixture = self.fixture()

                def drift():
                    path = fixture.published[1]["stage"][0] / "Noko.app/Contents/Resources/NokoAppIcon.icns"
                    path.write_bytes(SENTINEL)

                def journey(run, setup):
                    fixture.initialize(run, setup)
                    built, _ = delivery.command.observed(
                        run, ["build", "--version", "1.0.0", "--build-number", "1"], authorize=True
                    )
                    staged, _ = delivery.command.observed(run, ["stage", "--build", built["build_pin"]],
                                                          authorize=True)
                    if when == "before":
                        drift()
                    delivery.command.observed(run, ["inspect", "--bundle", staged["bundle_pin"]])

                def mutate(index, verb, waited):
                    if verb == "inspect":
                        drift()
                    return waited

                if when == "after":
                    fixture.mutate_wait = mutate
                sink = self.refuse(fixture, reason=("pre-invocation custody" if when == "before"
                                                   else "inspect publication and result"), journey=journey)
                self.assertEqual(len(fixture.waits), 2 if when == "before" else 3)
                self.assertEqual(sink.events, [])

    def test_input_bearing_success_line_is_refused_without_echo(self):
        fixture = self.fixture()

        def mutate(index, verb, waited):
            if (index, verb) == (1, "stage"):
                stdout = b'{"unapproved":"' + SENTINEL + b'",' + waited.result[1][1:]
                return replace(waited, result=(0, stdout, b""))
            return waited

        fixture.mutate_wait = mutate
        sink = self.refuse(fixture, reason="stage publication and result")
        self.assertEqual(len(fixture.waits), 2)
        self.assertEqual(sink.events, [])

    def test_matching_pin_cannot_log_an_unvalidated_sidecar(self):
        fixture = self.fixture()

        def mutate(index, verb, waited):
            if (index, verb) != (1, "stage"):
                return waited
            box, record = fixture.published[1]["stage"]
            unvalidated = record + SENTINEL
            (box / "bundle.record").write_bytes(unvalidated)
            result = json.loads(waited.result[1])
            result["bundle_pin"] = pin(box, unvalidated)
            return replace(waited, result=(0, json.dumps(result).encode() + b"\n", b""))

        fixture.mutate_wait = mutate
        status, output, errors, sink = fixture.main()
        self.assertEqual(status, 1)
        self.assertEqual(errors, "Private delivery refused (fixture-1): stage publication and result\n")
        self.assertNotIn(SIDECAR_PREFIX, output)
        self.assertNotIn(SENTINEL.decode(), output + errors)
        self.assertNotIn(SENTINEL.hex(), output + errors)
        self.assertEqual(sink.events, [])
        self.assertEqual(len(fixture.waits), 2)
        fixture.check_closed()

    def test_close_error_prevents_evidence(self):
        fixture = self.fixture()
        fixture.failed_close = True
        sink = self.refuse(fixture, slot="journey", reason="custody close")
        self.assertEqual(len(fixture.waits), 6)
        self.assertEqual(fixture.closed_fds, fixture.fds)
        self.assertEqual(sink.getvalue(), b"")
        self.assertEqual(sink.events, [])

    def test_write_short_second_line_and_flush_fail_closed(self):
        for fault, events, complete_lines in (
            ("write", ["write"], 0),
            ("short-second", ["write", "flush", "write"], 1),
            ("flush", ["write", "flush"], 1),
        ):
            with self.subTest(fault=fault):
                fixture = self.fixture()
                sink = self.refuse(fixture, slot="retention", reason="evidence output", output_fault=fault)
                self.assertEqual(sink.events, events)
                self.assertEqual(sink.getvalue().count(b"\n"), complete_lines)
                if fault == "short-second":
                    self.assertTrue(sink.getvalue().endswith(RECORD_PREFIX[:12]))

    def test_framing_prevalidates_both_lines_and_rejects_missing_or_duplicate_evidence(self):
        fixture = self.fixture()
        status, _, errors, _ = fixture.main()
        self.assertEqual((status, errors), (0, ""))
        run = fixture.run
        first, second = run.pairs

        def facts(path):
            return os.fsencode(path), delivery.identity(path.stat()), sha256(path.read_bytes()).digest()

        for pairs in ((first,), (first, first), (first, (second[0], second[1], second[2][:-1]))):
            with self.subTest(count=len(pairs)):
                sink = Sink(fixture, None)
                with self.assertRaises(AssertionError):
                    delivery.records.emit(sink, pairs, inputs=run._inputs, run_correlation=fixture.correlation,
                                          command=facts(fixture.product), script=facts(fixture.work / "offline-command"))
                self.assertEqual(sink.events, [])
                self.assertEqual(sink.getvalue(), b"")


if __name__ == "__main__":
    unittest.main()
