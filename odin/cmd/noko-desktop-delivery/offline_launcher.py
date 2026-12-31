"""Foreground owner for a private, offline desktop delivery run."""

import argparse
from contextlib import ExitStack
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import socket
import stat
import struct
import sys
import tempfile
import time

MAGIC = b"NOKODLV1"
FRAME_BYTES = 474
MAX_RECORD = 256 * 1024
MAX_ICON = 16 * 1024 * 1024
MAX_CONTROL = 6 * MAX_RECORD + 1024
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NONBLOCK
SOKO_REVISION = b"10d55f2f41fc92ea4d7319364c2d5d9b7e1368f5"
HEX = re.compile(r"[0-9a-f]+")
LEAF = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,254}")


def checked_hex(text, size):
    if not isinstance(text, str) or len(text) != 2 * size or not HEX.fullmatch(text):
        raise ValueError("invalid hexadecimal field")
    raw = bytes.fromhex(text)
    if not any(raw):
        raise ValueError("empty identifier")
    return raw


def pin_bytes(text):
    if not isinstance(text, str):
        raise ValueError("invalid pin")
    generation, separator, digest = text.partition(":")
    if not separator:
        raise ValueError("invalid pin")
    return checked_hex(generation, 16) + checked_hex(digest, 32)


def identity(fd):
    st = os.fstat(fd)
    return struct.pack(">QQ", st.st_dev & 0xFFFFFFFF, st.st_ino)


def clock_ns():
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)


def fresh_id():
    while True:
        value = secrets.token_bytes(16)
        if any(value):
            return value


def recv_exact(channel, size):
    data = bytearray()
    while len(data) < size:
        block = channel.recv(size - len(data))
        if not block:
            break
        data.extend(block)
    return bytes(data)


