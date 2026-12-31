"""File and directory custody for a single native completion invocation."""

import ctypes
from dataclasses import dataclass
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import sys
import unicodedata


class Refusal(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Refusal(message)


def identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid, info.st_nlink,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns, getattr(info, "st_flags", 0))


def pin(value, length=64):
    require(re.fullmatch(rf"[0-9a-f]{{{length}}}", value) and int(value, 16),
            f"expected a nonzero lowercase {length}-digit digest")
    return value


def canonical(value):
    path = Path(value)
    require(path.is_absolute() and str(path) == value and path.resolve(strict=True) == path,
            "expected a canonical absolute path")
    return path


def directory(path, *, private=False):
    canonical(str(path))
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode), f"expected a directory: {path}")
    if private:
        require(stat.S_IMODE(info.st_mode) == 0o700 and info.st_uid == os.geteuid(),
                f"expected an owner-only directory: {path}")
    return info


def protected_path(path):
    canonical(str(path))
    for member in (path, *path.parents):
        info = member.lstat()
        # A sticky ancestor (such as /private/tmp) protects the immediately
        # contained path, whose ownership is also checked by this loop.
        sticky_ancestor = member != path and info.st_mode & stat.S_ISVTX
        require(info.st_uid in (0, os.geteuid()) and (not info.st_mode & 0o022 or sticky_ancestor),
                f"input path is writable by others: {member}")


def no_extended_acl(fd):
    if sys.platform != "darwin":
        return
    libc = ctypes.CDLL(None, use_errno=True)
    libc.acl_get_fd_np.restype = ctypes.c_void_p
    acl = libc.acl_get_fd_np(fd, 0x100)
    if acl is None:
        require(ctypes.get_errno() == errno.ENOENT, "cannot inspect input ACL")
        return
    pointer = ctypes.c_void_p(acl)
    entry = ctypes.c_void_p()
    result = libc.acl_get_entry(pointer, 0, ctypes.byref(entry))
    reason = ctypes.get_errno()
    freed = libc.acl_free(pointer)
    require(result == -1 and reason == errno.EINVAL and entry.value is None and freed == 0,
            "expected an input without an extended ACL")


def directory_identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid,
            getattr(info, "st_flags", 0))


@dataclass(frozen=True)
class HeldFile:
    path: Path
    fd: int
    info: os.stat_result

    @classmethod
    def open(cls, stack, path, *, parent_fd=None, executable=False, manifest=False):
        canonical(str(path))
        fd = os.open(path if parent_fd is None else path.name,
                     os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC,
                     dir_fd=parent_fd)
        stack.callback(os.close, fd)
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_size > 0, f"expected a regular file: {path}")
        if executable:
            require(info.st_mode & 0o111 and os.access(path, os.X_OK),
                    f"expected an executable: {path}")
        if manifest:
            require(stat.S_IMODE(info.st_mode) == 0o600 and info.st_uid == os.geteuid()
                    and info.st_nlink == 1 and info.st_size <= 16384,
                    "unsafe approval file ownership, permissions, link count or size")
        item = cls(path, fd, info)
        item.recheck()
        return item

    def recheck(self):
        canonical(str(self.path))
        expected = identity(self.info)
        require(identity(self.path.lstat()) == expected and identity(os.fstat(self.fd)) == expected,
                f"file identity changed: {self.path}")

    def bytes(self):
        self.recheck()
        with os.fdopen(os.dup(self.fd), "rb") as stream:
            stream.seek(0)
            raw = stream.read(16385)
            require(len(raw) == self.info.st_size and not stream.read(1), "incomplete approval file")
        self.recheck()
        return raw

    def digest(self):
        self.recheck()
        with os.fdopen(os.dup(self.fd), "rb") as stream:
            stream.seek(0)
            result = hashlib.file_digest(stream, "sha256").hexdigest()
        self.recheck()
        return result

    def copy(self, destination):
        self.recheck()
        with os.fdopen(os.dup(self.fd), "rb") as source, destination.open("xb") as output:
            source.seek(0)
            shutil.copyfileobj(source, output)
            os.fchmod(output.fileno(), 0o500)
        self.recheck()

    def arm64(self):
        header = os.pread(self.fd, 8, 0)
        arm64 = b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01"
        if header == arm64:
            return self.info.st_size >= 32
        if len(header) != 8 or header[:4] not in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
            return False
        count = int.from_bytes(header[4:], "big")
        if not 0 < count <= 32:
            return False
        form = struct.Struct(">IIIII" if header[3] == 0xbe else ">IIQQII")
        for index in range(count):
            data = os.pread(self.fd, form.size, 8 + index * form.size)
            if len(data) != form.size:
                return False
            cpu, _, offset, size, *_ = form.unpack(data)
            if (cpu == 0x0100000c and size >= 32 and offset + size <= self.info.st_size
                    and os.pread(self.fd, 8, offset) == arm64):
                return True
        return False


APPROVAL_KEYS = frozenset(("HEAD40", "ODIN_ROOT", "CLT_SDK", "DRIVER", "DRIVER_SHA256",
                           "SOURCE_SHA256", "TOOLCHAIN_SHA256"))


def strict_pairs(pairs):
    values = dict(pairs)
    require(len(values) == len(pairs), "duplicate approval key")
    return values


@dataclass(frozen=True)
class Approval:
    placement_fd: int
    parent: Path
    parent_fd: int
    parent_info: os.stat_result
    file: HeldFile
    digest: str

    @classmethod
    def open(cls, stack, placement, selector):
        pin(selector)
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
        placement_info = directory(placement, private=True)
        placement_fd = os.open(placement, flags)
        stack.callback(os.close, placement_fd)
        require(directory_identity(os.fstat(placement_fd)) == directory_identity(placement_info),
                "approval placement changed")
        parent = placement / "approvals"
        info = directory(parent, private=True)
        fd = os.open(parent.name, flags, dir_fd=placement_fd)
        stack.callback(os.close, fd)
        require(directory_identity(os.fstat(fd)) == directory_identity(info), "approval directory changed")
        leaf = HeldFile.open(stack, parent / (selector + ".json"), parent_fd=fd, manifest=True)
        return cls(placement_fd, parent, fd, info, leaf, selector)

    def verified_bytes(self):
        actual = directory(self.parent, private=True)
        expected = directory_identity(self.parent_info)
        relative = os.stat(self.parent.name, dir_fd=self.placement_fd, follow_symlinks=False)
        require(directory_identity(actual) == expected and directory_identity(relative) == expected
                and directory_identity(os.fstat(self.parent_fd)) == expected,
                "approval directory changed")
        no_extended_acl(self.parent_fd)
        no_extended_acl(self.file.fd)
        raw = self.file.bytes()
        require(hashlib.sha256(raw).hexdigest() == self.digest, "approval byte digest mismatch")
        return raw

    def parse(self):
        values = json.loads(self.verified_bytes().decode("utf-8"), object_pairs_hook=strict_pairs)
        require(type(values) is dict and values.keys() == APPROVAL_KEYS, "invalid approval fields")
        require(all(type(value) is str and value and not any(
            unicodedata.category(char) in ("Cc", "Cs") for char in value
        ) for value in values.values()), "invalid approval value")
        pin(values["HEAD40"], 40)
        for key in ("DRIVER_SHA256", "SOURCE_SHA256", "TOOLCHAIN_SHA256"):
            pin(values[key])
        return values
