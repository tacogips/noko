"""Private, read-only evidence for the two Check-mode delivery fixtures.

The caller brackets each read with its run, executable and input custody
checks. No returned pin may enter a native argv until its row is validated.
"""

from contextlib import ExitStack
from dataclasses import dataclass
import fcntl
from functools import wraps
from hashlib import sha256
from importlib.util import module_from_spec, spec_from_file_location
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import struct
from time import monotonic
from typing import TYPE_CHECKING
from xml.parsers.expat import ExpatError

import launcher_darwin as darwin
from launcher_receipt import MAX_RECORD
from launcher_session import LAYOUT, MEMBER_FACTS, MEMBER_LIMITS, TREE_PREFIX, bundle_roles

if TYPE_CHECKING:
    from offline_launcher import _Waited

_path = Path(__file__).resolve().parents[3] / "odin/cmd/noko-desktop-image/release_launcher.py"
_spec = spec_from_file_location("release_launcher", _path)
_validator = module_from_spec(_spec)
_spec.loader.exec_module(_validator)
DeliveryExpected = _validator.DeliveryExpected
DeliveryResult = _validator.DeliveryResult

_FIXTURES = (("1.0.0", 1), ("1.1.0", 2))
_ROLE_NAMES = (b"noko-app", b"noko", b"noko-storage")
_ROLE_SOURCES = (b"odin/cmd/noko-app", b"odin/cmd/noko", b"odin/cmd/noko-storage")
_ROLE_VET = (
    b"-vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,timeline_screen,operations_screen",
    b"-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,quotacli,storagecli",
    b"-vet-packages:main,storage",
)
_DEPENDENCIES = (b"emaki", b"hako-sqlite", b"http-tls", b"soko")
_BUILD_LIMIT = 8192
_ICON = b"NokoAppIcon.icns"
_PRIVATE_DIR = stat.S_IFDIR | 0o700
_PRIVATE_FILE = stat.S_IFREG | 0o600
_U64 = 2**64 - 1
_ZERO = bytes(32)


class Refused(ValueError):
    """Fixed observation failure suitable for conversion to a private slot error."""


@dataclass(frozen=True, slots=True, repr=False)
class Publication:
    leaf: bytes
    directory_id: bytes
    record_id: bytes
    record: bytes


@dataclass(frozen=True, slots=True, repr=False)
class Member:
    name: bytes
    kind: int
    role: int
    mode: int
    length: int
    digest: bytes


@dataclass(frozen=True, slots=True, repr=False)
class BuildInputs:
    """Independent reviewed values, in native dependency order."""

    revision: str
    source_digest: bytes
    toolchain_digest: bytes
    toolchain_path: bytes
    dependency_digests: tuple[bytes, bytes, bytes, bytes]


@dataclass(frozen=True, slots=True, repr=False)
class _Node:
    path: tuple[bytes, ...]
    mode: int
    identity: bytes
    stable: bytes


@dataclass(frozen=True, slots=True, repr=False)
class _Workspace:
    identity: bytes
    path: bytes
    nodes: tuple[_Node, ...]
    icon: tuple[int, bytes]


@dataclass(frozen=True, slots=True, repr=False)
class _Build:
    workspace: _Workspace
    publication: Publication
    members: tuple[Member, ...]


@dataclass(frozen=True, slots=True, repr=False)
class _Stage:
    workspace: _Workspace
    publication: Publication
    members: tuple[Member, ...]
    expected: DeliveryExpected


def _require(condition, reason):
    if not condition:
        raise Refused(reason)


def _uint(value, minimum=0, maximum=_U64):
    return type(value) is int and minimum <= value <= maximum


def _nonzero(value, size):
    return type(value) is bytes and len(value) == size and any(value)


def _identity(value):
    return _nonzero(value, 16) and any(value[8:])


def _absolute(path):
    return (type(path) is bytes and 1 < len(path) < darwin.PATH_CAP
            and path.startswith(b"/") and b"\0" not in path
            and all(0 < len(part) <= 255 and part not in (b".", b"..")
                    for part in path[1:].split(b"/")))


