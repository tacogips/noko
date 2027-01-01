"""Private anchor comparison using only owned synthetic files and byte vectors."""

from collections import Counter
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from dataclasses import FrozenInstanceError, fields, replace
import errno
import fcntl
from hashlib import sha256
from io import BytesIO, StringIO
import json
import os
from pathlib import Path
import shutil
import stat
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SERVICES = Path(__file__).resolve().parent
sys.path[:0] = [str(SERVICES), str(SERVICES.parents[2] / "odin/cmd/noko-desktop-delivery")]

import delivery_anchors as anchors
import delivery_readback as reader
import test_delivery_readback as vectors


CALLER, RUN = b"private-caller!!", b"private-run-id!!"
SELECTOR = bytes.fromhex("71" * 32)
SENTINEL = "private-input-sentinel"
PID = 900  # A byte-vector value. No process is observed or contacted.
ARCHIVE = b"!<arch>\nsynthetic SQLite archive"
FILE_FIELDS = ("st_dev", "st_ino", "st_mode", "st_uid", "st_gid", "st_nlink",
               "st_size", "st_mtime_ns", "st_ctime_ns", "st_flags")


def node(path):
    info = path.lstat()
    return (info.st_dev & 0xffffffff).to_bytes(8, "big") + info.st_ino.to_bytes(8, "big")


def fingerprint(path):
    info = path.lstat()
    return (os.fsencode(path), tuple(getattr(info, field) for field in FILE_FIELDS),
            sha256(path.read_bytes()).digest())


