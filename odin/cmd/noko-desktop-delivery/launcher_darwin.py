"""Darwin arm64 observations for the private foreground launcher."""

from contextlib import ExitStack
import ctypes as c
import errno
import fcntl
import hashlib
import os
import signal
import stat
import struct

FILE_FLAGS = os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK
DIR_FLAGS = FILE_FLAGS | os.O_DIRECTORY
PATH_CAP = 1024
MAX_IMAGE = 512 * 1024 * 1024

_lib = c.CDLL(None, use_errno=True)


def native(name, result, *args):
    fn = getattr(_lib, name)
    fn.restype, fn.argtypes = result, args
    return fn


class Stat(c.Structure):
    # Darwin's 64-bit-inode stat. The padding before the times is native.
    _fields_ = [
        ("device", c.c_int32), ("mode", c.c_uint16), ("links", c.c_uint16),
        ("inode", c.c_uint64), ("uid", c.c_uint32), ("gid", c.c_uint32),
        ("rdev", c.c_int32), ("atime", c.c_int64 * 2), ("mtime", c.c_int64 * 2),
        ("ctime", c.c_int64 * 2), ("birth", c.c_int64 * 2), ("size", c.c_int64),
        ("blocks", c.c_int64), ("blocksize", c.c_int32), ("flags", c.c_uint32),
        ("generation", c.c_uint32), ("spare", c.c_int32), ("qspare", c.c_int64 * 2),
    ]

    def identity(self):
        return struct.pack(">QQ", self.device & 0xffffffff, self.inode)

    def stable(self):
        return (self.identity() + struct.pack(">QIIIIIIqIqIqI", self.size, self.mode,
                self.uid, self.gid, self.links, self.flags, self.generation,
                *self.mtime, *self.ctime, *self.birth))


def sample(fd, leaf=None):
    info = Stat()
    if leaf is None:
        rc = native("fstat", c.c_int, c.c_int, c.POINTER(Stat))(fd, c.byref(info))
    else:
        fstatat = native("fstatat", c.c_int, c.c_int, c.c_char_p, c.POINTER(Stat), c.c_int)
        rc = fstatat(fd, os.fsencode(leaf), c.byref(info), 0x0020)  # AT_SYMLINK_NOFOLLOW
    if rc != 0:
        raise OSError(c.get_errno(), "stat failed")
    return info


def _no_acl(fd):
    acl = native("acl_get_fd_np", c.c_void_p, c.c_int, c.c_int)(fd, 0x100)
    if not acl:
        return c.get_errno() == errno.ENOENT
    entry = c.c_void_p()
    result = native("acl_get_entry", c.c_int, c.c_void_p, c.c_int,
                    c.POINTER(c.c_void_p))(acl, 0, c.byref(entry))
    reason = c.get_errno()
    released = native("acl_free", c.c_int, c.c_void_p)(acl)
    return released == 0 and result == -1 and not entry.value and reason == errno.EINVAL


def private(info, mode, device):
    return (info.mode == mode and info.uid == os.geteuid() and info.device == device and
            info.inode != 0 and info.size >= 0 and info.flags == 0 and
            (stat.S_ISDIR(mode) or info.links == 1))


def checked_node(parent, leaf, fd, mode, device, frozen=None):
    before = sample(parent, leaf)
    held = sample(fd)
    if (not private(held, mode, device) or not private(before, mode, device) or
            held.stable() != before.stable() or not _no_acl(fd) or
            held.stable() != sample(parent, leaf).stable() or held.stable() != sample(fd).stable() or
            (frozen is not None and held.stable() != frozen)):
        raise ValueError("named object lost continuity")
    return held


def open_node(stack, parent, leaf, mode, device):
    before = sample(parent, leaf)
    if not private(before, mode, device):
        raise ValueError("unsafe named object")
    fd = os.open(leaf, DIR_FLAGS if stat.S_ISDIR(mode) else FILE_FLAGS, dir_fd=parent)
    stack.callback(os.close, fd)
    return fd, checked_node(parent, leaf, fd, mode, device, before.stable())