def _fixture(version, floor, number):
    _require(type(version) is str and _uint(floor, 1, 1) and _uint(number, 1, 2)
             and (version, number) in _FIXTURES, "invalid fixture")


def _generation(leaf, kind):
    if type(leaf) is bytes and re.fullmatch(kind + rb"-[0-9a-f]{32}", leaf):
        value = bytes.fromhex(leaf[-32:].decode("ascii"))
        if any(value):
            return value
    raise Refused("invalid publication name")


def _publication(publication, kind, limit):
    _require(type(publication) is Publication, "invalid publication")
    _require(_identity(publication.directory_id) and _identity(publication.record_id)
             and publication.directory_id != publication.record_id
             and publication.directory_id[:8] == publication.record_id[:8]
             and type(publication.record) is bytes and 0 < len(publication.record) <= limit,
             "invalid publication facts")
    generation = _generation(publication.leaf, kind)
    digest = sha256(publication.record).digest()
    _require(any(digest), "invalid record digest")
    return generation, digest


def _pin(generation, digest):
    return generation.hex() + ":" + digest.hex()


def _text(data):
    return struct.pack(">I", len(data)) + data


class _Reader:
    def __init__(self, record):
        self.record, self.offset = record, 0

    def take(self, size):
        end = self.offset + size
        _require(end <= len(self.record), "short record")
        data = self.record[self.offset:end]
        self.offset = end
        return data

    def integer(self, width):
        return int.from_bytes(self.take(width), "big")

    def text(self, maximum):
        size = self.integer(4)
        _require(size <= maximum, "oversized record field")
        data = self.take(size)
        _require(b"\0" not in data, "invalid record text")
        return data

    def end(self):
        _require(self.offset == len(self.record), "trailing record data")


def _header(reader, label, generation):
    _require(reader.text(32) == label and reader.take(16) == generation,
             "publication header mismatch")


def _version(reader, version, number):
    _require(reader.text(128) == version.encode("ascii") and reader.integer(8) == number,
             "publication fixture mismatch")


def _argv(workspace_path, toolchain_path, generation, version, role):
    exe = toolchain_path + b"/odin"
    out = workspace_path + b"/.build-" + generation.hex().encode("ascii") + b"/" + _ROLE_NAMES[role]
    _require(_absolute(exe) and _absolute(out), "invalid compiler path")
    args = (
        exe, b"build", _ROLE_SOURCES[role], b"-target:darwin_arm64", b"-minimum-os-version:14.0",
        b"-thread-count:1", b"-no-rpath", b"-extra-linker-flags:-Wl,-no_source_version",
        b"-vet", b"-vet-nil-deref", b"-vet-uninitialized", b"-vet-atomic-access",
        _ROLE_VET[role], b"-o:none", b"-out:" + out,
    )
    if role == 1:
        args += (b"-define:NOKO_VERSION=" + version.encode("ascii"),)
    return args


def _member_bytes(member, layout):
    _require(type(member) is Member and type(member.name) is bytes
             and all(type(value) is int for value in (member.kind, member.role, member.mode))
             and (member.name, member.kind, member.role, member.mode) == layout,
             "member layout mismatch")
    if member.kind == 1:
        valid = _uint(member.length, 0, 0) and type(member.digest) is bytes and member.digest == _ZERO
    else:
        valid = _uint(member.length, 1, MEMBER_LIMITS[member.kind]) and _nonzero(member.digest, 32)
    _require(valid, "invalid member facts")
    return _text(member.name) + MEMBER_FACTS.pack(
        member.kind, member.role, member.mode, member.length, member.digest
    )


def _build_header(reader, generation, version, number):
    _header(reader, b"noko-desktop-build/v1", generation)
    _version(reader, version, number)


