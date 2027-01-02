"""Synthetic byte and filesystem fixtures for the independent source reader."""

from contextlib import ExitStack
import ctypes
from dataclasses import replace
import errno
from hashlib import sha256
import os
from pathlib import Path
import re
import stat
import struct
import sys
from tempfile import TemporaryDirectory
import unittest
import zlib

import check as reader

BUILD_ID = bytes.fromhex("112233445566778899abcdef01234567")
STAGE_ID = bytes.fromhex("99aabbccddeeff001122334455667788")
VERSION = b"2.4.7-rc.3+offline"
NUMBER = 93
REVISION = b"0123456789abcdef0123456789abcdef01234567"
SOKO = b"bdf5564c83d254c8b08849526b59288dcd7d8454"
LEAVES = ("noko-app", "noko", "noko-storage")
CREATION_MAGIC = b"NOKO-STAGE-METADATA\0\x01"
PROVENANCE_NAME = b"com.apple.provenance"

# Literal fixture schema, independent of the observer's declarations.
STAGE_ROWS = (
    ("Contents", 1, 0, 0o755),
    ("Contents/Info.plist", 3, 0, 0o644),
    ("Contents/MacOS", 1, 0, 0o755),
    ("Contents/MacOS/noko", 2, 1, 0o755),
    ("Contents/MacOS/noko-app", 2, 0, 0o755),
    ("Contents/MacOS/noko-storage", 2, 2, 0o755),
    ("Contents/Resources", 1, 0, 0o755),
    ("Contents/Resources/NokoAppIcon.icns", 4, 0, 0o644),
)
SOURCE_FILES = {
    "VERSION": b"2.4.7-rc.3+offline\n",
    "vendor/emaki/input": b"emaki fixture",
    "vendor/hako/lib/libhako_sqlite.a": b"sqlite archive fixture",
    "vendor/odin-http-client/odin/tls/input": b"TLS fixture",
    "vendor/soko/input": b"soko fixture",
}
TOOL_FILES = {"odin": b"inert compiler fixture"}
TEMPLATE = Path(__file__).resolve().parents[2] / "packaging/desktop/stage-info.plist.in"


def digest(data):
    return sha256(data).digest()


def text(raw):
    return struct.pack(">I", len(raw)) + raw


def wire_pin(generation, data):
    return reader.Pin(generation, digest(data))


def disk_id(path):
    info = path.stat()
    return (info.st_dev & 0xffffffff, info.st_ino)


def write(path, data, mode):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    path.chmod(mode)


def fixture_snapshot(files):
    # Derive the preimage from the fixture plan in memory, before materializing
    # it and without reading any generated build, stage or export file.
    tree = {}
    for path, data in files.items():
        *parents, name = path.encode().split(b"/")
        group = tree
        for part in parents:
            group = group.setdefault(part, {})
        group[name] = data

    def encode(group):
        out = [struct.pack(">Q", len(group))]
        for name, value in sorted(group.items()):
            directory = isinstance(value, dict)
            mode = 0o40755 if directory else 0o100644
            out.append(struct.pack(">Q", len(name)) + name + struct.pack(">Q", mode))
            out.append(encode(value) if directory else struct.pack(">Q", len(value)) + value)
        return b"".join(out)

    return digest(struct.pack(">Q", 26) + b"noko-desktop-input-tree/v1" + encode(tree))


def fixture_components():
    archive = SOURCE_FILES["vendor/hako/lib/libhako_sqlite.a"]
    return (
        (b"emaki", fixture_snapshot({"input": SOURCE_FILES["vendor/emaki/input"]})),
        (b"hako-sqlite", digest(struct.pack(">Q", len(archive)) + archive)),
        (b"http-tls", fixture_snapshot({"input": SOURCE_FILES["vendor/odin-http-client/odin/tls/input"]})),
        (b"soko", fixture_snapshot({"input": SOURCE_FILES["vendor/soko/input"]})),
    )


