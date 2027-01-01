"""Exercise the offline pipe endpoints in fresh interpreters with owned FDs."""

from contextlib import ExitStack, contextmanager
import copy
import errno
import fcntl
from functools import wraps
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent))

from test_delivery_return import golden

import delivery_pipe
import delivery_return


EDGES = ((1, 61, 4808), (2, 60, 5869))
CLOSE, PIPE, READ, WRITE, FCNTL = os.close, os.pipe, os.read, os.write, fcntl.fcntl
OWNED_FIXTURE = False


def isolated(test):
    @wraps(test)
    def run(self):
        if OWNED_FIXTURE:
            test(self)
            return
        result = subprocess.run(
            [sys.executable, "-IB", str(HERE), "--fixture",
             f"{type(self).__name__}.{test.__name__}"],
            stdin=subprocess.DEVNULL, capture_output=True, close_fds=True, env={}, timeout=45,
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace"))

    return run


def frame_for(edge, *, maximum=False):
    if maximum:
        paths = [b"/" + b"/".join([bytes([letter]) * 255] * 3 + [bytes([letter]) * 254])
                 for letter in b"wtcs"]
        payload, tail, _ = golden(*paths, parent=2**31 - 1, icon_length=16 * 1024 * 1024)
    else:
        payload, tail, _ = golden()
    body = payload if edge == 1 else payload + tail
    return b"NKPR" + bytes((1, edge)) + len(body).to_bytes(2, "big") + body


def budget():
    return {"deadline": time.monotonic() + 5, "cancelled": lambda: False}


def fd_identity(fd):
    node = os.fstat(fd)
    return node.st_dev, node.st_ino, node.st_mode, FCNTL(fd, fcntl.F_GETFL) & os.O_ACCMODE


def track_fd(stack, fd):
    identity = fd_identity(fd)

    def release():
        try:
            current = fd_identity(fd)
        except OSError as error:
            if error.errno != errno.EBADF:
                raise
            return
        if current == identity:
            CLOSE(fd)

    stack.callback(release)


def reap(child):
    # The fixture owns only this direct child. None of the modes can exec or fork.
    if child.returncode is None:
        try:
            child.kill()
        finally:
            child.wait(timeout=5)


def child_body(mode, edge, slot, data):
    if mode == "hold":
        # Only the parent can release this barrier, or kill this child.
        return 0 if sys.stdin.buffer.read(1) == b"x" else 1
    if mode == "nonzero":
        return 7
    if mode == "zero":
        return 0
    if mode == "raw":
        return 0 if WRITE(slot, data) == len(data) else 2
    if mode != "send":
        raise ValueError("Unknown fixture mode.")
    with delivery_pipe.adopt(edge) as writer:
        if not (FCNTL(slot, fcntl.F_GETFD) & fcntl.FD_CLOEXEC
                and FCNTL(slot, fcntl.F_GETFL) & os.O_NONBLOCK
                and stat.S_ISFIFO(os.fstat(slot).st_mode)):
            return 3
        writer.send(data, **budget())
    try:
        FCNTL(slot, fcntl.F_GETFD)
    except OSError as error:
        if error.errno == errno.EBADF:
            return 0
        raise
    return 4


class PipeTransferTests(unittest.TestCase):
    def assert_closed(self, fd):
        with self.assertRaises(OSError) as caught:
            FCNTL(fd, fcntl.F_GETFD)
        self.assertEqual(caught.exception.errno, errno.EBADF)

    @contextmanager
    def refused(self, error=Exception):
        with self.assertRaises(error) as caught:
            yield
        self.assertNotIsInstance(caught.exception, AssertionError)

    def prepared(self, stack, edge):
        observed = []

        def allocate():
            ends = PIPE()
            observed.extend(ends)
            for fd in ends:
                track_fd(stack, fd)
            return ends

        with patch.object(os, "pipe", side_effect=allocate):
            owner = stack.enter_context(delivery_pipe.prepare(edge))
        self.assertEqual(len(observed), 2)
        return owner, observed[0]

    def spawn(self, stack, edge, slot, mode, *, owner=None, data=b""):
        passed = owner.pass_fds() if owner is not None else ()
        child = subprocess.Popen(
            [sys.executable, "-IB", str(HERE), "--child", mode, str(edge), str(slot), data.hex()],
            stdin=subprocess.PIPE if mode == "hold" else subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, close_fds=True, pass_fds=passed, env={},
        )
        if child.stdin is not None:
            stack.callback(child.stdin.close)
        stack.callback(reap, child)
        return child

    def arrived(self, stack, edge, slot, data, *, mode="raw"):
        owner, reader = self.prepared(stack, edge)
        child = self.spawn(stack, edge, slot, mode, owner=owner, data=data)
        owner.spawned(child)
        self.assert_closed(slot)
        self.assertEqual(child.wait(timeout=5), 0)
        return owner, reader, child

    def local_end(self, stack, slot, *, from_reader=False, inherited=True, blocking=False):
        # Allocate into a known free reserved slot without overwriting anything.
        self.assert_closed(slot)
        reader, writer = PIPE()
        track_fd(stack, reader)
        track_fd(stack, writer)
        self.assertNotIn(slot, (reader, writer))
        original = reader if from_reader else writer
        os.set_blocking(original, blocking)
        lifted = FCNTL(original, fcntl.F_DUPFD_CLOEXEC, slot)
        track_fd(stack, lifted)
        self.assertEqual(lifted, slot)
        CLOSE(original)
        os.set_inheritable(lifted, inherited)
        return writer if from_reader else reader

    @isolated
    def test_real_popen_maximum_on_both_edges_and_positive_eof_at_cap(self):
        for edge, slot, cap in EDGES:
            with self.subTest(edge=edge), ExitStack() as stack:
                frame = frame_for(edge, maximum=True)
                self.assertEqual(len(frame), cap)
                owner, reader, child = self.arrived(stack, edge, slot, frame, mode="send")
                results = []

                def fragmented(fd, request):
                    self.assertEqual(fd, reader)
                    self.assertGreater(request, 0)
                    self.assertLessEqual(request, cap + 1 - sum(n for _, n in results))
                    self.assertFalse(os.get_blocking(fd))
                    data = READ(fd, min(request, 997))
                    results.append((request, len(data)))
                    return data

                with patch.object(os, "read", side_effect=fragmented):
                    self.assertEqual(owner.receive(child, **budget()), frame)
                    with self.refused():
                        owner.receive(child, **budget())
                self.assertEqual(sum(n for _, n in results), cap)
                self.assertGreater(len(results), 2)
                self.assertEqual(results[-1], (1, 0))
                self.assert_closed(reader)

    @isolated
    def test_receive_refuses_unregistered_pending_nonzero_signal_and_wrong_object(self):
        for edge, slot, _ in EDGES:
            for case in ("unregistered", "pending", "nonzero", "signal", "wrong"):
                with self.subTest(edge=edge, case=case), ExitStack() as stack:
                    owner, _ = self.prepared(stack, edge)
                    mode = {"nonzero": "nonzero", "wrong": "send"}.get(case, "hold")
                    child = self.spawn(stack, edge, slot, mode, owner=owner, data=frame_for(edge))
                    if case != "unregistered":
                        owner.spawned(child)
                    if case == "signal":
                        child.send_signal(signal.SIGTERM)
                        self.assertLess(child.wait(timeout=5), 0)
                    if case == "nonzero":
                        self.assertGreater(child.wait(timeout=5), 0)
                    other = None
                    if case == "wrong":
                        self.assertEqual(child.wait(timeout=5), 0)
                        other = self.spawn(stack, edge, slot, "zero")
                        # A distinct real, reaped object with the same displayed PID
                        # and success status. Restore the fixture PID after the probe.
                        self.assertEqual(other.wait(timeout=5), 0)
                    subject = child if other is None else other
                    with ExitStack() as blocked:
                        if other is not None:
                            blocked.enter_context(patch.object(other, "pid", child.pid))
                        for method in ("wait", "poll", "communicate"):
                            blocked.enter_context(patch.object(
                                child, method, side_effect=AssertionError("endpoint waited")))
                            if other is not None:
                                blocked.enter_context(patch.object(
                                    other, method, side_effect=AssertionError("endpoint waited")))
                        touch = blocked.enter_context(patch.object(
                            os, "read", side_effect=AssertionError("endpoint read")))
                        with self.refused():
                            owner.receive(subject, **budget())
                        with self.refused():
                            owner.receive(child, **budget())
                        touch.assert_not_called()
                    owner.close()
                    self.assert_closed(slot)

    @isolated
    def test_spawn_consumes_transfer_on_bad_registration_duplicate_and_close_fault(self):
        for edge, slot, _ in EDGES:
            for case in ("bad-object", "duplicate", "close-error"):
                with self.subTest(edge=edge, case=case), ExitStack() as stack:
                    owner, reader = self.prepared(stack, edge)
                    child = self.spawn(stack, edge, slot, "hold", owner=owner)
                    if case == "duplicate":
                        owner.spawned(child)

                    def close(fd):
                        if fd == slot:
                            with self.refused():
                                owner.pass_fds()
                        CLOSE(fd)
                        if fd == slot and case == "close-error":
                            raise OSError(errno.EINTR, "fixture close")

                    with patch.object(os, "close", side_effect=close) as released:
                        with self.refused():
                            owner.spawned(object() if case == "bad-object" else child)
                        with self.refused():
                            owner.pass_fds()
                        owner.close()
                    self.assertEqual([entry.args[0] for entry in released.call_args_list],
                                     [reader] if case == "duplicate" else [slot, reader])
                    self.assert_closed(slot)
                    self.assert_closed(reader)

    @isolated
    def test_adopt_absence_indeterminate_probe_and_malformed_presence(self):
        with patch.object(fcntl, "fcntl", side_effect=AssertionError("unexpected probe")) as probe:
            for invalid in (True, 0, 3, "1", 1.0, None):
                with self.refused():
                    delivery_pipe.adopt(invalid)
            probe.assert_not_called()
        for edge, slot, _ in EDGES:
            with self.subTest(edge=edge):
                self.assert_closed(slot)
                self.assertIsNone(delivery_pipe.adopt(edge))
                for code in (errno.EIO, errno.EINTR):
                    with patch.object(fcntl, "fcntl", side_effect=OSError(code, "fixture probe")) as probe:
                        with self.refused():
                            delivery_pipe.adopt(edge)
                        probe.assert_called_once_with(slot, fcntl.F_GETFD)
                for case in ("read", "blocking", "regular", "cloexec"):
                    with self.subTest(case=case), ExitStack() as stack:
                        if case == "regular":
                            scratch = stack.enter_context(tempfile.TemporaryDirectory())
                            source = os.open(Path(scratch) / "not-a-pipe",
                                             os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NONBLOCK, 0o600)
                            stack.callback(CLOSE, source)
                            duplicate = FCNTL(source, fcntl.F_DUPFD_CLOEXEC, slot)
                            track_fd(stack, duplicate)
                            self.assertEqual(duplicate, slot)
                            os.set_inheritable(duplicate, True)
                        else:
                            self.local_end(stack, slot, from_reader=case == "read",
                                           blocking=case == "blocking", inherited=case != "cloexec")
                        with self.refused():
                            delivery_pipe.adopt(edge)
                        if case == "cloexec":
                            self.assertFalse(os.get_inheritable(slot))
                        else:
                            self.assert_closed(slot)

    @isolated
    def test_adopt_does_not_claim_a_second_owner_and_checks_cloexec_set(self):
        for edge, slot, _ in EDGES:
            with self.subTest(edge=edge), ExitStack() as stack:
                reader = self.local_end(stack, slot)
                writer = stack.enter_context(delivery_pipe.adopt(edge))
                self.assertFalse(os.get_inheritable(slot))
                self.assertFalse(os.get_blocking(slot))
                with self.refused():
                    delivery_pipe.adopt(edge)
                for copier in (copy.copy, copy.deepcopy):
                    with self.refused():
                        copier(writer)
                data = frame_for(edge)
                with patch.object(os, "write", wraps=WRITE) as write:
                    writer.send(data, **budget())
                    with self.refused():
                        writer.send(data, **budget())
                    write.assert_called_once_with(slot, data)
                self.assertEqual(READ(reader, len(data) + 1), data)
                self.assertEqual(READ(reader, 1), b"")
                self.assert_closed(slot)
            for case in ("set-raises", "set-ignored", "status-interrupt"):
                with self.subTest(edge=edge, case=case), ExitStack() as stack:
                    self.local_end(stack, slot)

                    def control(fd, command, *args):
                        if command == fcntl.F_SETFL:
                            self.fail("adopt changed status flags")
                        if command == fcntl.F_GETFL and case == "status-interrupt":
                            raise KeyboardInterrupt
                        if command == fcntl.F_SETFD:
                            if case == "set-raises":
                                raise OSError(errno.EIO, "fixture flags")
                            return 0
                        return FCNTL(fd, command, *args)

                    with patch.object(fcntl, "fcntl", side_effect=control):
                        with self.refused(KeyboardInterrupt if case == "status-interrupt" else Exception):
                            delivery_pipe.adopt(edge)
                    self.assert_closed(slot)

    @isolated
    def test_writer_refuses_bad_frame_full_pipe_short_zero_broken_and_interruption(self):
        for edge, slot, _ in EDGES:
            for case in ("kind", "oversize", "type", "full", "short", "zero", "broken", "interrupt"):
                with self.subTest(edge=edge, case=case), ExitStack() as stack:
                    reader = self.local_end(stack, slot)
                    writer = stack.enter_context(delivery_pipe.adopt(edge))
                    frame = frame_for(edge)
                    if case == "kind":
                        frame = frame_for(3 - edge)
                    elif case == "oversize":
                        frame = frame_for(edge, maximum=True) + b"x"
                    elif case == "type":
                        frame = bytearray(frame)
                    elif case == "full":
                        # Actual backpressure, including any partial fill at PIPE_BUF.
                        for _ in range(256):
                            try:
                                WRITE(slot, b"x" * 4096)
                            except BlockingIOError:
                                break
                        else:
                            self.fail("fixture pipe did not fill within 1 MiB")
                        # Exclude any residual space below the fill write size.
                        for _ in range(4096):
                            try:
                                WRITE(slot, b"x")
                            except BlockingIOError:
                                break
                        else:
                            self.fail("fixture pipe still writable")
                    elif case == "broken":
                        CLOSE(reader)

                    def attempt(fd, data):
                        self.assertEqual(fd, slot)
                        self.assertEqual(data, frame)
                        self.assertFalse(os.get_blocking(fd))
                        if case == "short":
                            return WRITE(fd, data[:17])
                        if case == "zero":
                            return 0
                        if case == "interrupt":
                            raise InterruptedError(errno.EINTR, "fixture write")
                        return WRITE(fd, data)

                    with patch.object(os, "write", side_effect=attempt) as write:
                        with self.refused():
                            writer.send(frame, **budget())
                        with self.refused():
                            writer.send(frame, **budget())
                        self.assertEqual(write.call_count, int(case not in ("kind", "oversize", "type")))
                    self.assert_closed(slot)
                    if case == "short":
                        self.assertEqual(READ(reader, len(frame)), frame[:17])
                        self.assertEqual(READ(reader, 1), b"")

    @isolated
    def test_receive_refuses_bad_stream_and_never_waits_for_stray_writer(self):
        for edge, slot, cap in EDGES:
            frame = frame_for(edge)
            for case, data in (
                ("empty", b""), ("truncated", frame[:-1]), ("kind", frame_for(3 - edge)),
                ("trailing", frame + b"x"), ("concatenated", frame + frame),
                ("overflow", frame_for(edge, maximum=True) + b"x"), ("stray", frame),
                ("interrupted", frame), ("io-error", frame),
            ):
                with self.subTest(edge=edge, case=case), ExitStack() as stack:
                    owner, reader = self.prepared(stack, edge)
                    if case == "stray":
                        stray = os.dup(slot)
                        stack.callback(CLOSE, stray)
                    child = self.spawn(stack, edge, slot, "raw", owner=owner, data=data)
                    owner.spawned(child)
                    self.assertEqual(child.wait(timeout=5), 0)
                    observed = []

                    def read(fd, request):
                        self.assertEqual(fd, reader)
                        self.assertGreater(request, 0)
                        self.assertLessEqual(request, cap + 1 - sum(observed))
                        if case in ("interrupted", "io-error"):
                            raise OSError(errno.EINTR if case == "interrupted" else errno.EIO,
                                          "fixture read")
                        chunk = READ(fd, request)
                        observed.append(len(chunk))
                        return chunk

                    with patch.object(os, "read", side_effect=read) as read_call:
                        with self.refused():
                            owner.receive(child, **budget())
                        calls = read_call.call_count
                        with self.refused():
                            owner.receive(child, **budget())
                        self.assertEqual(read_call.call_count, calls)
                    self.assert_closed(reader)
                    if case == "overflow":
                        self.assertEqual(sum(observed), cap + 1)
                        self.assertNotIn(0, observed)
                    elif case == "stray":
                        self.assertEqual(sum(observed), len(frame))
                        self.assertNotIn(0, observed)
                        self.assertEqual(calls, len(observed) + 1)
                    elif case in ("interrupted", "io-error"):
                        self.assertEqual(calls, 1)

    @isolated
    def test_send_and_receive_veto_deadlines_and_cancellation_at_operation_boundaries(self):
        for edge, slot, _ in EDGES:
            for direction in ("send", "receive"):
                for boundary in ("entry", "decode", "io", "close"):
                    for stop in ("outer", "local", "cancel"):
                        with self.subTest(edge=edge, direction=direction, boundary=boundary,
                                          stop=stop), ExitStack() as stack:
                            data = frame_for(edge)
                            if direction == "send":
                                self.local_end(stack, slot)
                                owner = stack.enter_context(delivery_pipe.adopt(edge))
                                action = lambda **options: owner.send(data, **options)
                                fd = slot
                            else:
                                owner, fd, child = self.arrived(stack, edge, slot, data)
                                action = lambda **options: owner.receive(child, **options)
                            clock = 100.0
                            stopped = False
                            deadline = 100.5 if stop == "outer" else 110.0

                            def stop_at(point):
                                nonlocal clock, stopped
                                if point == boundary:
                                    if stop == "cancel":
                                        stopped = True
                                    elif stop == "outer":
                                        clock = deadline
                                    else:
                                        clock = 101.0

                            def observe(point, operation):
                                def checked(*args):
                                    result = operation(*args)
                                    if point != "close" or args[0] == fd:
                                        stop_at(point)
                                    return result
                                return checked

                            decode_name = "decode_delivery" if edge == 1 else "decode_export"
                            decode = getattr(delivery_return, decode_name)
                            if boundary == "entry":
                                stop_at("entry")
                                # A local deadline starts per call. An advancing
                                # first cancellation check consumes that budget.
                                clock = 100.0 if stop == "local" else clock

                            def cancelled():
                                if boundary == "entry" and stop == "local":
                                    stop_at("entry")
                                return stopped

                            io_name, raw = ("write", WRITE) if direction == "send" else ("read", READ)
                            with (patch.object(time, "monotonic", lambda: clock),
                                  patch.object(delivery_return, decode_name, side_effect=observe("decode", decode)),
                                  patch.object(os, io_name, side_effect=observe("io", raw)) as io,
                                  patch.object(os, "close", side_effect=observe("close", CLOSE))):
                                with self.refused():
                                    action(deadline=deadline, cancelled=cancelled)
                                if boundary == "entry" or (boundary == "decode" and direction == "send"):
                                    io.assert_not_called()
                                with self.refused():
                                    action(deadline=110.0, cancelled=lambda: False)
                            self.assert_closed(fd)

    @isolated
    def test_reader_local_budget_does_not_reset_after_short_reads(self):
        for edge, slot, _ in EDGES:
            with self.subTest(edge=edge), ExitStack() as stack:
                owner, reader, child = self.arrived(stack, edge, slot, frame_for(edge))
                clock = 100.0

                def read(fd, count):
                    nonlocal clock
                    data = READ(fd, min(count, 7))
                    clock += 0.5
                    return data

                with patch.object(os, "read", side_effect=read) as io:
                    with patch.object(time, "monotonic", lambda: clock):
                        with self.refused():
                            owner.receive(child, deadline=110.0, cancelled=lambda: False)
                    self.assertEqual(io.call_count, 2)
                self.assert_closed(reader)

    @isolated
    def test_required_deadline_and_cancel_callback_and_nonfinite_deadline(self):
        for edge, slot, _ in EDGES:
            for direction in ("send", "receive"):
                for invalid in (float("nan"), float("inf"), -float("inf")):
                    with self.subTest(edge=edge, direction=direction, invalid=invalid), ExitStack() as stack:
                        data = frame_for(edge)
                        if direction == "send":
                            self.local_end(stack, slot)
                            owner = stack.enter_context(delivery_pipe.adopt(edge))
                            fd, action, value = slot, owner.send, data
                            operation = "write"
                        else:
                            owner, fd, child = self.arrived(stack, edge, slot, data)
                            action, value = owner.receive, child
                            operation = "read"
                        with patch.object(os, operation, side_effect=AssertionError("unexpected I/O")) as io:
                            with self.assertRaises(TypeError):
                                action(value, cancelled=lambda: False)
                            with self.assertRaises(TypeError):
                                action(value, deadline=time.monotonic() + 5)
                            FCNTL(fd, fcntl.F_GETFD)
                            with self.refused():
                                action(value, deadline=invalid, cancelled=lambda: False)
                            io.assert_not_called()
                        self.assert_closed(fd)

    @isolated
    def test_checked_close_refuses_and_never_retries_a_reused_number(self):
        for edge, slot, _ in EDGES:
            for case in ("adopt", "spawn", "receive", "send", "close", "context"):
                with self.subTest(edge=edge, case=case), ExitStack() as stack:
                    sentinel_r, sentinel_w = PIPE()
                    stack.callback(CLOSE, sentinel_r)
                    stack.callback(CLOSE, sentinel_w)
                    WRITE(sentinel_w, b"s")
                    data = frame_for(edge)
                    if case == "receive":
                        owner, fd, child = self.arrived(stack, edge, slot, data)
                        action = lambda: owner.receive(child, **budget())
                    elif case == "spawn":
                        owner, _ = self.prepared(stack, edge)
                        child = self.spawn(stack, edge, slot, "hold", owner=owner)
                        fd, action = slot, lambda: owner.spawned(child)
                    else:
                        self.local_end(stack, slot, blocking=case == "adopt")
                        fd = slot
                        if case == "adopt":
                            action = lambda: delivery_pipe.adopt(edge)
                            owner = None
                        else:
                            owner = delivery_pipe.adopt(edge)
                            stack.callback(owner.close)
                            if case == "send":
                                action = lambda: owner.send(data, **budget())
                            elif case == "close":
                                action = owner.close
                            else:
                                def action():
                                    with owner as entered:
                                        self.assertIs(entered, owner)

                    def replace_and_fail(closing):
                        CLOSE(closing)
                        if closing == fd:
                            replacement = FCNTL(sentinel_r, fcntl.F_DUPFD_CLOEXEC, fd)
                            track_fd(stack, replacement)
                            self.assertEqual(replacement, fd)
                            raise OSError(errno.EINTR, "fixture close")

                    with patch.object(os, "close", side_effect=replace_and_fail) as close:
                        with self.refused():
                            action()
                        if owner is not None:
                            owner.close()
                        self.assertEqual(sum(call.args == (fd,) for call in close.call_args_list), 1)
                    self.assertEqual(os.fstat(fd).st_ino, os.fstat(sentinel_r).st_ino)
                    self.assertEqual(READ(fd, 1), b"s")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--child"]:
        _, _, mode, edge, slot, data = sys.argv
        sys.exit(child_body(mode, int(edge), int(slot), bytes.fromhex(data)))
    if sys.argv[1:2] == ["--fixture"]:
        OWNED_FIXTURE = True
        del sys.argv[1]
    unittest.main()
