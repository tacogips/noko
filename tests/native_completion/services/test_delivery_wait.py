"""Exercise the production offline launcher with owned files and no child."""

from contextlib import ExitStack, contextmanager, redirect_stderr, redirect_stdout
from dataclasses import fields, FrozenInstanceError
import errno
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import shlex
import signal
import socket
import stat
import struct
import sys
from tempfile import TemporaryDirectory, TemporaryFile
import traceback
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "odin/cmd/noko-desktop-delivery"))
import offline_launcher as launcher


DARWIN = launcher.darwin

BUILD = ("build", "--version", "1.0.0", "--build-number", "1")
PIN = "1a" * 16 + ":" + "3b" * 32
STAGE = ("stage", "--build", PIN)
INSPECT = ("inspect", "--bundle", PIN)
OWNER, PID, GROUP, BIRTH = 101, 102, 103, 987654321
NOW = 10_000_000_000
TICKET_LIMIT = 5_000_000_000
GRANT_LIMIT = 600_000_000_000
REFUSED = "offline delivery observation refused"
SENTINEL = "synthetic-private-diagnostic"
RAW = b'{ "synthetic": true }\n'
TX = b"T" * 16


class Channel:
    def __init__(self, socket_, rig, name):
        self.socket = socket_
        self.rig = rig
        self.name = name
        self.closes = 0

    def __getattr__(self, name):
        return getattr(self.socket, name)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.closes += 1
        self.socket.close()
        if self.rig.close_failure == self.name:
            raise OSError(SENTINEL)

    def sendall(self, data):
        self.rig.sends.append(data)
        if len(self.rig.sends) == self.rig.fail_send:
            raise BrokenPipeError(SENTINEL)
        self.socket.sendall(data)

    def recv(self, size):
        self.rig.receives.append(size)
        if len(self.rig.receives) == self.rig.fail_recv:
            raise ConnectionResetError(SENTINEL)
        if self.rig.fragment:
            size = min(size, 5)
        return self.socket.recv(size)


class Output:
    def __init__(self, stream, rig, name):
        self.stream = stream
        self.rig = rig
        self.name = name
        self.closes = 0

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.closes += 1
        self.stream.close()
        if self.rig.close_failure == self.name:
            raise OSError(SENTINEL)

    def fileno(self):
        return self.stream.fileno()

    def seek(self, offset):
        self.rig.seeks.append((self.name, offset))
        return self.stream.seek(offset)

    def read(self, size):
        self.rig.reads.append((self.name, size))
        result = self.stream.read(size)
        if self.name == "stdout" and self.rig.output_fault == "short read":
            return result[:-1]
        return result


