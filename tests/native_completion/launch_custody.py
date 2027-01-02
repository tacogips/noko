"""File and directory custody for a single native completion invocation."""

import ctypes
from dataclasses import dataclass
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import stat
import struct
import sys
import tomllib
from typing import Literal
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


def entry_stat(parent, name):
    return os.stat(name, dir_fd=parent.fd, follow_symlinks=False)


@dataclass(frozen=True)
class HeldDir:
    path: Path
    fd: int
    info: os.stat_result
    parent: "HeldDir | None" = None

    def recheck(self):
        expected = directory_identity(self.info)
        actual = directory(self.path)
        relative = entry_stat(self.parent, self.path.name) if self.parent else actual
        require(all(directory_identity(info) == expected
                    for info in (actual, relative, os.fstat(self.fd))),
                f"directory identity changed: {self.path}")

    def protected(self, *, private=False):
        self.recheck()
        mode = stat.S_IMODE(self.info.st_mode)
        require(self.info.st_uid == os.geteuid() and
                (mode == 0o700 if private else mode & 0o700 == 0o700 and not mode & 0o022),
                f"unsafe directory ownership or mode: {self.path}")
        protected_path(self.path)
        no_extended_acl(self.fd)


def hold_dir(stack, path, parent=None):
    require(parent is None or path.parent == parent.path, "expected a direct directory child")
    info = directory(path)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    fd = os.open(path.name if parent else path, flags, dir_fd=parent.fd if parent else None)
    stack.callback(os.close, fd)
    held = HeldDir(path, fd, info, parent)
    held.recheck()
    return held


@dataclass(frozen=True)
class Slot:
    info: os.stat_result | None
    target: bytes | None

    @classmethod
    def read(cls, checkout):
        try:
            info = entry_stat(checkout, ".raven")
        except FileNotFoundError:
            return cls(None, None)
        if stat.S_ISLNK(info.st_mode):
            target = os.readlink(b".raven", dir_fd=checkout.fd)
            require(identity(entry_stat(checkout, ".raven")) == identity(info),
                    "Raven checkout link changed during read")
            return cls(info, target)
        require(stat.S_ISDIR(info.st_mode), "invalid .raven checkout entry")
        return cls(info, None)

    def recheck(self, checkout, root):
        current = Slot.read(checkout)
        require(current.target == self.target and (current.info is None) == (self.info is None),
                "Raven checkout slot changed")
        if self.info is None:
            return
        compare = identity if self.target is not None else directory_identity
        require(compare(current.info) == compare(self.info), "Raven checkout slot identity changed")
        if self.target is not None:
            # Check every raw component, including those removed by '..'.
            # A link followed by '..' can otherwise masquerade as a direct target.
            path = checkout.path
            raw = os.fsdecode(self.target)
            if raw.startswith("/"):
                path = Path("/")
            for part in raw.split("/"):
                if part in ("", "."):
                    continue
                path = path.parent if part == ".." else path / part
                require(stat.S_ISDIR(path.lstat().st_mode), f"indirect Raven checkout link: {path}")
            require(path == root.path, "Raven checkout link disagrees with prepared output")
        relative = os.stat(".raven", dir_fd=checkout.fd)
        require(directory_identity(relative) == directory_identity(root.info),
                "Raven checkout slot names another directory")


def external_dir(stack, path, checkout, *, missing=False):
    require(not path.is_relative_to(checkout.path) and not checkout.path.is_relative_to(path),
            f"Raven destination overlaps checkout: {path}")
    current = hold_dir(stack, Path(path.anchor))
    for part in path.parts[1:]:
        child = current.path / part
        try:
            info = entry_stat(current, part)
        except FileNotFoundError:
            if missing:
                return None
            raise
        require(stat.S_ISDIR(info.st_mode) and not os.path.samestat(info, checkout.info),
                f"invalid physical Raven destination component: {child}")
        held = hold_dir(stack, child, current)
        require(directory_identity(info) == directory_identity(held.info),
                f"Raven destination component changed: {child}")
        current = held
    return current


