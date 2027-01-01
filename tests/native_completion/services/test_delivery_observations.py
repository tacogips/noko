"""Private synthetic controls for offline delivery observation. No child runs."""

from contextlib import ExitStack
from dataclasses import replace
import errno
import fcntl
from hashlib import sha256
import json
import os
from pathlib import Path
import plistlib
import struct
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "odin/cmd/noko-desktop-delivery"))
import delivery_observations as obs


ICON = b"synthetic reviewed icon"
NAMES = (b"noko-app", b"noko", b"noko-storage")
DEPS = (b"emaki", b"hako-sqlite", b"http-tls", b"soko")
IMAGES = {name: struct.pack("<IIII", 0xFEEDFACF, 0x0100000C, 0, 2) + name for name in NAMES}
INPUTS = obs.BuildInputs("12" * 20, b"s" * 32, b"t" * 32, b"/reviewed tools", (b"d" * 32,
                         b"e" * 32, b"h" * 32, b"k" * 32))
LAYOUT = (
    (b"Contents", 1, 0, 0o755),
    (b"Contents/Info.plist", 3, 0, 0o644),
    (b"Contents/MacOS", 1, 0, 0o755),
    (b"Contents/MacOS/noko", 2, 1, 0o755),
    (b"Contents/MacOS/noko-app", 2, 0, 0o755),
    (b"Contents/MacOS/noko-storage", 2, 2, 0o755),
    (b"Contents/Resources", 1, 0, 0o755),
    (b"Contents/Resources/NokoAppIcon.icns", 4, 0, 0o644),
)
FIXED_FLAGS = (
    b"-target:darwin_arm64", b"-minimum-os-version:14.0", b"-thread-count:1", b"-no-rpath",
    b"-extra-linker-flags:-Wl,-no_source_version", b"-vet", b"-vet-nil-deref",
    b"-vet-uninitialized", b"-vet-atomic-access",
)
VET = (
    b"main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,timeline_screen,operations_screen",
    b"main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,quotacli,storagecli",
    b"main,storage",
)


def field(data):
    return len(data).to_bytes(4, "big") + data


def member(name, kind, role, mode, data):
    return field(name) + struct.pack(">IIIQ32s", kind, role, mode, len(data or b""),
                                    bytes(32) if data is None else sha256(data).digest())


def fixture_args(index):
    return {"version": f"1.{index - 1}.0", "floor": 1, "number": index}


def put(path, data, mode):
    if data is None:
        path.mkdir()
    else:
        path.write_bytes(data)
    path.chmod(mode)


def row(expected, verb, **overrides):
    document = dict(
        verb=verb, status="ok", version=expected.version, build_number=expected.build_number,
        sequence=0, build_pin=expected.build_pin if verb == "build" else "",
        bundle_pin="" if verb == "build" else expected.bundle_pin, current="", previous="",
        state="", tree_digest="" if verb == "build" else expected.tree_digest,
        phase="Unchanged" if verb == "inspect" else "Committed", transaction="", review="",
        provisioning="unprovisioned", decision="Allow", primary="None", cleanup="None",
        passkeys_available=False, recovery_required=False, remaining=[], changes=[],
        plan={"artifact": "", "entitlements": "", "cask": "", "actions": []},
    )
    document.update(overrides)
    return 0, json.dumps(document).encode("utf-8") + b"\n", b""