class Rig:
    def __init__(self, test, stack, base, args):
        self.test = test
        self.stack = stack
        self.args = args
        self.authorize = args in (BUILD, STAGE)
        self.script = base / "offline-command"
        self.image = base / "delivery image's path"
        self.image.write_bytes(b"synthetic image")
        self.image.chmod(0o700)
        self.script.write_text("#!/bin/sh\nexec /usr/bin/sandbox-exec -p "
                               "'(version 1) (allow default) (deny network*)' "
                               + shlex.quote(str(self.image)) + ' "$@"\n', encoding="utf-8")
        self.script.chmod(0o700)
        self.run = stack.enter_context(launcher.OfflineRun(self.script, base))
        # There may be an issued serial that was never consumed.
        self.run._issued, self.run._consumed = 7, 5
        self.run.caller, self.run.run = b"C" * 16, b"R" * 16
        self.nonce = b"R" * 8 + (8).to_bytes(8, "big")
        source, tools = base / "prepared source", base / "prepared tools"
        source.mkdir(mode=0o700)
        tools.mkdir(mode=0o700)
        self.run.configure_build(source, tools, "56" * 32, "78" * 32, "9a" * 20,
                                 fixture_versions=True)

        self.challenge = self.nonce if self.authorize else b""
        self.stdout, self.stderr = RAW, b""
        self.now = NOW
        self.pid = PID
        self.waited_pid, self.status = PID, 0
        self.paths = [os.fsencode(self.image)]
        self.samples = [(OWNER, GROUP, BIRTH)]
        self.spawn_hook = self.wait_hook = self.path_hook = lambda: None
        self.convert = os.waitstatus_to_exitcode
        self.close_failure = self.output_fault = None
        self.fail_send = self.fail_recv = 0
        self.fragment = False
        self.actions = self.argv = self.spawn_path = self.spawn_env = None
        self.channels, self.outputs, self.descriptors = [], [], []
        self.sends, self.receives, self.waits, self.signals = [], [], [], []
        self.seeks, self.reads, self.paths_seen, self.sleep = [], [], [], []
        self.closed_fds, self.duplicates = [], []

        stack.enter_context(patch.multiple(
            launcher,
            os=SimpleNamespace(**(vars(os) | dict(
                posix_spawn=self.spawn, waitpid=self.waitpid,
                waitstatus_to_exitcode=lambda status: self.convert(status),
                getpid=lambda: OWNER, getpgrp=lambda: GROUP, kill=self.kill,
                open=self.open, close=self.close, pread=self.pread))),
            darwin=SimpleNamespace(**(vars(launcher.darwin) | dict(
                process=self.process, process_path=self.process_path,
                open_node=self.open_node, sample=self.sample))),
            fcntl=SimpleNamespace(**(vars(launcher.fcntl) | dict(fcntl=self.duplicate))),
            socket=SimpleNamespace(**(vars(socket) | dict(socketpair=self.socketpair))),
            tempfile=SimpleNamespace(TemporaryFile=self.output),
            clock_ns=lambda: self.now,
            time=SimpleNamespace(sleep=self.advance),
            fresh_id=lambda: TX,
        ))

    def open(self, *args, **kwargs):
        fd = os.open(*args, **kwargs)
        self.descriptors.append(fd)
        return fd

    def close(self, fd):
        os.close(fd)
        self.closed_fds.append(fd)
        if self.close_failure == "duplicate" and fd == self.duplicates[0]:
            raise OSError(SENTINEL)

    def duplicate(self, fd, operation, minimum):
        self.test.assertEqual((operation, minimum), (launcher.fcntl.F_DUPFD_CLOEXEC, 20))
        # Keep the production duplication and descriptor action bookkeeping.
        duplicate = fcntl.fcntl(fd, operation, minimum)
        self.test.assertGreaterEqual(duplicate, minimum)
        self.test.assertFalse(os.get_inheritable(duplicate))
        self.descriptors.append(duplicate)
        self.duplicates.append(duplicate)
        return duplicate

    def open_node(self, *args):
        fd, info = DARWIN.open_node(*args)
        self.descriptors.append(fd)
        return fd, info

    def sample(self, fd, leaf=None):
        info = DARWIN.sample(fd, leaf)
        if (self.output_fault == "nonregular" and self.outputs and
                fd == self.outputs[0].fileno()):
            info.mode = stat.S_IFIFO | 0o600
        return info

    def pread(self, fd, count, offset):
        data = os.pread(fd, count, offset)
        if self.outputs and not self.outputs[0].stream.closed and fd == self.outputs[0].fileno():
            if self.output_fault == "trailing byte":
                return b"x"
            if self.output_fault == "unstable":
                os.fchmod(fd, 0o400)
        return data

    def socketpair(self):
        parent, peer = socket.socketpair()
        self.stack.callback(parent.close)
        self.stack.callback(peer.close)
        parent.settimeout(1)
        peer.settimeout(1)
        self.synthetic_peer = self.stack.enter_context(peer.dup())
        if self.challenge:
            peer.sendall(self.challenge)
        # Queue EOF independently of the launcher's duplicate of the peer fd.
        peer.shutdown(socket.SHUT_WR)
        self.channels = [Channel(parent, self, "parent"), Channel(peer, self, "child")]
        self.descriptors.extend(channel.fileno() for channel in self.channels)
        return self.channels

    def output(self, **kwargs):
        stream = self.stack.enter_context(TemporaryFile(**kwargs))
        name = ("stdout", "stderr")[len(self.outputs)]
        result = Output(stream, self, name)
        self.outputs.append(result)
        self.descriptors.append(stream.fileno())
        return result

    def spawn(self, path, argv, env, *, file_actions):
        self.test.assertIsNone(self.actions)
        self.spawn_path, self.argv, self.spawn_env, self.actions = path, argv, dict(env), file_actions
        fds = {destination: source for op, source, destination in file_actions}
        for destination, data in ((1, self.stdout), (2, self.stderr)):
            if data:
                self.test.assertEqual(os.write(fds[destination], data), len(data))
        for destination, owned in ((3, self.run.workspace_fd), (4, self.run.install_fd),
                                   (6, self.run.run_fd)):
            self.test.assertTrue(os.path.samestat(os.fstat(fds[destination]), os.fstat(owned)))
        if self.args[0] == "build":
            for destination, owned in zip((7, 8), self.run.build_fds):
                self.test.assertTrue(os.path.samestat(os.fstat(fds[destination]), os.fstat(owned)))
        self.spawn_hook()
        return self.pid

    def process(self, pid):
        self.test.assertEqual(pid, self.pid)
        self.test.assertFalse(self.waits)
        self.test.assertFalse(self.sends)
        self.test.assertEqual(self.channels[1].closes, 1)
        if len(self.samples) > 1:
            return self.samples.pop(0)
        return self.samples[0]

    def process_path(self, pid):
        self.test.assertEqual(pid, self.pid)
        self.test.assertFalse(self.waits)
        path = self.paths.pop(0) if len(self.paths) > 1 else self.paths[0]
        self.paths_seen.append(path)
        self.path_hook()
        return path

    def advance(self, seconds):
        duration = round(seconds * 1_000_000_000)
        self.sleep.append(duration)
        self.now += duration

    def waitpid(self, pid, options):
        self.test.assertEqual(pid, self.pid)
        self.test.assertEqual(self.waits, [])
        if options == 0:
            self.test.assertEqual(self.channels[0].closes, 1)
        self.waits.append((pid, options))
        self.wait_hook()
        return self.waited_pid, self.status

    def kill(self, pid, sig):
        self.signals.append((pid, sig))

    @property
    def image_path(self):
        return os.fsencode(self.image)

    def observe(self, **changes):
        options = dict(args=self.args, authorize=self.authorize, image=self.image_path)
        return self.run._invoke_observed(**(options | changes))

    def assert_released(self):
        self.test.assertFalse(self.run._in_flight)
        for resource in self.channels + self.outputs:
            self.test.assertEqual(resource.closes, 1)
        for fd in set(self.descriptors):
            with self.test.assertRaises(OSError) as caught:
                os.fstat(fd)
            self.test.assertEqual(caught.exception.errno, errno.EBADF)
        for duplicate in self.duplicates:
            self.test.assertEqual(self.closed_fds.count(duplicate), 1)