def _decode_build(version, floor, number, *, build, inputs, workspace_path, members):
    """Check every retained byte against independent input and member facts."""
    _fixture(version, floor, number)
    generation, digest = _publication(build, b"build", _BUILD_LIMIT)
    _require(type(inputs) is BuildInputs and type(inputs.revision) is str
             and _validator._valid_hex(inputs.revision, 40)
             and _nonzero(inputs.source_digest, 32) and _nonzero(inputs.toolchain_digest, 32)
             and _absolute(workspace_path) and _absolute(inputs.toolchain_path)
             and type(inputs.dependency_digests) is tuple
             and len(inputs.dependency_digests) == len(_DEPENDENCIES)
             and all(_nonzero(pin, 32) for pin in inputs.dependency_digests),
             "invalid independent build inputs")
    _require(type(members) is tuple and len(members) == len(_ROLE_NAMES),
             "invalid build member inventory")

    reader = _Reader(build.record)
    _build_header(reader, generation, version, number)
    _require(reader.text(40) == inputs.revision.encode("ascii")
             and reader.take(32) == inputs.source_digest
             and reader.take(32) == inputs.toolchain_digest
             and reader.integer(4) == 1 and reader.text(32) == b"darwin_arm64",
             "build input mismatch")
    _require(reader.integer(4) == len(_DEPENDENCIES), "build dependency count mismatch")
    for name, pin in zip(_DEPENDENCIES, inputs.dependency_digests):
        _require(reader.text(32) == name and reader.take(32) == pin, "build dependency mismatch")
    for role, member in enumerate(members):
        argv = _argv(workspace_path, inputs.toolchain_path, generation, version, role)
        _require(reader.integer(4) == len(argv), "compiler argument count mismatch")
        for word in argv:
            _require(reader.text(len(word)) == word, "compiler argument mismatch")
        encoded = _member_bytes(member, (_ROLE_NAMES[role], 2, role, 0o755))
        _require(reader.take(len(encoded)) == encoded, "build member mismatch")
    reader.end()
    return _pin(generation, digest)


def expectations(version: str, floor: int, number: int, *,
                 build: Publication, stage: Publication,
                 members: tuple[Member, ...]) -> DeliveryExpected:
    """Bind an already fully checked build to the measured stage publication."""
    _fixture(version, floor, number)
    build_id, build_digest = _publication(build, b"build", _BUILD_LIMIT)
    stage_id, stage_digest = _publication(stage, b"stage", MAX_RECORD)
    identities = (build.directory_id, build.record_id, stage.directory_id, stage.record_id)
    _require(len(set(identities)) == len(identities)
             and all(node[:8] == identities[0][:8] for node in identities),
             "publication objects are not distinct on one device")
    _build_header(_Reader(build.record), build_id, version, number)
    _require(type(members) is tuple and len(members) == len(LAYOUT), "invalid stage member inventory")
    section = struct.pack(">I", len(LAYOUT)) + b"".join(
        _member_bytes(member, layout) for member, layout in zip(members, LAYOUT)
    )
    tree = sha256(TREE_PREFIX + section).digest()
    reader = _Reader(stage.record)
    _header(reader, b"noko-desktop-bundle/v1", stage_id)
    _require(reader.take(32) == build_digest, "bundle build digest mismatch")
    _version(reader, version, number)
    _require(reader.take(len(section)) == section, "bundle member inventory mismatch")
    _require(any(tree) and reader.take(32) == tree, "bundle tree mismatch")
    reader.end()
    expected = DeliveryExpected(version, floor, number, _pin(build_id, build_digest),
                                _pin(stage_id, stage_digest), tree.hex())
    # Preserve the managed decoder as a second check on the untouched bytes.
    roles = {member.role: (member.length, member.digest) for member in members if member.kind == 2}
    _require(bundle_roles(stage.record, expected.bundle_pin) == roles, "bundle role mismatch")
    return expected


