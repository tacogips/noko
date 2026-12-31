"""Read-only observations for the private unsigned copy fixture.

The caller owns the leases, monotonic deadlines, child, and frozen case plan.
This module neither creates a fixture nor derives expectations from child data.

Body decoders receive bytes following the common attempt/case binding. The
inspected description is build digest, framed version, u64 build number,
u32-counted approval-width rows and Darwin tree digest. Kind 6 starts with a
u8 view (first read, second read, walk are 1, 2, 3). Reads carry build and
bundle pins, raw revision, framed target, and the same description. The walk
carries its root identity and counted rows. Both end in a u8 nil bitmap.
Kind 7 starts with u8 view, u8 member index, and u64 offset before exact data.
"""

from contextlib import ExitStack, contextmanager
import ctypes
from dataclasses import dataclass, field
from hashlib import sha256
from importlib.util import find_spec
from itertools import islice
import os
from pathlib import Path
import re
import stat
import struct
import unicodedata
import zlib

# These two legacy modules use top-level imports. Reject a conflicting module
# before importing it, including the delivery command consumer's check.py.
for _module in ("offline_reader_files", "check"):
    _spec = find_spec(_module)
    if _spec is None or _spec.origin is None or not Path(_spec.origin).samefile(
        Path(__file__).with_name(_module + ".py")
    ):
        raise ImportError(f"expected desktop image oracle sibling {_module}.py")

import check
import offline_reader_files as files

need = files.need
ReaderError = files.ReaderError

MAGIC = b"NOKOCPT1"
FRAME_LIMIT = 1 << 20
CHUNK_SIZE = 256 << 10
PAIR_LIMIT = 65536
DATA_PAIRS = 18627
CONTROL_PAIRS = PAIR_LIMIT - DATA_PAIRS
PROJECTED_LIMIT = 1048961
FILE_CAPS = {2: 512 << 20, 3: 256 << 10, 4: 16 << 20}
RECORD_CAP = 256 << 10
PROVENANCE = b"com.apple.provenance"
SHOW_COMPRESSION = 0x0020
ENOATTR = 93
XATTR_LIST_CAP = len(PROVENANCE) + 1 + 128
ROUTE_ENTRIES = 250_000
# F_GETPATH is Darwin's fixed 1024-byte pathname query.
F_GETPATH = 50
AT_SYMLINK_NOFOLLOW = 0x0020
OPEN_DIR = os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY | os.O_CLOEXEC | os.O_NONBLOCK

INVENTORY = (
    (b"Noko.app", 1, 0, 0o755),
    (b"Contents", 1, 0, 0o755),
    (b"Contents/Info.plist", 3, 0, 0o644),
    (b"Contents/MacOS", 1, 0, 0o755),
    (b"Contents/MacOS/noko", 2, 1, 0o755),
    (b"Contents/MacOS/noko-app", 2, 0, 0o755),
    (b"Contents/MacOS/noko-storage", 2, 2, 0o755),
    (b"Contents/Resources", 1, 0, 0o755),
    (b"Contents/Resources/NokoAppIcon.icns", 4, 0, 0o644),
)
WORD_LENGTHS = (7, 7, 97, 8, 97, 9, 64)
NULL_BITMAP = 0b01000101


@dataclass(frozen=True)
class Frame:
    sequence: int
    kind: int
    body: bytes


def read_exact(read, size):
    """Read from a caller-supplied bounded/deadline-aware stream."""
    parts = bytearray()
    while len(parts) < size:
        try:
            part = read(size - len(parts))
        except InterruptedError:
            continue
        need(type(part) is bytes and 0 < len(part) <= size - len(parts), "short or invalid frame read")
        parts.extend(part)
    return bytes(parts)


def decode_frame(read):
    magic, size = struct.unpack(">8sI", read_exact(read, 12))
    need(magic == MAGIC and 5 <= size <= FRAME_LIMIT, "frame header")
    payload = read_exact(read, size)
    sequence, kind = struct.unpack_from(">IB", payload)
    need(1 <= sequence <= PAIR_LIMIT and 1 <= kind <= 9, "frame sequence or kind")
    return Frame(sequence, kind, payload[5:])


def encode_frame(frame):
    need(type(frame.body) is bytes and 5 + len(frame.body) <= FRAME_LIMIT, "frame body")
    need(type(frame.sequence) is int and type(frame.kind) is int
         and 1 <= frame.sequence <= PAIR_LIMIT and 1 <= frame.kind <= 9, "frame sequence or kind")
    return struct.pack(">8sIIB", MAGIC, len(frame.body) + 5, frame.sequence, frame.kind) + frame.body


def binding(attempt, case):
    need(type(attempt) is bytes and len(attempt) == 16 and any(attempt), "attempt")
    need(type(case) is int and 1 <= case < 2**32, "case ID")
    return attempt + struct.pack(">I", case)


