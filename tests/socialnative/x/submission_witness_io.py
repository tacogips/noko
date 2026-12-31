"""Custody, fixture inventory and bounded channels for the Darwin lockprobe."""

import ctypes
import errno
import fcntl
import hashlib
import os
from pathlib import Path
import select
import stat
import struct
from time import monotonic

from submission_witness_reader import require

NOFOLLOW = os.O_NOFOLLOW | os.O_CLOEXEC
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | NOFOLLOW
INSPECT = os.O_RDWR | os.O_NONBLOCK | NOFOLLOW
FRAME = struct.Struct("<8s32s32s16sBBBBiiIQQ")
STAGES = ("ready", "start", "outcome", "finish", "cleanup", "gap", "resume")
WAIT = 6


def pinned_directory(stack, path):
    """Walk an absolute canonical path one component at a time."""
    path = Path(path)
    require(path.is_absolute() and ".." not in path.parts, "noncanonical directory path")
    fd = os.open("/", DIRECTORY)
    try:
        for component in path.parts[1:]:
            child = os.open(component, DIRECTORY, dir_fd=fd)
            try:
                os.close(fd)
            finally:
                fd = child
    except BaseException:
        os.close(fd)
        raise
    stack.callback(os.close, fd)
    return fd


def meta(info):
    return (info.st_dev & 0xffffffff, info.st_ino, info.st_mode,
            info.st_uid, info.st_nlink, info.st_size)


class Darwin:
    def __init__(self):
        libc = ctypes.CDLL(None, use_errno=True)
        self.increment = libc.OSAtomicIncrement64Barrier
        self.increment.argtypes = (ctypes.POINTER(ctypes.c_int64),)
        self.increment.restype = ctypes.c_int64
        self.get_acl = libc.acl_get_fd_np
        self.get_acl.argtypes = (ctypes.c_int, ctypes.c_int)
        self.get_acl.restype = ctypes.c_void_p
        self.free_acl = libc.acl_free
        self.free_acl.argtypes = (ctypes.c_void_p,)
        self.free_acl.restype = ctypes.c_int
        self.flock = libc.flock
        self.flock.argtypes = (ctypes.c_int, ctypes.c_int)
        self.flock.restype = ctypes.c_int

    def no_acl(self, fd):
        acl = self.get_acl(fd, 256)
        if acl:
            require(self.free_acl(acl) == 0, "independent ACL free failed")
            return False
        return ctypes.get_errno() == errno.ENOENT


class Image:
    def __init__(self, stack, root, root_fd, record):
        name = record["name"]
        require(type(name) is str and name not in ("", ".", "..") and Path(name).name == name,
                "invalid pinned image name")
        self.path = root / name
        self.digest = bytes.fromhex(record["sha256"])
        require(len(self.digest) == 32 and any(self.digest), "invalid image digest")
        self.fd = os.open(name, os.O_RDONLY | NOFOLLOW, dir_fd=root_fd)
        stack.callback(os.close, self.fd)
        info = os.fstat(self.fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and
                info.st_nlink == 1 and not info.st_mode & 0o022 and info.st_size > 0,
                "unsafe pinned image")
        self.pin = self.identity(info)
        self.check()

    @staticmethod
    def identity(info):
        return (*meta(info), info.st_mtime_ns, info.st_ctime_ns)

    def check(self):
        require(self.identity(os.fstat(self.fd)) == self.pin ==
                self.identity(self.path.lstat()), "pinned image replaced")
        digest = hashlib.sha256()
        offset = 0
        while offset < self.pin[5]:
            block = os.pread(self.fd, min(65536, self.pin[5] - offset), offset)
            require(block, "short pinned image")
            digest.update(block)
            offset += len(block)
        require(digest.digest() == self.digest and self.identity(os.fstat(self.fd)) == self.pin ==
                self.identity(self.path.lstat()), "pinned image digest or path changed")


