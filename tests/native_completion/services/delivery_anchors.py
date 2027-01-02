"""Freeze owner-supplied private delivery facts for an offline comparison."""

from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
import errno
from hashlib import sha256
import json
import os
import re
import shlex
import stat
import struct
import sys

import launcher_darwin as darwin
from delivery_records import correlation


_REFUSAL = "Private delivery anchors refused."
_PRIVATE_DIR = stat.S_IFDIR | 0o700
_U64_MAX = 2**64 - 1
_PID_MAX = 2**31 - 1
_ICON_MAX = 16 * 1024 * 1024
_DEPENDENCIES = ("emaki", "hako-sqlite", "http-tls", "soko")
_RESOURCE_ERRORS = {errno.ENOMEM, errno.EMFILE, errno.ENFILE, errno.ENOSPC,
                    errno.EDQUOT, errno.ENOBUFS, errno.EAGAIN}


class AnchorRefused(ValueError):
    """The supplied facts could not form a private anchor candidate."""


@dataclass(frozen=True, slots=True, repr=False)
class Image:
    path: bytes
    identity: tuple[int, ...]
    sha256: bytes


@dataclass(frozen=True, slots=True, repr=False)
class Roots:
    workspace_path: bytes
    workspace_id: bytes
    source_id: bytes
    toolchain_id: bytes
    toolchain_path: bytes
    correlation: bytes


@dataclass(frozen=True, slots=True, repr=False)
class Local:
    roots: Roots
    command: Image
    script: Image
    parent: int
    group: int
    dependencies: tuple[bytes, bytes, bytes, bytes]
    icon_length: int
    icon_sha256: bytes


@dataclass(frozen=True, slots=True, repr=False)
class Approved:
    selector: bytes
    revision: str
    source_digest: bytes
    toolchain_digest: bytes
    command: Image
    work: bytes
    icon_length: int
    icon_sha256: bytes


@dataclass(frozen=True, slots=True, repr=False)
class Exported:
    source_id: bytes
    toolchain_id: bytes
    toolchain_path: bytes
    delivery_pid: int


@contextmanager
def _refusal_boundary():
    ambient = sys.exception()
    try:
        yield
    except (OSError, ValueError, AttributeError) as error:
        # A fallible close can mask an earlier interruption or resource failure.
        while error is not None and error is not ambient:
            if (isinstance(error, (MemoryError, InterruptedError, KeyboardInterrupt, SystemExit))
                    or isinstance(error, OSError) and error.errno in _RESOURCE_ERRORS):
                raise error from None
            error = error.__context__
    else:
        return
    try:
        raise AnchorRefused(_REFUSAL) from None
    except AnchorRefused as refusal:
        refusal.__context__ = None
        raise


def _require(condition):
    if not condition:
        raise AnchorRefused(_REFUSAL)


def _integer(value, lower, upper):
    _require(type(value) is int and lower <= value <= upper)


def _nonzero_bytes(value, size):
    _require(type(value) is bytes and len(value) == size and any(value))


def _node_id(value):
    _nonzero_bytes(value, 16)
    _require(value[:4] == bytes(4) and any(value[8:]))


def _path(value):
    _require(type(value) is bytes and 1 < len(value) < darwin.PATH_CAP
             and value.startswith(b"/") and b"\0" not in value
             and all(0 < len(part) <= 255 and part not in (b".", b"..")
                     for part in value[1:].split(b"/")))


def _within(path, root):
    return path == root or path.startswith(root + b"/")


def _disjoint(left, right):
    return not _within(left, right) and not _within(right, left)


def _named_directory(path, held=None):
    """Walk from / without following links and check the final private node."""
    with ExitStack() as stack:
        parent = os.open(b"/", darwin.DIR_FLAGS)
        stack.callback(os.close, parent)
        parts = path[1:].split(b"/")
        for leaf in parts[:-1]:
            fd = os.open(leaf, darwin.DIR_FLAGS, dir_fd=parent)
            stack.callback(os.close, fd)
            _require(darwin.sample(fd).identity() == darwin.sample(parent, leaf).identity())
            parent = fd
        if held is None:
            held = os.open(parts[-1], darwin.DIR_FLAGS, dir_fd=parent)
            stack.callback(os.close, held)
        _require(darwin.fd_path(held) == path)
        info = darwin.checked_node(parent, parts[-1], held, _PRIVATE_DIR, darwin.sample(held).device)
        _require(darwin.fd_path(held) == path)
        return info.identity()