def _names(fd, limit):
    # scandir owns a duplicate of the supplied descriptor. Reopen first to
    # guarantee a new directory offset and leave the owner's offset alone.
    with ExitStack() as stack:
        scan = os.open(b".", darwin.DIR_FLAGS, dir_fd=fd)
        stack.callback(os.close, scan)
        _require(darwin.sample(scan).identity() == darwin.sample(fd).identity(),
                 "directory stream identity mismatch")
        with os.scandir(scan) as entries:
            names = set()
            for entry in entries:
                name = os.fsencode(entry.name)
                _require(len(names) < limit and name not in names, "unexpected directory inventory")
                names.add(name)
            return names


class _Readback:
    """One workspace-lock interval. All objects stay open until final rechecks."""

    def __init__(self, stack, workspace_fd, prior):
        _require(_uint(workspace_fd, 0, 2**31 - 1), "invalid workspace descriptor")
        self.stack = stack
        self.deadline = monotonic() + 180
        self.owner = workspace_fd
        self.fd = os.open(b".", darwin.DIR_FLAGS, dir_fd=workspace_fd)
        stack.callback(os.close, self.fd)
        fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        root = darwin.sample(workspace_fd)
        self.device, self.identity = root.device, root.identity()
        self.stable = darwin.checked_node(workspace_fd, b".", self.fd, _PRIVATE_DIR,
                                          self.device, root.stable()).stable()
        self.path = darwin.fd_path(self.fd)
        _require(_absolute(self.path) and darwin.fd_path(workspace_fd) == self.path,
                 "workspace descriptor path mismatch")
        self.handles = {(): self.fd}
        self.nodes = {}
        self.identities = {self.identity}
        if prior is not None:
            _require(type(prior) is _Workspace and prior.identity == self.identity
                     and prior.path == self.path, "workspace identity changed")
            for node in prior.nodes:
                self.open(node.path, node.mode, prior=node)

    def open(self, path, mode, *, prior=None):
        parent = self.handles[path[:-1]]
        fd, held = darwin.open_node(self.stack, parent, path[-1], mode, self.device)
        node = _Node(path, mode, held.identity(), held.stable())
        _require(node.identity not in self.identities and path not in self.nodes,
                 "publication object alias")
        _require(prior is None or node == prior, "publication changed")
        self.handles[path], self.nodes[path] = fd, node
        self.identities.add(node.identity)
        return fd, held.size

    def added_box(self, kind):
        prior = {path[0] for path in self.nodes if len(path) == 1}
        names = _names(self.fd, len(prior) + 1)
        extra = names - prior
        _require(prior <= names and len(extra) == 1 and len(prior) < 5,
                 "publication inventory mismatch")
        leaf, = extra
        _generation(leaf, kind)
        return leaf

    def finish(self, icon):
        # Recheck all inventories while the lock and object descriptions are
        # still held. Also check the parent samples again after enumeration.
        children = {path: set() for path, node in self.nodes.items() if stat.S_ISDIR(node.mode)}
        children[()] = set()
        for path in self.nodes:
            children[path[:-1]].add(path[-1])
        for path, names in children.items():
            _require(_names(self.handles[path], len(names)) == names, "unexpected directory inventory")
        for path, node in reversed(tuple(self.nodes.items())):
            darwin.checked_node(self.handles[path[:-1]], path[-1], self.handles[path],
                                node.mode, self.device, node.stable)
        darwin.checked_node(self.owner, b".", self.fd, _PRIVATE_DIR, self.device, self.stable)
        _require(darwin.fd_path(self.fd) == self.path and darwin.fd_path(self.owner) == self.path,
                 "workspace descriptor path changed")
        self.tick()
        return _Workspace(self.identity, self.path, tuple(self.nodes.values()), icon)

    def tick(self):
        _require(monotonic() < self.deadline, "workspace observation timed out")


def _read_boundary(read):
    @wraps(read)
    def guarded(*args, **kwargs):
        try:
            try:
                return read(*args, **kwargs)
            except Refused:
                raise
            except (OSError, ValueError, OverflowError, struct.error):
                raise Refused("workspace observation failed") from None
        except Refused as refusal:
            # Cleanup has finished. Clear implicit context before the bare
            # re-raise, including when the caller already handles an error.
            refusal.__context__ = None
            raise

    return guarded


