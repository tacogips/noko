"""Independent Darwin source observations for the offline desktop image tests.

Call observe_source under the fixture's retained lease, before relocation.
Supply reviewed export authority and externally observed pins. Returned rows
describe the staged source only.
"""

from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
from hashlib import sha256
import os
import plistlib
import re
import stat
import struct
from xml.parsers.expat import ExpatError

from offline_reader_files import (
    DarwinMetadata, PATH_CAP, ZERO, ReaderError, absolute_path, component_hashes,
    identity, names, need, open_node, open_root, read_bytes, snapshot_hash, stamp,
    valid_leaf,
)

RECORD_LIMIT = 256 << 10
IMAGE_LIMIT = 512 << 20
ICON_LIMIT = 16 << 20
BUILD_FORMAT = b"noko-desktop-build/v1"
BUNDLE_FORMAT = b"noko-desktop-bundle/v1"
TREE_FORMAT = b"noko-desktop-tree/v1"
CREATION_MAGIC = b"NOKO-STAGE-METADATA\0\x01"
CREATION_SIZE = len(CREATION_MAGIC) + 16 + 48 + 9 * 49 + 32
SOKO_REVISION = b"2596ef557673c1391ce557dfe8f5ee01d1c991be"
COMPONENTS = (
    (b"emaki", b"vendor/emaki", False),
    (b"hako-sqlite", b"vendor/hako/.raven/libhako_sqlite.a", True),
    (b"http-tls", b"vendor/odin-http-client/.raven/tls", False),
    (b"soko", b"vendor/soko", False),
)
ROLES = (b"noko-app", b"noko", b"noko-storage")
ROLE_SOURCES = (b"odin/cmd/noko-app", b"odin/cmd/noko", b"odin/cmd/noko-storage")
ROLE_VET = (
    b"main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,"
    b"timeline_screen,operations_screen",
    b"main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,"
    b"workplan,workview,quotacli,storagecli",
    b"main,storage",
)
DIR, EXE, PLIST, ICON = 1, 2, 3, 4
LAYOUT = (
    (b"Contents", DIR, 0, 0o755),
    (b"Contents/Info.plist", PLIST, 0, 0o644),
    (b"Contents/MacOS", DIR, 0, 0o755),
    (b"Contents/MacOS/noko", EXE, 1, 0o755),
    (b"Contents/MacOS/noko-app", EXE, 0, 0o755),
    (b"Contents/MacOS/noko-storage", EXE, 2, 0o755),
    (b"Contents/Resources", DIR, 0, 0o755),
    (b"Contents/Resources/NokoAppIcon.icns", ICON, 0, 0o644),
)
# Fixed creation slots. This order is part of the wire format.
CREATION_PATHS = (
    b"Noko.app",
    b"Noko.app/Contents",
    b"Noko.app/Contents/Info.plist",
    b"Noko.app/Contents/MacOS",
    b"Noko.app/Contents/MacOS/noko",
    b"Noko.app/Contents/MacOS/noko-app",
    b"Noko.app/Contents/MacOS/noko-storage",
    b"Noko.app/Contents/Resources",
    b"Noko.app/Contents/Resources/NokoAppIcon.icns",
)
PURPOSES = {
    "NSAppleEventsUsageDescription": "Noko sends Apple events when you authorize a workflow to control another app.",
    "NSContactsUsageDescription": "Noko reads contacts when you authorize a workflow to look up a person.",
    "NSCalendarsUsageDescription": "Noko reads your calendar for calendar actions you authorize.",
    "NSCalendarsFullAccessUsageDescription": "Noko changes calendar events when you authorize a workflow to manage them.",
    "NSRemindersUsageDescription": "Noko reads your reminders for reminder actions you authorize.",
    "NSRemindersFullAccessUsageDescription": "Noko manages reminders when you authorize a workflow to create or change them.",
    "NSMicrophoneUsageDescription": "Noko uses your microphone for audio capture you start.",
    "NSSpeechRecognitionUsageDescription": "Noko transcribes speech when you request a transcription.",
}
DYLIB_COMMANDS = {0x0C, 0x20, 0x80000018, 0x8000001F, 0x80000023}
OTHER_COMMANDS = {
    0x02, 0x0B, 0x19, 0x1B, 0x21, 0x22, 0x26, 0x29, 0x2B, 0x2C,
    0x2E, 0x31, 0x33, 0x34, 0x36, 0x37, 0x80000022, 0x80000028,
    0x80000033, 0x80000034,
}
ICON_DIMENSIONS = dict(zip(
    (b"icp4", b"icp5", b"icp6", b"ic07", b"ic08", b"ic09", b"ic10",
     b"ic11", b"ic12", b"ic13", b"ic14"),
    (16, 32, 64, 128, 256, 512, 1024, 32, 64, 256, 512),
))
LIMITS = {EXE: IMAGE_LIMIT, PLIST: RECORD_LIMIT, ICON: ICON_LIMIT}