def read_exact(fd, size):
    data = bytearray()
    while len(data) < size:
        chunk = os.pread(fd, size - len(data), len(data))
        require(chunk, "short fixture/evidence file")
        data.extend(chunk)
    return bytes(data)


def new_file(stack, directory, name, data):
    fd = os.open(name, os.O_RDWR | os.O_CREAT | os.O_EXCL | NOFOLLOW, 0o600, dir_fd=directory)
    stack.callback(os.close, fd)
    os.ftruncate(fd, len(data))
    offset = 0
    while offset < len(data):
        count = os.pwrite(fd, data[offset:], offset)
        require(count > 0, "short fixture/evidence write")
        offset += count
    require(meta(os.fstat(fd))[2:] == (0o100600, os.geteuid(), 1, len(data)),
            "unsafe fixture/evidence file")
    return fd


def inventory(directory, fixtures):
    result = {}
    for name in sorted(os.listdir(directory)):
        info = os.stat(name, dir_fd=directory, follow_symlinks=False)
        record = {"stat": meta(info)}
        if stat.S_ISREG(info.st_mode):
            require(0 <= info.st_size <= 128, "unexpected fixture payload size")
            fd = fixtures.get(name)
            if fd is None:
                require(info.st_size == 0, "unexpected bytes on an unpinned inode")
                record["bytes"] = ""
            else:
                require(meta(os.fstat(fd)) == record["stat"], "inventory file changed before read")
                record["bytes"] = read_exact(fd, info.st_size).hex()
                require(meta(os.fstat(fd)) == record["stat"], "inventory file changed after read")
        elif stat.S_ISLNK(info.st_mode):
            record["target"] = os.readlink(name, dir_fd=directory)
        else:
            require(stat.S_ISFIFO(info.st_mode), "unexpected primitive inventory type")
        result[name] = record
    return result


def pipe(owned):
    read, write = os.pipe()
    owned.update((read, write))
    for fd, access in ((read, os.O_RDONLY), (write, os.O_WRONLY)):
        os.set_blocking(fd, False)
        flags = fcntl.fcntl(fd, fcntl.F_GETFL)
        info = os.fstat(fd)
        require(fd >= 3 and not os.get_inheritable(fd) and stat.S_ISFIFO(info.st_mode) and
                info.st_uid == os.geteuid() and flags & os.O_ACCMODE == access and
                flags & os.O_NONBLOCK, "invalid pipe capability")
    return read, write


def await_fd(fd, reading, deadline):
    left = deadline - monotonic()
    require(left > 0, "protocol timeout")
    ready = select.select([fd] if reading else [], [] if reading else [fd], [], left)
    require(fd in ready[0 if reading else 1] and monotonic() < deadline, "protocol timeout")


def quiet(fd):
    require(not select.select([fd], [], [], 0)[0], "early or duplicate child frame")


def send_frame(fd, data, deadline):
    limit = min(deadline, monotonic() + WAIT)
    while data:
        await_fd(fd, False, limit)
        try:
            count = os.write(fd, data)
        except (BlockingIOError, InterruptedError):
            continue
        require(count > 0, "short protocol write")
        data = data[count:]


def receive_frame(fd, transcript, deadline):
    limit = min(deadline, monotonic() + WAIT)
    data = bytearray()
    while len(data) < FRAME.size:
        await_fd(fd, True, limit)
        try:
            chunk = os.read(fd, FRAME.size - len(data))
        except (BlockingIOError, InterruptedError):
            continue
        require(chunk, "premature protocol EOF")
        data.extend(chunk)
        transcript.extend(chunk)
    return bytes(data)


def expect_eof(fd, transcript, deadline):
    limit = min(deadline, monotonic() + WAIT)
    while True:
        await_fd(fd, True, limit)
        try:
            data = os.read(fd, FRAME.size)
        except (BlockingIOError, InterruptedError):
            continue
        transcript.extend(data)
        require(not data, "trailing protocol bytes")
        return