class Transcript:
    """Check one synchronous exchange at a time against the frozen case.

    The fixture supplies the expected kind and body checks from the case plan.
    Validate both directions before the fixture sends a reply. The fixture
    stops on a failed write. A rejected frame or event poisons this transcript.
    """

    def __init__(self, attempt, case, kinds, events):
        self._binding = binding(attempt, case)
        self._kinds = tuple(islice(kinds, PAIR_LIMIT + 1))
        self._events = tuple(islice(events, 2 * CONTROL_PAIRS + 1))
        need(2 <= len(self._kinds) <= PAIR_LIMIT and self._kinds[0] == 1 and self._kinds[-1] == 9
             and all(type(kind) is int and 2 <= kind <= 8 for kind in self._kinds[1:-1]),
             "transcript case plan")
        data = self._kinds.count(7)
        need(data <= DATA_PAIRS and len(self._kinds) - data <= CONTROL_PAIRS
             and len(self._events) <= 2 * CONTROL_PAIRS, "transcript plan budget")
        self._at = self._pairs = self._data = self._control = 0
        self._pending = None
        self._failed = self._final = self._finished = False

    @contextmanager
    def _checking(self):
        need(not self._failed and not self._finished, "closed or failed transcript")
        try:
            yield
        except Exception:
            self._failed = True
            raise

    def event(self, actual, *, prefix_check=None):
        """Compare in exact order, including repeats, using frozen event values.

        A caller can compare dynamic fields with a separate check on this sample.
        It must raise on mismatch.
        """
        with self._checking():
            need(self._at < len(self._events) and actual == self._events[self._at], "transcript event")
            if prefix_check is not None:
                prefix_check()
            self._at += 1

    def request(self, read, kind, check_body):
        with self._checking():
            need(self._pending is None and not self._final, "request order")
            sequence = self._pairs + 1
            need(sequence <= len(self._kinds) and kind == self._kinds[sequence - 1],
                 "request differs from case plan")
            need((kind == 1) == (sequence == 1), "initial request order")
            data = self._data + (kind == 7)
            control = self._control + (kind != 7)
            need(data <= DATA_PAIRS and control <= CONTROL_PAIRS and sequence <= PAIR_LIMIT,
                 "transcript pair budget")
            frame = decode_frame(read)
            need((frame.sequence, frame.kind) == (sequence, kind), "request sequence or kind")
            body = frame.body
            if sequence == 1:
                need(body == b"", "initial request body")
            else:
                need(body.startswith(self._binding), "request binding")
                body = body[len(self._binding):]
            check_body(body)
            self._pending = (sequence, kind)
            self._data, self._control = data, control

    def reply(self, frame, check_body):
        with self._checking():
            need(self._pending == (frame.sequence, frame.kind), "reply sequence or kind")
            encode_frame(frame)  # Apply the same size and tag bounds in either direction.
            need(frame.body.startswith(self._binding), "reply binding")
            check_body(frame.body[len(self._binding):])
            self._pairs = frame.sequence
            self._pending = None
            self._final = frame.kind == 9

    def finish(self, read):
        with self._checking():
            need(self._final and self._pending is None and self._at == len(self._events),
                 "incomplete transcript")
            while True:
                try:
                    need(read(1) == b"", "trailing transcript data")
                    break
                except InterruptedError:
                    continue
            self._finished = True


def decode_projected(parts, words):
    """Check contiguous kind-3 body parts and return opaque Open and two pins.

    Parts exclude the common attempt/case binding. The reviewed command words
    come from the fixture plan before this exchange.
    """
    need(tuple(map(len, words)) == WORD_LENGTHS, "expected command word widths")
    need((words[0], words[1], words[3], words[5]) == (b"produce", b"--build", b"--bundle", b"--request"),
         "expected command flags")
    for pin_word in (words[2], words[4]):
        need(re.fullmatch(rb"[0-9a-f]{32}:[0-9a-f]{64}", pin_word) is not None,
             "expected command pin syntax")
        generation, digest = pin_word.split(b":")
        check.require_pin(check.Pin(bytes.fromhex(generation.decode()), bytes.fromhex(digest.decode())))
    out = bytearray()
    total = None
    for part in parts:
        need(9 <= len(part) <= 8 + CHUNK_SIZE, "projected part length")
        extent, offset = struct.unpack_from(">II", part)
        need(0 < extent <= PROJECTED_LIMIT and (total is None or total == extent)
             and offset == len(out) < extent, "projected part offset or total")
        total = extent
        need(len(part) == 8 + min(CHUNK_SIZE, total - offset), "projected part chunk size")
        out.extend(memoryview(part)[8:])
    need(total is not None and len(out) == total, "incomplete projected input")
    record = check.Cursor(bytes(out), PROJECTED_LIMIT)
    size = record.number(4)
    need(0 < size <= FRAME_LIMIT, "Open size")
    result = record.take(size), record.digest(), record.digest()
    need(words[-1] == result[1].hex().encode("ascii"), "request command digest binding")
    for expected in words:
        need(record.text(len(expected)) == expected, "projected command word")
    record.finish()
    return result


@dataclass(frozen=True)
class ByteChunk:
    view: int
    index: int
    offset: int
    data: bytes


def decode_chunk(body):
    """Decode the kind-7 body after the attempt/case binding."""
    need(10 < len(body) <= 10 + CHUNK_SIZE, "byte frame length")
    view, index, offset = struct.unpack_from(">BBQ", body)
    need(view in (1, 2, 3) and index < 8 and not (NULL_BITMAP & (1 << index)),
         "byte frame placement")
    cap = FILE_CAPS[INVENTORY[index + 1][1]]
    need(offset % CHUNK_SIZE == 0 and offset + len(body) - 10 <= cap, "byte frame role bound")
    return ByteChunk(view, index, offset, body[10:])


@dataclass(frozen=True)
class Walk:
    root: tuple
    members: tuple
    nil_bitmap: int
    chunks: object  # A single-use iterator of ByteChunk.


@dataclass(frozen=True)
class SourceRead:
    build: check.Pin
    bundle: check.Pin
    revision: bytes
    target: bytes
    description: check.StageRecord
    nil_bitmap: int
    chunks: object


def _description(cursor):
    build_digest, version, number = cursor.digest(), cursor.text(128), cursor.number(8)
    check.version_core(version)
    need(number > 0, "description build number")
    rows = _rows(cursor)
    tree = cursor.digest()
    need(tree == check.tree_digest(rows), "description tree")
    return check.StageRecord(build_digest, version, number, rows, tree)