def fixture_vectors(workspace, tools):
    compiler = os.fsencode(tools / "odin")
    pending = os.fsencode(workspace / ".build-112233445566778899abcdef01234567")
    fixed = (b"-target:darwin_arm64", b"-minimum-os-version:14.0", b"-thread-count:1",
             b"-no-rpath", b"-extra-linker-flags:-Wl,-no_source_version", b"-vet",
             b"-vet-nil-deref", b"-vet-uninitialized", b"-vet-atomic-access")
    vet = (
        b"-vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,"
        b"timeline_screen,operations_screen",
        b"-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,"
        b"workplan,workview,quotacli,storagecli",
        b"-vet-packages:main,storage",
    )
    return tuple((compiler, b"build", b"odin/cmd/" + leaf.encode()) + fixed
                 + (flags, b"-o:speed", b"-out:" + pending + b"/" + leaf.encode())
                 + ((b"-define:NOKO_VERSION=2.4.7-rc.3+offline",) if leaf == "noko" else ())
                 for leaf, flags in zip(LEAVES, vet, strict=True))


def member_wire(row, portable=False):
    path, kind, role, mode, data = row
    fields = struct.pack(">BBH", kind, role, mode) if portable else struct.pack(">III", kind, role, mode)
    return text(path.encode()) + fields + struct.pack(">Q", len(data)) + (digest(data) if data else bytes(32))


def dylib(command, path, nonzero_padding=False):
    field = path + b"\0"
    field += bytes((-len(field)) % 8)
    if nonzero_padding:
        field = field[:-1] + b"!"
    return struct.pack("<6I", command, 24 + len(field), 24, 0, 0, 0) + field


def macho(marker=1, *, subtype=0, build_size=32, tools=1, minimum=0xE0000, platform=1,
          libraries=None, dyld_count=1, signature_delta=0, extra=b"", unused=b""):
    dyld = struct.pack("<3I", 0xE, 32, 12) + b"/usr/lib/dyld\0" + bytes(6)
    build = struct.pack("<8I", 0x32, build_size, platform, minimum, 0xF0000, tools, 3, 0x10000)
    if libraries is None:
        libraries = (dylib(0xC, b"/usr/lib/libSystem.B.dylib"),
                     dylib(0x80000018, b"/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"))
    parts = [build, *([dyld] * dyld_count), *libraries, struct.pack("<II", 0x80000028, 24) + bytes(16)]
    if extra:
        parts.append(extra)
    size = sum(map(len, parts)) + 16 + len(unused)
    signature = struct.pack("<4I", 0x1D, 16, 32 + size + signature_delta, 16)
    header = struct.pack("<8I", 0xFEEDFACF, 0x100000C, subtype, 2, len(parts) + 1, size, 0, 0)
    return header + b"".join(parts) + signature + unused + bytes([marker]) * 16


def icon():
    def png_chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    out = []
    for tag, size in ((b"icp4", 16), (b"icp5", 32), (b"ic07", 128), (b"ic08", 256),
                      (b"ic09", 512), (b"ic10", 1024), (b"ic11", 32), (b"ic12", 64),
                      (b"ic13", 256), (b"ic14", 512)):
        png = b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 0, 0, 0, 0))
        png += png_chunk(b"IDAT", zlib.compress(bytes((size + 1) * size))) + png_chunk(b"IEND", b"")
        out.append(tag + struct.pack(">I", 8 + len(png)) + png)
    return b"icns" + struct.pack(">I", 8 + sum(map(len, out))) + b"".join(out)


class SyntheticMetadata:
    """Expose inert provenance data independently of host xattr support."""

    def __init__(self):
        self.values = {}

    def no_acl(self, fd):
        pass

    def provenance(self, fd):
        st = os.fstat(fd)
        return self.values.get((st.st_dev & 0xffffffff, st.st_ino))