@dataclass(frozen=True)
class Pin:
    generation: bytes
    digest: bytes


@dataclass(frozen=True)
class Root:
    path: str
    id: tuple


@dataclass(frozen=True)
class ReviewedExport:
    source: Root
    toolchain: Root
    source_digest: bytes
    toolchain_digest: bytes
    revision: bytes
    soko_revision: bytes
    dependency_digests: tuple  # Ordered (wire name, digest) pairs from external review.
    version: bytes
    minimum_build_number: int
    build_number: int
    target: bytes
    icon_digest: bytes
    plist_template: bytes


@dataclass(frozen=True)
class Member:
    name: bytes
    kind: int
    role: int
    mode: int
    size: int
    digest: bytes


@dataclass(frozen=True)
class BuildRecord:
    version: bytes
    number: int
    revision: bytes
    source: bytes
    compiler: bytes
    mode: int
    target: bytes
    dependencies: tuple
    vectors: tuple
    members: tuple


@dataclass(frozen=True)
class StageRecord:
    build_digest: bytes
    version: bytes
    number: int
    members: tuple
    tree: bytes


class Cursor:
    def __init__(self, data, limit):
        need(len(data) <= limit, "wire size bound")
        self.data = data
        self.at = 0

    def take(self, size):
        need(0 <= size <= len(self.data) - self.at, "truncated wire")
        end = self.at + size
        out = self.data[self.at:end]
        self.at = end
        return out

    def number(self, size):
        return int.from_bytes(self.take(size), "big")

    def text(self, limit):
        size = self.number(4)
        need(size <= limit, "wire text bound")
        raw = self.take(size)
        need(b"\0" not in raw, "wire text NUL")
        return raw

    def digest(self):
        raw = self.take(32)
        require_digest(raw)
        return raw

    def finish(self):
        need(self.at == len(self.data), "trailing wire")


def require_digest(raw):
    need(len(raw) == 32 and raw != ZERO, "nonzero digest")


def require_pin(pin):
    need(len(pin.generation) == 16 and any(pin.generation), "nonzero generation")
    require_digest(pin.digest)


def record_cursor(data, pin, form):
    r = Cursor(data, RECORD_LIMIT)
    require_pin(pin)
    need(sha256(data).digest() == pin.digest, "raw record pin")
    need(r.text(32) == form, "Darwin record format")
    need(r.take(16) == pin.generation, "record generation")
    return r


def version_core(version):
    need(0 < len(version) <= 128, "version bound")
    number = rb"(?:0|[1-9][0-9]{0,8})"
    identifiers = rb"[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*"
    match = re.fullmatch(rb"(" + number + rb"(?:\." + number + rb"){2})(?:-("
                         + identifiers + rb"))?(?:\+" + identifiers + rb")?", version)
    need(match is not None, "version syntax")
    prerelease = match.group(2)
    if prerelease:
        need(all(not (len(part) > 1 and part.isdigit() and part.startswith(b"0"))
                 for part in prerelease.split(b".")), "version prerelease")
    return match.group(1)


def read_member(r, layout):
    row = Member(r.text(255), r.number(4), r.number(4), r.number(4), r.number(8), r.take(32))
    need((row.name, row.kind, row.role, row.mode) == layout, "member layout")
    if row.kind == DIR:
        need(row.size == 0 and row.digest == ZERO, "directory member content")
    else:
        need(0 < row.size <= LIMITS[row.kind], "member length")
        require_digest(row.digest)
    return row


