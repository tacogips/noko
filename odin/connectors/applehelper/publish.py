"""Filesystem custody for a single Apple helper installation attempt."""

import ctypes
import errno
import os
import secrets
import shutil
import stat
from contextlib import ExitStack

APP = "NokoAppleNotifier.app"
EXE = "NokoAppleNotifier"
DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC | os.O_NOFOLLOW
FILE = os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC | os.O_NOFOLLOW
BAD_MODE = stat.S_IWGRP | stat.S_IWOTH | stat.S_ISUID | stat.S_ISGID
RENAME_EXCL = 0x00000004


class Refused(Exception):
    """An error whose message is safe to show to the operator."""


def require(condition, message):
    if not condition:
        raise Refused(message)


def identity(info):
    return info.st_dev, info.st_ino


def safe(info):
    return info.st_uid in (0, os.geteuid()) and not info.st_mode & BAD_MODE


def components(path, allow_app=False):
    require(path.startswith("/") and len(os.fsencode(path)) <= 1023
            and not any(ord(char) < 32 or ord(char) == 127 for char in path),
            "unsafe absolute path")
    names = path[1:].split("/")
    require(all(name and name not in (".", "..")
                and (allow_app or not name.casefold().endswith(".app")) for name in names),
            "unsafe path component")
    return names


class Entry:
    """An open entry and the name by which its parent must still reach it."""

    def __init__(self, handles, parent, name, directory=False, executable=False):
        self.parent = parent
        self.name = name
        self.directory = directory
        self.executable = executable
        self.fd = os.open(name, DIR if directory else FILE, dir_fd=parent)
        handles.callback(os.close, self.fd)
        self.pinned = identity(os.fstat(self.fd))
        self.check()

    def check(self):
        current = os.fstat(self.fd)
        named = os.stat(self.name, dir_fd=self.parent, follow_symlinks=False)
        require(identity(current) == identity(named) == self.pinned and safe(current),
                "an installation entry changed or is unsafe")
        if self.directory:
            require(stat.S_ISDIR(current.st_mode), "expected a directory")
        else:
            require(stat.S_ISREG(current.st_mode) and current.st_nlink == 1,
                    "expected a single-link regular file")
            if self.executable:
                require(current.st_mode & stat.S_IXUSR, "expected an executable")
        return current


class DirectoryPath:
    def __init__(self, handles, path, allow_app=False):
        names = components(path, allow_app)
        self.entries = [Entry(handles, None, "/", directory=True)]
        for name in names:
            self.entries.append(Entry(handles, self.fd, name, directory=True))

    @property
    def fd(self):
        return self.entries[-1].fd

    def check(self):
        for entry in self.entries:
            info = entry.check()
        return info


def read_file(entry, limit):
    info = entry.check()
    require(info.st_size <= limit, "a source file exceeds its size limit")
    remaining = info.st_size
    result = bytearray()
    while remaining:
        data = os.read(entry.fd, min(remaining, 65536))
        require(data, "a source file was truncated")
        result.extend(data)
        remaining -= len(data)
    require(not os.read(entry.fd, 1) and fingerprint(info) == fingerprint(entry.check()),
            "a source file changed while being read")
    return bytes(result)


def write_file(parent, name, data):
    with ExitStack() as handles:
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC | os.O_NOFOLLOW,
                     0o644, dir_fd=parent)
        handles.callback(os.close, fd)
        remaining = memoryview(data)
        while remaining:
            written = os.write(fd, remaining)
            require(written > 0, "could not write bundle metadata")
            remaining = remaining[written:]


def fingerprint(info):
    return identity(info), info.st_mode, info.st_uid, info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def bundle_tree(bundle, checkpoint, sync=False):
    """Return a bounded identity snapshot. Only the root is renamed."""
    entries = {}

    def visit(directory, prefix, depth):
        checkpoint()
        require(depth <= 12, "bundle exceeds the allowed depth")
        with os.scandir(directory.fd) as children:
            for child in children:
                name = child.name
                path = (*prefix, name)
                require(len(entries) < 1024, "bundle has too many entries")
                listed = child.stat(follow_symlinks=False)
                is_dir = stat.S_ISDIR(listed.st_mode)
                require(safe(listed) and (is_dir or stat.S_ISREG(listed.st_mode) and listed.st_nlink == 1),
                        "unsafe bundle entry")
                with ExitStack() as handles:
                    entry = Entry(handles, directory.fd, name, directory=is_dir)
                    opened = entry.check()
                    require(fingerprint(opened) == fingerprint(listed), "bundle changed while inspecting it")
                    entries[path] = fingerprint(opened)
                    if is_dir:
                        visit(entry, path, depth + 1)
                    elif sync:
                        os.fsync(entry.fd)
                    require(fingerprint(entry.check()) == entries[path], "bundle changed while inspecting it")
        directory.check()
        if sync:
            os.fsync(directory.fd)

    root = bundle.check()
    entries[()] = identity(root), root.st_mode, root.st_uid
    visit(bundle, (), 0)
    return entries


def exclusive_rename():
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    rename = libc.renameatx_np
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    return rename


class Attempt:
    def __init__(self, bin_path, rename):
        self.bin = bin_path
        self.rename = rename
        self.name = None
        self.work = None
        self.staging = {}
        self.uncertain = False
        self.published = False

    def check_bin(self):
        info = self.bin.check()
        require(info.st_uid == os.geteuid() and info.st_mode & 0o300 == 0o300,
                "bin directory must be owner controlled and writable")

    def check_absent(self):
        try:
            os.stat(APP, dir_fd=self.bin.fd, follow_symlinks=False)
        except FileNotFoundError:
            return
        raise Refused("helper destination already exists")

    def create(self, handles):
        require(shutil.rmtree.avoids_symlink_attacks, "descriptor-relative cleanup is unavailable")
        self.name = ".noko-apple-install-" + secrets.token_hex(16)
        os.mkdir(self.name, 0o700, dir_fd=self.bin.fd)
        self.work = Entry(handles, self.bin.fd, self.name, directory=True)
        self.check_work()
        for name in (APP, "tools"):
            os.mkdir(name, 0o700, dir_fd=self.work.fd)
            self.staging[name] = Entry(handles, self.work.fd, name, directory=True)
        return self.staging[APP]

    def check_work(self):
        self.check_bin()
        info = self.work.check()
        require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700
                and info.st_dev == os.fstat(self.bin.fd).st_dev, "unsafe private workspace")

    def publish(self):
        self.check_work()
        self.staging[APP].check()
        leaf = os.fsencode(APP)
        self.uncertain = True
        ctypes.set_errno(0)
        if self.rename(self.work.fd, leaf, self.bin.fd, leaf, RENAME_EXCL) != 0:
            error = ctypes.get_errno()
            if error == errno.EEXIST:
                self.uncertain = False
                raise Refused("helper destination already exists")
            if error in (errno.ENOTSUP, errno.ENOSYS, errno.EXDEV, errno.EINVAL):
                self.uncertain = False
                raise Refused("exclusive publication is unavailable on this filesystem")
            raise Refused("exclusive publication result is uncertain")
        self.published = True
        os.fsync(self.work.fd)
        os.fsync(self.bin.fd)

    def cleanup(self):
        if self.work is None or (self.uncertain and not self.published):
            return
        self.check_work()
        for name, entry in self.staging.items():
            if self.published and name == APP:
                continue
            entry.check()
            shutil.rmtree(name, dir_fd=self.work.fd)
        self.check_work()
        os.rmdir(self.name, dir_fd=self.bin.fd)
        os.fsync(self.bin.fd)