class DeliveryWaitTests(unittest.TestCase):
    @contextmanager
    def rig(self, args=INSPECT):
        with ExitStack() as stack:
            base = Path(stack.enter_context(TemporaryDirectory(prefix="offline wait "))).resolve()
            rig = Rig(self, stack, base, args)
            yield rig
            rig.assert_released()

    def refused(self, operation):
        output, errors = io.StringIO(), io.StringIO()
        with redirect_stdout(output), redirect_stderr(errors):
            try:
                operation()
            except ValueError as failure:
                self.assertIs(type(failure), ValueError)
                self.assertEqual(failure.args, (REFUSED,))
                self.assertIsNone(failure.__context__)
                self.assertIsNone(failure.__cause__)
                formatted = "".join(traceback.format_exception(failure))
                self.assertNotIn(SENTINEL, formatted)
                self.assertNotIn(SENTINEL.encode().hex(), formatted)
            else:
                self.fail("observation returned a row after refusal")
        self.assertEqual((output.getvalue(), errors.getvalue()), ("", ""))

    def test_exact_waited_row_spawn_frame_and_cleanup(self):
        for args in (BUILD, STAGE, INSPECT):
            with self.subTest(verb=args[0]), self.rig(args) as rig:
                rig.fragment = True
                rig.paths = [os.fsencode(rig.script), b"/bin/sh", b"/usr/bin/sandbox-exec",
                             rig.image_path]
                row = rig.observe()
                self.assertIs(type(row), launcher._Waited)
                argv = tuple(os.fsencode(word) for word in (rig.script, *args))
                digest = hashlib.sha256(b"\0".join(argv[1:]) + b"\0").digest()
                after = 8 if rig.authorize else 7
                consumed = 8 if rig.authorize else 5
                self.assertEqual(tuple(getattr(row, field.name) for field in fields(row)),
                                 (argv, digest, OWNER, PID, GROUP, BIRTH, rig.image_path, PID, 0,
                                  7, after, 5, consumed, rig.authorize, True, (0, RAW, b"")))
                self.assertIs(type(row.challenge_accepted), bool)
                self.assertIs(type(row.channel_eof), bool)
                self.assertIs(type(row.result[0]), int)
                self.assertFalse(hasattr(row, "__dict__"))
                self.assertNotIn(str(rig.image), repr(row))
                self.assertNotIn("synthetic", repr(row))
                with self.assertRaises(FrozenInstanceError):
                    row.pid = 100
                self.assertEqual(rig.spawn_path, argv[0])
                self.assertEqual(rig.argv, argv)
                self.assertEqual(rig.spawn_env, rig.run.env)
                self.assertEqual(rig.paths_seen, [
                    argv[0], b"/bin/sh", b"/usr/bin/sandbox-exec", rig.image_path])
                destinations = range(9) if args == BUILD else range(7)
                self.assertEqual(rig.actions, [(os.POSIX_SPAWN_DUP2, fd, dest)
                                               for fd, dest in zip(rig.duplicates, destinations)])
                self.assertEqual(len(rig.duplicates), len(destinations))
                roots = b"".join(struct.pack(">QQ", info.st_dev & 0xffffffff, info.st_ino)
                                 for info in map(os.fstat, (rig.run.run_fd, rig.run.workspace_fd,
                                                           rig.run.install_fd)))
                frame = (b"NOKODLV1" + roots + b"C" * 16 + b"R" * 16
                         + (rig.nonce + TX if rig.authorize else bytes(32))
                         + struct.pack(">Q", NOW + GRANT_LIMIT) + digest + bytes(128)
                         + rig.run.build_frame)
                self.assertEqual(len(frame), 474)
                self.assertEqual(rig.sends, [frame, b"\x01"] if rig.authorize else [frame])
                with rig.synthetic_peer.makefile("rb") as wire:
                    self.assertEqual(wire.read(), b"".join(rig.sends))
                self.assertEqual(rig.waits, [(PID, 0)])
                self.assertEqual(rig.signals, [])
                self.assertEqual(rig.seeks, [("stdout", 0), ("stderr", 0)])
                self.assertEqual(rig.reads, [("stdout", 262145), ("stderr", 8193)])

    def test_refuses_malformed_requests_before_issue_or_spawn(self):
        class Text(str):
            pass

        class Bytes(bytes):
            pass

        class Args(tuple):
            pass

        uppercase_pin = PIN.upper()
        self.assertNotEqual(uppercase_pin, PIN)
        with self.rig(BUILD) as rig:
            cases = (
                dict(args=list(BUILD)), dict(args=Args(BUILD)),
                dict(args=(*BUILD[:-1], Text("1"))), dict(args=(*BUILD[:-1], b"1")),
                dict(args=(*BUILD, "--extra")), dict(args=("status",)),
                dict(args=("install", "--apply", PIN)), dict(args=("inspect", "--build", PIN)),
                dict(args=("stage", "--bundle", PIN)), dict(args=(*STAGE[:-1], uppercase_pin)),
                dict(args=("stage", "--build", PIN + "\0")),
                dict(args=("build", "--build-number", "1", "--version", "1.0.0")),
                dict(args=("build", "--version", "1.0.0-01", "--build-number", "1")),
                dict(args=("build", "--version", "1.0.0", "--build-number", "01")),
                dict(args=(*BUILD[:-1], str(2**64))), dict(args=(*BUILD[:-1], "9" * 513)),
                dict(authorize=False), dict(authorize=1), dict(args=INSPECT, authorize=True),
                dict(args=STAGE, authorize=False), dict(image=Bytes(rig.image_path)),
                dict(image=bytearray(rig.image_path)), dict(image=str(rig.image)),
                dict(image=b""), dict(image=b"relative"), dict(image=b"/bad\0image"),
                dict(image=b"/" + b"x" * 1023),
            )
            for index, changes in enumerate(cases):
                with self.subTest(case=index):
                    self.refused(lambda: rig.observe(**changes))
            rig.run.env["NOKO_PACKAGING_DRY_RUN"] = ""
            self.refused(rig.observe)
            del rig.run.env["NOKO_PACKAGING_DRY_RUN"]
            rig.run._in_flight = True
            self.refused(rig.observe)
            rig.run._in_flight = False
            rig.run._product = object()
            self.refused(rig.observe)
            rig.run._product = None
            self.assertEqual((rig.run._issued, rig.run._consumed), (7, 5))
            self.assertEqual((rig.descriptors, rig.waits), ([], []))

    def test_refuses_wrong_argv0_frame_hash_or_executable(self):
        for case in ("argv0", "hash", "script bytes", "script mode", "script image",
                     "interpreter image", "image mode", "missing image", "image alias"):
            with self.subTest(case=case), self.rig() as rig:
                if case == "argv0":
                    rig.run.command = rig.script.with_name("other-command")
                elif case == "script bytes":
                    rig.script.write_bytes(rig.script.read_bytes() + b"# different\n")
                elif case == "script mode":
                    rig.script.chmod(0o755)
                elif case == "image mode":
                    rig.image.chmod(0o720)
                elif case == "missing image":
                    rig.image.unlink()
                elif case == "image alias":
                    original = rig.image.rename(rig.image.with_name("other image"))
                    rig.image.symlink_to(original)
                if case == "hash":
                    word_encodings = []

                    def change_second_encoding(word):
                        if word == "--bundle":
                            word_encodings.append(word)
                            if len(word_encodings) == 2:
                                return b"--different"
                        return os.fsencode(word)

                    with patch.object(launcher.os, "fsencode", change_second_encoding):
                        self.refused(rig.observe)
                    self.assertEqual(len(word_encodings), 2)
                else:
                    image = {"script image": os.fsencode(rig.script),
                             "interpreter image": b"/bin/sh"}.get(case, rig.image_path)
                    self.refused(lambda: rig.observe(image=image))
                self.assertIsNone(rig.actions)
                self.assertEqual((rig.sends, rig.waits), ([], []))

    def test_refuses_image_or_script_drift_and_waits_for_owned_pid(self):
        for case in ("named image", "named script", "digest"):
            with self.subTest(case=case), self.rig() as rig:
                def replace_node():
                    path = rig.image if case == "named image" else rig.script
                    held = path.rename(path.with_name("retained original"))
                    path.write_bytes(held.read_bytes())
                    path.chmod(0o700)

                if case == "named image":
                    rig.path_hook = replace_node
                elif case == "named script":
                    rig.wait_hook = replace_node

                digests = []

                def sample_digest(fd, size, tick):
                    digest = DARWIN.image_digest(fd, size, tick)
                    digests.append(digest)
                    return bytes(32) if case == "digest" and len(digests) == 2 else digest

                with patch.object(launcher.darwin, "image_digest", sample_digest):
                    self.refused(rig.observe)
                self.assertEqual(len(rig.sends), 0 if case == "named image" else 1)
                self.assertEqual(len(digests), 2 if case == "digest" else 1)
                self.assertEqual(rig.waits, [(PID, 0)])

    def test_refuses_child_identity_and_path_mutations_before_ticket(self):
        for case in ("pid bool", "wrong path", "parent", "group", "birth zero",
                     "bracket drift", "exec drift", "sample missing", "path missing"):
            with self.subTest(case=case), self.rig() as rig:
                if case == "pid bool":
                    rig.pid = True
                elif case == "wrong path":
                    rig.paths = [b"/synthetic/other-image"]
                elif case == "parent":
                    rig.samples = [(OWNER + 1, GROUP, BIRTH)]
                elif case == "group":
                    rig.samples = [(OWNER, GROUP + 1, BIRTH)]
                elif case == "birth zero":
                    rig.samples = [(OWNER, GROUP, 0)]
                elif case == "bracket drift":
                    rig.samples.append((OWNER, GROUP, BIRTH + 1))
                elif case == "exec drift":
                    rig.paths.insert(0, b"/bin/sh")
                    rig.samples *= 2
                    rig.samples.append((OWNER, GROUP, BIRTH + 1))

                def missing(_pid):
                    raise ValueError(SENTINEL)

                method = {"sample missing": "process", "path missing": "process_path"}.get(case)
                if method is None:
                    self.refused(rig.observe)
                else:
                    with patch.object(launcher.darwin, method, missing):
                        self.refused(rig.observe)
                self.assertEqual(rig.sends, [])
                self.assertEqual(rig.waits, [(rig.pid, 0)])
                if case == "exec drift":
                    self.assertEqual(rig.paths_seen, [b"/bin/sh", rig.image_path])

    def test_startup_deadline_prevents_ticket_and_reaps(self):
        for case in ("startup never execs", "image at deadline", "grant deadline", "clock reversal"):
            with self.subTest(case=case), self.rig() as rig:
                if case == "startup never execs":
                    rig.paths = [b"/usr/bin/sandbox-exec"]
                elif case == "image at deadline":
                    rig.path_hook = lambda: setattr(rig, "now", NOW + TICKET_LIMIT)
                elif case == "grant deadline":
                    rig.spawn_hook = lambda: setattr(rig, "now", NOW + GRANT_LIMIT)
                else:
                    rig.path_hook = lambda: setattr(rig, "now", NOW - 1)
                self.refused(rig.observe)
                self.assertEqual((rig.sends, rig.waits), ([], [(PID, 0)]))
                if case == "startup never execs":
                    self.assertEqual(sum(rig.sleep), TICKET_LIMIT)
                    self.assertEqual(rig.now, NOW + TICKET_LIMIT)
                    self.assertGreater(len(rig.paths_seen), 1)

    def test_refuses_incomplete_exchange_and_preserves_actual_grant_burn(self):
        for case, reply, burned in (
            ("missing challenge", None, False), ("partial challenge", b"\x00", False),
            ("wrong nonce", b"\x00", False), ("stale serial", b"\x00", False),
            ("future serial", b"\x00", False), ("late challenge", b"\x00", False),
            ("broken ticket", None, False), ("reset before challenge", None, False),
            ("failed acknowledgement", b"\x01", True), ("reset after acknowledgement", b"\x01", True),
            ("trailing byte", b"\x01", True), ("challenge on inspect", b"\x00", False),
        ):
            args = INSPECT if case == "challenge on inspect" else BUILD
            with self.subTest(case=case), self.rig(args) as rig:
                if case == "missing challenge":
                    rig.challenge = b""
                elif case == "partial challenge":
                    rig.challenge = rig.nonce[:-1]
                elif case == "wrong nonce":
                    rig.challenge = b"W" + rig.nonce[1:]
                elif case in ("stale serial", "future serial"):
                    serial = 5 if case == "stale serial" else 9
                    rig.challenge = rig.nonce[:8] + serial.to_bytes(8, "big")
                elif case == "broken ticket":
                    rig.fail_send = 1
                elif case == "reset before challenge":
                    rig.fail_recv = 1
                elif case == "failed acknowledgement":
                    rig.fail_send = 2
                elif case == "reset after acknowledgement":
                    rig.fail_recv = 2
                elif case == "trailing byte":
                    rig.challenge += b"x"
                elif case == "challenge on inspect":
                    rig.challenge = b"R" * 8 + (7).to_bytes(8, "big")

                if case == "late challenge":
                    original_sendall = Channel.sendall

                    def expire_after_ticket(channel, data):
                        original_sendall(channel, data)
                        if len(rig.sends) == 1:
                            rig.now = NOW + GRANT_LIMIT

                    with patch.object(Channel, "sendall", expire_after_ticket):
                        self.refused(rig.observe)
                    self.assertEqual(rig.now, NOW + GRANT_LIMIT)
                    self.assertEqual(len(rig.sends[0]), 474)
                    with rig.synthetic_peer.makefile("rb") as wire:
                        self.assertEqual(wire.read(), b"".join(rig.sends))
                else:
                    self.refused(rig.observe)
                self.assertEqual(rig.sends[1:], [] if reply is None else [reply])
                self.assertEqual(rig.waits, [(PID, 0)])
                self.assertEqual(rig.run._issued, 8 if rig.authorize else 7)
                self.assertEqual(rig.run._consumed, 8 if burned else 5)

    def test_refuses_counter_mismatch_before_and_after_wait(self):
        with self.rig(BUILD) as rig:
            for counters in ((True, 0), (7, False), (-1, 0), (7, 8), (2**64, 5),
                             (2**64 - 1, 5)):
                with self.subTest(counters=counters):
                    rig.run._issued, rig.run._consumed = counters
                    self.refused(rig.observe)
                    self.assertIsNone(rig.actions)

        for args, counter, value in ((BUILD, "_issued", 9), (BUILD, "_consumed", 7),
                                     (INSPECT, "_issued", 8), (INSPECT, "_consumed", 6),
                                     (INSPECT, "_consumed", False)):
            with self.subTest(verb=args[0], counter=counter, value=value), self.rig(args) as rig:
                rig.wait_hook = lambda: setattr(rig.run, counter, value)
                self.refused(rig.observe)
                self.assertEqual(rig.waits, [(PID, 0)])

    def test_refuses_wait_pid_status_and_exit_conversion_disagreement(self):
        for case in ("other pid", "bool pid", "zero pid", "bool status", "exit", "signal",
                     "oversize status", "conversion", "bool exit", "lost wait"):
            with self.subTest(case=case), self.rig() as rig:
                if case in ("other pid", "bool pid", "zero pid"):
                    rig.waited_pid = {"other pid": PID + 1, "bool pid": True, "zero pid": 0}[case]
                elif case in ("bool status", "exit", "signal", "oversize status"):
                    rig.status = {"bool status": False, "exit": 1 << 8, "signal": int(signal.SIGTERM),
                                  "oversize status": 1 << 16}[case]
                    # The raw wait must independently reject even a clean conversion.
                    rig.convert = lambda _: 0
                elif case in ("conversion", "bool exit"):
                    rig.convert = lambda _: False if case == "bool exit" else 1
                else:
                    def lost():
                        raise ChildProcessError(SENTINEL)
                    rig.wait_hook = lost
                self.refused(rig.observe)
                self.assertEqual(rig.waits, [(PID, 0)])
                self.assertEqual(rig.signals, [])

    def test_output_probe_limits_exact_read_and_eof(self):
        with self.rig() as rig:
            rig.stdout = b"x" * 262143 + b"\n"
            self.assertEqual(rig.observe().result, (0, rig.stdout, b""))
        for case in ("oversize stdout", "oversize stderr", "stderr", "empty", "short line",
                     "missing LF", "short read", "trailing byte", "unstable", "nonregular"):
            with self.subTest(case=case), self.rig() as rig:
                if case == "oversize stdout":
                    rig.stdout = b"x" * 262144 + b"\n"
                elif case in ("oversize stderr", "stderr"):
                    rig.stderr = SENTINEL.encode() if case == "stderr" else b"x" * 8193
                elif case in ("empty", "short line", "missing LF"):
                    rig.stdout = {"empty": b"", "short line": b"\n",
                                  "missing LF": SENTINEL.encode()}[case]
                else:
                    rig.output_fault = case
                self.refused(rig.observe)
                self.assertEqual(rig.waits, [(PID, 0)])
                self.assertEqual(rig.reads, [("stdout", 262145), ("stderr", 8193)])

    def test_close_failure_aborts_row_and_cleans_owned_descriptors(self):
        for handle in ("duplicate", "child", "parent", "stdout", "stderr"):
            with self.subTest(handle=handle), self.rig(BUILD) as rig:
                rig.close_failure = handle
                self.refused(rig.observe)
                self.assertEqual(rig.waits, [(PID, 0)])
                self.assertEqual(rig.run._consumed, 5 if handle in ("duplicate", "child") else 8)

    def test_interruption_propagates_after_cleanup(self):
        with self.rig() as rig:
            def interrupt():
                raise KeyboardInterrupt
            rig.path_hook = interrupt
            with self.assertRaises(KeyboardInterrupt):
                rig.observe()
            self.assertEqual((rig.sends, rig.waits), ([], [(PID, 0)]))

    def test_ordinary_denied_call_and_tolerated_broken_pipe_keep_tuple(self):
        with self.rig(BUILD) as rig:
            rig.challenge = b""
            rig.fail_send = 1
            rig.status = 1 << 8
            rig.stderr = b"synthetic ordinary diagnostic\n"
            result = rig.run.invoke(list(BUILD))
            self.assertIs(type(result), tuple)
            self.assertEqual(result, (1, RAW, rig.stderr))
            self.assertEqual(rig.spawn_path, rig.script)
            self.assertEqual(rig.argv, [str(rig.script), *BUILD])
            self.assertEqual(rig.waits, [(PID, 0)])
            self.assertEqual(rig.paths_seen, [])
            self.assertEqual((rig.run._issued, rig.run._consumed), (7, 5))

    def test_strict_status_keeps_its_own_wait_and_grant_refusal(self):
        with self.rig(("status",)) as rig:
            state = rig.run._receipt.state
            rig.stdout = json.dumps(dict(
                verb="status", status="ok", decision="Allow", primary="None", cleanup="None",
                provisioning="unprovisioned", review="", passkeys_available=False,
                recovery_required=False, state=state.wire().hex(), sequence=0, current="",
                previous="", remaining=[], changes=[], transaction="", phase="Unchanged",
            )).encode() + b"\n"
            self.assertEqual(rig.run._status(), rig.run._receipt)
            self.assertEqual(rig.waits, [(PID, os.WNOHANG)])
            self.assertEqual(rig.signals, [])
            self.assertEqual(rig.paths_seen, [])
            self.assertEqual((rig.run._issued, rig.run._consumed), (7, 5))
        with self.rig(("status",)) as rig:
            rig.challenge = b"x"
            with self.assertRaisesRegex(ValueError, "^status used the write-grant channel$"):
                rig.run._status()
            self.assertEqual(rig.waits, [(PID, 0)])
            self.assertEqual(rig.signals, [(PID, signal.SIGKILL)])
            self.assertEqual((rig.run._issued, rig.run._consumed), (7, 5))


if __name__ == "__main__":
    unittest.main()