def read_build_record(data, pin):
    r = record_cursor(data, pin, BUILD_FORMAT)
    version, number, revision = r.text(128), r.number(8), r.text(40)
    version_core(version)
    need(number > 0, "build number")
    need(re.fullmatch(rb"[0-9a-f]{40}", revision) and revision != b"0" * 40, "build revision")
    source, compiler = r.digest(), r.digest()
    mode, target = r.number(4), r.text(32)
    need(mode in (1, 2), "build mode")
    need(target == b"darwin_arm64", "Darwin wire target")
    need(r.number(4) == 4, "dependency count")
    dependencies = []
    for expected, _, _ in COMPONENTS:
        name = r.text(32)
        need(name == expected, "dependency order")
        dependencies.append((name, r.digest()))
    vectors, members = [], []
    for role, leaf in enumerate(ROLES):
        argc = r.number(4)
        need(argc == (16 if role == 1 else 15), "compiler argc")
        words = []
        for index in range(argc):
            limit = 152 if index == 15 else PATH_CAP + 5 if index == 14 else PATH_CAP
            words.append(r.text(limit))
        vectors.append(tuple(words))
        members.append(read_member(r, (leaf, EXE, role, 0o755)))
    r.finish()
    return BuildRecord(version, number, revision, source, compiler, mode, target,
                       tuple(dependencies), tuple(vectors), tuple(members))


def tree_digest(rows):
    digest = sha256()
    digest.update(struct.pack(">I", len(TREE_FORMAT)) + TREE_FORMAT)
    digest.update(struct.pack(">I", len(rows)))
    for row in rows:
        digest.update(struct.pack(">I", len(row.name)) + row.name)
        digest.update(struct.pack(">IIIQ", row.kind, row.role, row.mode, row.size))
        digest.update(row.digest)
    return digest.digest()


def read_stage_record(data, pin):
    r = record_cursor(data, pin, BUNDLE_FORMAT)
    build_digest, version, number = r.digest(), r.text(128), r.number(8)
    version_core(version)
    need(number > 0, "stage build number")
    need(r.number(4) == 8, "stage member count")
    members = tuple(read_member(r, layout) for layout in LAYOUT)
    tree = r.digest()
    r.finish()
    need(tree == tree_digest(members), "Darwin stage tree encoding")
    return StageRecord(build_digest, version, number, members, tree)


def read_creation(data, workspace, bundle, observed):
    require_pin(bundle)
    need(len(data) == CREATION_SIZE, "creation size")
    payload, checksum = data[:-32], data[-32:]
    need(sha256(payload).digest() == checksum, "creation checksum")
    r = Cursor(payload, CREATION_SIZE - 32)
    need(r.take(len(CREATION_MAGIC)) == CREATION_MAGIC, "creation magic")
    need(workspace[0] != 0 and workspace[1] != 0
         and (r.number(8), r.number(8)) == workspace, "creation workspace")
    need((r.take(16), r.take(32)) == (bundle.generation, bundle.digest), "creation bundle pin")
    need(observed.keys() == set(CREATION_PATHS), "creation observations")
    for path in CREATION_PATHS:
        device, inode, tag, digest = r.number(8), r.number(8), r.number(1), r.take(32)
        need(device == workspace[0] and inode != 0, f"creation identity: {path!r}")
        need((tag == 1 and digest == ZERO) or (tag == 2 and digest != ZERO),
             f"creation stamp: {path!r}")
        need((device, inode, tag, digest) == observed[path], f"creation observation: {path!r}")
    r.finish()


def expected_vectors(workspace, toolchain, generation, version):
    compiler = absolute_path(toolchain) + b"/odin"
    pending = absolute_path(workspace) + b"/.build-" + generation.hex().encode("ascii")
    need(len(compiler) < PATH_CAP, "compiler path bound")
    vectors = []
    for role, leaf in enumerate(ROLES):
        output = pending + b"/" + leaf
        need(len(output) < PATH_CAP, "output path bound")
        vector = (
            compiler, b"build", ROLE_SOURCES[role], b"-target:darwin_arm64",
            b"-minimum-os-version:14.0", b"-thread-count:1", b"-no-rpath",
            b"-extra-linker-flags:-Wl,-no_source_version", b"-vet", b"-vet-nil-deref",
            b"-vet-uninitialized", b"-vet-atomic-access", b"-vet-packages:" + ROLE_VET[role],
            b"-o:speed", b"-out:" + output,
        )
        if role == 1:
            vector += (b"-define:NOKO_VERSION=" + version,)
        vectors.append(vector)
    return tuple(vectors)


def compare_build(record, reviewed, dependencies, vectors):
    need(reviewed.target == b"darwin-arm64", "reviewed request target")
    need(record.mode == 2, "release build mode")
    need((record.version, record.number, record.revision, record.source, record.compiler)
         == (reviewed.version, reviewed.build_number, reviewed.revision,
             reviewed.source_digest, reviewed.toolchain_digest), "reviewed build fields")
    need(record.dependencies == dependencies, "reviewed component digests")
    for role, (actual, expected) in enumerate(zip(record.vectors, vectors, strict=True)):
        for index, (word, approved) in enumerate(zip(actual, expected, strict=True)):
            need(word == approved, f"compiler vector role {role} word {index}")


