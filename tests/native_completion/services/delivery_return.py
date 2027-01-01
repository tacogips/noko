"""Bounded private byte records. Custody, origin and approval belong to the owners."""

from contextlib import contextmanager
from dataclasses import dataclass
from struct import Struct

import delivery_anchors as anchors
from delivery_anchors import Exported, Image, Local, Roots


_REFUSAL = "Private delivery return refused."
_HEADER = Struct(">4sBBH")
_U16 = Struct(">H")
_U32 = Struct(">I")
_MAGIC = b"NKPR"
_VERSION = 1
_DELIVERY, _EXPORT = 1, 2
_PATH_MAX = 1023
_IDENTITY_WIDTH = 16
# The fixed counts exclude the length-prefixed paths.
_DELIVERY_FIXED = 700
_EXPORT_FIXED = _DELIVERY_FIXED + 36
_PAYLOAD_BOUNDS = {
    _DELIVERY: (_DELIVERY_FIXED + 4 * 4, _DELIVERY_FIXED + 4 * (2 + _PATH_MAX)),
    _EXPORT: (_EXPORT_FIXED + 5 * 4, _EXPORT_FIXED + 5 * (2 + _PATH_MAX)),
}


@dataclass(frozen=True, slots=True, repr=False)
class Measured:
    local: Local
    sidecars: tuple[bytes, bytes]


@dataclass(frozen=True, slots=True, repr=False)
class Returned:
    measured: Measured
    exported: Exported


class ReturnRefused(ValueError):
    """The supplied value or frame failed the closed return contract."""


@contextmanager
def _refusal_boundary():
    try:
        yield
    except (anchors.AnchorRefused, AttributeError):
        # Exact slotted records can still be manufactured with missing fields.
        pass
    else:
        return
    try:
        raise ReturnRefused(_REFUSAL) from None
    except ReturnRefused as refusal:
        # Also clear a caller's ambient exception, if there is one.
        refusal.__context__ = None
        raise


def _path_bytes(path):
    # Callers validate the exact path type and grammar before packing.
    return _U16.pack(len(path)) + path


def _image_bytes(image):
    identity = b"".join(word.to_bytes(_IDENTITY_WIDTH, "big", signed=True)
                        for word in image.identity)
    return _path_bytes(image.path) + identity + image.sha256


def _measured_bytes(measured):
    anchors._require(type(measured) is Measured and type(measured.local) is Local)
    local = measured.local
    roots = local.roots
    anchors._require(type(roots) is Roots)
    for path in (roots.workspace_path, roots.toolchain_path):
        anchors._path(path)
    node_ids = roots.workspace_id, roots.source_id, roots.toolchain_id
    for node in node_ids:
        anchors._node_id(node)
    anchors._require(len(set(node_ids)) == 3 and roots.workspace_path != roots.toolchain_path)
    anchors._nonzero_bytes(roots.correlation, 32)

    command, script = local.command, local.script
    anchors._image(command)
    anchors._image(script)
    anchors._require(command.path != script.path and command.identity[:2] != script.identity[:2])
    for pid in (local.parent, local.group):
        anchors._integer(pid, 2, anchors._PID_MAX)
    anchors._require(local.parent == local.group)
    anchors._icon(local.icon_length, local.icon_sha256)

    dependencies, sidecars = local.dependencies, measured.sidecars
    anchors._require(type(dependencies) is tuple and len(dependencies) == 4
                     and type(sidecars) is tuple and len(sidecars) == 2)
    for pin in (*dependencies, *sidecars):
        anchors._nonzero_bytes(pin, 32)
    anchors._require(sidecars[0] != sidecars[1])

    return b"".join((
        _path_bytes(roots.workspace_path), *node_ids, _path_bytes(roots.toolchain_path),
        roots.correlation, _image_bytes(command), _image_bytes(script),
        _U32.pack(local.parent), _U32.pack(local.group), *dependencies,
        _U32.pack(local.icon_length), local.icon_sha256, *sidecars,
    ))


def _exported_bytes(exported, local):
    anchors._require(type(exported) is Exported)
    anchors._node_id(exported.source_id)
    anchors._node_id(exported.toolchain_id)
    anchors._path(exported.toolchain_path)
    anchors._integer(exported.delivery_pid, 2, anchors._PID_MAX)
    roots = local.roots
    anchors._require((exported.source_id, exported.toolchain_id, exported.toolchain_path,
                      exported.delivery_pid)
                     == (roots.source_id, roots.toolchain_id, roots.toolchain_path, local.parent))
    return b"".join((exported.source_id, exported.toolchain_id, _path_bytes(exported.toolchain_path),
                     _U32.pack(exported.delivery_pid)))


def _frame(kind, value):
    if kind == _EXPORT:
        anchors._require(type(value) is Returned)
        payload = _measured_bytes(value.measured)
        payload += _exported_bytes(value.exported, value.measured.local)
    else:
        payload = _measured_bytes(value)
    lower, upper = _PAYLOAD_BOUNDS[kind]
    anchors._require(lower <= len(payload) <= upper)
    return _HEADER.pack(_MAGIC, _VERSION, kind, len(payload)) + payload


class _Cursor:
    __slots__ = ("frame", "offset")

    def __init__(self, frame):
        self.frame = frame
        self.offset = _HEADER.size

    def take(self, size):
        end = self.offset + size
        anchors._require(end <= len(self.frame))
        raw = self.frame[self.offset:end]
        self.offset = end
        return raw

    def u32(self):
        return _U32.unpack(self.take(_U32.size))[0]

    def path(self):
        size = _U16.unpack(self.take(_U16.size))[0]
        anchors._require(2 <= size <= _PATH_MAX)
        return self.take(size)

    def image(self):
        path = self.path()
        identity = tuple(int.from_bytes(self.take(_IDENTITY_WIDTH), "big", signed=True)
                         for _ in range(10))
        return Image(path, identity, self.take(32))

    def measured(self):
        roots = Roots(self.path(), self.take(16), self.take(16), self.take(16),
                      self.path(), self.take(32))
        command, script = self.image(), self.image()
        parent, group = self.u32(), self.u32()
        dependencies = (self.take(32), self.take(32), self.take(32), self.take(32))
        local = Local(roots, command, script, parent, group, dependencies, self.u32(), self.take(32))
        return Measured(local, (self.take(32), self.take(32)))

    def exported(self):
        return Exported(self.take(16), self.take(16), self.path(), self.u32())


def _decode(kind, frame):
    lower, upper = _PAYLOAD_BOUNDS[kind]
    anchors._require(type(frame) is bytes and lower <= len(frame) - _HEADER.size <= upper)
    magic, version, actual_kind, size = _HEADER.unpack_from(frame)
    anchors._require((magic, version, actual_kind, size)
                     == (_MAGIC, _VERSION, kind, len(frame) - _HEADER.size))
    cursor = _Cursor(frame)
    result = cursor.measured()
    if kind == _EXPORT:
        result = Returned(result, cursor.exported())
    # The encoder applies the same exact type, range and join checks.
    anchors._require(cursor.offset == len(frame) and _frame(kind, result) == frame)
    return result


def encode_delivery(value: Measured) -> bytes:
    with _refusal_boundary():
        return _frame(_DELIVERY, value)


def decode_delivery(frame: bytes) -> Measured:
    with _refusal_boundary():
        return _decode(_DELIVERY, frame)


def encode_export(value: Returned) -> bytes:
    with _refusal_boundary():
        return _frame(_EXPORT, value)


def decode_export(frame: bytes) -> Returned:
    with _refusal_boundary():
        return _decode(_EXPORT, frame)