class DarwinCreationMetadata:
    """Fixture-owner measurement taken before any node contents or mode changes."""

    def __init__(self, test):
        self.test = test
        libc = ctypes.CDLL(None, use_errno=True)
        self.list_names = libc.flistxattr
        self.list_names.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int)
        self.list_names.restype = ctypes.c_ssize_t
        self.get_value = libc.fgetxattr
        self.get_value.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p,
                                   ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int)
        self.get_value.restype = ctypes.c_ssize_t
        self.get_acl = libc.acl_get_fd_np
        self.get_acl.argtypes = (ctypes.c_int, ctypes.c_int)
        self.get_acl.restype = ctypes.c_void_p
        self.get_entry = libc.acl_get_entry
        self.get_entry.argtypes = (ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_void_p))
        self.free_acl = libc.acl_free
        self.free_acl.argtypes = (ctypes.c_void_p,)

    def assert_no_acl(self, fd):
        acl = self.get_acl(fd, 0x100)  # ACL_TYPE_EXTENDED
        if acl is None:
            self.test.assertEqual(ctypes.get_errno(), errno.ENOENT)
            return
        entry = ctypes.c_void_p()
        status = self.get_entry(acl, 0, ctypes.byref(entry))  # ACL_FIRST_ENTRY
        error = ctypes.get_errno()
        released = self.free_acl(acl)
        self.test.assertEqual((status, error, entry.value, released), (-1, errno.EINVAL, None, 0))

    def read_provenance(self, fd):
        views = []
        expected = PROVENANCE_NAME + b"\0"
        for flags in (0, 0x0020):  # XATTR_SHOWCOMPRESSION
            size = self.list_names(fd, None, 0, flags)
            self.test.assertIn(size, (0, len(expected)))
            names = ctypes.create_string_buffer(len(expected))
            self.test.assertEqual(self.list_names(fd, names, len(names), flags), size)
            view = names.raw[:size]
            self.test.assertIn(view, (b"", expected))
            views.append(view)
        self.test.assertEqual(views[0], views[1])

        size = self.get_value(fd, PROVENANCE_NAME, None, 0, 0, 0)
        error = ctypes.get_errno()
        if not views[0]:
            self.test.assertEqual((size, error), (-1, 93))  # ENOATTR
            return None
        self.test.assertTrue(1 <= size <= 4096)
        value = ctypes.create_string_buffer(size)
        self.test.assertEqual(self.get_value(fd, PROVENANCE_NAME, value, size, 0, 0), size)
        self.test.assertEqual(self.get_value(fd, PROVENANCE_NAME, None, 0, 0, 0), size)
        return value.raw


def creation_stat(info):
    birth = getattr(info, "st_birthtime_ns", info.st_birthtime)
    return (info.st_dev, info.st_ino, getattr(info, "st_gen", 0), birth, info.st_mtime_ns,
            info.st_ctime_ns, info.st_uid, info.st_gid, info.st_mode, info.st_nlink,
            info.st_flags, info.st_size)


def creation_row(device, inode, provenance):
    if provenance is None:
        return struct.pack(">QQB", device, inode, 1) + bytes(32)
    stamp = digest(b"NOKO-PROVENANCE\0" + struct.pack("<I", len(provenance)) + provenance)
    return struct.pack(">QQB", device, inode, 2) + stamp