def _current_roots(run_path, workspace, install, work, source, toolchain, fds):
    run_fd, workspace_fd, install_fd, source_fd, toolchain_fd = fds
    work_id = _named_directory(work)
    run = darwin.sample(run_fd)
    run_id = run.identity()
    children = []
    for leaf, path, fd in ((b"workspace", workspace, workspace_fd), (b"install", install, install_fd)):
        node = darwin.sample(fd).identity()
        darwin.private_directory(run_fd, leaf, fd, run.device, node)
        _require(darwin.fd_path(fd) == path)
        children.append(node)
    source_id = _named_directory(source, source_fd)
    toolchain_id = _named_directory(toolchain, toolchain_fd)
    darwin.named_run(run_path, run_fd)
    _require(darwin.sample(run_fd).identity() == run_id)
    return work_id, run_id, *children, source_id, toolchain_id


def _measure_directory(fd):
    info = os.fstat(fd)
    _integer(info.st_ino, 1, _U64_MAX)
    _require(info.st_mode == _PRIVATE_DIR and info.st_uid == os.geteuid()
             and info.st_size >= 0 and info.st_flags == 0)
    return struct.pack(">QQ", info.st_dev & 0xffffffff, info.st_ino)


def freeze_roots(*, caller: bytes, run: bytes, run_fd: int,
                 workspace_fd: int, install_fd: int, source_fd: int,
                 toolchain_fd: int, work: bytes, run_path: bytes,
                 source: bytes, toolchain: bytes) -> Roots:
    """Check the owner's original run path while borrowing its leased descriptors."""
    with _refusal_boundary():
        for raw in (caller, run):
            _nonzero_bytes(raw, 16)
        for path in (work, run_path, source, toolchain):
            _path(path)
        fds = run_fd, workspace_fd, install_fd, source_fd, toolchain_fd
        for fd in fds:
            _integer(fd, 0, _PID_MAX)
        _require(len(set(fds)) == len(fds))

        workspace, install = run_path + b"/workspace", run_path + b"/install"
        for path in (workspace, install):
            _path(path)
        _require(run_path.rpartition(b"/")[0] == work
                 and _disjoint(source, toolchain) and _disjoint(source, run_path)
                 and _disjoint(toolchain, run_path))
        _require(darwin.fd_path(run_fd) == run_path)

        before = _current_roots(run_path, workspace, install, work, source, toolchain, fds)
        ids = tuple(_measure_directory(fd) for fd in fds)
        after = _current_roots(run_path, workspace, install, work, source, toolchain, fds)
        _require(before == after and ids == before[1:] and len(set(before)) == len(before))

        # Match the record layout against an independent digest of the actual
        # frame inputs supplied by the owner. The caller owns checking its frame.
        fields = caller, run, *ids
        digest = sha256(b"".join(fields)).digest()
        _require(any(digest) and digest.hex() == correlation(*fields))
        _, workspace_id, _, source_id, toolchain_id = ids
        return Roots(workspace, workspace_id, source_id, toolchain_id, toolchain, digest)


def _image(value):
    _require(type(value) is Image)
    _path(value.path)
    _nonzero_bytes(value.sha256, 32)
    identity = value.identity
    _require(type(identity) is tuple and len(identity) == 10)
    for field in identity:
        _integer(field, -(2**63), _U64_MAX)
    _, inode, mode, uid, _, links, size, _, _, _ = identity
    _require(0 < inode and uid == os.geteuid() and 0 <= mode <= 0xffff
             and stat.S_ISREG(mode) and mode & stat.S_IXUSR and not mode & 0o7022
             and links == 1 and 0 < size <= darwin.MAX_IMAGE)


def _icon(length, digest):
    _integer(length, 1, _ICON_MAX)
    _nonzero_bytes(digest, 32)