class UniqueDict(dict):
    def __setitem__(self, key, value):
        need(key not in self, "duplicate plist key")
        super().__setitem__(key, value)


def inspect_plist(data, template, version, number):
    need(0 < len(data) <= RECORD_LIMIT and 0 < len(template) <= RECORD_LIMIT, "plist size")
    doctype = b'<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    need(b"<!" not in data.replace(doctype, b"", 1), "unexpected plist declaration")
    short = version_core(version)
    need(0 < number < 2**64, "plist build number")
    try:
        values = plistlib.loads(data, fmt=plistlib.FMT_XML, dict_type=UniqueDict)
        expected_bytes = template % (short, number)
    except ReaderError:
        raise
    except (TypeError, ValueError, OverflowError, ExpatError, plistlib.InvalidFileException) as exc:
        raise ReaderError("malformed plist or template") from exc
    expected = {
        "CFBundlePackageType": "APPL", "CFBundleExecutable": "noko-app",
        "CFBundleIdentifier": "com.tacogips.noko.app", "CFBundleName": "Noko",
        "CFBundleDisplayName": "Noko", "CFBundleIconFile": "NokoAppIcon",
        "CFBundleShortVersionString": short.decode("ascii"), "CFBundleVersion": str(number),
        "LSMinimumSystemVersion": "14.0", "LSUIElement": True, "NSHighResolutionCapable": True,
        **PURPOSES,
    }
    need(isinstance(values, dict) and values == expected
         and all(type(values[key]) is type(value) for key, value in expected.items()), "plist dictionary")
    need(data == expected_bytes, "exact Darwin plist XML")


def load_path(command, minimum):
    need(len(command) > minimum, "loader command size")
    offset = struct.unpack_from("<I", command, 8)[0]
    need(minimum <= offset < len(command), "loader path offset")
    path, terminator, padding = command[offset:].partition(b"\0")
    need(path and terminator and not any(padding)
         and all(0x21 <= char <= 0x7e and char != 0x5c for char in path), "loader path framing")
    return path


def inspect_macho(data):
    need(32 <= len(data) <= IMAGE_LIMIT, "Mach-O size bound")
    magic, cpu, subtype, kind, count, size, _, _ = struct.unpack_from("<8I", data)
    need((magic, cpu, subtype, kind) == (0xFEEDFACF, 0x0100000C, 0, 2), "thin arm64 executable")
    end = 32 + size
    need(1 <= count <= 4096 and end <= len(data), "Mach-O command region")
    at = 32
    builds = signatures = linkers = 0
    for _ in range(count):
        need(end - at >= 8, "Mach-O command header")
        command, length = struct.unpack_from("<II", data, at)
        need(8 <= length <= end - at and length % 8 == 0, "Mach-O command size")
        body = memoryview(data)[at:at + length]
        at += length
        if command == 0x32:
            need(length >= 24, "Mach-O build version size")
            platform, minimum, _, tools = struct.unpack_from("<4I", body, 8)
            need(platform == 1 and 0x10000 <= minimum <= 0xE0000, "Mach-O macOS build version")
            need(length == 24 + tools * 8, "Mach-O tool array")
            # Tool identifiers and versions are linker observations; the policy
            # constrains their wire extent and does not pin individual values.
            builds += 1
        elif command == 0x1D:
            need(length == 16, "Mach-O signature size")
            offset, size = struct.unpack_from("<II", body, 8)
            need(end <= offset < len(data) and 0 < size <= len(data) - offset, "Mach-O signature range")
            signatures += 1
        elif command == 0x0E:
            need(load_path(bytes(body), 12) == b"/usr/lib/dyld", "Mach-O system dyld")
            linkers += 1
        elif command in DYLIB_COMMANDS:
            path = load_path(bytes(body), 24)
            need(path.startswith((b"/usr/lib/", b"/System/Library/"))
                 and all(valid_leaf(part) for part in path[1:].split(b"/")), "Mach-O system library")
        else:
            need(command in OTHER_COMMANDS, "Mach-O command allowlist")
    need(at == end, "Mach-O exact command consumption")
    need((builds, signatures, linkers) == (1, 1, 1), "Mach-O command cardinality")