@dataclass(frozen=True)
class LocalConfig:
    path: Path
    snapshot: tuple[os.stat_result, str] | None

    @classmethod
    def read(cls, path):
        # A missing component is absence. A dangling link, ENOTDIR or
        # inaccessible component is an error, including on the final leaf.
        for part in (*reversed(path.parents), path):
            try:
                part.lstat()
            except FileNotFoundError:
                return cls(path, None), None
            resolved = part.resolve(strict=True)
            if part != path:
                require(resolved.is_dir(), f"invalid Raven config parent: {part}")
        before = resolved.lstat()
        require(stat.S_ISREG(before.st_mode) and before.st_mode & 0o444,
                f"expected readable Raven config: {path}")
        fd = os.open(resolved, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
        try:
            with os.fdopen(fd, "rb", closefd=False) as stream:
                opened = os.fstat(fd)
                require(identity(before) == identity(opened), f"Raven config changed: {path}")
                raw = stream.read()
                require(len(raw) == opened.st_size and identity(os.fstat(fd)) == identity(opened)
                        and identity(path.stat()) == identity(opened),
                        f"Raven config changed: {path}")
        finally:
            os.close(fd)
        return cls(path, (opened, hashlib.sha256(raw).hexdigest())), raw

    def recheck(self):
        current, _ = self.read(self.path)
        expected = None if self.snapshot is None else (identity(self.snapshot[0]), self.snapshot[1])
        actual = None if current.snapshot is None else (identity(current.snapshot[0]), current.snapshot[1])
        require(actual == expected, f"Raven config changed: {self.path}")

    @staticmethod
    def require_implicit(raw):
        if raw is not None:
            build = tomllib.loads(raw.decode("utf-8")).get("build", {})
            require(isinstance(build, dict), "expected a Raven [build] table")
            require("build-dir" not in build, "local Raven output conflicts with explicit build-dir")


@dataclass(frozen=True)
class Output:
    checkout: HeldDir
    slot: Slot
    root: HeldDir
    local_config: LocalConfig | None

    def recheck(self):
        self.checkout.recheck()
        self.root.protected()
        ancestor = self.root.parent
        while ancestor is not None:
            ancestor.recheck()
            ancestor = ancestor.parent
        self.slot.recheck(self.checkout, self.root)
        if self.local_config is not None:
            self.local_config.recheck()


@dataclass(frozen=True)
class Mode:
    folder: Literal["check", "bin"]
    tool: str


@dataclass(frozen=True)
class Pair:
    parent: HeldDir
    cli: "HeldFile"
    worker: "HeldFile"
    digests: tuple[str, str]

    def inputs(self):
        return tuple(zip((self.cli, self.worker), self.digests))

    def recheck(self):
        self.parent.protected()
        for item, digest in self.inputs():
            require(identity(entry_stat(self.parent, item.path.name)) == identity(item.info)
                    and item.digest() == digest, f"prepared executable changed: {item.path}")


def hold_pair(stack, output, mode):
    parent = hold_dir(stack, output.root.path / mode.folder, output.root)
    parent.protected()
    cli, worker = (HeldFile.open(stack, parent.path / name, parent_fd=parent.fd, executable=True)
                   for name in ("noko", "noko-storage"))
    require(cli.info.st_nlink == worker.info.st_nlink == 1
            and not os.path.samestat(cli.info, worker.info),
            "prepared pair must be distinct files without aliases")
    return Pair(parent, cli, worker, (cli.digest(), worker.digest()))


def recheck(output, evidence, pair):
    output.recheck()
    evidence.protected(private=True)
    if pair is not None:
        pair.recheck()


def private_leaf(stack, parent, prefix, *, transient=False):
    parent.recheck()
    while True:
        name = prefix + secrets.token_hex(12)
        try:
            os.mkdir(name, 0o700, dir_fd=parent.fd)
            break
        except FileExistsError:
            continue
    path = parent.path / name
    info = entry_stat(parent, name)
    if transient:
        def cleanup():
            parent.recheck()
            require(os.path.samestat(entry_stat(parent, name), info),
                    f"owned scratch directory was replaced: {path}")
            shutil.rmtree(name, dir_fd=parent.fd)

        stack.callback(cleanup)
    held = hold_dir(stack, path, parent)
    require(directory_identity(held.info) == directory_identity(info),
            f"private directory changed during creation: {path}")
    held.protected(private=True)
    return held


def new_evidence(stack, output, scope):
    output.recheck()
    return private_leaf(stack, output.root, f"completion-{scope}.")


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