def _read(fd, size, limit, tick):
    _require(0 < size <= limit, "publication file size outside read bound")
    raw = b"".join(darwin.read_file(fd, size, tick))
    _require(len(raw) == size, "short publication read")
    return raw


def _file_member(fd, size, layout, tick):
    name, kind, role, mode = layout
    _require(0 < size <= MEMBER_LIMITS[kind], "publication file size outside read bound")
    digest = sha256()
    length = 0
    header = bytearray()
    for block in darwin.read_file(fd, size, tick):
        if kind == 2 and len(header) < 16:
            header.extend(block[:16 - len(header)])
        digest.update(block)
        length += len(block)
    _require(length == size, "short publication read")
    if kind == 2:
        _require(len(header) == 16 and struct.unpack("<IIII", header) ==
                 (0xFEEDFACF, 0x0100000C, 0, 2), "invalid arm64 image header")
    return Member(name, kind, role, mode, length, digest.digest())


def _record(readback, leaf, name, limit):
    fd, size = readback.open((leaf, name), _PRIVATE_FILE)
    return Publication(leaf, readback.nodes[(leaf,)].identity,
                       readback.nodes[(leaf, name)].identity, _read(fd, size, limit, readback.tick))


@_read_boundary
def workspace_start(workspace_fd: int, *, icon_digest: bytes) -> _Workspace:
    """Measure the reviewed fixture icon in an otherwise empty workspace."""
    _require(_nonzero(icon_digest, 32), "invalid reviewed icon digest")
    with ExitStack() as stack:
        readback = _Readback(stack, workspace_fd, None)
        fd, size = readback.open((_ICON,), _PRIVATE_FILE)
        icon = _file_member(fd, size, (_ICON, 4, 0, 0o600), readback.tick)
        _require(icon.digest == icon_digest, "reviewed icon mismatch")
        return readback.finish((icon.length, icon.digest))


@_read_boundary
def recheck(workspace_fd: int, previous: _Workspace) -> None:
    """Check the same stable named objects and inventories before or after inspect."""
    _require(type(previous) is _Workspace, "invalid workspace observation")
    with ExitStack() as stack:
        readback = _Readback(stack, workspace_fd, previous)
        readback.finish(previous.icon)


@_read_boundary
def observe_build(workspace_fd: int, previous: _Workspace, *, version: str,
                  floor: int, number: int, inputs: BuildInputs) -> _Build:
    """Read the unique new build and check all record bytes before returning."""
    _fixture(version, floor, number)
    _require(type(previous) is _Workspace, "invalid workspace observation")
    _require(sum(len(node.path) == 1 for node in previous.nodes) == 2 * number - 1,
             "unexpected build publication order")
    with ExitStack() as stack:
        readback = _Readback(stack, workspace_fd, previous)
        leaf = readback.added_box(b"build")
        readback.open((leaf,), _PRIVATE_DIR)
        publication = _record(readback, leaf, b"build.record", _BUILD_LIMIT)
        members = []
        for role, name in enumerate(_ROLE_NAMES):
            fd, size = readback.open((leaf, name), stat.S_IFREG | 0o755)
            members.append(_file_member(fd, size, (name, 2, role, 0o755), readback.tick))
        members = tuple(members)
        _decode_build(version, floor, number, build=publication, inputs=inputs,
                      workspace_path=readback.path, members=members)
        return _Build(readback.finish(previous.icon), publication, members)


def _plist(raw, version, number):
    try:
        info = plistlib.loads(raw, fmt=plistlib.FMT_XML)
    except (ValueError, TypeError, OverflowError, plistlib.InvalidFileException,
            ExpatError):
        info = None
    _require(type(info) is dict and info.get("CFBundleShortVersionString") == version
             and info.get("CFBundleVersion") == str(number)
             and info.get("CFBundleIdentifier") == "com.tacogips.noko.app"
             and info.get("LSMinimumSystemVersion") == "14.0"
             and info.get("LSUIElement") is True
             and info.get("NSHighResolutionCapable") is True, "stage plist mismatch")