def inspect_icon(data, approved):
    require_digest(approved)
    need(8 <= len(data) <= ICON_LIMIT and data[:4] == b"icns"
         and struct.unpack_from(">I", data, 4)[0] == len(data), "ICNS header")
    need(sha256(data).digest() == approved, "approved icon digest")
    seen = set()
    at = 8
    while at < len(data):
        need(len(data) - at >= 8, "ICNS entry header")
        tag, length = struct.unpack_from(">4sI", data, at)
        need(tag in ICON_DIMENSIONS and tag not in seen and 41 <= length <= len(data) - at,
             "ICNS entry framing")
        start = at + 8
        need(data[start:start + 16] == b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR"
             and struct.unpack_from(">II", data, start + 16) == (ICON_DIMENSIONS[tag],) * 2,
             "ICNS PNG dimensions")
        seen.add(tag)
        at += length
    need(ICON_DIMENSIONS.keys() - {b"icp6"} <= seen, "ICNS representation set")


def inspect_export(stack, reviewed, acl):
    version_core(reviewed.version)
    need(0 < reviewed.minimum_build_number <= reviewed.build_number < 2**64, "reviewed build floor")
    need(reviewed.soko_revision == SOKO_REVISION, "reviewed Soko revision")
    require_digest(reviewed.source_digest)
    require_digest(reviewed.toolchain_digest)
    source, source_path = stack.enter_context(open_root(reviewed.source, acl, 0o700))
    tools, tools_path = stack.enter_context(open_root(reviewed.toolchain, acl, 0o700))
    device = reviewed.source.id[0]
    fd, info = stack.enter_context(open_node(source, b"VERSION", stat.S_IFREG, device, acl))
    need(read_bytes(fd, info, 129).removesuffix(b"\n") == reviewed.version, "export VERSION")
    need(snapshot_hash(source, source_path, device, acl) == reviewed.source_digest,
         "reviewed export snapshot")
    need(snapshot_hash(tools, tools_path, reviewed.toolchain.id[0], acl)
         == reviewed.toolchain_digest, "reviewed toolchain snapshot")
    dependencies = component_hashes(source, source_path, device, acl, COMPONENTS)
    need(dependencies == reviewed.dependency_digests, "reviewed export components")
    return dependencies


def exact_names(fd, expected):
    need(names(fd, len(expected) + 1) == sorted(expected), "exact directory names")


@contextmanager
def observe_metadata(fd, metadata, path):
    raw = metadata.provenance(fd)
    need(metadata.provenance(fd) == raw, f"unstable provenance: {path!r}")
    observed = (*identity(os.fstat(fd)), *stamp(raw))
    yield observed
    need(metadata.provenance(fd) == raw, f"changed provenance: {path!r}")


def measure_member(fd, info, layout, reviewed):
    name, kind, role, mode = layout
    if kind == DIR:
        return Member(name, kind, role, mode, 0, ZERO)
    data = read_bytes(fd, info, LIMITS[kind])
    if kind == EXE:
        inspect_macho(data)
    elif kind == PLIST:
        inspect_plist(data, reviewed.plist_template, reviewed.version, reviewed.build_number)
    else:
        inspect_icon(data, reviewed.icon_digest)
    return Member(name, kind, role, mode, len(data), sha256(data).digest())


def inspect_stage_app(stack, stage_fd, device, metadata, reviewed):
    app, _ = stack.enter_context(open_node(stage_fd, b"Noko.app", stat.S_IFDIR, device,
                                          metadata.no_acl, 0o755, private=True))
    dirs = {b"": app}
    observed = {b"Noko.app": stack.enter_context(observe_metadata(app, metadata, b"Noko.app"))}
    rows = []
    for layout in LAYOUT:
        path, kind, _, mode = layout
        parent, _, leaf = path.rpartition(b"/")
        node_kind = stat.S_IFDIR if kind == DIR else stat.S_IFREG
        fd, info = stack.enter_context(open_node(dirs[parent], leaf, node_kind, device,
                                                metadata.no_acl, mode, private=True))
        creation_path = b"Noko.app/" + path
        observed[creation_path] = stack.enter_context(observe_metadata(fd, metadata, creation_path))
        if kind == DIR:
            dirs[path] = fd
        rows.append(measure_member(fd, info, layout, reviewed))
    for directory, fd in dirs.items():
        expected = [path.rpartition(b"/")[2] for path, *_ in LAYOUT
                    if path.rpartition(b"/")[0] == directory]
        exact_names(fd, expected)
    return tuple(rows), observed