class OfflineSourceFixture(unittest.TestCase):
    def prepare_fixture(self, *, host=False):
        scratch = self.enterContext(TemporaryDirectory(prefix="noko-image-reader "))
        self.base = Path(scratch).resolve()
        self.store = self.base / "run owner"
        self.workspace = self.store / "workspace"
        self.source = self.base / "source export"
        self.tools = self.base / "toolchain export"
        self.build = self.workspace / ("build-" + BUILD_ID.hex())
        self.stage = self.workspace / ("stage-" + STAGE_ID.hex())
        self.app = self.stage / "Noko.app"
        self.evidence = self.store / ("stage-metadata-" + STAGE_ID.hex())
        for path in (self.store, self.workspace, self.build, self.stage, self.source, self.tools):
            path.mkdir(mode=0o700)
            path.chmod(0o700)
        self.store_root = self.root(self.store)
        self.workspace_root = self.root(self.workspace)
        for root, files in ((self.source, SOURCE_FILES), (self.tools, TOOL_FILES)):
            for leaf, data in files.items():
                write(root / leaf, data, 0o644)
                for parent in (root / leaf).parents:
                    if parent == root:
                        break
                    parent.chmod(0o755)
        self.binaries = tuple(macho(i) for i in (1, 2, 3))
        self.template = TEMPLATE.read_bytes()
        self.plist = self.template % (b"2.4.7", 93)
        self.icon = icon()
        self.vectors = fixture_vectors(self.workspace, self.tools)
        self.components = fixture_components()
        self.review = reader.ReviewedExport(
            self.root(self.source), self.root(self.tools), fixture_snapshot(SOURCE_FILES),
            fixture_snapshot(TOOL_FILES), REVISION, SOKO, self.components,
            VERSION, 90, NUMBER, b"darwin-arm64", digest(self.icon), self.template,
        )
        for leaf, data in zip(LEAVES, self.binaries, strict=True):
            write(self.build / leaf, data, 0o755)
        self.build_wire_bytes = self.build_wire()
        self.build_pin = wire_pin(BUILD_ID, self.build_wire_bytes)
        write(self.build / "build.record", self.build_wire_bytes, 0o600)
        self.rows = tuple((*layout, self.asset(layout[1], layout[2])) for layout in STAGE_ROWS)
        if host:
            creation_rows = self.create_host_stage()
        else:
            self.app.mkdir()
            self.app.chmod(0o755)
            for path, kind, _, mode, data in self.rows:
                if kind == 1:
                    (self.app / path).mkdir()
                    (self.app / path).chmod(mode)
                else:
                    write(self.app / path, data, mode)
        self.tree = self.fixture_tree()
        self.stage_wire_bytes = self.stage_wire()
        self.stage_pin = wire_pin(STAGE_ID, self.stage_wire_bytes)
        write(self.stage / "bundle.record", self.stage_wire_bytes, 0o600)
        if host:
            self.seal_creation(creation_rows)
        else:
            self.metadata = SyntheticMetadata()
            self.seal()

    def create_host_stage(self):
        metadata = DarwinCreationMetadata(self)
        flags = os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
        open_directory = flags | os.O_RDONLY | os.O_DIRECTORY
        workspace = self.workspace.stat()
        plan = [("Noko.app", 1, 0o755, b"")]
        plan.extend(("Noko.app/" + path, kind, mode, data) for path, kind, _, mode, data in self.rows)
        captured = []
        with ExitStack() as stack:
            stage_named = self.stage.lstat()
            stage = os.open(self.stage, open_directory)
            stack.callback(os.close, stage)
            self.assertEqual(creation_stat(os.fstat(stage)), creation_stat(stage_named))
            self.assertEqual((stage_named.st_dev, stage_named.st_uid, stage_named.st_mode, stage_named.st_flags),
                             (workspace.st_dev, os.geteuid(), stat.S_IFDIR | 0o700, 0))
            self.assertEqual(os.listdir(stage), [])
            directories = {"": stage}
            for path, kind, mode, data in plan:
                parent_path, _, leaf = path.rpartition("/")
                parent = directories[parent_path]
                directory = kind == 1
                if directory:
                    os.mkdir(leaf, 0o700, dir_fd=parent)
                    named = os.stat(leaf, dir_fd=parent, follow_symlinks=False)
                    fd = os.open(leaf, open_directory, dir_fd=parent)
                else:
                    fd = os.open(leaf, flags | os.O_RDWR | os.O_CREAT | os.O_EXCL,
                                 0o600, dir_fd=parent)
                stack.callback(os.close, fd)
                if not directory:
                    named = os.stat(leaf, dir_fd=parent, follow_symlinks=False)
                initial = creation_stat(named)
                self.assertEqual(creation_stat(os.fstat(fd)), initial, path)
                self.assertEqual((named.st_dev, named.st_uid, named.st_flags),
                                 (workspace.st_dev, os.geteuid(), 0), path)
                self.assertNotEqual(named.st_ino, 0, path)
                if directory:
                    self.assertEqual(named.st_mode, stat.S_IFDIR | 0o700, path)
                    self.assertEqual(os.listdir(fd), [], path)
                else:
                    self.assertEqual((named.st_mode, named.st_size, named.st_nlink),
                                     (stat.S_IFREG | 0o600, 0, 1), path)
                metadata.assert_no_acl(fd)
                raw = metadata.read_provenance(fd)
                self.assertTrue(metadata.read_provenance(fd) == raw, path)
                self.assertEqual(creation_stat(os.fstat(fd)), initial, path)
                self.assertEqual(creation_stat(os.stat(leaf, dir_fd=parent, follow_symlinks=False)),
                                 initial, path)
                captured.append(creation_row(named.st_dev & 0xffffffff, named.st_ino, raw))

                if directory:
                    directories[path] = fd
                else:
                    self.assertEqual(os.write(fd, data), len(data), path)
                os.fchmod(fd, mode)
        return tuple(captured)

    def root(self, path):
        return reader.Root(str(path), disk_id(path))

    def asset(self, kind, role):
        return {1: b"", 2: self.binaries[role], 3: self.plist, 4: self.icon}[kind]

    def build_wire(self, *, vectors=None, components=None, count=4, mode=2, target=b"darwin_arm64",
                   portable=False):
        vectors = self.vectors if vectors is None else vectors
        components = self.components if components is None else components
        form = b"noko.desktop.build.v1" if portable else b"noko-desktop-build/v1"
        words = [text(form), b"" if portable else BUILD_ID, text(VERSION), struct.pack(">Q", NUMBER),
                 text(REVISION), self.review.source_digest, self.review.toolchain_digest,
                 struct.pack(">B" if portable else ">I", mode), text(target), struct.pack(">I", count)]
        words.extend(text(name) + value for name, value in components)
        for role, (leaf, argv, data) in enumerate(zip(LEAVES, vectors, self.binaries, strict=True)):
            words.append(struct.pack(">I", len(argv)) + b"".join(map(text, argv)))
            words.append(member_wire((leaf, 2, role, 0o755, data), portable))
        return b"".join(words)

    def fixture_tree(self, *, portable=False):
        form = b"noko.desktop.tree.v1" if portable else b"noko-desktop-tree/v1"
        return digest(text(form) + struct.pack(">I", 8)
                      + b"".join(member_wire(row, portable) for row in self.rows))

    def stage_wire(self, *, portable=False, tree=None):
        form = b"noko.desktop.bundle.v1" if portable else b"noko-desktop-bundle/v1"
        return (text(form) + (b"" if portable else STAGE_ID) + self.build_pin.digest + text(VERSION)
                + struct.pack(">QI", NUMBER, 8)
                + b"".join(member_wire(row, portable) for row in self.rows)
                + (self.tree if tree is None else tree))

    def seal(self, provenance=None):
        rows = []
        for path in [self.app] + [self.app / row[0] for row in self.rows]:
            dev, ino = disk_id(path)
            raw = None
            if provenance and path == self.app / provenance[0]:
                raw = provenance[1]
                self.metadata.values[(dev, ino)] = raw
            rows.append(creation_row(dev, ino, raw))
        self.seal_creation(rows)

    def seal_creation(self, rows):
        self.creation_header = (CREATION_MAGIC + struct.pack(">QQ", *self.workspace_root.id)
                                + STAGE_ID + self.stage_pin.digest)
        self.creation_rows = tuple(rows)
        self.creation_payload = self.creation_header + b"".join(self.creation_rows)
        self.write_creation(self.creation_payload)

    def write_creation(self, payload):
        if self.evidence.exists():
            self.evidence.chmod(0o600)
        write(self.evidence, payload + digest(payload), 0o400)