@_read_boundary
def observe_stage(workspace_fd: int, build: _Build, *, version: str,
                  floor: int, number: int) -> _Stage:
    """Check the unique new bundle against the held workspace and build."""
    _fixture(version, floor, number)
    _require(type(build) is _Build, "invalid build observation")
    _require(sum(len(node.path) == 1 for node in build.workspace.nodes) == 2 * number,
             "unexpected stage publication order")
    with ExitStack() as stack:
        readback = _Readback(stack, workspace_fd, build.workspace)
        leaf = readback.added_box(b"stage")
        readback.open((leaf,), _PRIVATE_DIR)
        publication = _record(readback, leaf, b"bundle.record", MAX_RECORD)
        app = (leaf, b"Noko.app")
        readback.open(app, stat.S_IFDIR | 0o755)
        members = []
        for layout in LAYOUT:
            name, kind, role, mode = layout
            path = app + tuple(name.split(b"/"))
            fd, size = readback.open(path, (stat.S_IFDIR if kind == 1 else stat.S_IFREG) | mode)
            if kind == 1:
                member = Member(*layout, 0, _ZERO)
            elif kind == 2:
                member = _file_member(fd, size, layout, readback.tick)
                original = build.members[role]
                _require((member.length, member.digest) == (original.length, original.digest),
                         "staged image differs from measured build")
            else:
                raw = _read(fd, size, MEMBER_LIMITS[kind], readback.tick)
                if kind == 3:
                    _plist(raw, version, number)
                else:
                    icon_size, icon_digest = build.workspace.icon
                    original = _read(readback.handles[(_ICON,)], icon_size,
                                     MEMBER_LIMITS[kind], readback.tick)
                    _require(raw == original and sha256(original).digest() == icon_digest,
                             "stage icon differs from reviewed input")
                member = Member(*layout, size, sha256(raw).digest())
            members.append(member)
        members = tuple(members)
        expected = expectations(version, floor, number, build=build.publication,
                                stage=publication, members=members)
        return _Stage(readback.finish(build.workspace.icon), publication, members, expected)


def row_matches(expected: DeliveryExpected, verb: str, result: DeliveryResult) -> bool:
    """Check a complete single row before passing raw output onward."""
    if not _validator._valid_expected(expected) or type(verb) is not str:
        return False
    if not _validator._clean_result(result):
        return False
    if verb == "build":
        return _validator._body_matches(result[1], expected, verb, "Committed", expected.build_pin, "", "")
    if verb in ("stage", "inspect"):
        phase = "Committed" if verb == "stage" else "Unchanged"
        return _validator._body_matches(
            result[1], expected, verb, phase, "", expected.bundle_pin, expected.tree_digest
        )
    return False


def checked_build_pin(version: str, floor: int, number: int, *,
                      build: _Build, result: DeliveryResult) -> str:
    """Return the command's build pin after exact row and publication agreement."""
    _fixture(version, floor, number)
    _require(type(build) is _Build, "invalid build observation")
    generation, digest = _publication(build.publication, b"build", _BUILD_LIMIT)
    _build_header(_Reader(build.publication.record), generation, version, number)
    expected = DeliveryExpected(version, floor, number, _pin(generation, digest), "", "")
    _require(_validator._clean_result(result) and _validator._body_matches(
        result[1], expected, "build", "Committed", expected.build_pin, "", ""
    ), "build row mismatch")
    return json.loads(result[1])["build_pin"]


def checked_bundle_pin(expected: DeliveryExpected, result: DeliveryResult) -> str:
    """Return the command's stage pin after exact row and publication agreement."""
    _require(row_matches(expected, "stage", result), "stage row mismatch")
    return json.loads(result[1])["bundle_pin"]


def _is_waited(value):
    # The owner defines the record in its separate patch. File and row
    # helpers remain usable without an owner observation implementation.
    import offline_launcher
    return getattr(offline_launcher, "_Waited", None) is type(value)