def _image_object(image):
    return {"path_hex": image.path.hex(), "identity": image.identity, "sha256": image.sha256.hex()}


def encode_candidate(approved: Approved, exported: Exported, local: Local, *,
                     sidecars: tuple[bytes, bytes], log_sha256: bytes) -> bytes:
    """Compare supplied facts and encode the closed reader object without I/O."""
    with _refusal_boundary():
        _require(type(approved) is Approved and type(exported) is Exported and type(local) is Local)
        _nonzero_bytes(approved.selector, 32)
        _require(type(approved.revision) is str and len(approved.revision) == 40
                 and re.fullmatch("[0-9a-f]{40}", approved.revision) is not None
                 and approved.revision != "0" * 40)
        _path(approved.work)
        roots = local.roots
        _require(type(roots) is Roots)
        for path in (roots.workspace_path, roots.toolchain_path, exported.toolchain_path):
            _path(path)
        for node in (roots.workspace_id, roots.source_id, roots.toolchain_id,
                     exported.source_id, exported.toolchain_id):
            _node_id(node)
        _require(len({roots.workspace_id, roots.source_id, roots.toolchain_id}) == 3
                 and (roots.source_id, roots.toolchain_id, roots.toolchain_path)
                 == (exported.source_id, exported.toolchain_id, exported.toolchain_path))
        for pid in (local.parent, local.group, exported.delivery_pid):
            _integer(pid, 2, _PID_MAX)
        _require(local.parent == local.group == exported.delivery_pid)
        for image in (approved.command, local.command, local.script):
            _image(image)
        _icon(approved.icon_length, approved.icon_sha256)
        _icon(local.icon_length, local.icon_sha256)
        _require((approved.icon_length, approved.icon_sha256) == (local.icon_length, local.icon_sha256)
                 and approved.command == local.command)

        command, script = local.command, local.script
        run_path, _, workspace = roots.workspace_path.rpartition(b"/")
        _require(workspace == b"workspace" and run_path.rpartition(b"/")[0] == approved.work
                 and _disjoint(run_path, roots.toolchain_path)
                 and command.path.endswith(b"/command") and not _within(command.path, approved.work)
                 and script.path == approved.work + b"/offline-command"
                 and command.identity[:2] != script.identity[:2]
                 and script.identity[2] == stat.S_IFREG | 0o700)
        argv = ["/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)",
                os.fsdecode(command.path)]
        wrapper = os.fsencode('#!/bin/sh\nexec ' + shlex.join(argv) + ' "$@"\n')
        _require(script.identity[6] == len(wrapper) and script.sha256 == sha256(wrapper).digest())

        _require(type(local.dependencies) is tuple and len(local.dependencies) == 4
                 and type(sidecars) is tuple and len(sidecars) == 2)
        for pin in (approved.source_digest, approved.toolchain_digest, roots.correlation,
                    *local.dependencies, *sidecars, log_sha256):
            _nonzero_bytes(pin, 32)
        _require(sidecars[0] != sidecars[1])

        candidate = {
            "scope": "rehearsal", "release": False, "revision": approved.revision,
            "source_digest": approved.source_digest.hex(), "toolchain_digest": approved.toolchain_digest.hex(),
            "toolchain_path_hex": roots.toolchain_path.hex(),
            "dependency_digests": dict(zip(_DEPENDENCIES, (pin.hex() for pin in local.dependencies))),
            "run_correlation": roots.correlation.hex(), "workspace_path_hex": roots.workspace_path.hex(),
            "workspace_id": roots.workspace_id.hex(),
            "command": _image_object(command), "script": _image_object(script),
            "parent": local.parent, "group": local.group,
            "icon": {"length": local.icon_length, "sha256": local.icon_sha256.hex()},
            "sidecar_sha256": [pin.hex() for pin in sidecars], "log_sha256": log_sha256.hex(),
        }
        raw = json.dumps(candidate, ensure_ascii=True, sort_keys=True, separators=(",", ":")).encode("ascii") + b"\n"
        _require(len(raw) <= 16384)
        return raw