def _rows(cursor):
    need(cursor.number(4) == 8, "observation member count")
    rows = []
    for layout in INVENTORY[1:]:
        name, kind, role, mode = cursor.text(255), cursor.number(1), cursor.number(1), cursor.number(2)
        size, digest = cursor.number(8), cursor.take(32)
        need((name, kind, role, mode) == layout, "observation member layout")
        if kind == 1:
            need(size == 0 and digest == files.ZERO, "observation directory row")
        else:
            need(0 < size <= FILE_CAPS[kind], "observation row size")
            check.require_digest(digest)
        rows.append(check.Member(name, kind, role, mode, size, digest))
    return tuple(rows)


def decode_inspected(body):
    cursor = check.Cursor(body, FRAME_LIMIT)
    description = _description(cursor)
    cursor.finish()
    return description


def _pin(cursor):
    pin = check.Pin(cursor.take(16), cursor.take(32))
    check.require_pin(pin)
    return pin


def decode_source_header(body, view, chunks):
    cursor = check.Cursor(body, FRAME_LIMIT)
    need(view in (1, 2) and cursor.number(1) == view, "source observation view")
    build, bundle = _pin(cursor), _pin(cursor)
    revision, target = cursor.take(40), cursor.text(12)
    need(all(char in b"0123456789abcdef" for char in revision) and revision != b"0" * 40
         and target == b"darwin-arm64", "source revision or target")
    description, bitmap = _description(cursor), cursor.number(1)
    need(bitmap == NULL_BITMAP, "source nil bitmap")
    cursor.finish()
    return SourceRead(build, bundle, revision, target, description, bitmap, chunks)


def decode_walk_header(body, chunks):
    cursor = check.Cursor(body, FRAME_LIMIT)
    need(cursor.number(1) == 3, "walk observation view")
    root = cursor.number(8), cursor.number(8)
    _unique((root,))
    rows, bitmap = _rows(cursor), cursor.number(1)
    need(bitmap == NULL_BITMAP, "walk nil bitmap")
    cursor.finish()
    return Walk(root, rows, bitmap, chunks)


def check_current(before, now, after, previous, grant_deadline, request_deadline):
    values = (before, now, after, previous, grant_deadline, request_deadline)
    need(all(type(value) is int and 0 <= value < 2**64 for value in values), "current clock width")
    need(0 < before <= now <= after and previous <= now, "current bracket or rollback")
    need(after < grant_deadline <= request_deadline, "current deadline")


def compare_stream(members, frozen_bytes, chunks, view, observed_member=None):
    """Require full chunks, exact placement, byte equality and iterator EOF."""
    need(iter(chunks) is chunks, "single-use byte iterator")
    need(len(members) == len(frozen_bytes) == 8 and view in (1, 2, 3), "byte view shape")
    for index, (row, expected) in enumerate(zip(members, frozen_bytes, strict=True)):
        if NULL_BITMAP & (1 << index):
            need(row.kind == 1 and row.size == 0 and row.digest == files.ZERO
                 and expected is None, "directory byte slot")
            continue
        need(row.kind in FILE_CAPS and 0 < row.size <= FILE_CAPS[row.kind]
             and type(expected) is bytes and row.size == len(expected), "byte view declared size")
        digest = sha256()
        received = 0
        matched = False
        try:
            for offset in range(0, row.size, CHUNK_SIZE):
                part = next(chunks, None)
                span = min(CHUNK_SIZE, row.size - offset)
                need(isinstance(part, ByteChunk) and (part.view, part.index, part.offset)
                     == (view, index, offset) and type(part.data) is bytes
                     and len(part.data) == span, "byte view chunk order or length")
                digest.update(part.data)
                received += len(part.data)
                need(part.data == expected[offset:offset + span], "byte view content")
            need(digest.digest() == row.digest, "byte view digest")
            matched = True
        finally:
            if observed_member is not None and received:
                observed_member(index, received, digest.digest(), matched)
    end = object()
    need(next(chunks, end) is end, "extra byte chunk")


def compare_source(baseline, observed, view, *, observed_member=None):
    """Compare one locked read with inspection, without refreshing inspection."""
    need(view in (1, 2), "source view")
    need((observed.build, observed.bundle, observed.revision, observed.target, observed.description)
         == (baseline.build_pin, baseline.bundle_pin, baseline.reviewed.revision,
             baseline.reviewed.target, baseline.bundle), "source description")
    need(observed.nil_bitmap == NULL_BITMAP, "source nil bitmap")
    compare_stream(baseline.bundle.members, baseline.data, observed.chunks, view, observed_member)


class _Timespec(ctypes.Structure):
    _fields_ = [("sec", ctypes.c_int64), ("nsec", ctypes.c_int64)]

    def parts(self):
        need(0 <= self.nsec < 1_000_000_000, "Darwin stat nanoseconds")
        return self.sec, self.nsec

    def nanoseconds(self):
        sec, nsec = self.parts()
        return sec * 1_000_000_000 + nsec