def private_directory(parent, leaf, fd, device, expected):
    # Profile and scratch contents can change while the product is live.
    # Pin the directory object and its protection, not its write times.
    mode = stat.S_IFDIR | 0o700
    for info in (sample(fd), sample(parent, leaf)):
        if info.identity() != expected or not private(info, mode, device):
            raise ValueError("private directory changed")
    if not _no_acl(fd):
        raise ValueError("private directory has an ACL")
    last = sample(parent, leaf)
    if last.identity() != expected or not private(last, mode, device):
        raise ValueError("private directory changed")


def fd_path(fd):
    raw = fcntl.fcntl(fd, 50, bytes(PATH_CAP))  # F_GETPATH
    end = raw.find(b"\0")
    if not 1 < end < PATH_CAP or not raw.startswith(b"/"):
        raise ValueError("invalid descriptor path")
    return raw[:end]


def named_run(path, active):
    raw = os.fsencode(path)
    if raw != fd_path(active):
        raise ValueError("run path changed")
    # The build volume may be mounted above the run. Each component must
    # resolve by its ordinary name, without aliases or symlinks.
    with ExitStack() as stack:
        fd = os.open("/", DIR_FLAGS)
        stack.callback(os.close, fd)
        for leaf in raw.split(b"/")[1:]:
            if not leaf or leaf in (b".", b".."):
                raise ValueError("invalid run path component")
            parent = fd
            fd = os.open(leaf, DIR_FLAGS, dir_fd=parent)
            stack.callback(os.close, fd)
            if sample(fd).identity() != sample(parent, leaf).identity():
                raise ValueError("run ancestry changed")
        held = sample(active)
        if (sample(fd).identity() != held.identity() or not _no_acl(active) or
                not private(held, stat.S_IFDIR | 0o700, held.device)):
            raise ValueError("run root changed")

    with ExitStack() as stack:
        probe = os.open(".", DIR_FLAGS, dir_fd=active)
        stack.callback(os.close, probe)
        try:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            if exc.errno not in (errno.EAGAIN, errno.EWOULDBLOCK):
                raise
        else:
            raise ValueError("run lease is no longer held")


def image_digest(fd, size, tick):
    if not 0 < size <= MAX_IMAGE:
        raise ValueError("image exceeds size limit")
    digest = hashlib.sha256()
    for block in read_file(fd, size, tick):
        digest.update(block)
    return digest.digest()


def read_file(fd, size, tick):
    offset = 0
    while offset < size:
        tick()
        block = os.pread(fd, min(1024 * 1024, size - offset), offset)
        if not block:
            raise ValueError("short pinned read")
        offset += len(block)
        yield block
    if os.pread(fd, 1, offset):
        raise ValueError("long pinned read")


def process(pid):
    if not 1 < pid < 2**31:
        raise ValueError("invalid process ID")
    info = c.create_string_buffer(136)
    pidinfo = native("proc_pidinfo", c.c_int, c.c_int, c.c_int, c.c_uint64, c.c_void_p, c.c_int)
    if pidinfo(pid, 3, 0, info, len(info)) != len(info):
        raise ValueError("process identity unavailable")
    actual, parent, uid = struct.unpack_from("<III", info, 12)
    group, = struct.unpack_from("<I", info, 100)
    seconds, micros = struct.unpack_from("<QQ", info, 120)
    birth = seconds * 1_000_000 + micros
    if actual != pid or uid != os.geteuid() or seconds == 0 or micros >= 1_000_000 or birth >= 2**64:
        raise ValueError("process identity mismatch")
    return parent, group, birth


def process_path(pid):
    path = c.create_string_buffer(4096)  # PROC_PIDPATHINFO_MAXSIZE
    size = native("proc_pidpath", c.c_int, c.c_int, c.c_void_p, c.c_uint32)(pid, path, len(path))
    if not 0 < size < PATH_CAP or len(path.value) != size:
        raise ValueError("process path unavailable")
    return path.value


