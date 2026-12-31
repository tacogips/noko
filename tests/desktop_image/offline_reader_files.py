"""Bounded, read-only file observations for the desktop image test oracle."""

from contextlib import contextmanager
from hashlib import sha256
import ctypes
import errno
import os
import stat
import struct
import sys
import time

PATH_CAP = 1024
ZERO = bytes(32)
MAX_INPUT_ENTRIES = 250_000
MAX_INPUT_BYTES = 64 << 30
MAX_INPUT_FILE = 2 << 30
MAX_INPUT_DEPTH = 64


class ReaderError(ValueError):
    """The fixture does not satisfy an independent reader assertion."""


def need(condition, label):
    if not condition:
        raise ReaderError(label)


def identity(info):
    return info.st_dev & 0xffffffff, info.st_ino


def stable(info):
    return (identity(info), info.st_mode, info.st_uid, info.st_gid, info.st_nlink,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns,
            getattr(info, "st_birthtime_ns", getattr(info, "st_birthtime", None)),
            getattr(info, "st_flags", 0), getattr(info, "st_gen", 0))


def valid_leaf(name):
    return 0 < len(name) <= 255 and name not in (b".", b"..") and b"/" not in name and b"\0" not in name


def absolute_path(path):
    raw = os.fsencode(path)
    need(raw.startswith(b"/") and len(raw) < PATH_CAP
         and all(valid_leaf(part) for part in raw[1:].split(b"/")), "absolute path")
    return raw


class DarwinMetadata:
    """Read the host ACL and the bounded, exact Darwin provenance attribute."""

    def __init__(self):
        need(sys.platform == "darwin", "Darwin metadata observer requires Darwin")
        libc = ctypes.CDLL(None, use_errno=True)
        self.list = libc.flistxattr
        self.list.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
        self.get = libc.fgetxattr
        self.get.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t,
                             ctypes.c_uint32, ctypes.c_int]
        self.list.restype = self.get.restype = ctypes.c_ssize_t
        self.acl = libc.acl_get_fd_np
        self.acl.argtypes = [ctypes.c_int, ctypes.c_int]
        self.acl.restype = ctypes.c_void_p
        self.entry = libc.acl_get_entry
        self.entry.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_void_p)]
        self.free = libc.acl_free
        self.free.argtypes = [ctypes.c_void_p]

    def no_acl(self, fd):
        acl = self.acl(fd, 0x100)  # ACL_TYPE_EXTENDED
        if acl is None:
            need(ctypes.get_errno() == errno.ENOENT, "ACL observation")
            return
        entry = ctypes.c_void_p()
        status = self.entry(acl, 0, ctypes.byref(entry))  # ACL_FIRST_ENTRY
        why = ctypes.get_errno()
        released = self.free(acl)
        need(status == -1 and why == errno.EINVAL and entry.value is None and released == 0,
             "unexpected ACL")

    def provenance(self, fd):
        name = b"com.apple.provenance"
        names = ctypes.create_string_buffer(len(name) + 1)
        count = self.list(fd, None, 0, 0)
        need(count in (0, len(names)), "provenance list size")
        need(self.list(fd, names, len(names), 0) == count, "provenance list changed")
        size = self.get(fd, name, None, 0, 0, 0)
        if count == 0:
            need(size == -1 and ctypes.get_errno() == 93, "unlisted provenance")  # ENOATTR
            return None
        need(names.raw == name + b"\0" and 0 < size <= 4096, "provenance attribute")
        value = ctypes.create_string_buffer(size)
        need(self.get(fd, name, value, size, 0, 0) == size
             and self.get(fd, name, None, 0, 0, 0) == size, "provenance size changed")
        return value.raw


def stamp(raw):
    if raw is None:
        return 1, ZERO
    need(0 < len(raw) <= 4096, "provenance size")
    return 2, sha256(b"NOKO-PROVENANCE\0" + struct.pack("<I", len(raw)) + raw).digest()


def lookup(parent, leaf):
    return os.stat(leaf, dir_fd=parent, follow_symlinks=False)


def check_node(info, kind, device, mode):
    need(stat.S_IFMT(info.st_mode) == kind and identity(info)[0] == device
         and info.st_uid == os.geteuid() and not info.st_mode & 0o7022
         and (mode is None or stat.S_IMODE(info.st_mode) == mode)
         and (kind == stat.S_IFDIR or info.st_nlink == 1), "file identity or mode")