class OfflineRun:
    """The caller is the trusted owner of every process and file in this run.

    Keep this object alive across the foreground command invocations. Each
    invocation gets a separate channel and nonce. Scope includes the exact
    command, input identities, review and compatibility assertion.
    """

    def __init__(self, command, build_root):
        if sys.platform != "darwin" or os.uname().machine != "arm64":
            raise ValueError("desktop delivery requires Darwin arm64")
        self.command = Path(command).resolve(strict=True)
        base = Path(build_root).resolve(strict=True)
        st = base.stat()
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) != 0o700:
            raise ValueError("build root must be a private owner directory")
        self.path = Path(tempfile.mkdtemp(prefix="run.", dir=base))
        self.caller, self.run = fresh_id(), fresh_id()
        self.handles = ExitStack()
        self.build_frame = bytes(186)
        self.build_fds = ()
        self.icon_digest = bytes(32)
        self._in_flight = False
        self._issued = 0
        self._consumed = 0
        try:
            self.run_fd = self._open(self.path)
            fcntl.flock(self.run_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for name in ("workspace", "install", "home", "scratch", "config", "data", "state", "cache"):
                (self.path / name).mkdir(mode=0o700)
            self.workspace_fd = self._open(self.path / "workspace")
            self.install_fd = self._open(self.path / "install")
            self.env = {
                "HOME": str(self.path / "home"), "TMPDIR": str(self.path / "scratch"),
                "XDG_CONFIG_HOME": str(self.path / "config"), "XDG_DATA_HOME": str(self.path / "data"),
                "XDG_STATE_HOME": str(self.path / "state"), "XDG_CACHE_HOME": str(self.path / "cache"),
                "LC_ALL": "C", "PATH": "",
            }
            self.env.update(TMP=self.env["TMPDIR"], TEMP=self.env["TMPDIR"])
        except BaseException:
            self.handles.close()
            raise

    def _open(self, path, stack=None):
        fd = os.open(path, DIR_FLAGS)
        owner = self.handles if stack is None else stack
        owner.callback(os.close, fd)
        st = os.fstat(fd)
        if st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) != 0o700:
            raise ValueError("launcher directories require private ownership and mode")
        return fd

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, traceback):
        self.handles.close()

    def configure_build(self, source, toolchain, source_digest, toolchain_digest, revision,
                        *, minimum_build_number=1, release=False, fixture_versions=False):
        if self.build_fds:
            raise ValueError("build inputs already pinned")
        checked_hex(revision, 20)
        if type(minimum_build_number) is not int or not 1 <= minimum_build_number < 2**64:
            raise ValueError("invalid minimum build number")
        if release and fixture_versions:
            raise ValueError("fixture versions require check mode")
        src, tool = Path(source), Path(toolchain)
        pinned_paths = [path.resolve(strict=True) for path in (src, tool, self.path)]
        for i, path in enumerate(pinned_paths):
            if any(path == other or path in other.parents or other in path.parents
                   for other in pinned_paths[:i]):
                raise ValueError("build inputs and run must be disjoint")
        with ExitStack() as opening:
            src_fd, tool_fd = self._open(src, opening), self._open(tool, opening)
            frame = (identity(src_fd) + identity(tool_fd) +
                     checked_hex(source_digest, 32) + checked_hex(toolchain_digest, 32) +
                     revision.encode("ascii") + SOKO_REVISION +
                     struct.pack(">QBB", minimum_build_number, 2 if release else 1, fixture_versions))
            self.build_fds = (src_fd, tool_fd)
            self.build_frame = frame
            self.handles.enter_context(opening.pop_all())

    def put_input(self, leaf, data):
        if not isinstance(leaf, str) or not LEAF.fullmatch(leaf):
            raise ValueError("invalid workspace leaf")
        limit = MAX_ICON if leaf == "NokoAppIcon.icns" else MAX_RECORD
        if not isinstance(data, bytes) or not 0 < len(data) <= limit:
            raise ValueError("workspace input exceeds size limit")
        fd = os.open(leaf, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600,
                     dir_fd=self.workspace_fd)
        with os.fdopen(fd, "wb") as file:
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
        os.fsync(self.workspace_fd)

    def review_icon(self, data, reviewed_digest):
        digest = checked_hex(reviewed_digest, 32)
        if not 0 < len(data) <= MAX_ICON or hashlib.sha256(data).digest() != digest:
            raise ValueError("reviewed icon digest mismatch")
        self.put_input("NokoAppIcon.icns", data)
        self.icon_digest = digest

    def invoke(self, args, *, authorize=False, compatible=None, dry_setting=None):
        if self._in_flight:
            raise ValueError("launcher already owns a running child")
        if (not isinstance(args, (tuple, list)) or len(args) > 7 or
                any(not isinstance(arg, str) or "\0" in arg or len(arg.encode()) > 512 for arg in args)):
            raise ValueError("invalid command arguments")
        if type(authorize) is not bool:
            raise ValueError("explicit authorization must be boolean")
        verb = args[0] if args else ""
        if authorize and verb not in ("build", "stage") and not (
                verb in ("install", "rollback", "recover", "uninstall") and "--apply" in args):
            raise ValueError("authorization requires a write request")
        nonce = bytes(16)
        if authorize:
            if self._issued == 2**64 - 1:
                raise ValueError("launcher grant sequence exhausted")
            self._issued += 1
            nonce = self.run[:8] + struct.pack(">Q", self._issued)
        transaction = (checked_hex(args[args.index("--transaction") + 1], 16)
                       if authorize and verb == "recover" else fresh_id() if authorize else bytes(16))
        pair = bytes(96)
        if compatible is not None:
            if verb != "install" or not isinstance(compatible, (tuple, list)) or len(compatible) != 2:
                raise ValueError("compatibility evidence requires an install and two pins")
            pair = pin_bytes(compatible[0]) + pin_bytes(compatible[1])
        argv_hash = hashlib.sha256(b"".join(os.fsencode(arg) + b"\0" for arg in args)).digest()
        deadline = clock_ns() + 600_000_000_000
        frame = (MAGIC + identity(self.run_fd) + identity(self.workspace_fd) + identity(self.install_fd)
                 + self.caller + self.run + nonce + transaction + struct.pack(">Q", deadline)
                 + argv_hash + pair + self.icon_digest + self.build_frame)
        if len(frame) != FRAME_BYTES:
            raise ValueError("invalid launcher frame")
        env = dict(self.env)
        if dry_setting is not None:
            if not isinstance(dry_setting, str) or len(dry_setting) > 32 or "\0" in dry_setting:
                raise ValueError("invalid dry-run setting")
            env["NOKO_PACKAGING_DRY_RUN"] = dry_setting
        self._in_flight = True
        try:
            return self._spawn(args, env, frame, nonce, deadline)
        finally:
            self._in_flight = False

    def _spawn(self, args, env, frame, nonce, deadline):
        scratch = self.path / "scratch"
        with ExitStack() as stack:
            parent, child = socket.socketpair()
            stack.enter_context(parent)
            stack.enter_context(child)
            output = stack.enter_context(tempfile.TemporaryFile(dir=scratch))
            diagnostics = stack.enter_context(tempfile.TemporaryFile(dir=scratch))
            devnull = os.open(os.devnull, os.O_RDONLY | os.O_CLOEXEC)
            stack.callback(os.close, devnull)
            mappings = [
                (devnull, 0), (output.fileno(), 1), (diagnostics.fileno(), 2),
                (self.workspace_fd, 3), (self.install_fd, 4), (child.fileno(), 5), (self.run_fd, 6),
            ]
            if self.build_fds and args and args[0] == "build":
                mappings += list(zip(self.build_fds, (7, 8)))
            actions = []
            # The sources sit above all protocol destinations. Python keeps
            # unrelated descriptors non-inheritable.
            with ExitStack() as copies:
                for source, destination in mappings:
                    owned = fcntl.fcntl(source, fcntl.F_DUPFD_CLOEXEC, 20)
                    copies.callback(os.close, owned)
                    actions.append((os.POSIX_SPAWN_DUP2, owned, destination))
                pid = os.posix_spawn(self.command, [str(self.command), *args], env, file_actions=actions)
            child.close()
            try:
                try:
                    parent.sendall(frame)
                    challenge = recv_exact(parent, 16)
                    if challenge:
                        serial = int.from_bytes(challenge[8:], "big")
                        accept = (len(challenge) == 16 and self._consumed < serial == self._issued and
                                  secrets.compare_digest(challenge, nonce) and clock_ns() < deadline)
                        if accept:
                            self._consumed = serial
                        parent.sendall(b"\x01" if accept else b"\x00")
                        # Keep cancellation and custody intact until the child
                        # closes the channel. No second challenge is admitted.
                        if not parent.recv(1) == b"":
                            parent.shutdown(socket.SHUT_RDWR)
                except (BrokenPipeError, ConnectionResetError):
                    pass
            finally:
                try:
                    parent.close()
                finally:
                    _, wait = os.waitpid(pid, 0)
            output.seek(0)
            diagnostics.seek(0)
            stdout, stderr = output.read(MAX_RECORD + 1), diagnostics.read(8193)
            if len(stdout) > MAX_RECORD or len(stderr) > 8192:
                raise ValueError("delivery output exceeds limits")
            return os.waitstatus_to_exitcode(wait), stdout, stderr