class OfflineSourceReaderTests(OfflineSourceFixture):
    def setUp(self):
        self.prepare_fixture()

    def observe(self, *, review=None, build_pin=None, stage_pin=None):
        return reader._observe_source(self.workspace_root, self.store_root,
                                      build_pin or self.build_pin, stage_pin or self.stage_pin,
                                      self.tree, review or self.review, self.metadata)

    def test_complete_source_with_absent_and_present_provenance(self):
        observed = self.observe()
        self.assertEqual(observed.tree, self.tree)
        self.assertEqual(observed.build_digest, self.build_pin.digest)
        self.assertEqual(tuple(row.digest for row in observed.members),
                         tuple(digest(data) if data else bytes(32) for *_, data in self.rows))
        self.seal(("Contents/Info.plist", b"synthetic provenance"))
        self.assertEqual(self.observe(), observed)

    def test_portable_wire_and_both_target_aliases(self):
        portable_build = self.build_wire(portable=True, target=b"darwin-arm64")
        portable_tree = self.fixture_tree(portable=True)
        portable_stage = self.stage_wire(portable=True, tree=portable_tree)
        for decode, data, generation in ((reader.read_build_record, portable_build, BUILD_ID),
                                         (reader.read_stage_record, portable_stage, STAGE_ID)):
            with self.subTest(decode=decode.__name__):
                with self.assertRaisesRegex(reader.ReaderError, "Darwin record format"):
                    decode(data, wire_pin(generation, data))
        data = self.stage_wire(tree=portable_tree)
        with self.assertRaisesRegex(reader.ReaderError, "Darwin stage tree encoding"):
            reader.read_stage_record(data, wire_pin(STAGE_ID, data))
        data = self.build_wire(target=b"darwin-arm64")
        with self.assertRaisesRegex(reader.ReaderError, "Darwin wire target"):
            reader.read_build_record(data, wire_pin(BUILD_ID, data))
        with self.assertRaisesRegex(reader.ReaderError, "reviewed request target"):
            self.observe(review=replace(self.review, target=b"darwin_arm64"))

    def test_each_changed_vector_word_with_fresh_raw_pin(self):
        for role, args in enumerate(self.vectors):
            for index, value in enumerate(args):
                with self.subTest(role=role, word=index):
                    words = list(args)
                    if index == 0:
                        words[index] = os.fsencode(self.base / "wrong compiler" / "odin")
                    elif index == 14:
                        words[index] = value.replace(b"/.build-", b"/build-")
                    elif index == 3:
                        words[index] = b"-target:darwin-arm64"
                    else:
                        words[index] += b"-changed"
                    vectors = list(self.vectors)
                    vectors[role] = tuple(words)
                    data = self.build_wire(vectors=vectors)
                    write(self.build / "build.record", data, 0o600)
                    with self.assertRaisesRegex(reader.ReaderError, f"compiler vector role {role} word {index}$"):
                        self.observe(build_pin=wire_pin(BUILD_ID, data))

    def test_dependency_count_order_and_each_digest(self):
        for components, count, reason in (
            (self.components, 3, "dependency count"),
            (self.components[::-1], 4, "dependency order"),
        ):
            data = self.build_wire(components=components, count=count)
            with self.assertRaisesRegex(reader.ReaderError, reason):
                reader.read_build_record(data, wire_pin(BUILD_ID, data))
        for index, (name, _) in enumerate(self.components):
            with self.subTest(component=name):
                changed = list(self.components)
                changed[index] = (name, digest(b"changed component"))
                data = self.build_wire(components=changed)
                write(self.build / "build.record", data, 0o600)
                with self.assertRaisesRegex(reader.ReaderError, "reviewed component digests"):
                    self.observe(build_pin=wire_pin(BUILD_ID, data))

    def test_malformed_record_framing_and_wrong_generation(self):
        for decode, data, generation in ((reader.read_build_record, self.build_wire_bytes, BUILD_ID),
                                         (reader.read_stage_record, self.stage_wire_bytes, STAGE_ID)):
            for changed, reason in ((data[:-1], "truncated wire"), (data + b"\0", "trailing wire"),
                                    (b"\xff" * 4 + data[4:], "wire text bound")):
                with self.subTest(decode=decode.__name__, reason=reason):
                    with self.assertRaisesRegex(reader.ReaderError, reason):
                        decode(changed, wire_pin(generation, changed))
            with self.assertRaisesRegex(reader.ReaderError, "record generation"):
                decode(data, wire_pin(b"\x01" * 16, data))
            with self.assertRaisesRegex(reader.ReaderError, "raw record pin"):
                decode(data, wire_pin(generation, data + b"!"))

    def test_bad_creation_fields_with_fresh_checksum(self):
        slots = len(CREATION_MAGIC) + 16 + 48
        for index in range(9):
            at = slots + 49 * index
            for changed, reason in (
                (self.creation_payload[:at + 8] + bytes(8) + self.creation_payload[at + 16:], "creation identity"),
                (self.creation_payload[:at + 8] + b"\xff" * 8 + self.creation_payload[at + 16:], "creation observation"),
                (self.creation_payload[:at + 16] + b"\0" + self.creation_payload[at + 17:], "creation stamp"),
            ):
                with self.subTest(slot=index, reason=reason):
                    self.write_creation(changed)
                    with self.assertRaisesRegex(reader.ReaderError, reason):
                        self.observe()
        for at, reason in ((0, "creation magic"), (len(CREATION_MAGIC), "creation workspace"),
                           (len(CREATION_MAGIC) + 16, "creation bundle pin"),
                           (len(CREATION_MAGIC) + 32, "creation bundle pin")):
            with self.subTest(reason=reason, at=at):
                displaced = self.creation_payload[:at] + bytes([self.creation_payload[at] ^ 1]) + self.creation_payload[at + 1:]
                self.write_creation(displaced)
                with self.assertRaisesRegex(reader.ReaderError, reason):
                    self.observe()
        self.write_creation(self.creation_payload[:-1])
        with self.assertRaisesRegex(reader.ReaderError, "creation size"):
            self.observe()
        self.evidence.chmod(0o600)
        write(self.evidence, self.creation_payload + b"x" * 32, 0o400)
        with self.assertRaisesRegex(reader.ReaderError, "creation checksum"):
            self.observe()

    def test_missing_evidence_and_same_byte_inode_replacement(self):
        self.evidence.unlink()
        with self.assertRaises(FileNotFoundError):
            self.observe()
        self.seal()
        helper = self.app / "Contents/MacOS/noko-storage"
        replacement = self.base / "same bytes"
        write(replacement, helper.read_bytes(), stat.S_IMODE(helper.stat().st_mode))
        replacement.replace(helper)
        with self.assertRaisesRegex(reader.ReaderError, "creation observation"):
            self.observe()

    def test_same_byte_evidence_replacement_during_observation(self):
        replacement = self.store / "alternate evidence"
        write(replacement, self.evidence.read_bytes(), 0o400)
        evidence = self.evidence
        app_device, app_inode = disk_id(self.app)

        class ReplaceEvidence(SyntheticMetadata):
            def provenance(self, fd):
                info = os.fstat(fd)
                if (info.st_dev & 0xffffffff, info.st_ino) == (app_device, app_inode) and replacement.exists():
                    replacement.replace(evidence)
                return None

        self.metadata = ReplaceEvidence()
        # The owner directory's recheck can also detect the rejected replacement.
        with self.assertRaisesRegex(reader.ReaderError, "named or held file changed"):
            self.observe()

    def test_export_version_snapshot_and_release_mode(self):
        self.assertEqual(self.observe().tree, self.tree)
        stale = replace(self.review, soko_revision=b"2596ef557673c1391ce557dfe8f5ee01d1c991be")
        with self.assertRaisesRegex(reader.ReaderError, r"^reviewed Soko revision$"):
            self.observe(review=stale)

        version = self.source / "VERSION"
        write(version, b"2.4.7\n", 0o644)
        with self.assertRaisesRegex(reader.ReaderError, "export VERSION"):
            self.observe()
        write(version, SOURCE_FILES["VERSION"], 0o644)
        write(self.source / "vendor/soko/input", b"different Soko input", 0o644)
        with self.assertRaisesRegex(reader.ReaderError, "reviewed export snapshot"):
            self.observe()
        write(self.source / "vendor/soko/input", SOURCE_FILES["vendor/soko/input"], 0o644)
        data = self.build_wire(mode=1)
        write(self.build / "build.record", data, 0o600)
        with self.assertRaisesRegex(reader.ReaderError, "release build mode"):
            self.observe(build_pin=wire_pin(BUILD_ID, data))

    def test_export_refuses_retired_hako_archive(self):
        archive = "vendor/hako/lib/libhako_sqlite.a"
        retired = "vendor/hako/.raven/libhako_sqlite.a"
        (self.source / archive).parent.rename((self.source / retired).parent)
        files = dict(SOURCE_FILES)
        files[retired] = files.pop(archive)
        review = replace(self.review, source_digest=fixture_snapshot(files))
        with self.assertRaises(FileNotFoundError) as refused:
            self.observe(review=review)
        self.assertEqual(refused.exception.filename, b"lib")

    def test_export_refuses_retired_tls(self):
        tls = "vendor/odin-http-client/odin/tls/input"
        retired = "vendor/odin-http-client/.raven/tls/input"
        (self.source / tls).parent.parent.rename((self.source / retired).parent.parent)
        files = dict(SOURCE_FILES)
        files[retired] = files.pop(tls)
        review = replace(self.review, source_digest=fixture_snapshot(files))
        with self.assertRaises(FileNotFoundError) as refused:
            self.observe(review=review)
        self.assertEqual(refused.exception.filename, b"odin")

    def test_resealed_stage_cannot_substitute_another_build_role(self):
        cli = self.app / "Contents/MacOS/noko"
        write(cli, self.binaries[0], 0o755)
        self.rows = tuple((*layout, self.binaries[0] if layout[0] == "Contents/MacOS/noko" else data)
                          for *layout, data in self.rows)
        self.tree = self.fixture_tree()
        wire = self.stage_wire()
        self.stage_pin = wire_pin(STAGE_ID, wire)
        write(self.stage / "bundle.record", wire, 0o600)
        self.seal()
        with self.assertRaisesRegex(reader.ReaderError, "stage executable build role"):
            self.observe()

    def test_plist_duplicate_exact_xml_and_portable_usage(self):
        key = b"<key>CFBundleName</key><string>Noko</string>"
        controls = (
            (self.plist.replace(key, key + key), "duplicate plist key"),
            (self.plist.replace(key, key + b"\n"), "exact Darwin plist XML"),
            (self.plist.replace(b"Noko sends Apple events when you authorize a workflow to control another app.",
                                b"Noko sends Apple events for automation you approve."), "plist dictionary"),
            (self.plist.replace(b"<true/>", b"<integer>1</integer>"), "plist dictionary"),
            (self.plist[:-6], "malformed plist"),
        )
        for changed, reason in controls:
            with self.subTest(reason=reason):
                with self.assertRaisesRegex(reader.ReaderError, reason):
                    reader.inspect_plist(changed, self.template, VERSION, NUMBER)

    def test_macho_malformed_load_commands(self):
        reader.inspect_macho(macho())
        cases = (
            (macho()[:31], "Mach-O size bound"),
            (macho(subtype=2), "thin arm64 executable"),
            (macho(build_size=27), "Mach-O command size"),
            (macho(tools=2), "Mach-O tool array"),
            (macho(minimum=0xE0001), "Mach-O macOS build version"),
            (macho(platform=2), "Mach-O macOS build version"),
            (macho(dyld_count=2), "Mach-O command cardinality"),
            (macho(signature_delta=-1), "Mach-O signature range"),
            (macho(signature_delta=16), "Mach-O signature range"),
            (macho(libraries=(dylib(0xC, b"@rpath/not-system.dylib"),)), "Mach-O system library"),
            (macho(libraries=(dylib(0xC, b"/usr/lib/../bad"),)), "Mach-O system library"),
            (macho(libraries=(dylib(0xC, b"/usr/lib/root", True),)), "loader path framing"),
            (macho(extra=struct.pack("<II", 0x8000001C, 8)), "Mach-O command allowlist"),
            (macho(unused=bytes(8)), "Mach-O exact command consumption"),
        )
        for data, reason in cases:
            with self.subTest(reason=reason):
                with self.assertRaisesRegex(reader.ReaderError, reason):
                    reader.inspect_macho(data)