def _wait_fields_match(waited, *, argv, authorize, image, parent, group):
    """Pure field check. The public-to-the-harness helper checks the owner type."""
    try:
        if (type(authorize) is not bool or type(argv) is not tuple or not 1 <= len(argv) <= 8
                or not _absolute(argv[0]) or not _absolute(image)
                or not all(type(word) is bytes and 0 < len(word) <= 512 and b"\0" not in word
                           for word in argv[1:])
                or type(waited.argv) is not tuple or len(waited.argv) != len(argv)
                or not all(type(word) is bytes for word in waited.argv) or waited.argv != argv
                or type(waited.image) is not bytes or waited.image != image
                or not _nonzero(waited.argv_sha256, 32)
                or waited.argv_sha256 != sha256(b"".join(word + b"\0" for word in argv[1:])).digest()):
            return False
        if (not all(_uint(value, 2, 2**31 - 1) for value in
                    (parent, group, waited.parent, waited.group, waited.pid, waited.waited_pid))
                or (waited.parent, waited.group) != (parent, group)
                or waited.pid == parent or waited.waited_pid != waited.pid
                or not _uint(waited.birth_us, 1)
                or not _uint(waited.wait_status, 0, 0)
                or not os.WIFEXITED(waited.wait_status) or os.WEXITSTATUS(waited.wait_status) != 0
                or not _validator._clean_result(waited.result)
                or os.waitstatus_to_exitcode(waited.wait_status) != waited.result[0]
                or waited.challenge_accepted is not authorize or waited.channel_eof is not True):
            return False
        issued_before, issued_after = waited.issued_before, waited.issued_after
        consumed_before, consumed_after = waited.consumed_before, waited.consumed_after
        if not all(_uint(value) for value in (issued_before, issued_after, consumed_before, consumed_after)):
            return False
        if consumed_before > issued_before:
            return False
        if authorize:
            return issued_after == issued_before + 1 and consumed_after == issued_after
        return issued_after == issued_before and consumed_after == consumed_before
    except AttributeError:
        return False


def waited_matches(waited: "_Waited", *, argv: tuple[bytes, ...], authorize: bool,
                   image: bytes, parent: int, group: int) -> bool:
    """Check one actual owner observation against independently held bindings."""
    return _is_waited(waited) and _wait_fields_match(
        waited, argv=argv, authorize=authorize, image=image, parent=parent, group=group
    )


def compare(expected: DeliveryExpected, *, build: "_Waited", stage: "_Waited",
            inspect: "_Waited") -> bool:
    """Compare a bound triple. Call waited_matches with independent bindings first."""
    if not all(_is_waited(row) for row in (build, stage, inspect)):
        return False
    return _compare_fields(expected, build=build, stage=stage, inspect=inspect)


def _compare_fields(expected, *, build, stage, inspect):
    if (not _validator._valid_expected(expected) or expected.minimum_build_number != 1
            or (expected.version, expected.build_number) not in _FIXTURES):
        return False
    rows = (build, stage, inspect)
    tails = (
        (b"build", b"--version", expected.version.encode("ascii"), b"--build-number",
         str(expected.build_number).encode("ascii")),
        (b"stage", b"--build", expected.build_pin.encode("ascii")),
        (b"inspect", b"--bundle", expected.bundle_pin.encode("ascii")),
    )
    try:
        if type(build.argv) is not tuple or not build.argv:
            return False
        wrapper = build.argv[0]
        for row, tail, authorize in zip(rows, tails, (True, True, False)):
            if not _wait_fields_match(row, argv=(wrapper, *tail), authorize=authorize,
                                      image=build.image, parent=build.parent, group=build.group):
                return False
        if len({(row.pid, row.birth_us) for row in rows}) != len(rows):
            return False
        for earlier, later in zip(rows, rows[1:]):
            if (later.issued_before < earlier.issued_after
                    or later.consumed_before < earlier.consumed_after):
                return False
    except AttributeError:
        return False
    return _validator.delivery_outputs_match(
        expected, build=build.result, stage=stage.result, inspect=inspect.result
    )