@contextmanager
def open_node(parent, leaf, kind, device, acl, mode=None, private=False):
    # Reject special files before opening. O_NONBLOCK also covers a raced FIFO.
    before = lookup(parent, leaf)
    check_node(before, kind, device, mode)
    need(not private or getattr(before, "st_flags", 0) == 0, "file flags")
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    if kind == stat.S_IFDIR:
        flags |= os.O_DIRECTORY
    fd = os.open(leaf, flags, dir_fd=parent)
    try:
        acl(fd)
        need(stable(os.fstat(fd)) == stable(before), "opened file changed")
        yield fd, before
        acl(fd)
        need(stable(os.fstat(fd)) == stable(lookup(parent, leaf)) == stable(before),
             "named or held file changed")
    finally:
        os.close(fd)


@contextmanager
def open_root(root, acl, mode=None):
    path = absolute_path(root.path)
    with open_node(None, path, stat.S_IFDIR, root.id[0], acl, mode) as (fd, info):
        need(root.id[0] != 0 and root.id[1] != 0 and identity(info) == root.id, "root pin")
        need(os.path.realpath(path) == path, "root path alias")
        yield fd, path
        need(os.path.realpath(path) == path, "root path changed")


def names(fd, limit):
    found = []
    scan = os.open(b".", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
    try:
        with os.scandir(scan) as entries:
            for entry in entries:
                raw = os.fsencode(entry.name)
                need(len(found) < limit and valid_leaf(raw), "directory entry bound")
                found.append(raw)
    finally:
        os.close(scan)
    return sorted(found)


def chunks(fd, size):
    remaining = size
    while remaining:
        data = os.read(fd, min(remaining, 64 << 10))
        need(bool(data), "short file read")
        remaining -= len(data)
        yield data
    need(os.read(fd, 1) == b"", "file grew")


def read_bytes(fd, info, limit):
    need(0 < info.st_size <= limit, "file size bound")
    return b"".join(chunks(fd, info.st_size))


def component_hashes(fd, path, device, acl, components):
    def component(parent, base, parts, is_file):
        leaf, *rest = parts
        full = base + b"/" + leaf
        need(len(full) < PATH_CAP, "component path bound")
        kind = stat.S_IFREG if is_file and not rest else stat.S_IFDIR
        with open_node(parent, leaf, kind, device, acl) as (child, info):
            if rest:
                return component(child, full, rest, is_file)
            if is_file:
                need(0 < info.st_size <= MAX_INPUT_FILE, "SQLite archive size")
                digest = sha256(struct.pack(">Q", info.st_size))
                for data in chunks(child, info.st_size):
                    digest.update(data)
                return digest.digest()
            return snapshot_hash(child, full, device, acl)

    return tuple((name, component(fd, path, relative.split(b"/"), is_file))
                 for name, relative, is_file in components)


def snapshot_hash(fd, path, device, acl):
    digest = sha256()
    entries = total = 0
    deadline = time.monotonic() + 180

    def number(value):
        digest.update(struct.pack(">Q", value))

    def text(raw):
        number(len(raw))
        digest.update(raw)

    def walk(directory, path_length, depth):
        nonlocal entries, total
        need(depth <= MAX_INPUT_DEPTH and time.monotonic() < deadline, "snapshot walk bound")
        found = names(directory, MAX_INPUT_ENTRIES - entries)
        number(len(found))
        for name in found:
            entries += 1
            child_length = path_length + 1 + len(name)
            need(entries <= MAX_INPUT_ENTRIES and name != b".git" and child_length < PATH_CAP
                 and time.monotonic() < deadline, "snapshot entry bound")
            kind = stat.S_IFMT(lookup(directory, name).st_mode)
            need(kind in (stat.S_IFDIR, stat.S_IFREG), "snapshot node kind")
            with open_node(directory, name, kind, device, acl) as (child, info):
                text(name)
                number(info.st_mode)
                if kind == stat.S_IFDIR:
                    walk(child, child_length, depth + 1)
                else:
                    total += info.st_size
                    need(0 <= info.st_size <= MAX_INPUT_FILE and total <= MAX_INPUT_BYTES,
                         "snapshot byte bound")
                    number(info.st_size)
                    for data in chunks(child, info.st_size):
                        need(time.monotonic() < deadline, "snapshot read deadline")
                        digest.update(data)

    text(b"noko-desktop-input-tree/v1")
    walk(fd, len(path), 0)
    return digest.digest()