class _DarwinStat(ctypes.Structure):
    # Darwin sys/stat.h, __DARWIN_STRUCT_STAT64 on LP64. Keep the entire
    # output buffer, including fields outside the stable comparison.
    _fields_ = [
        ("dev", ctypes.c_int32), ("mode", ctypes.c_uint16), ("nlink", ctypes.c_uint16),
        ("ino", ctypes.c_uint64), ("uid", ctypes.c_uint32), ("gid", ctypes.c_uint32),
        ("rdev", ctypes.c_int32), ("atime", _Timespec), ("mtime", _Timespec),
        ("ctime", _Timespec), ("birth", _Timespec), ("size", ctypes.c_int64),
        ("blocks", ctypes.c_int64), ("blksize", ctypes.c_int32), ("flags", ctypes.c_uint32),
        ("gen", ctypes.c_uint32), ("lspare", ctypes.c_int32), ("qspare", ctypes.c_int64 * 2),
    ]

    def stable(self, info):
        identity = (self.dev & 0xffffffff, self.ino)
        native = (identity, self.mode, self.uid, self.gid, self.nlink, self.size,
                  self.mtime.nanoseconds(), self.ctime.nanoseconds(), self.flags, self.gen)
        python = (files.identity(info), info.st_mode, info.st_uid, info.st_gid,
                  info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns,
                  getattr(info, "st_flags", None), getattr(info, "st_gen", None))
        need(all(type(value) is int for value in python[1:]) and native == python,
             "Darwin stat fields disagree")
        # CPython exposes birth only as a float on some Darwin versions.
        return (*native[:8], self.birth.parts(), *native[8:])


class _DarwinObservation(files.DarwinMetadata):
    def __init__(self):
        super().__init__()
        machine = os.uname().machine
        need(machine in ("arm64", "x86_64") and ctypes.sizeof(ctypes.c_void_p) == 8
             and ctypes.sizeof(ctypes.c_long) == 8 and ctypes.sizeof(_Timespec) == 16
             and ctypes.sizeof(_DarwinStat) == 144 and ctypes.alignment(_DarwinStat) == 8
             and (_DarwinStat.ino.offset, _DarwinStat.mtime.offset, _DarwinStat.ctime.offset,
                  _DarwinStat.birth.offset, _DarwinStat.size.offset,
                  _DarwinStat.flags.offset, _DarwinStat.gen.offset) == (8, 48, 64, 80, 96, 116, 120),
             "unsupported Darwin stat ABI")
        libc = ctypes.CDLL(None, use_errno=True)
        # arm64 always uses 64-bit inodes. Darwin x86_64 names that ABI explicitly.
        suffix = "$INODE64" if machine == "x86_64" else ""
        out = ctypes.POINTER(_DarwinStat)
        self._fstat = getattr(libc, "fstat" + suffix)
        self._fstat.argtypes = [ctypes.c_int, out]
        self._fstat.restype = ctypes.c_int
        self._fstatat = getattr(libc, "fstatat" + suffix)
        self._fstatat.argtypes = [ctypes.c_int, ctypes.c_char_p, out, ctypes.c_int]
        self._fstatat.restype = ctypes.c_int
        self.fcntl = libc.fcntl
        # fcntl is variadic on Darwin arm64. Declare only its fixed arguments.
        self.fcntl.argtypes = [ctypes.c_int, ctypes.c_int]
        self.fcntl.restype = ctypes.c_int

    def path(self, fd):
        out = ctypes.create_string_buffer(files.PATH_CAP)
        need(self.fcntl(fd, F_GETPATH, out) == 0, "F_GETPATH")
        return out.value

    def stat(self, fd, leaf=None, *, info=None):
        need(type(fd) is int and 0 <= fd < 2**31, "Darwin stat descriptor")
        native = _DarwinStat()
        if leaf is None:
            if info is None:
                info = os.fstat(fd)
            result = self._fstat(fd, ctypes.byref(native))
            operation = "fstat"
        else:
            need(type(leaf) is bytes and files.valid_leaf(leaf) and info is None,
                 "Darwin stat leaf")
            info = files.lookup(fd, leaf)
            result = self._fstatat(fd, leaf, ctypes.byref(native), AT_SYMLINK_NOFOLLOW)
            operation = "fstatat"
        need(result == 0, f"Darwin {operation} failed (errno {ctypes.get_errno()})")
        return native.stable(info)


def _attribute_names(metadata, fd, flags):
    size = metadata.list(fd, None, 0, flags)
    need(0 <= size <= XATTR_LIST_CAP, "xattr list bound")
    out = ctypes.create_string_buffer(XATTR_LIST_CAP)
    need(metadata.list(fd, out, len(out), flags) == size, "xattr list size changed")
    if not size:
        return set()
    names = out.raw[:size].split(b"\0")
    need(names.pop() == b"" and all(names) and len(set(names)) == len(names), "xattr list framing")
    return set(names)


def _attribute(metadata, fd, name, flags, present):
    ctypes.set_errno(0)
    size = metadata.get(fd, name, None, 0, 0, flags)
    error = ctypes.get_errno()
    if not present:
        need((size, error) == (-1, ENOATTR), "xattr absence probe")
        return None
    need(1 <= size <= 4096, "provenance bound")
    out = ctypes.create_string_buffer(size)
    need(metadata.get(fd, name, out, size, 0, flags) == size
         and metadata.get(fd, name, None, 0, 0, flags) == size, "xattr value size changed")
    return out.raw


def _metadata(metadata, fd, forbidden=None):
    def sample():
        metadata.no_acl(fd)
        ordinary = _attribute_names(metadata, fd, 0)
        visible = _attribute_names(metadata, fd, SHOW_COMPRESSION)
        need(ordinary == visible and ordinary <= {PROVENANCE}, "unsigned xattr set")
        raw = _attribute(metadata, fd, PROVENANCE, 0, PROVENANCE in ordinary)
        if forbidden is not None:
            for flags in (0, SHOW_COMPRESSION):
                _attribute(metadata, fd, forbidden, flags, False)
        return raw

    raw = sample()
    need(sample() == raw, "unstable raw metadata")
    tag, digest = files.stamp(raw)
    need(tag == 1 or digest != files.ZERO, "provenance stamp digest")
    return raw


def canonical_path(path):
    raw = files.absolute_path(path)
    try:
        spelling = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ReaderError("path UTF-8") from exc
    need(not any(unicodedata.category(char) == "Cc" for char in spelling), "path control character")
    return raw