class Fixture:
    def __init__(self, base, handles, *, caller=CALLER, run=RUN):
        self.base = base
        self.work = base / "scratch/delivery"
        self.run = self.work / "run.synthetic"
        self.workspace = self.run / "workspace"
        self.install = self.run / "install"
        self.source = base / "export/source"
        self.toolchain = base / "export/toolchain"
        self.product = base / "bin's/command"
        self.script = self.work / "offline-command"
        directories = (base, self.work.parent, self.work, self.run, self.workspace, self.install,
                       self.source.parent, self.source, self.toolchain, self.product.parent)
        for path in directories:
            path.mkdir(mode=0o700)

        # Independent shell byte vector, including a single quote in COMMAND.
        command = os.fsencode(self.product).replace(b"'", b"""'"'"'""")
        self.wrapper = (b"#!/bin/sh\nexec /usr/bin/sandbox-exec -p "
                        b"'(version 1) (allow default) (deny network*)' '" + command + b"' \"$@\"\n")
        self.product.write_bytes(b"synthetic command image")
        self.product.chmod(0o755)
        self.script.write_bytes(self.wrapper)
        self.script.chmod(0o700)
        self.command_facts = fingerprint(self.product)
        self.script_facts = fingerprint(self.script)
        self.archive_pin = sha256(len(ARCHIVE).to_bytes(8, "big") + ARCHIVE).digest()
        self.dependencies = (b"\x11" * 32, self.archive_pin, b"\x33" * 32, b"\x44" * 32)
        self.icon = b"synthetic reviewed icon"

        self.paths = self.run, self.workspace, self.install, self.source, self.toolchain
        self.ids = tuple(map(node, self.paths))
        self.preimage = caller + run + b"".join(self.ids)
        fds = []
        for path in self.paths:
            fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
            handles.callback(os.close, fd)
            fds.append(fd)
        self.fds = tuple(fds)
        fcntl.flock(fds[0], fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.inputs = dict(zip(("run_fd", "workspace_fd", "install_fd", "source_fd", "toolchain_fd"), fds))
        self.inputs.update(caller=caller, run=run, work=os.fsencode(self.work),
                           run_path=os.fsencode(self.run),
                           source=os.fsencode(self.source), toolchain=os.fsencode(self.toolchain))

    def freeze(self, **changes):
        return anchors.freeze_roots(**(self.inputs | changes))

    def extra_records(self, roots):
        icon = len(self.icon), sha256(self.icon).digest()
        approved = anchors.Approved(SELECTOR, "1a" * 20, b"\x2b" * 32, b"\x3c" * 32,
                                    anchors.Image(*self.command_facts), os.fsencode(self.work), *icon)
        exported = anchors.Exported(self.ids[3], self.ids[4], os.fsencode(self.toolchain), PID)
        local = anchors.Local(roots, anchors.Image(*self.command_facts), anchors.Image(*self.script_facts),
                              PID, PID, self.dependencies, *icon)
        return approved, exported, local

    def expected(self):
        def image(facts):
            path, identity, digest = facts
            return {"path_hex": path.hex(), "identity": list(identity), "sha256": digest.hex()}

        return {
            "scope": "rehearsal", "release": False, "revision": "1a" * 20,
            "source_digest": "2b" * 32, "toolchain_digest": "3c" * 32,
            "toolchain_path_hex": os.fsencode(self.toolchain).hex(),
            "workspace_path_hex": os.fsencode(self.workspace).hex(),
            "workspace_id": self.ids[1].hex(), "run_correlation": sha256(self.preimage).hexdigest(),
            "dependency_digests": {"emaki": "11" * 32, "hako-sqlite": self.archive_pin.hex(),
                                   "http-tls": "33" * 32, "soko": "44" * 32},
            "command": image(self.command_facts), "script": image(self.script_facts),
            "parent": PID, "group": PID,
            "icon": {"length": len(self.icon), "sha256": sha256(self.icon).hexdigest()},
        }


def subject_lines(fixture, expected):
    # Use only the independent reader test's byte builders. It never consumes
    # the helper candidate and never starts a journey or an executable.
    with patch.multiple(vectors, COMMAND=os.fsencode(fixture.product), SCRIPT=os.fsencode(fixture.script),
                        WORKSPACE=os.fsencode(fixture.workspace), TOOLCHAIN=os.fsencode(fixture.toolchain),
                        ICON=expected["icon"], DEPENDENCIES=expected["dependency_digests"],
                        node=lambda inode: (fixture.ids[1][:8] + inode.to_bytes(8, "big")).hex()):
        pairs = [vectors.vectors(index, expected) for index in (1, 2)]
    return ([vectors.SIDECAR + vectors.wire(sidecar) for _, sidecar in pairs],
            [vectors.OBSERVATION + vectors.wire(row) for row, _ in pairs])


def log_bytes(sidecars, rows):
    return b"synthetic outer input\n" + b"".join(sidecars) + b"".join(rows) + b"synthetic cleanup\n"


def pin(raw):
    return sha256(raw).digest()


class DeliveryAnchorsTest(unittest.TestCase):
    def setUp(self):
        self.base = Path(self.enterContext(TemporaryDirectory(prefix="delivery anchors "))).resolve()
        self.handles = self.enterContext(ExitStack())
        self.fixture = Fixture(self.base / "owned", self.handles)
        self.roots = self.fixture.freeze()
        self.approved, self.exported, self.local = self.fixture.extra_records(self.roots)
        self.pins = pin(b"synthetic A\n"), pin(b"synthetic B\n")
        self.log_pin = pin(b"synthetic log\n")

    def encode(self, *, approved=None, exported=None, local=None, **pins):
        return anchors.encode_candidate(self.approved if approved is None else approved,
                                        self.exported if exported is None else exported,
                                        self.local if local is None else local,
                                        **({"sidecars": self.pins, "log_sha256": self.log_pin} | pins))

    def refused(self, function, *args, **kwargs):
        out, err = StringIO(), StringIO()
        with redirect_stdout(out), redirect_stderr(err), self.assertRaises(anchors.AnchorRefused) as caught:
            function(*args, **kwargs)
        self.assertEqual(str(caught.exception), "Private delivery anchors refused.")
        self.assertIsNone(caught.exception.__cause__)
        self.assertIsNone(caught.exception.__context__)
        self.assertEqual((out.getvalue(), err.getvalue()), ("", ""))

    def test_frozen_records_and_independent_frame_order(self):
        fixture = self.fixture
        # Simulated grant/build frame inputs have a different wire order
        # from the preimage. Extract each independent input explicitly.
        run_dir, workspace, install, source, toolchain = fixture.ids
        grant = b"NOKODLV1" + run_dir + workspace + install + CALLER + RUN
        build = source + toolchain + bytes(154)
        preimage = grant[56:88] + grant[8:56] + build[:32]
        self.assertEqual(self.roots.correlation, pin(preimage))
        self.assertEqual((self.roots.workspace_id, self.roots.source_id, self.roots.toolchain_id),
                         (workspace, build[:16], build[16:32]))
        self.assertNotEqual(self.roots.correlation, pin(CALLER + RUN + workspace + run_dir + install + build[:32]))
        for changed in (fixture.freeze(run=b"Z" * 16), fixture.freeze(caller=b"Y" * 16)):
            self.assertEqual(changed.workspace_id, self.roots.workspace_id)
            self.assertNotEqual(changed.correlation, self.roots.correlation)
        for record in (self.roots, self.approved, self.exported, self.local, self.local.command):
            with self.subTest(record=type(record).__name__):
                self.assertFalse(hasattr(record, "__dict__"))
                first = fields(record)[0].name
                with self.assertRaises(FrozenInstanceError):
                    setattr(record, first, None)
                self.assertNotIn(SENTINEL, repr(record))
                self.assertNotIn(repr(getattr(record, first)), repr(record))
        with patch.object(anchors, "correlation", return_value=pin(b"reordered").hex()):
            self.refused(fixture.freeze)

    def test_directory_device_mask_and_image_device_are_distinct_layouts(self):
        fd = self.fixture.fds[3]
        fstat = os.fstat
        sample = anchors.darwin.sample
        device = -2147483643

        def signed_stat(actual):
            info = fstat(actual)
            if actual == fd:
                return SimpleNamespace(st_dev=device, **{key: getattr(info, key) for key in
                                       ("st_ino", "st_mode", "st_uid", "st_size", "st_flags")})
            return info

        def signed_sample(actual, leaf=None):
            info = sample(actual, leaf)
            if actual == fd or leaf == b"source":
                info.device = device
            return info

        with patch.object(anchors.os, "fstat", signed_stat), patch.object(anchors.darwin, "sample", signed_sample):
            measured = self.fixture.freeze()
        encoded_device = b"\x00\x00\x00\x00\x80\x00\x00\x05"
        source_id = encoded_device + self.fixture.ids[3][8:]
        self.assertEqual(measured.source_id, source_id)
        self.assertEqual(measured.correlation, pin(self.fixture.preimage[:80] + source_id + self.fixture.ids[4]))
        image = replace(self.local.command, identity=(device, *self.local.command.identity[1:]))
        raw = self.encode(approved=replace(self.approved, command=image), local=replace(self.local, command=image))
        self.assertEqual(json.loads(raw)["command"]["identity"][0], device)

    def test_roots_require_exact_inputs_and_descriptor_roles(self):
        fixture = self.fixture
        for changed in (
            {"caller": bytes(16)}, {"caller": b"x" * 15}, {"run": bytearray(RUN)}, {"run": RUN + b"x"},
            {"run_fd": True}, {"workspace_fd": -1}, {"install_fd": 2**31},
            {"source_fd": fixture.fds[4]}, {"work": os.fsencode(fixture.work.parent)},
            {"source": os.fsencode(fixture.run)}, {"source": os.fsencode(fixture.source.parent)},
            {"source": os.fsencode(fixture.workspace)}, {"toolchain": os.fsencode(fixture.run.parent)},
            {"source": fixture.inputs["source"] + b"/"}, {"work": fixture.work},
        ):
            with self.subTest(field=next(iter(changed))):
                self.refused(fixture.freeze, **changed)
        self.refused(fixture.freeze, workspace_fd=fixture.fds[2], install_fd=fixture.fds[1])
        self.refused(fixture.freeze, source_fd=fixture.fds[4], toolchain_fd=fixture.fds[3])
        self.refused(fixture.freeze, source=fixture.inputs["toolchain"], toolchain=fixture.inputs["source"])
        duplicate = os.dup(fixture.fds[3])
        try:
            self.refused(fixture.freeze, toolchain_fd=duplicate)
        finally:
            os.close(duplicate)
        with patch.object(anchors.darwin, "fd_path", return_value=b"/"):
            self.refused(fixture.freeze)

        original = fixture.inputs["run_path"]
        work = fixture.inputs["work"]
        for path in (fixture.run, bytearray(original), b"", b"/", b"relative/run",
                     original + b"/", original + b"\0", work + b"//run",
                     work + b"/./run", work + b"/../run",
                     work + b"/" + b"x" * 256, (b"/" + b"x" * 255) * 4,
                     os.fsencode(fixture.work.parent / fixture.run.name)):
            with self.subTest(run_path=path):
                self.refused(fixture.freeze, run_path=path)

    def test_run_path_pin_refuses_a_separately_locked_sibling(self):
        fixture = self.fixture
        sibling = fixture.run.with_name("run.other")
        paths = sibling, sibling / "workspace", sibling / "install"
        with ExitStack() as handles:
            sibling_fds = []
            for path in paths:
                path.mkdir(mode=0o700)
                fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
                handles.callback(os.close, fd)
                sibling_fds.append(fd)
            fcntl.flock(sibling_fds[0], fcntl.LOCK_EX | fcntl.LOCK_NB)
            supplied = dict(zip(("run_fd", "workspace_fd", "install_fd"), sibling_fds))
            sibling_path = os.fsencode(sibling)

            # Establish that the sibling and its two children agree under their own pin.
            sibling_roots = fixture.freeze(run_path=sibling_path, **supplied)
            self.assertEqual(sibling_roots.workspace_id, node(paths[1]))
            self.refused(fixture.freeze, run_path=sibling_path)
            self.refused(fixture.freeze, **supplied)
            self.assertEqual(fixture.freeze(run_path=sibling_path, **supplied), sibling_roots)
        self.assertEqual(fixture.freeze(), self.roots)

    def test_named_drift_wrong_inode_alias_and_lock(self):
        fixture = self.fixture
        for path in fixture.paths + (fixture.work,):
            with self.subTest(path=path.name):
                old = path.with_name(path.name + ".stale")
                path.rename(old)
                try:
                    with self.subTest(state="renamed"):
                        if path == fixture.run:
                            moved_paths = (old, old / "workspace", old / "install", *fixture.paths[3:])
                            self.assertEqual(tuple(anchors.darwin.fd_path(fd) for fd in fixture.fds),
                                             tuple(map(os.fsencode, moved_paths)))
                            self.assertEqual(tuple(map(node, moved_paths)), fixture.ids)
                        self.refused(fixture.freeze)
                    path.symlink_to(old, target_is_directory=True)
                    try:
                        with self.subTest(state="symlink at original path"):
                            self.refused(fixture.freeze)
                    finally:
                        path.unlink()
                    path.mkdir(mode=0o700)
                    try:
                        with self.subTest(state="directory at original path"):
                            self.refused(fixture.freeze)
                    finally:
                        path.rmdir()
                finally:
                    old.rename(path)
        alias = fixture.source.parent.with_name("export-alias")
        alias.symlink_to(fixture.source.parent, target_is_directory=True)
        self.refused(fixture.freeze, source=os.fsencode(alias / "source"))

        fcntl.flock(fixture.fds[0], fcntl.LOCK_UN)
        self.refused(fixture.freeze)
        fcntl.flock(fixture.fds[0], fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertEqual(fixture.freeze(), self.roots)

    def test_each_root_protection_and_bracketed_measurement(self):
        fixture = self.fixture
        for path in (*fixture.paths, fixture.work):
            with self.subTest(path=path.name):
                path.chmod(0o755)
                try:
                    self.refused(fixture.freeze)
                finally:
                    path.chmod(0o700)
        no_acl = anchors.darwin._no_acl
        for fd in fixture.fds:
            with patch.object(anchors.darwin, "_no_acl", side_effect=lambda actual: actual != fd and no_acl(actual)):
                self.refused(fixture.freeze)
        fstat = os.fstat
        for fd in fixture.fds:
            for key, mutation in (("st_uid", os.geteuid() + 1), ("st_ino", 0), ("st_flags", 1),
                                  ("st_dev", fstat(fd).st_dev ^ 1), ("st_ino", fstat(fd).st_ino + 1)):
                with self.subTest(protection=key):
                    def changed(actual):
                        info = fstat(actual)
                        if actual == fd:
                            values = {name: getattr(info, name) for name in FILE_FIELDS}
                            return SimpleNamespace(**(values | {key: mutation}))
                        return info
                    with patch.object(anchors.os, "fstat", changed):
                        self.refused(fixture.freeze)

        # Rename WORK or the run after the last independent fstat. In both
        # cases the second root check must still use the original names.
        for path in (fixture.work, fixture.run):
            with self.subTest(renamed_after_measurement=path.name):
                moved = path.with_name(path.name + ".moved")

                def moving(actual):
                    info = fstat(actual)
                    if actual == fixture.fds[-1]:
                        path.rename(moved)
                    return info

                try:
                    with patch.object(anchors.os, "fstat", moving):
                        self.refused(fixture.freeze)
                    self.assertTrue(moved.is_dir())
                finally:
                    if moved.exists():
                        moved.rename(path)
                self.assertEqual(fixture.freeze(), self.roots)

    def test_owned_cleanup_and_abort_boundaries(self):
        fixture = self.fixture
        open_, close = os.open, os.close
        borrowed = set(fixture.fds)

        for failure in ("close", "partial open", "interruption", "interruption and close", "exhaustion", "memory"):
            with self.subTest(failure=failure):
                opened, closed, live = [], [], {}

                def opening(*args, **kwargs):
                    if len(opened) == 2:
                        if failure == "partial open":
                            raise OSError(errno.EIO, SENTINEL)
                        if failure == "exhaustion":
                            raise OSError(errno.EMFILE, SENTINEL)
                        if failure == "memory":
                            raise MemoryError(SENTINEL)
                        if failure.startswith("interruption"):
                            raise InterruptedError(errno.EINTR, SENTINEL)
                    fd = open_(*args, **kwargs)
                    self.assertNotIn(fd, borrowed | live.keys())
                    live[fd] = len(opened)
                    opened.append(fd)
                    return fd

                def closing(fd):
                    closed.append(live.pop(fd))
                    close(fd)
                    if len(closed) == 1 and "close" in failure:
                        raise OSError(errno.EIO, SENTINEL)

                with patch.object(anchors.os, "open", opening), patch.object(anchors.os, "close", closing):
                    if failure.startswith("interruption"):
                        with self.assertRaises(InterruptedError):
                            fixture.freeze()
                    elif failure in ("exhaustion", "memory"):
                        with self.assertRaises(OSError if failure == "exhaustion" else MemoryError):
                            fixture.freeze()
                    else:
                        self.refused(fixture.freeze)
                self.assertEqual(Counter(closed), Counter(range(len(opened))))
                self.assertFalse(live)
                for fd in borrowed:
                    os.fstat(fd)
                self.assertEqual(fixture.freeze(), self.roots)

    def test_rejects_malformed_closed_records_and_unjoined_facts(self):
        class DerivedBytes(bytes):
            pass

        class DerivedImage(anchors.Image):
            __slots__ = ()

        for field, values in {
            "selector": (bytes(32), b"x" * 31, SELECTOR.hex(), DerivedBytes(SELECTOR)),
            "revision": ("0" * 40, "AF" * 20, "ab" * 19, "ab" * 21, b"ab" * 20),
            "source_digest": (bytes(32), b"x" * 33, memoryview(b"x" * 32)),
            "toolchain_digest": (bytes(32), b"x" * 31, bytearray(b"x" * 32)),
            "work": (self.approved.work + b"/", b"/wrong-work", b"/with/../work"),
            "icon_length": (True, 0, 16 * 1024 * 1024 + 1, self.local.icon_length + 1),
            "icon_sha256": (b"\x77" * 32, b"x", bytes(32)),
        }.items():
            for value in values:
                with self.subTest(record="approved", field=field):
                    self.refused(self.encode, approved=replace(self.approved, **{field: value}))
        for field, values in {
            "source_id": (self.roots.toolchain_id, bytes(16), self.roots.source_id[:8] + bytes(8)),
            "toolchain_id": (self.roots.source_id, self.roots.workspace_id, b"\x01" + self.roots.toolchain_id[1:]),
            "toolchain_path": (b"/wrong toolchain", b"relative/toolchain", self.approved.work),
            "delivery_pid": (True, 1, 2**31, PID + 1),
        }.items():
            for value in values:
                with self.subTest(record="exported", field=field):
                    self.refused(self.encode, exported=replace(self.exported, **{field: value}))
        for field, values in {
            "roots": ({}, None),
            "parent": (True, 1, 2**31, PID + 1),
            "group": (True, 1, 2**31, PID + 1),
            "dependencies": (list(self.local.dependencies), self.local.dependencies[:3],
                             (*self.local.dependencies, b"x" * 32), (bytes(32), *self.local.dependencies[1:])),
            "icon_length": (True, 0, 16 * 1024 * 1024 + 1, self.approved.icon_length + 1),
            "icon_sha256": (bytes(32), b"x" * 31, b"x" * 32),
        }.items():
            for value in values:
                with self.subTest(record="local", field=field):
                    self.refused(self.encode, local=replace(self.local, **{field: value}))
        for field, values in {
            "workspace_id": (self.roots.source_id, self.roots.toolchain_id, b"x" * 15,
                             self.roots.workspace_id[:8] + bytes(8)),
            "workspace_path": (self.roots.workspace_path + b"/extra", self.approved.work + b"/workspace",
                               self.approved.work + b"/run/install", b"/elsewhere/run/workspace"),
            "source_id": (self.roots.toolchain_id, b"x", bytearray(self.roots.source_id)),
            "toolchain_id": (self.roots.source_id, bytes(16), b"x" * 17),
            "toolchain_path": (b"/wrong toolchain", self.approved.work, b"/untrusted\0path"),
            "correlation": (bytes(32), b"x" * 31, b"x" * 33, True),
        }.items():
            for value in values:
                with self.subTest(record="roots", field=field):
                    roots = replace(self.roots, **{field: value})
                    self.refused(self.encode, local=replace(self.local, roots=roots))

        self.refused(self.encode, approved={"scope": "services"})
        self.refused(self.encode, approved=object.__new__(anchors.Approved))
        self.refused(self.encode, local=replace(self.local, script=object.__new__(anchors.Image)))
        self.refused(self.encode, local=replace(self.local, command=DerivedImage(*self.fixture.command_facts)))
        for bad in (list(self.pins), self.pins[:1], (*self.pins, self.pins[0]), (self.pins[0],) * 2,
                    (bytes(32), self.pins[1]), (b"x" * 33, self.pins[1])):
            self.refused(self.encode, sidecars=bad)
        for bad in (bytes(32), b"x" * 31, b"x" * 33, bytearray(self.log_pin)):
            self.refused(self.encode, log_sha256=bad)
        try:
            raise OSError(errno.ENOSPC, SENTINEL)
        except OSError:
            self.refused(self.encode, log_sha256=b"short")

    def test_command_path_full_identity_and_independent_script_signature(self):
        command, script = self.local.command, self.local.script
        for index in range(10):
            identity = list(command.identity)
            identity[index] += 1
            self.refused(self.encode, local=replace(self.local, command=replace(command, identity=tuple(identity))))
            identity[index] = True
            bad = replace(command, identity=tuple(identity))
            self.refused(self.encode, approved=replace(self.approved, command=bad),
                         local=replace(self.local, command=bad))
        for path in (b"/other/command", self.approved.work + b"/command", b"/bin/sibling", b"/bin/snapshot-driver"):
            candidate = replace(command, path=path)
            self.refused(self.encode, local=replace(self.local, command=candidate))
            self.refused(self.encode, approved=replace(self.approved, command=candidate),
                         local=replace(self.local, command=candidate))
        self.refused(self.encode, local=replace(self.local, command=replace(command, sha256=b"\xfd" * 32)))
        for path in (self.approved.work + b"/offline-stage", b"/other/offline-command",
                     self.approved.work + b"/run.synthetic/scratch/fail-create"):
            self.refused(self.encode, local=replace(self.local, script=replace(script, path=path)))
        for raw in (self.fixture.wrapper[:-1], self.fixture.wrapper + b"\n",
                    self.fixture.wrapper.replace(b"deny network", b"allow networ"),
                    self.fixture.wrapper.replace(b"deny network*)", b"deny network*) (deny file-write-create)")):
            identity = (*script.identity[:6], len(raw), *script.identity[7:])
            bad = replace(script, identity=identity, sha256=pin(raw))
            self.refused(self.encode, local=replace(self.local, script=bad))
        for identity in (
            list(script.identity), script.identity[:-1], (*script.identity, 0),
            (*command.identity[:2], *script.identity[2:]),
            (*script.identity[:2], stat.S_IFREG | 0o755, *script.identity[3:]),
            (*script.identity[:3], os.geteuid() + 1, *script.identity[4:]),
            (*script.identity[:5], 2, *script.identity[6:]),
            (*script.identity[:6], script.identity[6] - 1, *script.identity[7:]),
            (*script.identity[:-1], 2**64), (*script.identity[:-1], -(2**63) - 1),
        ):
            self.refused(self.encode, local=replace(self.local, script=replace(script, identity=identity)))

        # An inode-only wrapper replacement can pass the script byte check.
        # The owner's held identity and the unchanged candidate detect it.
        path = self.fixture.script
        path.rename(path.with_suffix(".original"))
        path.write_bytes(self.fixture.wrapper)
        path.chmod(0o700)
        replacement = anchors.Image(*fingerprint(path))
        self.assertNotEqual(replacement.identity[1], script.identity[1])
        self.assertNotEqual(self.encode(local=replace(self.local, script=replacement)), self.encode())

    def test_filesystem_byte_limits_pid_limits_and_anchor_bound(self):
        longest = b"/" + b"/".join([b"x" * 255] * 3 + [b"y" * 254])
        self.assertEqual(len(longest), 1023)
        for path in (longest, b"/synthetic/non-utf8-\xff"):
            roots = replace(self.roots, toolchain_path=path)
            raw = self.encode(local=replace(self.local, roots=roots),
                              exported=replace(self.exported, toolchain_path=path))
            self.assertLessEqual(len(raw), 16384)
            self.assertEqual(json.loads(raw)["toolchain_path_hex"], path.hex())
        for path in (longest + b"y", b"/" + b"x" * 256, b"/x//y", b"//x", b"relative",
                     b"/x/./y", b"/x/../y", b"/x/", b"/", b"/x\0/y"):
            self.refused(self.fixture.freeze, toolchain=path)
            roots = replace(self.roots, toolchain_path=path)
            self.refused(self.encode, local=replace(self.local, roots=roots),
                         exported=replace(self.exported, toolchain_path=path))
        for pid in (2, 2**31 - 1):
            raw = self.encode(local=replace(self.local, parent=pid, group=pid),
                              exported=replace(self.exported, delivery_pid=pid))
            self.assertEqual(json.loads(raw)["parent"], pid)

    def write_private(self, name, raw):
        fd = os.open(self.base / name, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as stream:
            self.assertEqual(stream.write(raw), len(raw))
        return self.base / name

    def readback(self, log, candidate):
        reader.readback(self.write_private("private.log", log),
                        self.write_private("candidate.json", candidate))

    def pair(self, fixture):
        expected = fixture.expected()
        sidecars, rows = subject_lines(fixture, expected)
        log = log_bytes(sidecars, rows)
        return (expected | {"sidecar_sha256": [pin(line).hex() for line in sidecars],
                            "log_sha256": pin(log).hex()}, sidecars, rows, log)

    def test_exact_candidate_then_readback_after_synthetic_cleanup(self):
        expected, sidecars, _, log = self.pair(self.fixture)
        raw = self.encode(sidecars=tuple(map(pin, sidecars)), log_sha256=pin(log))
        self.assertEqual(raw, json.dumps(expected, sort_keys=True, separators=(",", ":")).encode("ascii") + b"\n")
        self.assertTrue(raw.isascii())
        for private in (CALLER, RUN, SELECTOR, self.fixture.ids[0], *self.fixture.ids[2:], SENTINEL.encode()):
            self.assertNotIn(private, raw)
            self.assertNotIn(private.hex().encode(), raw)
        self.handles.close()
        shutil.rmtree(self.fixture.base)
        self.readback(log, raw)
        with self.assertRaises(reader.Refused):
            self.readback(log, raw[:-1] + b"x")
        with self.assertRaises(reader.Refused):
            self.readback(log, b" " * 16385)
        for key, value in (("scope", "services"), ("release", True), ("release", 0),
                           ("selector", SELECTOR.hex()), ("driver", SENTINEL)):
            with self.assertRaises(reader.Refused):
                self.readback(log, vectors.wire(expected | {key: value}))
        with self.assertRaises(reader.Refused):
            self.readback(log, b'{"release":false,' + raw[1:])
        for key in expected:
            missing = expected.copy()
            del missing[key]
            with self.subTest(missing=key), self.assertRaises(reader.Refused):
                self.readback(log, vectors.wire(missing))

    def test_short_candidate_read_refuses_with_held_length_unchanged(self):
        _, sidecars, _, log = self.pair(self.fixture)
        candidate = self.encode(sidecars=tuple(map(pin, sidecars)), log_sha256=pin(log))
        log_path = self.write_private("private.log", log)
        candidate_path = self.write_private("candidate.json", candidate)
        candidate_id = candidate_path.stat().st_ino

        def short_open(fd, *args, **kwargs):
            if os.fstat(fd).st_ino == candidate_id:
                return BytesIO(candidate[:-1])
            return open(fd, *args, **kwargs)

        with patch.object(reader, "open", short_open, create=True), self.assertRaises(reader.Refused):
            reader.readback(log_path, candidate_path)

    def test_offline_readback_rejects_changed_input_pins_and_line_framing(self):
        _, sidecars, rows, log = self.pair(self.fixture)
        pins = tuple(map(pin, sidecars))
        options = {"sidecars": pins, "log_sha256": pin(log)}
        for changed in (
            {"approved": replace(self.approved, revision="1b" * 20)},
            {"approved": replace(self.approved, source_digest=b"\xac" * 32)},
            {"approved": replace(self.approved, toolchain_digest=b"\xad" * 32)},
            {"local": replace(self.local, dependencies=self.local.dependencies[::-1])},
            {"local": replace(self.local, dependencies=(self.local.dependencies[0], pin(ARCHIVE),
                                                        *self.local.dependencies[2:]))},
            {"local": replace(self.local, roots=self.fixture.freeze(run=b"Z" * 16))},
            {"local": replace(self.local, script=replace(self.local.script, identity=(
                self.local.script.identity[0], self.local.script.identity[1] + 1, *self.local.script.identity[2:])))},
            {"sidecars": pins[::-1]}, {"log_sha256": b"\x77" * 32},
        ):
            with self.subTest(field=next(iter(changed))), self.assertRaises(reader.Refused):
                self.readback(log, self.encode(**(options | changed)))

        first, second = sidecars
        a, b = rows
        for variant in (
            log_bytes([first], rows), log_bytes([second, first], rows), log_bytes([first, first], rows),
            log_bytes([first, second, second], rows), log_bytes([b"injected " + first, second], rows),
            log_bytes([first[:-1] + b"\r\n", second], rows), log_bytes([first[:-8] + b"\n", second], rows),
            log_bytes(sidecars, [a]), log_bytes(sidecars, [b, a]), log_bytes(sidecars, [a, a]),
            log_bytes(sidecars, [a, b, b]), log_bytes(sidecars, [a, b"injected " + b]),
            log_bytes(sidecars, [a[:-1] + b"\r\n", b]), log_bytes(sidecars, [a, b[:len(b) // 2] + b"\n"]),
            b"x" * (4 * 1024 * 1024) + b"\n" + log, log[:-1],
        ):
            with self.subTest(size=len(variant)), self.assertRaises(reader.Refused):
                self.readback(variant, self.encode(sidecars=pins, log_sha256=pin(variant)))
        with self.assertRaises(reader.Refused):
            self.readback(log + b"synthetic unrelated writer\n", self.encode(**options))
        log_path = self.write_private("private.log", log)
        candidate_path = self.write_private("candidate.json", self.encode(**options))
        with log_path.open("r+b") as stream:
            stream.truncate(64 * 1024 * 1024 + 1)
        with self.assertRaises(reader.Refused):
            reader.readback(log_path, candidate_path)

    def test_owner_facts_stay_independent_of_replacement_pair_and_reader_gaps(self):
        _, original_sidecars, _, original_log = self.pair(self.fixture)
        original = self.encode(sidecars=tuple(map(pin, original_sidecars)), log_sha256=pin(original_log))

        other = Fixture(self.base / "other", self.handles, caller=b"Y" * 16, run=b"Z" * 16)
        other_approved, other_exported, other_local = other.extra_records(other.freeze())
        _, sidecars, _, log = self.pair(other)
        other_pins = {"sidecars": tuple(map(pin, sidecars)), "log_sha256": pin(log)}
        swapped = anchors.encode_candidate(other_approved, other_exported, other_local, **other_pins)
        self.readback(log, swapped)
        self.assertNotEqual(original, swapped)
        with self.assertRaises(reader.Refused):
            self.readback(log, self.encode(**other_pins))
        self.refused(self.encode, exported=other_exported)
        self.refused(self.encode, local=other_local)

        # An otherwise unused same-device workspace inode and a different
        # well-formed selector need the owner's independently retained facts.
        wrong_inode = self.roots.workspace_id[:8] + (2**64 - 1).to_bytes(8, "big")
        changed = replace(self.roots, workspace_id=wrong_inode)
        self.assertNotEqual(changed, self.fixture.freeze())
        wrong = self.encode(local=replace(self.local, roots=changed), sidecars=tuple(map(pin, original_sidecars)),
                            log_sha256=pin(original_log))
        self.readback(original_log, wrong)
        self.assertNotEqual(wrong, original)
        changed_approval = replace(self.approved, selector=b"\xf8" * 32)
        self.assertNotEqual(changed_approval.selector, self.approved.selector)
        self.assertEqual(self.encode(approved=changed_approval), self.encode())


if __name__ == "__main__":
    unittest.main()