def observe_source(workspace, metadata_owner, build_pin, bundle_pin, inspected_tree, reviewed):
    """Compare actual build and stage boxes against separate reviewed inputs.

    Roots contain the canonical paths and identities retained by the fixture
    owner. Pins and inspected_tree come from earlier public operations under
    the same fixture lease. An exception leaves no usable observation.
    """
    return _observe_source(workspace, metadata_owner, build_pin, bundle_pin,
                           inspected_tree, reviewed, DarwinMetadata())


def _observe_source(workspace, metadata_owner, build_pin, bundle_pin, inspected_tree, reviewed, metadata):
    require_pin(build_pin)
    require_pin(bundle_pin)
    require_digest(inspected_tree)
    roots = (workspace, metadata_owner, reviewed.source, reviewed.toolchain)
    ws_path, store_path, src_path, tools_path = [absolute_path(root.path) for root in roots]
    need(len({root.id for root in roots}) == 4, "distinct root identities")
    for first, second in ((ws_path, src_path), (ws_path, tools_path), (src_path, tools_path)):
        need(first != second and not first.startswith(second + b"/")
             and not second.startswith(first + b"/"), "distinct root paths")
    # OfflineRun's metadata owner may be the workspace's parent.
    need(store_path != ws_path and not store_path.startswith(ws_path + b"/"), "metadata owner path")
    device = workspace.id[0]
    need(metadata_owner.id[0] == device, "metadata owner device")
    need(len(ws_path) + len(b"/stage-") + 32 + 1 + len(max(CREATION_PATHS, key=len)) < PATH_CAP,
         "stage path bound")
    build_name = b"build-" + build_pin.generation.hex().encode("ascii")
    stage_suffix = bundle_pin.generation.hex().encode("ascii")
    stage_name = b"stage-" + stage_suffix
    with ExitStack() as stack:
        ws, _ = stack.enter_context(open_root(workspace, metadata.no_acl, 0o700))
        store, _ = stack.enter_context(open_root(metadata_owner, metadata.no_acl, 0o700))
        dependencies = inspect_export(stack, reviewed, metadata.no_acl)
        vectors = expected_vectors(workspace.path, reviewed.toolchain.path, build_pin.generation,
                                   reviewed.version)

        def hold(parent, name, kind, mode):
            fd, info = stack.enter_context(open_node(parent, name, kind, device,
                                                     metadata.no_acl, mode, private=True))
            stack.enter_context(observe_metadata(fd, metadata, name))
            return fd, info

        build_fd, _ = hold(ws, build_name, stat.S_IFDIR, 0o700)
        exact_names(build_fd, (*ROLES, b"build.record"))
        fd, info = hold(build_fd, b"build.record", stat.S_IFREG, 0o600)
        build = read_build_record(read_bytes(fd, info, RECORD_LIMIT), build_pin)
        compare_build(build, reviewed, dependencies, vectors)
        build_members = []
        for role, leaf in enumerate(ROLES):
            fd, info = hold(build_fd, leaf, stat.S_IFREG, 0o755)
            build_members.append(measure_member(fd, info, (leaf, EXE, role, 0o755), reviewed))
        need(tuple(build_members) == build.members, "observed build executables")

        evidence_fd, evidence_info = hold(store, b"stage-metadata-" + stage_suffix, stat.S_IFREG, 0o400)
        evidence = read_bytes(evidence_fd, evidence_info, CREATION_SIZE)
        stage_fd, _ = hold(ws, stage_name, stat.S_IFDIR, 0o700)
        exact_names(stage_fd, (b"Noko.app", b"bundle.record"))
        fd, info = hold(stage_fd, b"bundle.record", stat.S_IFREG, 0o600)
        bundle = read_stage_record(read_bytes(fd, info, RECORD_LIMIT), bundle_pin)
        need((bundle.build_digest, bundle.version, bundle.number)
             == (build_pin.digest, build.version, build.number), "stage build binding")

        rows, observed = inspect_stage_app(stack, stage_fd, device, metadata, reviewed)
        need(rows == bundle.members, "observed stage members")
        need(tree_digest(rows) == bundle.tree == inspected_tree, "independently inspected stage tree")
        for row in rows:
            if row.kind == EXE:
                binary = build_members[row.role]
                need((row.size, row.digest) == (binary.size, binary.digest), "stage executable build role")
        read_creation(evidence, workspace.id, bundle_pin, observed)
    return bundle
