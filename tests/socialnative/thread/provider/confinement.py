"""Private Darwin launch and pipe handling for the Threads provider fixture."""

import fcntl
import json
import os
from pathlib import Path
import pwd
from selectors import DefaultSelector, EVENT_READ, EVENT_WRITE
import stat
import subprocess
import sys
import time

SEATBELT = Path("/usr/bin/sandbox-exec")
LIMIT = 20
OUTPUT_LIMIT = 16 * 1024
SERVICES = (
    "com.apple.mDNSResponder", "com.apple.mDNSResponderHelper", "com.apple.networkd",
    "com.apple.securityd", "com.apple.securityd.xpc", "com.apple.secd",
)


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def protected_paths():
    login = Path(pwd.getpwuid(os.geteuid()).pw_dir).resolve(strict=True)
    paths = (login / ".noko", login / "Library/Keychains", Path("/Library/Keychains"))
    return tuple(dict.fromkeys((*paths, *(path.resolve() for path in paths))))


def within(path, root):
    return path == root or root in path.parents


def owned_directory(path):
    require(path.is_absolute() and path.resolve(strict=True) == path, "noncanonical fixture directory")
    info = path.stat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid() and
            stat.S_IMODE(info.st_mode) == 0o700, "fixture directory must be owned and mode 0700")
    return path


def private_directory(path):
    owned_directory(path)
    require(not any(within(path, protected) or within(protected, path)
                    for protected in protected_paths()), "fixture directory overlaps protected storage")
    return path


def identity(path, *, executable=False):
    require(path.is_absolute() and path.resolve(strict=True) == path, "noncanonical fixture input")
    info = path.stat()
    require(stat.S_ISREG(info.st_mode) and (not executable or os.access(path, os.X_OK)),
            "invalid fixture input")
    return info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def port_number(port):
    require(type(port) is int and 1 <= port <= 65535, "invalid fixture port")
    return port


def profile(root, *, listener=False, port=None):
    require(not listener or port is None, "listener cannot take a driver port")
    if port is not None:
        port_number(port)
    private_directory(root)
    rules = ["(version 1)", "(allow default)", "(deny network*)"]
    for path in protected_paths():
        rules.append(f"(deny file-read* file-write* (subpath {json.dumps(str(path))}))")
    for service in SERVICES:
        rules.append(f"(deny mach-lookup (global-name {json.dumps(service)}))")
    rules += ["(deny file-write*)", f"(allow file-write* (subpath {json.dumps(str(root))}))"]
    if listener:
        rules += ['(allow network-bind (local tcp "localhost:*"))',
                  '(allow network-inbound (local tcp "localhost:*"))',
                  '(allow network-outbound (remote tcp "localhost:*"))']
    elif port is not None:
        rules.append(f'(allow network-outbound (remote tcp "localhost:{port}"))')
    return "\n".join(rules)


def clean_env(home, tmp):
    return {
        "PATH": "/usr/bin:/bin", "LC_ALL": "C", "NO_COLOR": "1", "OTEL_SDK_DISABLED": "true",
        "HOME": str(home), "TMPDIR": str(tmp), "TMP": str(tmp), "TEMP": str(tmp),
        "XDG_CONFIG_HOME": str(home / ".config"), "XDG_DATA_HOME": str(home / ".local/share"),
        "XDG_STATE_HOME": str(home / ".local/state"), "XDG_CACHE_HOME": str(home / ".cache"),
    }


def isolated_python():
    require(sys.flags.isolated and sys.flags.dont_write_bytecode and not sys.flags.optimize,
            "fixture requires pinned Python -IB with assertions enabled")


class Pipes:
    """Own anonymous descriptors until the corresponding barrier ends."""

    def __init__(self):
        self.open = set()

    def pair(self):
        read, write = os.pipe()
        self.open.update((read, write))
        os.set_blocking(read, False)
        os.set_blocking(write, False)
        return read, write

    def close(self, fd):
        self.open.remove(fd)
        os.close(fd)

    def close_all(self):
        failed = False
        for fd in tuple(self.open):
            try:
                self.close(fd)
            except OSError:
                failed = True
        require(not failed, "fixture pipe close failed")