def _separate_paths(first, second):
    return first != second and not first.startswith(second + b"/") and not second.startswith(first + b"/")


def _unique(ids):
    seen = set()
    for pair in ids:
        need(len(pair) == 2 and all(type(value) is int and 0 < value < 2**64 for value in pair)
             and pair not in seen, "nonzero disjoint identities")
        seen.add(pair)


def _spelled(parent, leaf):
    need(leaf in files.names(parent, ROUTE_ENTRIES), "noncanonical named spelling")


@contextmanager
def _route(root, metadata):
    raw = canonical_path(root.path)
    _unique((root.id,))
    with ExitStack() as stack:
        fd = os.open(b"/", OPEN_DIR)
        stack.callback(os.close, fd)
        edges = []
        path = b""
        for leaf in raw[1:].split(b"/"):
            parent = fd
            _spelled(parent, leaf)
            before = metadata.stat(parent, leaf)
            need(stat.S_ISDIR(before[1]), "route directory kind")
            fd = os.open(leaf, OPEN_DIR, dir_fd=parent)
            stack.callback(os.close, fd)
            path += b"/" + leaf
            need(metadata.stat(fd) == before
                 and metadata.path(fd) == path, "route named and held path")
            edges.append((parent, leaf, fd, path))
        info = os.fstat(fd)
        files.check_node(info, stat.S_IFDIR, root.id[0], 0o700)
        need(files.identity(info) == root.id and getattr(info, "st_flags", 0) == 0, "root identity or flags")
        yield fd
        for parent, leaf, child, path in edges:
            _spelled(parent, leaf)
            need(metadata.path(child) == path
                 and metadata.stat(child) == metadata.stat(parent, leaf),
                 "changed named or held route")


def _root_stats(metadata, fd):
    # Scratch and admitted fixture operations can change the root's entry count
    # and timestamps. Keep identity, owner, mode, flags, generation and birth.
    values = metadata.stat(fd)
    device_inode, mode, uid, gid, _, _, _, _, birth, flags, generation = values
    return device_inode, mode, uid, gid, birth, flags, generation


@dataclass(frozen=True)
class _Node:
    fd: int
    parent: int
    leaf: bytes
    path: bytes
    info: object
    stats: tuple
    raw: bytes | None
    forbidden: bytes | None

    @property
    def id(self):
        return files.identity(self.info)

    @property
    def stamp(self):
        return files.stamp(self.raw)


def _node(stack, parent, leaf, path, device, mode, directory, metadata, forbidden=None):
    need(canonical_path(path) == path, "node path")
    kind = stat.S_IFDIR if directory else stat.S_IFREG
    before = metadata.stat(parent, leaf)
    with files.open_node(parent, leaf, kind, device, metadata.no_acl, mode, private=True) as (fd, info):
        _spelled(parent, leaf)
        need(metadata.path(fd) == path, "node F_GETPATH")
        need(metadata.stat(fd, info=info) == before, "opened node changed")
        raw = _metadata(metadata, fd, forbidden)
        retained = os.dup(fd)
        stack.callback(os.close, retained)
    need(metadata.stat(parent, leaf) == metadata.stat(retained) == before, "node changed after metadata")
    return _Node(retained, parent, leaf, path, info, before, raw, forbidden)


def _recheck(node, metadata):
    _spelled(node.parent, node.leaf)
    need(metadata.path(node.fd) == node.path, "changed node path")
    need(metadata.stat(node.parent, node.leaf) == metadata.stat(node.fd)
         == node.stats, "changed named or held node")
    need(_metadata(metadata, node.fd, node.forbidden) == node.raw, "changed node provenance")
    need(metadata.stat(node.parent, node.leaf) == metadata.stat(node.fd)
         == node.stats, "changed node after metadata")


def _exact_names(fd, expected):
    need(files.names(fd, len(expected) + 1) == sorted(expected), "exact unsigned directory membership")


def _read(node, cap, expected=None):
    size = node.info.st_size
    need(0 < size <= cap and (expected is None or len(expected) == size), "file size bound or changed size")
    offset = 0
    spans = []
    while offset < size:
        try:
            part = os.pread(node.fd, min(CHUNK_SIZE, size - offset), offset)
        except InterruptedError:
            continue
        need(bool(part), "short file data")
        if expected is None:
            spans.append(part)
        else:
            need(part == expected[offset:offset + len(part)], "disk byte comparison")
        offset += len(part)
    while True:
        try:
            need(os.pread(node.fd, 1, size) == b"", "file data beyond declared size")
            break
        except InterruptedError:
            continue
    return b"".join(spans) if expected is None else expected


def _png_fixture(data, dimension):
    need(data[:8] == b"\x89PNG\r\n\x1a\n", "PNG signature")
    cursor = check.Cursor(data, FILE_CAPS[4])
    cursor.take(8)
    length = cursor.number(4)
    kind = cursor.take(4)
    need(length == 13 and kind == b"IHDR", "PNG first IHDR")
    header = cursor.take(length)
    need(cursor.number(4) == zlib.crc32(kind + header), "PNG CRC")
    # The reviewed icon fixture has 8-bit grayscale, noninterlaced scanlines.
    need(header == struct.pack(">IIBBBBB", dimension, dimension, 8, 0, 0, 0, 0),
         "PNG fixture header")
    expected = (dimension + 1) * dimension
    decoder = zlib.decompressobj()
    pixels = bytearray()
    seen_data = False
    while True:
        size = cursor.number(4)
        kind = cursor.take(4)
        need(kind in (b"IDAT", b"IEND"), "PNG fixture chunk order")
        raw = cursor.take(size)
        need(cursor.number(4) == zlib.crc32(raw, zlib.crc32(kind)), "PNG CRC")
        if kind == b"IEND":
            need(size == 0 and seen_data and decoder.eof and len(pixels) == expected, "PNG decompressed size or IEND")
            cursor.finish()
            break
        seen_data = True
        try:
            pixels.extend(decoder.decompress(raw, expected + 1 - len(pixels)))
        except zlib.error as exc:
            raise ReaderError("invalid PNG deflate stream") from exc
        need(len(pixels) <= expected and not decoder.unused_data and not decoder.unconsumed_tail,
             "PNG decompression bound or trailing stream")
    need(not any(pixels[::dimension + 1]), "PNG fixture scanline filter")