class PublicationTests(unittest.TestCase):
    def setUp(self):
        work = self.enterContext(ExitStack())
        self.path = Path(work.enter_context(TemporaryDirectory())).resolve() / "workspace with spaces"
        put(self.path, None, 0o700)
        put(self.path / "NokoAppIcon.icns", ICON, 0o600)
        self.fd = os.open(self.path, os.O_RDONLY | os.O_DIRECTORY)
        work.callback(os.close, self.fd)
        self.before = obs.workspace_start(self.fd, icon_digest=sha256(ICON).digest())

    def build(self, index, *, transform=lambda record: record):
        generation = bytes([index]) * 16
        leaf = "build-" + generation.hex()
        box = self.path / leaf
        put(box, None, 0o700)
        args = fixture_args(index)
        version = args["version"].encode("ascii")
        record = (field(b"noko-desktop-build/v1") + generation + field(version)
                  + struct.pack(">Q", index) + field(INPUTS.revision.encode("ascii"))
                  + INPUTS.source_digest + INPUTS.toolchain_digest + struct.pack(">I", 1)
                  + field(b"darwin_arm64") + struct.pack(">I", len(DEPS)))
        for name, digest in zip(DEPS, INPUTS.dependency_digests):
            record += field(name) + digest
        for role, name in enumerate(NAMES):
            put(box / os.fsdecode(name), IMAGES[name], 0o755)
            output = os.fsencode(self.path / ("." + leaf) / os.fsdecode(name))
            argv = (b"/reviewed tools/odin", b"build", b"odin/cmd/" + name, *FIXED_FLAGS,
                    b"-vet-packages:" + VET[role], b"-o:none", b"-out:" + output)
            if role == 1:
                argv += (b"-define:NOKO_VERSION=" + version,)
            record += struct.pack(">I", len(argv)) + b"".join(field(word) for word in argv)
            record += member(name, 2, role, 0o755, IMAGES[name])
        put(box / "build.record", transform(record), 0o600)
        return box

    def observe_build(self, index=1):
        return obs.observe_build(self.fd, self.before, inputs=INPUTS, **fixture_args(index))

    def stage(self, build, index, *, icon=ICON, plist_overrides=None, transform=lambda record: record):
        generation = bytes([index + 2]) * 16
        box = self.path / ("stage-" + generation.hex())
        put(box, None, 0o700)
        app = box / "Noko.app"
        put(app, None, 0o755)
        version = fixture_args(index)["version"]
        plist = dict(CFBundleShortVersionString=version, CFBundleVersion=str(index),
                     CFBundleIdentifier="com.tacogips.noko.app", LSMinimumSystemVersion="14.0",
                     LSUIElement=True, NSHighResolutionCapable=True)
        plist.update(plist_overrides or {})
        payloads = {
            b"Contents/Info.plist": plistlib.dumps(plist),
            b"Contents/Resources/NokoAppIcon.icns": icon,
            **{b"Contents/MacOS/" + name: data for name, data in IMAGES.items()},
        }
        section = struct.pack(">I", len(LAYOUT))
        for name, kind, role, mode in LAYOUT:
            data = payloads.get(name)
            put(app / os.fsdecode(name), data, mode)
            section += member(name, kind, role, mode, data)
        tree = sha256(field(b"noko-desktop-tree/v1") + section).digest()
        record = (field(b"noko-desktop-bundle/v1") + generation
                  + sha256(build.publication.record).digest() + field(version.encode("ascii"))
                  + struct.pack(">Q", index) + section + tree)
        put(box / "bundle.record", transform(record), 0o600)
        return box

    def test_both_generations_and_exact_returned_rows(self):
        previous = None
        for index in (1, 2):
            build_box = self.build(index)
            build = self.observe_build(index)
            stage_box = self.stage(build, index)
            current = obs.observe_stage(self.fd, build, **fixture_args(index))
            expected = current.expected
            self.assertIs(type(expected), obs.DeliveryExpected)
            self.assertEqual(len(current.members), 8)
            for box, record, pin in ((build_box, "build.record", expected.build_pin),
                                     (stage_box, "bundle.record", expected.bundle_pin)):
                self.assertEqual(pin, box.name.split("-")[1] + ":" + sha256((box / record).read_bytes()).hexdigest())
            self.assertEqual(obs.checked_build_pin(
                **fixture_args(index), build=build, result=row(expected, "build")), expected.build_pin)
            self.assertEqual(obs.checked_bundle_pin(expected, row(expected, "stage")), expected.bundle_pin)
            self.assertTrue(obs.row_matches(expected, "inspect", row(expected, "inspect")))
            if previous is not None:
                with self.assertRaises(obs.Refused):
                    obs.checked_build_pin(**fixture_args(index), build=build, result=row(
                        expected, "build", build_pin=previous.build_pin
                    ))
            obs.recheck(self.fd, current.workspace)
            self.before, previous = current.workspace, expected

    def test_bounded_build_and_every_section_bound(self):
        box = self.build(1)
        file = box / "build.record"
        raw = file.read_bytes()
        mutations = {
            "short": raw[:-1], "trailing": raw + b"x", "writer limit": raw + bytes(8192),
            "id": raw.replace(b"\x01" * 16, b"\x02" * 16, 1),
            "source": raw.replace(b"s" * 32, b"z" * 32, 1),
            "toolchain": raw.replace(b"t" * 32, b"z" * 32, 1),
            "dependency order": raw.replace(b"emaki", b"other", 1),
            "dependency pin": raw.replace(b"d" * 32, b"z" * 32, 1),
            "compiler": raw.replace(b"/reviewed tools/odin", b"/attacked tools/odin", 1),
            "output": raw.replace(b"/.build-", b"/xbuild-", 1),
            "mode": raw.replace(b"-o:none", b"-o:fast", 1),
            "member": raw[:-32] + bytes(32),
        }
        for label, changed in mutations.items():
            with self.subTest(label=label):
                file.write_bytes(changed)
                with self.assertRaises(obs.Refused):
                    self.observe_build()

    def test_stage_decode_rejects_substitutions_and_forged_tree(self):
        self.build(1)
        build = self.observe_build()
        box = self.stage(build, 1)
        file = box / "bundle.record"
        raw = file.read_bytes()
        stage = obs.observe_stage(self.fd, build, **fixture_args(1))
        start = 4 + len(b"noko-desktop-bundle/v1") + 16 + 32 + len(field(b"1.0.0")) + 8
        section = bytearray(raw[start:-32])
        offset = section.index(b"Contents/MacOS/noko-app") + len(b"Contents/MacOS/noko-app")
        section[offset + 7] = 1  # App role changed to CLI.
        forged = raw[:start] + section + sha256(field(b"noko-desktop-tree/v1") + section).digest()
        for changed in (raw[:-1], raw + b"x", raw[:-32] + b"z" * 32, forged,
                        raw.replace(sha256(build.publication.record).digest(), b"z" * 32, 1)):
            with self.subTest(length=len(changed)):
                bad = replace(stage.publication, record=bytes(changed))
                with self.assertRaises(obs.Refused):
                    obs.expectations(**fixture_args(1), build=build.publication, stage=bad, members=stage.members)

    def test_stage_rejects_matching_record_with_wrong_icon_or_plist(self):
        self.build(1)
        build = self.observe_build()
        box = self.stage(build, 1, icon=b"different icon")
        with self.assertRaisesRegex(obs.Refused, "stage icon"):
            obs.observe_stage(self.fd, build, **fixture_args(1))
        box.rename(self.path.parent / "wrong-icon")
        self.stage(build, 1, plist_overrides={"CFBundleVersion": "9"})
        with self.assertRaisesRegex(obs.Refused, "stage plist"):
            obs.observe_stage(self.fd, build, **fixture_args(1))

    def test_exact_inventory_no_matching_pin_can_select_an_extra_box(self):
        box = self.build(1)
        extra = self.path / ("build-" + "ff" * 16)
        put(extra, None, 0o700)
        with self.assertRaises(obs.Refused):
            self.observe_build()
        extra.rmdir()
        build = self.observe_build()
        with self.assertRaises(obs.Refused):
            obs.observe_stage(self.fd, build, **fixture_args(1))
        box.rename(self.path / ("build-" + "ff" * 16))
        with self.assertRaises(obs.Refused):
            obs.recheck(self.fd, build.workspace)

    def test_mode_alias_and_replaced_same_bytes(self):
        box = self.build(1)
        record = box / "build.record"
        record.chmod(0o644)
        with self.assertRaises(obs.Refused):
            self.observe_build()
        record.chmod(0o600)
        alias = box / "alias"
        os.link(record, alias)
        with self.assertRaises(obs.Refused):
            self.observe_build()
        alias.unlink()
        build = self.observe_build()
        record.rename(alias)
        put(record, alias.read_bytes(), 0o600)
        alias.unlink()
        with self.assertRaises(obs.Refused):
            obs.recheck(self.fd, build.workspace)
        record.unlink()
        record.symlink_to("/unowned/SENSITIVE-TEST-SENTINEL")
        with self.assertRaises(obs.Refused) as caught:
            self.observe_build()
        self.assertNotIn("SENSITIVE-TEST-SENTINEL", str(caught.exception))
        self.assertIsNone(caught.exception.__context__)

    def test_uses_independent_lock_and_releases_after_refusal(self):
        with ExitStack() as handles:
            lock = os.open(self.path, os.O_RDONLY | os.O_DIRECTORY)
            handles.callback(os.close, lock)
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaises(obs.Refused) as caught:
                obs.recheck(self.fd, self.before)
            self.assertIsNone(caught.exception.__context__)
        obs.recheck(self.fd, self.before)
        self.assertIsNone(obs.recheck(self.fd, self.before))

    def test_public_reads_close_owned_descriptors_on_read_failure(self):
        self.build(1)
        build = self.observe_build()
        self.stage(build, 1)
        open_node = obs.darwin.open_node
        for boundary, read in (
            ("workspace_start", lambda: obs.workspace_start(self.fd, icon_digest=sha256(ICON).digest())),
            ("recheck", lambda: obs.recheck(self.fd, self.before)),
            ("observe_build", self.observe_build),
            ("observe_stage", lambda: obs.observe_stage(self.fd, build, **fixture_args(1))),
        ):
            with self.subTest(boundary=boundary):
                owned = []

                def fail_after_open(stack, parent, leaf, mode, device):
                    fd, _ = open_node(stack, parent, leaf, mode, device)
                    owned.extend((parent, fd))
                    raise ValueError("SENSITIVE-READ-SENTINEL")

                with patch.object(obs.darwin, "open_node", side_effect=fail_after_open):
                    with self.assertRaises(obs.Refused) as caught:
                        read()
                self.assertEqual(str(caught.exception), "workspace observation failed")
                self.assertIsNone(caught.exception.__context__)
                self.assertIsNone(caught.exception.__cause__)
                self.assertEqual(len(owned), 2)
                for fd in owned:
                    with self.assertRaises(OSError) as closed:
                        os.fstat(fd)
                    self.assertEqual(closed.exception.errno, errno.EBADF)
                os.fstat(self.fd)

    def test_cleanup_failure_releases_lock_and_drops_caller_context(self):
        open_node = obs.darwin.open_node
        close = os.close
        icon_fd = None

        def track_icon(*args):
            nonlocal icon_fd
            icon_fd, held = open_node(*args)
            return icon_fd, held

        def close_with_failure(fd):
            close(fd)
            if fd == icon_fd:
                raise OSError(errno.EIO, "SENSITIVE-CLOSE-SENTINEL")

        with (
            patch.object(obs.darwin, "open_node", side_effect=track_icon),
            patch.object(obs.os, "close", side_effect=close_with_failure),
        ):
            try:
                raise ValueError("SENSITIVE-CALLER-SENTINEL")
            except ValueError:
                with self.assertRaises(obs.Refused) as caught:
                    obs.workspace_start(self.fd, icon_digest=sha256(ICON).digest())
        self.assertEqual(str(caught.exception), "workspace observation failed")
        self.assertIsNone(caught.exception.__context__)
        self.assertIsNone(caught.exception.__cause__)
        self.assertIsNone(obs.recheck(self.fd, self.before))