def listener_ends(args, count):
    require(len(args) == 2 * count, "invalid listener descriptor count")
    fds = []
    pipes = set()
    for index, arg in enumerate(args):
        require(0 < len(arg) <= 10 and arg.isascii() and arg.isdecimal(),
                "invalid listener descriptor number")
        fd = int(arg)
        require(fd > 2 and str(fd) == arg and fd not in fds, "duplicate or reserved listener descriptor")
        info = os.fstat(fd)
        access = fcntl.fcntl(fd, fcntl.F_GETFL)
        require(stat.S_ISFIFO(info.st_mode) and
                (access & os.O_ACCMODE) == (os.O_RDONLY if index % 2 else os.O_WRONLY),
                "invalid listener pipe direction")
        # Some Darwin versions do not expose pipe inode identities.
        if info.st_ino:
            pipe = info.st_dev, info.st_ino
            require(pipe not in pipes, "duplicate listener pipe")
            pipes.add(pipe)
        fds.append(fd)
    return tuple(zip(fds[::2], fds[1::2]))


def remaining(deadline):
    left = deadline - time.monotonic()
    require(left > 0, "fixture deadline expired")
    return left


def wait_fd(fd, events, deadline, watch=None):
    with DefaultSelector() as selector:
        selector.register(fd, events)
        while True:
            left = remaining(deadline)
            if watch is not None:
                watch()
            try:
                if selector.select(min(left, 0.05)):
                    return
            except InterruptedError:
                continue


def read_exact(fd, size, deadline, watch=None):
    data = bytearray()
    while True:
        wait_fd(fd, EVENT_READ, deadline, watch)
        try:
            block = os.read(fd, size + 1 - len(data))
        except (BlockingIOError, InterruptedError):
            continue
        if not block:
            require(len(data) == size, "short fixture pipe message")
            return bytes(data)
        data.extend(block)
        require(len(data) <= size, "extra fixture pipe bytes")


def write_exact(fd, data, deadline, watch=None):
    while data:
        wait_fd(fd, EVENT_WRITE, deadline, watch)
        try:
            count = os.write(fd, data)
        except (BlockingIOError, InterruptedError):
            continue
        require(count > 0, "fixture pipe write made no progress")
        data = data[count:]


def spawn(binary, args, cwd, *, listener=False, port=None, fds=()):
    policy = profile(cwd, listener=listener, port=port)
    return subprocess.Popen(
        [SEATBELT, "-p", policy, binary, *map(str, args)],
        cwd=cwd, env=clean_env(cwd, cwd), stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, close_fds=True, pass_fds=fds,
    )


def capture(child, deadline, watch, *, limit=OUTPUT_LIMIT):
    """Drain both streams under one deadline and retain at most limit bytes each."""
    output = {}
    with DefaultSelector() as selector:
        for stream in (child.stdout, child.stderr):
            os.set_blocking(stream.fileno(), False)
            output[stream] = bytearray()
            selector.register(stream, EVENT_READ)
        while selector.get_map() or child.poll() is None:
            left = remaining(deadline)
            watch()
            if not selector.get_map():
                time.sleep(min(left, 0.05))
                continue
            for key, _ in selector.select(min(left, 0.05)):
                data = output[key.fileobj]
                try:
                    block = os.read(key.fd, min(4096, limit + 1 - len(data)))
                except (BlockingIOError, InterruptedError):
                    continue
                if not block:
                    selector.unregister(key.fileobj)
                    continue
                data.extend(block)
                require(len(data) <= limit, "fixture child output exceeded limit")
    watch()
    return bytes(output[child.stdout]), bytes(output[child.stderr])


def stop(child, grace):
    """Reap a child, permitting the listener to finish after its pipes close."""
    try:
        try:
            child.wait(timeout=grace)
        except subprocess.TimeoutExpired:
            child.terminate()
            try:
                child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
    finally:
        close_output(child)


def close_output(child):
    try:
        child.stdout.close()
    finally:
        child.stderr.close()