def inspect_fixture_icon(data, approved_digest, canonical):
    """Check the independently supplied canonical synthetic artwork."""
    check.inspect_icon(data, approved_digest)
    need(type(canonical) is bytes and data == canonical, "canonical fixture icon bytes")
    cursor = check.Cursor(data, FILE_CAPS[4])
    cursor.take(8)
    seen = []
    while cursor.at < len(data):
        tag, size = cursor.take(4), cursor.number(4)
        seen.append(tag)
        _png_fixture(cursor.take(size - 8), check.ICON_DIMENSIONS[tag])
    need(tuple(seen) == (b"icp4", b"icp5", b"ic07", b"ic08", b"ic09", b"ic10",
                         b"ic11", b"ic12", b"ic13", b"ic14"), "canonical ICNS representation order")
    cursor.finish()


def _parse_payload(kind, data, reviewed, canonical_icon):
    if kind == 2:
        check.inspect_macho(data)
    elif kind == 3:
        check.inspect_plist(data, reviewed.plist_template, reviewed.version, reviewed.build_number)
    else:
        inspect_fixture_icon(data, reviewed.icon_digest, canonical_icon)


def _ticket(ticket):
    if ticket is None:
        return {}
    host, name = ticket
    hosts = {path for path, *_ in INVENTORY[1:]} | {b""}
    alphabet = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_."
    need(host in hosts and type(name) is bytes and 0 < len(name) <= 127
         and name[0] not in b".-_" and not name.endswith(b".")
         and all(char in alphabet for char in name), "forbidden ticket binding")
    # This is only an absence probe, never an allowed payload attribute.
    need(name.lower() != PROVENANCE, "reserved provenance ticket name")
    return {b"Noko.app" + (b"/" + host if host else b""): name}


def _app(stack, parent_fd, base, device, metadata, ticket):
    nodes = {}
    child_names = {}
    for index, (relative, kind, _, mode) in enumerate(INVENTORY):
        key = relative if index == 0 else b"Noko.app/" + relative
        parent, _, leaf = key.rpartition(b"/")
        fd = nodes[parent].fd if parent else parent_fd
        nodes[key] = _node(stack, fd, leaf, base + b"/" + key, device, mode,
                           kind == 1, metadata, ticket.get(key))
        child_names.setdefault(parent, []).append(leaf)
    listings = tuple((nodes[key].fd, tuple(leaves))
                     for key, leaves in child_names.items() if key)
    for fd, leaves in listings:
        _exact_names(fd, leaves)
    return nodes, listings


def _app_data(nodes, reviewed, canonical_icon, expected=None):
    rows = []
    data = []
    for index, (path, kind, role, mode) in enumerate(INVENTORY[1:]):
        if kind == 1:
            raw, size, digest = None, 0, files.ZERO
        else:
            node = nodes[b"Noko.app/" + path]
            raw = _read(node, FILE_CAPS[kind])
            if expected is not None:
                need(raw == expected[index], "copy differs from retained original bytes")
            _parse_payload(kind, raw, reviewed, canonical_icon)
            size, digest = len(raw), sha256(raw).digest()
        rows.append(check.Member(path, kind, role, mode, size, digest))
        # Use the already equal immutable source storage after a copy read.
        data.append(raw if expected is None else expected[index])
    return tuple(rows), tuple(data)


@dataclass(frozen=True)
class _RootAnchor:
    root: check.Root
    fd: int
    stats: tuple
    raw: bytes | None


def _anchor(stack, root, metadata):
    with _route(root, metadata) as fd:
        stats = _root_stats(metadata, fd)
        raw = _metadata(metadata, fd)
        need(_root_stats(metadata, fd) == stats, "root changed after metadata")
        held = os.dup(fd)
        stack.callback(os.close, held)
        return _RootAnchor(root, held, stats, raw)


def _current_root(anchor, metadata):
    with _route(anchor.root, metadata) as named:
        for fd in (named, anchor.fd):
            need(_root_stats(metadata, fd) == anchor.stats
                 and _metadata(metadata, fd) == anchor.raw
                 and _root_stats(metadata, fd) == anchor.stats, "root custody")


@dataclass(frozen=True)
class Baseline:
    build_pin: check.Pin
    bundle_pin: check.Pin
    reviewed: check.ReviewedExport
    bundle: check.StageRecord
    data: tuple
    roots: tuple
    nodes: tuple
    listings: tuple
    sealed_files: tuple
    canonical_icon: bytes
    _metadata: object
    _ticket: dict
    _custody_failure: list = field(default_factory=list, init=False, repr=False, compare=False)

    @property
    def identities(self):
        return tuple(anchor.root.id for anchor in self.roots) + tuple(node.id for node in self.nodes)

    def recheck(self, *, deep=False):
        """Check the first baseline, with optional full byte reread."""
        try:
            self._sample(deep)
        except (ReaderError, OSError):
            if not self._custody_failure:
                self._custody_failure.append(True)
            raise
        need(not self._custody_failure, "earlier original custody failure")

    def _sample(self, deep):
        for anchor in self.roots:
            _current_root(anchor, self._metadata)
        if deep:
            for node, cap, data in self.sealed_files:
                _read(node, cap, data)
        for fd, expected in self.listings:
            _exact_names(fd, expected)
        for node in self.nodes:
            _recheck(node, self._metadata)
        for anchor in self.roots:
            _current_root(anchor, self._metadata)