def group_gone(pid):
    try:
        os.killpg(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


def profile_unlocked(home_fd):
    """Probe both profile lock names under the caller's exclusive run custody."""
    with ExitStack() as stack:
        device = sample(home_fd).device
        directory = stat.S_IFDIR | 0o700
        lock = stat.S_IFREG | 0o600
        directories, locks, absent = [], [], []

        def observe(parent, leaf, mode, path):
            try:
                before = sample(parent, leaf)
            except FileNotFoundError:
                absent.append((parent, leaf, path))
                return None
            fd, held = open_node(stack, parent, leaf, mode, device)
            if held.stable() != before.stable():
                raise ValueError(f"profile object changed while opening: {path}")
            if mode == directory:
                directories.append((parent, leaf, fd, held.identity()))
            else:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError as exc:
                    raise BlockingIOError(exc.errno, f"profile lock is held: {path}") from exc
                locks.append((parent, leaf, fd, held.stable()))
            return fd

        noko_fd = observe(home_fd, ".noko", directory, ".noko")
        if noko_fd is not None:
            app_fd = observe(noko_fd, "nokoapp", directory, ".noko/nokoapp")
            if app_fd is not None:
                observe(app_fd, "app.lock", lock, ".noko/nokoapp/app.lock")
                run_fd = observe(app_fd, "run", directory, ".noko/nokoapp/run")
                if run_fd is not None:
                    observe(run_fd, "app.lock", lock, ".noko/nokoapp/run/app.lock")

        for parent, leaf, fd, frozen in locks:
            checked_node(parent, leaf, fd, lock, device, frozen)
        for parent, leaf, path in absent:
            try:
                sample(parent, leaf)
            except FileNotFoundError:
                continue
            raise ValueError(f"profile object appeared during probe: {path}")
        for parent, leaf, fd, expected in directories:
            private_directory(parent, leaf, fd, device, expected)


def spawn_product(session, path, env, mappings, cwd):
    """Install only 0..6, even if the embedding owner has inheritable FDs."""
    def checked(rc):
        if rc != 0:
            raise OSError(rc, "product spawn setup or cleanup failed")

    ptr, integer, void = c.POINTER(c.c_void_p), c.c_int, c.c_void_p
    actions, attrs = void(), void()
    with ExitStack() as stack:
        for prefix, handle in (("posix_spawn_file_actions", actions), ("posix_spawnattr", attrs)):
            checked(native(prefix + "_init", integer, ptr)(c.byref(handle)))
            destroy = native(prefix + "_destroy", integer, ptr)
            stack.callback(lambda fn=destroy, h=handle: checked(fn(c.byref(h))))
        checked(native("posix_spawnattr_setflags", integer, ptr, c.c_short)(
            c.byref(attrs), 0x4000 | 0x0002 | 0x0004 | 0x0008))
        checked(native("posix_spawnattr_setpgroup", integer, ptr, integer)(c.byref(attrs), 0))
        empty, defaults = c.c_uint32(), c.c_uint32()
        sigset = c.POINTER(c.c_uint32)
        add_signal = native("sigaddset", integer, sigset, integer)
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGPIPE):
            if add_signal(c.byref(defaults), sig) != 0:
                raise OSError(c.get_errno(), "product signal setup failed")
        checked(native("posix_spawnattr_setsigmask", integer, ptr, sigset)(
            c.byref(attrs), c.byref(empty)))
        checked(native("posix_spawnattr_setsigdefault", integer, ptr, sigset)(
            c.byref(attrs), c.byref(defaults)))
        addclose = native("posix_spawn_file_actions_addclose", integer, ptr, integer)
        cwd_copy = fcntl.fcntl(cwd, fcntl.F_DUPFD_CLOEXEC, 20)
        stack.callback(os.close, cwd_copy)
        checked(native("posix_spawn_file_actions_addfchdir_np", integer, ptr, integer)(
            c.byref(actions), cwd_copy))
        checked(addclose(c.byref(actions), cwd_copy))
        dup2 = native("posix_spawn_file_actions_adddup2", integer, ptr, integer, integer)
        for source, destination in mappings:
            copy = fcntl.fcntl(source, fcntl.F_DUPFD_CLOEXEC, 20)
            stack.callback(os.close, copy)
            checked(dup2(c.byref(actions), copy, destination))
            checked(addclose(c.byref(actions), copy))
        argv = (c.c_char_p * 2)(path, None)
        values = [os.fsencode(key + "=" + value) for key, value in env.items()]
        envp = (c.c_char_p * (len(values) + 1))(*values, None)
        spawn = native("posix_spawn", integer, c.POINTER(integer), c.c_char_p, ptr, ptr,
                       c.POINTER(c.c_char_p), c.POINTER(c.c_char_p))
        pid = integer()
        checked(spawn(c.byref(pid), path, c.byref(actions), c.byref(attrs), argv, envp))
        # Publish custody before fallible action destruction and descriptor close.
        session.pid = pid.value
