"""Foreground owner for a private, offline desktop delivery run."""

import argparse
from contextlib import ExitStack
import fcntl
from functools import wraps
import hashlib
import json
import os
from pathlib import Path
import re
import select
import secrets
import signal
import socket
import stat
import struct
import sys
import tempfile
import threading
import time

import launcher_darwin as darwin
from launcher_receipt import (
    MAX_RECORD, MUTATIONS, Receipt, State, Transition, checked_hex,
    command_receipt, decode_json, pin_bytes,
)
from launcher_session import POLL_NS, STOP_NS, Clock, Product

MAGIC = b"NOKODLV1"
FRAME_BYTES = 474
MAX_ICON = 16 * 1024 * 1024
MAX_CONTROL = 6 * MAX_RECORD + 1024
DIR_FLAGS = darwin.DIR_FLAGS
SOKO_REVISION = b"2596ef557673c1391ce557dfe8f5ee01d1c991be"
LEAF = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,254}")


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


def exclusive(operation):
    @wraps(operation)
    def call(self, *args, **kwargs):
        if not self._operation.acquire(blocking=False):
            raise ValueError("launcher already owns an operation")
        try:
            if self._closed:
                raise ValueError("launcher is closed")
            return operation(self, *args, **kwargs)
        finally:
            self._operation.release()
    return call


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
        self._operation = threading.RLock()
        self._stop_requested = False
        self._product = None
        self._fenced = False
        self._idle_drift = False
        self._pending = None
        self._closed = False
        try:
            self.run_fd = self._open(self.path)
            fcntl.flock(self.run_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for name in ("workspace", "install", "home", "scratch", "config", "data", "state", "cache"):
                (self.path / name).mkdir(mode=0o700)
            self.workspace_fd = self._open(self.path / "workspace")
            self.install_fd = self._open(self.path / "install")
            self._dir_fds = {"run": self.run_fd, "workspace": self.workspace_fd,
                             "install": self.install_fd}
            for name in ("home", "scratch", "config", "data", "state", "cache"):
                self._dir_fds[name] = self._open(self.path / name)
            self._root_ids = {name: identity(fd) for name, fd in self._dir_fds.items()}
            self._receipt = Receipt(State(self._root_ids["install"], 0))
            self._product_env = {
                "HOME": str(self.path / "home"), "TMPDIR": str(self.path / "scratch"),
                "XDG_CONFIG_HOME": str(self.path / "config"), "XDG_DATA_HOME": str(self.path / "data"),
                "XDG_STATE_HOME": str(self.path / "state"), "XDG_CACHE_HOME": str(self.path / "cache"),
                "LC_ALL": "C", "PATH": "",
            }
            self._product_env.update(TMP=self._product_env["TMPDIR"], TEMP=self._product_env["TMPDIR"])
            self.env = dict(self._product_env)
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
        self.request_stop()
        with self._operation:
            # Never drop the lease while an owned product can still run.
            while self._product is not None:
                if self._physically_joined(self._product):
                    self._release_product()
                else:
                    time.sleep(POLL_NS / 1_000_000_000)
            self._closed = True
            self.handles.close()

    @exclusive
    def configure_build(self, source, toolchain, source_digest, toolchain_digest, revision,
                        *, minimum_build_number=1, release=False, fixture_versions=False):
        self._allow_inputs()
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

    @exclusive
    def put_input(self, leaf, data):
        self._allow_inputs()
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

    @exclusive
    def review_icon(self, data, reviewed_digest):
        digest = checked_hex(reviewed_digest, 32)
        if not 0 < len(data) <= MAX_ICON or hashlib.sha256(data).digest() != digest:
            raise ValueError("reviewed icon digest mismatch")
        self.put_input("NokoAppIcon.icns", data)
        self.icon_digest = digest

    def _allow_inputs(self):
        if self._in_flight or self._product is not None or self._fenced or self._idle_drift:
            raise ValueError("launcher custody blocks input changes")

    def _roots_current(self):
        darwin.named_run(self.path, self.run_fd)
        device = darwin.sample(self.run_fd).device
        for name, fd in self._dir_fds.items():
            if name != "run":
                darwin.private_directory(self.run_fd, name, fd, device, self._root_ids[name])
                if darwin.fd_path(fd) != os.fsencode(self.path / name):
                    raise ValueError("private directory path changed")
        if identity(self.run_fd) != self._root_ids["run"]:
            raise ValueError("private run identity changed")

    def _status(self):
        self._roots_current()
        result = self._invoke(["status"], strict_status=True)
        receipt = command_receipt(result, "status", self._root_ids["install"])
        self._roots_current()
        return receipt

    def _check_retained_status(self):
        try:
            if self._status() != self._receipt:
                raise ValueError("installed receipt differs from retained review")
        except (OSError, ValueError):
            self._idle_drift = True
            raise

    def _reviewed_transition(self, verb, args, transaction):
        if verb not in MUTATIONS:
            return None
        options = dict(zip(args[1::2], args[2::2]))
        try:
            return Transition.reviewed(verb, options, self._receipt, transaction.hex())
        except ValueError:
            # Preserve the native command's diagnostics for malformed inputs.
            return None

    def _complete_apply(self, result, verb, transition):
        try:
            receipt = command_receipt(result, verb, self._root_ids["install"])
        except ValueError:
            return
        if receipt == transition.after:
            self._receipt = receipt
            self._pending = None

    def _complete_recovery(self, result, transaction):
        transition = self._pending
        if transaction != transition.after.transaction:
            return
        try:
            restored = command_receipt(result, "recover", self._root_ids["install"])
            if restored.transaction != transaction or restored.state not in (
                    transition.before.state, transition.after.state):
                return
            surviving = self._status()
        except (OSError, ValueError):
            return
        if (surviving.state == restored.state and
                surviving in (transition.before, transition.after)):
            self._receipt = surviving
            self._pending = None

    def request_stop(self):
        """Request drain from the foreground supervisor without taking its lock."""
        self._stop_requested = True

    @exclusive
    def launch(self, *, expect, transaction, current):
        if (self._in_flight or self._product is not None or self._fenced or self._idle_drift or
                self._pending is not None or not self._receipt.select(expect, transaction, current)):
            raise ValueError("no matching launch approval is available")
        self._stop_requested = False
        pinned = Product(self, self._receipt, clock_ns, self._stopping)
        self._product = pinned
        try:
            self._check_retained_status()
            pinned.pin()
            self._check_retained_status()
            pinned.execute()
        except (OSError, ValueError):
            if not pinned.pid:
                self._idle_drift = True
                self._release_product()
                return {"status": "refused"}
            pinned.fenced = True
        except BaseException:
            pinned.fenced = self._fenced = True
            raise
        return self._finish_product(pinned)

    def _stopping(self):
        return self._stop_requested

    def _physically_joined(self, pinned):
        try:
            return not pinned.pid or pinned.physical_join()
        except OSError:
            pinned.fenced = self._fenced = True
            return False

    def _release_product(self):
        pinned, self._product = self._product, None
        try:
            pinned.pins.close()
        except OSError:
            self._fenced = True
            return False
        return True

    def _finish_product(self, pinned):
        deadline = pinned.stop_deadline
        try:
            if deadline is None:
                deadline = pinned.clock.now() + STOP_NS
            while not self._physically_joined(pinned) and pinned.clock.now() < deadline:
                time.sleep(POLL_NS / 1_000_000_000)
        except (OSError, ValueError):
            pinned.fenced = True
        if not self._physically_joined(pinned):
            pinned.fenced = self._fenced = True
            return {"status": "not-stopped"}
        code = os.waitstatus_to_exitcode(pinned.wait)
        try:
            if (pinned.fenced or pinned.attached or not pinned.joined or code != 0 or deadline is None or
                    pinned.clock.now() >= deadline):
                raise ValueError("product did not join cleanly")
            pinned.current()
            if self._status() != pinned.receipt:
                raise ValueError("installed receipt changed during the launch")
            pinned.current()
            darwin.profile_unlocked(self._dir_fds["home"])
            pinned.current()
            clean = True
        except (OSError, ValueError):
            clean = False
        if not self._release_product() or not clean:
            self._fenced = True
            return {"status": "attached" if pinned.attached else "fenced", "exit": code}
        return {"status": "joined", "exit": code}

    @exclusive
    def reconcile(self, *, expect, transaction, current, incumbent_released):
        if incumbent_released is not True or self._in_flight:
            raise ValueError("an independent incumbent observation is required")
        if self._product is not None and not self._physically_joined(self._product):
            return {"status": "not-stopped"}
        if not (self._fenced or self._idle_drift or self._pending):
            raise ValueError("no unresolved launcher custody")
        selected = Receipt(State.parse(expect), transaction)
        if current != selected.state.current:
            raise ValueError("inconsistent reconciliation selection")
        permitted = (self._receipt,) if self._pending is None else (
            self._pending.before, self._pending.after)
        if selected not in permitted or self._status() != selected:
            raise ValueError("reconciliation differs from the retained reviewed transition")
        if self._pending is not None and selected == self._pending.after:
            # A receipt can have survived a lost command result. Require
            # native recovery acknowledgement of that exact transaction.
            result = self._invoke(["recover", "--transaction", transaction, "--expect", expect])
            if command_receipt(result, "recover", self._root_ids["install"]) != selected:
                raise ValueError("native recovery did not confirm the selected receipt")
            if self._status() != selected:
                raise ValueError("recovered receipt changed")
        darwin.profile_unlocked(self._dir_fds["home"])
        self._roots_current()
        if self._product is not None and not self._release_product():
            raise ValueError("product descriptors did not close cleanly")
        self._receipt = selected
        self._pending = None
        self._idle_drift = self._fenced = False
        return {"status": "reconciled"}

    @exclusive
    def invoke(self, args, *, authorize=False, compatible=None, dry_setting=None):
        if self._in_flight or self._product is not None:
            raise ValueError("launcher already owns a running child")
        return self._invoke(args, authorize=authorize, compatible=compatible, dry_setting=dry_setting)

    def _invoke(self, args, *, authorize=False, compatible=None, dry_setting=None, strict_status=False):
        if (not isinstance(args, (tuple, list)) or len(args) > 7 or
                any(not isinstance(arg, str) or "\0" in arg or len(arg.encode()) > 512 for arg in args)):
            raise ValueError("invalid command arguments")
        if type(authorize) is not bool:
            raise ValueError("explicit authorization must be boolean")
        verb = args[0] if args else ""
        if authorize and verb not in ("build", "stage") and not (
                verb in ("install", "rollback", "recover", "uninstall") and "--apply" in args):
            raise ValueError("authorization requires a write request")
        if authorize and (self._fenced or self._idle_drift):
            raise ValueError("launcher requires owner reconciliation")
        if authorize and verb in MUTATIONS:
            if self._pending is not None:
                raise ValueError("an earlier installer transaction requires recovery")
            self._check_retained_status()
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
        env = dict(self._product_env if strict_status else self.env)
        if dry_setting is not None:
            if not isinstance(dry_setting, str) or len(dry_setting) > 32 or "\0" in dry_setting:
                raise ValueError("invalid dry-run setting")
            env["NOKO_PACKAGING_DRY_RUN"] = dry_setting
        self._in_flight = True
        try:
            transition = self._reviewed_transition(verb, args, transaction) if authorize else None
            serial = self._issued
            try:
                result = self._spawn(args, env, frame, nonce, deadline, strict_status)
            finally:
                # A lost result after the native consume cut still retains
                # the exact original reviewed transition for recovery.
                if transition is not None and self._consumed == serial:
                    self._pending = transition
                elif authorize and verb in MUTATIONS and self._consumed == serial:
                    self._idle_drift = True
            if transition is not None and self._pending is transition:
                self._complete_apply(result, verb, transition)
        finally:
            self._in_flight = False
        if authorize and verb == "recover" and self._pending is not None and self._consumed == serial:
            self._complete_recovery(result, transaction.hex())
        return result

    def _spawn(self, args, env, frame, nonce, deadline, strict_status):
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
            pid = 0
            wait = None
            try:
                with ExitStack() as copies:
                    for source, destination in mappings:
                        owned = fcntl.fcntl(source, fcntl.F_DUPFD_CLOEXEC, 20)
                        copies.callback(os.close, owned)
                        actions.append((os.POSIX_SPAWN_DUP2, owned, destination))
                    pid = os.posix_spawn(self.command, [str(self.command), *args], env, file_actions=actions)
                child.close()
                if strict_status:
                    wait = self._wait_status(pid, parent, frame, deadline)
                else:
                    self._delivery_exchange(parent, frame, nonce, deadline)
            finally:
                try:
                    parent.close()
                finally:
                    if pid and wait is None:
                        if strict_status:
                            # Only the unreaped direct status child is ours.
                            # This command has no grant or product processes.
                            try:
                                os.kill(pid, signal.SIGKILL)
                            except ProcessLookupError:
                                pass
                        _, wait = os.waitpid(pid, 0)
            output.seek(0)
            diagnostics.seek(0)
            stdout, stderr = output.read(MAX_RECORD + 1), diagnostics.read(8193)
            if len(stdout) > MAX_RECORD or len(stderr) > 8192:
                raise ValueError("delivery output exceeds limits")
            return os.waitstatus_to_exitcode(wait), stdout, stderr

    def _delivery_exchange(self, parent, frame, nonce, deadline):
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
                if parent.recv(1) != b"":
                    parent.shutdown(socket.SHUT_RDWR)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _wait_status(self, pid, parent, frame, deadline):
        clock = Clock(clock_ns)
        parent.setblocking(False)
        poll = select.poll()
        poll.register(parent, select.POLLOUT)
        at = 0
        closed = False
        while clock.now() < deadline:
            if closed:
                found, wait = os.waitpid(pid, os.WNOHANG)
                if found == pid:
                    return wait
                time.sleep(POLL_NS / 1_000_000_000)
                continue
            ready = poll.poll(max(0, min(POLL_NS, deadline - clock.now())) // 1_000_000)
            if not ready or clock.now() >= deadline:
                continue
            if ready[0][1] & (select.POLLNVAL | select.POLLERR):
                raise ValueError("status channel failed")
            try:
                if at < len(frame):
                    count = parent.send(frame[at:])
                    if not count:
                        raise ValueError("short status ticket")
                    at += count
                    if at == len(frame):
                        poll.modify(parent, select.POLLIN)
                else:
                    if parent.recv(1) != b"":
                        raise ValueError("status used the write-grant channel")
                    closed = True
            except (BlockingIOError, InterruptedError):
                continue
        raise ValueError("status deadline expired")


def control(run, request):
    if not isinstance(request, dict):
        raise ValueError("control request must be an object")
    if set(request) == {"signing", "text"} and request["signing"] != "NokoAppIcon.icns":
        run.put_input(request["signing"], request["text"].encode("utf-8"))
        return {"status": "input-ready"}
    if "args" in request and set(request) <= {"args", "authorize", "compatible", "dry_setting"}:
        code, output, diagnostics = run.invoke(**request)
        return {"exit": code, "output": output.decode("utf-8"), "diagnostics": diagnostics.decode("utf-8")}
    if set(request) == {"launch"}:
        selection = request["launch"]
        if isinstance(selection, dict) and set(selection) == {"expect", "transaction", "current"}:
            return run.launch(**selection)
    if set(request) == {"reconcile"}:
        selection = request["reconcile"]
        if isinstance(selection, dict) and set(selection) == {
                "expect", "transaction", "current", "incumbent_released"}:
            return run.reconcile(**selection)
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

    with ExitStack() as signals, OfflineRun(args.command, args.build_root) as run:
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
        def interrupt(_signum, _frame):
            if run._product is not None:
                run.request_stop()
            else:
                raise KeyboardInterrupt

        for sig in (signal.SIGINT, signal.SIGTERM):
            signals.callback(signal.signal, sig, signal.signal(sig, interrupt))
        try:
            while line := sys.stdin.buffer.readline(MAX_CONTROL + 1):
                if len(line) > MAX_CONTROL:
                    raise SystemExit("launcher control exceeds size limit")
                try:
                    reply = control(run, decode_json(line))
                except (ValueError, OSError, IndexError, AttributeError):
                    reply = {"status": "refused"}
                print(json.dumps(reply), flush=True)
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