@contextmanager
def hold_source(workspace, metadata_owner, build_pin, bundle_pin, inspected_tree,
                reviewed, *, canonical_icon, ticket=None, build_mode=2):
    """Hold independently observed originals under the caller's lease.

    The fixture supplies the reviewed icon bytes and optional (app-relative
    host, forbidden attribute name). Set build_mode=1 only for the separate
    Check-mode observation. The caller still requires check.observe_source's
    specific release rejection in that journey.
    """
    with _hold_source(workspace, metadata_owner, build_pin, bundle_pin, inspected_tree,
                      reviewed, canonical_icon, ticket, build_mode, _DarwinObservation()) as baseline:
        yield baseline


@contextmanager
def _hold_source(workspace, metadata_owner, build_pin, bundle_pin, inspected_tree,
                 reviewed, canonical_icon, ticket, build_mode, metadata):
    roots = (workspace, metadata_owner, reviewed.source, reviewed.toolchain)
    paths = tuple(canonical_path(root.path) for root in roots)
    ws_path, run_path, src_path, tools_path = paths
    _unique(root.id for root in roots)
    need(workspace.id[0] == metadata_owner.id[0] and ws_path != run_path
         and not run_path.startswith(ws_path + b"/"), "workspace and run ancestry")
    for first, second in ((ws_path, src_path), (ws_path, tools_path), (src_path, tools_path),
                          (run_path, src_path), (run_path, tools_path)):
        need(_separate_paths(first, second), "disjoint source routes")
    check.require_pin(build_pin)
    check.require_pin(bundle_pin)
    check.require_digest(inspected_tree)
    need(type(canonical_icon) is bytes and 0 < len(canonical_icon) <= FILE_CAPS[4], "reviewed icon bytes")
    need(type(build_mode) is int and build_mode in (1, 2), "expected build mode")
    forbidden = _ticket(ticket)
    build_leaf = b"build-" + build_pin.generation.hex().encode("ascii")
    stage_suffix = bundle_pin.generation.hex().encode("ascii")
    stage_leaf = b"stage-" + stage_suffix
    evidence_leaf = b"stage-metadata-" + stage_suffix
    dev = workspace.id[0]

    with ExitStack() as stack:
        anchors = tuple(_anchor(stack, root, metadata) for root in roots)
        ws, run, _, _ = (anchor.fd for anchor in anchors)
        dependencies = check.inspect_export(stack, reviewed, metadata.no_acl)
        vectors = check.expected_vectors(workspace.path, reviewed.toolchain.path,
                                         build_pin.generation, reviewed.version)
        if build_mode == 1:
            vectors = tuple(vector[:13] + (b"-o:none",) + vector[14:] for vector in vectors)

        build_path = ws_path + b"/" + build_leaf
        stage_path = ws_path + b"/" + stage_leaf
        build_box = _node(stack, ws, build_leaf, build_path, dev, 0o700, True, metadata)
        stage_box = _node(stack, ws, stage_leaf, stage_path, dev, 0o700, True, metadata)
        build_leaves = (b"noko-app", b"noko", b"noko-storage")
        listings = ((build_box.fd, (*build_leaves, b"build.record")),
                    (stage_box.fd, (b"Noko.app", b"bundle.record")))
        for fd, expected in listings:
            _exact_names(fd, expected)
        build_record = _node(stack, build_box.fd, b"build.record", build_path + b"/build.record",
                             dev, 0o600, False, metadata)
        bundle_record = _node(stack, stage_box.fd, b"bundle.record", stage_path + b"/bundle.record",
                              dev, 0o600, False, metadata)
        evidence = _node(stack, run, evidence_leaf, run_path + b"/" + evidence_leaf,
                         dev, 0o400, False, metadata)
        build_raw = _read(build_record, RECORD_CAP)
        bundle_raw = _read(bundle_record, RECORD_CAP)
        seal = _read(evidence, check.CREATION_SIZE)
        build = check.read_build_record(build_raw, build_pin)
        if build_mode == 2:
            check.compare_build(build, reviewed, dependencies, vectors)
        else:
            need((build.mode, build.version, build.number, build.revision, build.source, build.compiler,
                  build.dependencies, build.vectors, reviewed.target)
                 == (1, reviewed.version, reviewed.build_number, reviewed.revision, reviewed.source_digest,
                     reviewed.toolchain_digest, dependencies, vectors, b"darwin-arm64"),
                 "reviewed check build fields or vectors")
        bundle = check.read_stage_record(bundle_raw, bundle_pin)
        need((bundle.build_digest, bundle.version, bundle.number)
             == (build_pin.digest, build.version, build.number), "stage build binding")
        app, app_listings = _app(stack, stage_box.fd, stage_path, dev, metadata, forbidden)
        build_nodes = tuple(_node(stack, build_box.fd, leaf, build_path + b"/" + leaf,
                                  dev, 0o755, False, metadata) for leaf in build_leaves)
        nodes = (build_box, stage_box, build_record, bundle_record, evidence, *build_nodes, *app.values())
        _unique((*[root.id for root in roots], *[node.id for node in nodes]))
        rows, data = _app_data(app, reviewed, canonical_icon)
        need(rows == bundle.members and check.tree_digest(rows) == bundle.tree == inspected_tree,
             "independent stage rows or tree")
        sealed = [(build_record, RECORD_CAP, build_raw), (bundle_record, RECORD_CAP, bundle_raw),
                  (evidence, check.CREATION_SIZE, seal)]
        for index, row in enumerate(rows):
            if row.kind != 1:
                sealed.append((app[b"Noko.app/" + row.name], FILE_CAPS[row.kind], data[index]))
            if row.kind == 2:
                original = build_nodes[row.role]
                pinned = build.members[row.role]
                need((row.size, row.digest) == (pinned.size, pinned.digest), "build role measurement")
                _read(original, FILE_CAPS[2], data[index])
                sealed.append((original, FILE_CAPS[2], data[index]))
        check.read_creation(seal, workspace.id, bundle_pin,
                            {name: (*node.id, *node.stamp) for name, node in app.items()})
        baseline = Baseline(build_pin, bundle_pin, reviewed, bundle, data, anchors, nodes,
                            listings + app_listings, tuple(sealed), canonical_icon, metadata, forbidden)
        baseline.recheck()
        yield baseline