def control(run, request):
    if not isinstance(request, dict):
        raise ValueError("control request must be an object")
    if set(request) == {"signing", "text"} and request["signing"] != "NokoAppIcon.icns":
        run.put_input(request["signing"], request["text"].encode("utf-8"))
        return {"status": "input-ready"}
    if "args" in request and set(request) <= {"args", "authorize", "compatible", "dry_setting"}:
        code, output, diagnostics = run.invoke(**request)
        return {"exit": code, "output": output.decode("utf-8"), "diagnostics": diagnostics.decode("utf-8")}
    raise ValueError("unknown launcher control")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--command", type=Path, required=True)
    cli.add_argument("--build-root", type=Path, required=True)
    cli.add_argument("--source", type=Path)
    cli.add_argument("--toolchain", type=Path)
    cli.add_argument("--source-digest")
    cli.add_argument("--toolchain-digest")
    cli.add_argument("--revision")
    cli.add_argument("--icon", type=Path)
    cli.add_argument("--icon-digest")
    cli.add_argument("--fixture-versions", action="store_true")
    args = cli.parse_args()

    with OfflineRun(args.command, args.build_root) as run:
        print(json.dumps({"run": str(run.path)}), flush=True)
        build_fields = (args.source, args.toolchain, args.source_digest, args.toolchain_digest, args.revision)
        if any(build_fields):
            if not all(build_fields):
                cli.error("build requires all source and toolchain inputs")
            run.configure_build(*build_fields, fixture_versions=args.fixture_versions)
        if bool(args.icon) != bool(args.icon_digest):
            cli.error("the reviewed icon and digest must be supplied together")
        if args.icon:
            with args.icon.open("rb") as file:
                run.review_icon(file.read(MAX_ICON + 1), args.icon_digest)
        while line := sys.stdin.buffer.readline(MAX_CONTROL + 1):
            if len(line) > MAX_CONTROL:
                raise SystemExit("launcher control exceeds size limit")
            try:
                reply = control(run, json.loads(line))
            except (ValueError, OSError, IndexError, AttributeError):
                reply = {"status": "refused"}
            print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    main()