@unittest.skipUnless(sys.platform == "darwin", "Darwin descriptor metadata")
class DarwinOfflineSourceReaderTests(OfflineSourceFixture):
    def setUp(self):
        self.prepare_fixture(host=True)

    def observe_host(self):
        return reader.observe_source(self.workspace_root, self.store_root,
                                     self.build_pin, self.stage_pin, self.tree, self.review)

    def test_darwin_host_observer_on_private_fixture(self):
        self.assertEqual(self.observe_host().tree, self.tree)

    def test_darwin_host_rejects_wrong_creation_stamp_at_each_slot(self):
        self.assertEqual(self.observe_host().tree, self.tree)
        paths = [b"Noko.app"] + [b"Noko.app/" + path.encode() for path, *_ in self.rows]
        for index, (path, row) in enumerate(zip(paths, self.creation_rows, strict=True)):
            with self.subTest(path=path):
                if row[16] == 1:
                    wrong = b"\x02" + digest(b"wrong fixture stamp")
                else:
                    # Keep the presence tag and change only the expected digest.
                    wrong = b"\x02" + bytes([2 if row[17] == 1 else 1]) + row[18:]
                altered = list(self.creation_rows)
                altered[index] = row[:16] + wrong
                self.write_creation(self.creation_header + b"".join(altered))
                reason = re.escape(f"creation observation: {path!r}")
                with self.assertRaisesRegex(reader.ReaderError, f"^{reason}$"):
                    self.observe_host()