@dataclass(frozen=True)
class CopyDisk:
    parent: check.Root
    attempt: bytes
    root: tuple
    members: tuple
    nodes: tuple


@dataclass(frozen=True)
class ReleaseParent:
    anchor: _RootAnchor
    sentinels: tuple


@contextmanager
def hold_parent(baseline, parent, sentinels=()):
    """Pin the initial exact release-parent membership and its files.

    Sentinels are independently expected (leaf bytes, data bytes) pairs.
    Their order has no effect on the exact on-disk membership comparison.
    """
    path = canonical_path(parent.path)
    _unique((*baseline.identities, parent.id))
    need(all(_separate_paths(path, canonical_path(anchor.root.path)) for anchor in baseline.roots),
         "release parent path overlaps original")
    need(len(sentinels) <= 16, "sentinel count")
    need(all(type(leaf) is bytes and files.valid_leaf(leaf) and not leaf.startswith((b"candidate-", b"work-"))
             and type(data) is bytes and 0 < len(data) <= RECORD_CAP for leaf, data in sentinels),
         "sentinel shape")
    md = baseline._metadata
    with ExitStack() as stack:
        anchor = _anchor(stack, parent, md)
        retained = tuple((_node(stack, anchor.fd, leaf, path + b"/" + leaf,
                                parent.id[0], 0o600, False, md), data) for leaf, data in sentinels)
        _unique((*baseline.identities, parent.id, *(node.id for node, _ in retained)))
        state = ReleaseParent(anchor, retained)
        check_contained(baseline, state)
        yield state


def _parent_sample(parent, metadata, extra=()):
    _current_root(parent.anchor, metadata)
    _exact_names(parent.anchor.fd, tuple(node.leaf for node, _ in parent.sentinels) + extra)
    for node, data in parent.sentinels:
        _read(node, RECORD_CAP, data)
        _recheck(node, metadata)


def check_contained(baseline, parent):
    """Check the original sentinel-only parent after containment or denial."""
    _parent_sample(parent, baseline._metadata)


def observe_copy(baseline, parent, attempt):
    """Disk-only observation before Walk, including a complete readback."""
    return _observe_copy(baseline, parent, attempt, None, None, None)


def compare_copy(baseline, parent, attempt, observed, *, first, observed_member=None):
    """Reopen from the named parent and compare the actual walk and both disks.

    Supply the immutable result of the first disk-only observation. Check the
    original source separately so the fixture can record an exact synthetic
    custody failure without replacing its first source baseline.
    """
    _observe_copy(baseline, parent, attempt, observed, first, observed_member)


def _observe_copy(baseline, parent, attempt, observed, first, observed_member):
    need(type(attempt) is bytes and len(attempt) == 16 and any(attempt), "candidate attempt")
    leaf = b"candidate-" + attempt.hex().encode("ascii")
    root = parent.anchor.root
    md = baseline._metadata
    path = canonical_path(root.path) + b"/" + leaf
    need((observed is None) == (first is None), "copy observation pair")
    _parent_sample(parent, md, (leaf,))
    with ExitStack() as stack:
        reopened = stack.enter_context(_route(root, md))
        candidate = _node(stack, reopened, leaf, path, root.id[0], 0o700, True, md)
        source = _node(stack, candidate.fd, b"SOURCE", path + b"/SOURCE", root.id[0], 0o700, True, md)
        app, listings = _app(stack, source.fd, path + b"/SOURCE", root.id[0], md, baseline._ticket)
        nodes = (candidate, source, *app.values())
        _unique((*baseline.identities, root.id, *(node.id for node, _ in parent.sentinels),
                 *(node.id for node in nodes)))
        listings += ((candidate.fd, (b"SOURCE",)), (source.fd, (b"Noko.app",)))
        for fd, expected in listings:
            _exact_names(fd, expected)
        # Compare identities and metadata before accepting any reported bytes.
        witness = tuple((node.path, node.stats, node.stamp) for node in nodes)
        if first is not None:
            need((first.parent, first.attempt, first.nodes) == (root, attempt, witness),
                 "copy changed since first disk observation")
        rows, _ = _app_data(app, baseline.reviewed, baseline.canonical_icon, baseline.data)
        need(rows == baseline.bundle.members, "copy disk member rows")
        app_id = app[b"Noko.app"].id
        if observed is not None:
            need((first.root, first.members) == (app_id, rows), "first copy disk rows or root")
            need((observed.root, observed.members) == (app_id, rows), "walk root or member rows")
            need(observed.nil_bitmap == NULL_BITMAP, "walk nil bitmap")
            compare_stream(rows, baseline.data, observed.chunks, 3, observed_member)
        for fd, expected in listings:
            _exact_names(fd, expected)
        for node in nodes:
            _recheck(node, md)
        _parent_sample(parent, md, (leaf,))
    return CopyDisk(root, attempt, app_id, rows, witness)