class RowTests(unittest.TestCase):
    def setUp(self):
        self.expected = obs.DeliveryExpected("1.0.0", 1, 1, "12" * 16 + ":" + "34" * 32,
                                             "56" * 16 + ":" + "78" * 32, "9a" * 32)

    def test_strict_row_checks(self):
        expected = self.expected
        for verb in ("build", "stage", "inspect"):
            good = row(expected, verb)
            self.assertTrue(obs.row_matches(expected, verb, good))
            for bad in (
                (False, good[1], b""), (0, bytearray(good[1]), b""), (0, good[1], b"secret"),
                (0, good[1][:-1], b""), (0, good[1] + b"\n", b""),
                (0, b'{"verb":"wrong",' + good[1][1:], b""),
                (0, b"x" * 262145, b""), (0, good[1], b"x" * 8193),
                row(expected, verb, changes=None), row(expected, verb, build_number=True),
                row(expected, verb, plan={"artifact": "", "entitlements": "", "cask": "", "actions": None}),
            ):
                with self.subTest(verb=verb, sizes=(len(bad[1]), len(bad[2]))):
                    self.assertFalse(obs.row_matches(expected, verb, bad))
        self.assertFalse(obs.row_matches(replace(expected, minimum_build_number=True),
                                         "build", row(expected, "build")))

    def test_strict_wait_fields_with_explicit_bindings(self):
        for authorize in (True, False):
            argv = (b"/private/offline-command", b"stage", b"--build", self.expected.build_pin.encode())
            binding = dict(argv=argv, authorize=authorize, image=b"/private/COMMAND", parent=10, group=8)
            facts = dict(
                argv=argv, argv_sha256=sha256(b"\0".join(argv[1:]) + b"\0").digest(),
                image=binding["image"], parent=10, group=8, pid=13, birth_us=1234, waited_pid=13,
                wait_status=0, issued_before=2, issued_after=2 + authorize,
                consumed_before=1, consumed_after=3 if authorize else 1,
                challenge_accepted=authorize, channel_eof=True, result=row(self.expected, "stage"),
            )
            self.assertTrue(obs._wait_fields_match(SimpleNamespace(**facts), **binding))
            mutations = dict(
                argv=(b"/private/replaced", *argv[1:]), argv_sha256=bytes(32), image=b"/private/sibling",
                parent=11, group=9, birth_us=True, pid=10, waited_pid=15, wait_status=9,
                issued_after=7, consumed_after=7, consumed_before=3,
                challenge_accepted=not authorize, channel_eof=1,
            )
            for field_name, value in mutations.items():
                with self.subTest(authorize=authorize, field=field_name):
                    self.assertFalse(obs._wait_fields_match(
                        SimpleNamespace(**(facts | {field_name: value})), **binding
                    ))
            self.assertFalse(obs.waited_matches(SimpleNamespace(**facts), **binding))

    def test_triple_keeps_intervening_serials_and_rejects_any_failed_row(self):
        expected = self.expected
        tails = (
            (b"build", b"--version", b"1.0.0", b"--build-number", b"1"),
            (b"stage", b"--build", expected.build_pin.encode()),
            (b"inspect", b"--bundle", expected.bundle_pin.encode()),
        )
        rows = {}
        for index, (verb, tail) in enumerate(zip(("build", "stage", "inspect"), tails)):
            before = (0, 1, 7)[index]
            authorize = verb != "inspect"
            after = before + authorize
            rows[verb] = SimpleNamespace(
                argv=(b"/private/offline-command", *tail), argv_sha256=sha256(b"\0".join(tail) + b"\0").digest(),
                image=b"/private/COMMAND", parent=10, group=8, pid=20 + index,
                birth_us=1234 + index, waited_pid=20 + index, wait_status=0,
                issued_before=before, consumed_before=before, issued_after=after, consumed_after=after,
                challenge_accepted=authorize, channel_eof=True, result=row(expected, verb),
            )
        self.assertTrue(obs._compare_fields(expected, **rows))
        for verb in rows:
            refused = SimpleNamespace(**(vars(rows[verb]) | {"result": (1, b"private diagnostic", b"")}))
            self.assertFalse(obs._compare_fields(expected, **(rows | {verb: refused})))
        repeated = SimpleNamespace(**(vars(rows["inspect"]) | {
            "pid": rows["stage"].pid, "waited_pid": rows["stage"].pid, "birth_us": rows["stage"].birth_us,
        }))
        self.assertFalse(obs._compare_fields(expected, **(rows | {"inspect": repeated})))
        regressed = SimpleNamespace(**(vars(rows["inspect"]) | {
            "issued_before": 1, "issued_after": 1, "consumed_before": 1, "consumed_after": 1,
        }))
        self.assertFalse(obs._compare_fields(expected, **(rows | {"inspect": regressed})))

    def test_typed_publication_values(self):
        expected = self.expected
        publication = obs.Publication(b"build-" + b"12" * 16, bytes(16), b"r" * 16, b"data")
        with self.assertRaises(obs.Refused):
            obs._publication(publication, b"build", 8192)
        with self.assertRaises(obs.Refused):
            obs._member_bytes(obs.Member(b"Contents", True, 0, 0o755, 0, bytes(32)), LAYOUT[0])
        with self.assertRaises(obs.Refused):
            obs.checked_bundle_pin(expected, row(expected, "stage", bundle_pin=expected.build_pin))
        self.assertFalse(obs.compare(expected, build=None, stage=None, inspect=None))
