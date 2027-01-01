"""Offline controls for the parent-only delivery_pipe API.

Each unittest runs its descriptor cases in a fresh interpreter without a
production child. The interposer observes real syscalls in prepare and close.
"""

from collections import Counter
from contextlib import contextmanager, ExitStack
import copy
import errno
import fcntl
from functools import wraps
import os
from pathlib import Path
import resource
import stat
import subprocess
import sys
import unittest
from unittest.mock import patch


EDGES = ((1, 61), (2, 60))
SLOTS = {60, 61}
FIXTURE = False
SAMPLE = b"offline pipe fixture"
PIPE, CLOSE, FCNTL = os.pipe, os.close, fcntl.fcntl
SET_BLOCKING = os.set_blocking
SET_INHERITABLE = os.set_inheritable


def isolated(test):
    @wraps(test)
    def run(self):
        if FIXTURE:
            test(self)
            return
        result = subprocess.run(
            [sys.executable, "-IB", str(Path(__file__).resolve()),
             "--fixture", f"{type(self).__name__}.{test.__name__}"],
            input=b"", capture_output=True, timeout=30, close_fds=True, env={},
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace"))
    return run


def flags(fd):
    return FCNTL(fd, fcntl.F_GETFL), FCNTL(fd, fcntl.F_GETFD)


def assert_closed(test, fd):
    with test.assertRaises(OSError) as caught:
        FCNTL(fd, fcntl.F_GETFD)
    test.assertEqual(caught.exception.errno, errno.EBADF)


def interrupted():
    raise KeyboardInterrupt


def fail(code):
    def raise_error():
        raise OSError(code, "synthetic syscall failure")
    return raise_error


class Syscalls:
    """Record owned generations only. The raw fixture calls bypass the patches."""

    def __init__(self, test, slot):
        self.test = test
        self.slot = slot
        self.events = []
        self.live = {}
        self.acquired = []
        self.sentinels = {}
        self.uncertain = set()
        self.configured = set()
        self.close_attempts = []
        self.faults = {}
        self.landing = None
        self.wrong_lift = False
        self.writer_identity = None

    def record(self, op, role, fd=None):
        self.events.append((op, role, fd))
        action = self.faults.pop((op, role), None)
        if action is not None:
            action()

    def register(self, fd, role):
        self.test.assertNotIn(fd, self.live)
        self.test.assertNotIn(fd, self.sentinels)
        self.live[fd] = role
        self.acquired.append((role, fd))

    def sentinel(self, number=None):
        """Hold a fresh synthetic pipe reader, optionally at a free exact number."""
        read, write = PIPE()
        try:
            if number is not None:
                if read != number:
                    self.test.assertNotEqual(write, number)
                    duplicate = FCNTL(read, fcntl.F_DUPFD_CLOEXEC, number)
                    CLOSE(read)
                    read = duplicate
                self.test.assertEqual(read, number)
            os.write(write, SAMPLE)
            self.sentinels[read] = (os.fstat(read), flags(read))
        except BaseException:
            CLOSE(read)
            raise
        finally:
            CLOSE(write)
        return read

    def pipe(self):
        self.record("pipe", None)
        read, write = PIPE()
        if self.landing is not None:
            role, slot = self.landing
            source = read if role == "R" else write
            duplicate = FCNTL(source, fcntl.F_DUPFD_CLOEXEC, slot)
            CLOSE(source)
            if role == "R":
                read = duplicate
            else:
                write = duplicate
        self.register(read, "R")
        self.register(write, "W")
        self.writer_identity = os.fstat(write)
        self.events.extend((("acquire", "R", read), ("acquire", "W", write)))
        for fd in (read, write):
            self.test.assertTrue(flags(fd)[1] & fcntl.FD_CLOEXEC)
        return read, write

    def role(self, fd):
        if fd in self.live:
            return self.live[fd]
        self.test.assertIn(fd, SLOTS, f"unexpected descriptor probe on {fd}")
        return "slot"

    def get_fd(self, fd):
        self.record("getfd", self.role(fd), fd)
        return FCNTL(fd, fcntl.F_GETFD)

    def get_fl(self, fd):
        op = "getfl" if fd in self.configured else "readfl"
        self.record(op, self.live[fd], fd)
        return FCNTL(fd, fcntl.F_GETFL)

    def set_blocking(self, fd, blocking):
        self.record("setfl", self.live[fd], fd)
        self.test.assertIs(blocking, False)
        SET_BLOCKING(fd, blocking)
        self.configured.add(fd)

    def fcntl(self, fd, command, *args):
        if command == fcntl.F_GETFD:
            return self.get_fd(fd)
        if command == fcntl.F_GETFL:
            return self.get_fl(fd)
        if command == fcntl.F_SETFL:
            self.record("setfl", self.live[fd], fd)
            self.test.assertTrue(args[0] & os.O_NONBLOCK)
            result = FCNTL(fd, command, *args)
            self.configured.add(fd)
            return result
        self.test.assertEqual(command, fcntl.F_DUPFD_CLOEXEC)
        self.test.assertEqual(self.live.get(fd), "W")
        self.test.assertEqual(args, (self.slot,))
        self.record("duplicate", "W", fd)
        duplicate = FCNTL(fd, command, 62 if self.wrong_lift else self.slot)
        self.register(duplicate, "T")
        self.events.append(("acquire", "T", duplicate))
        return duplicate

    def close(self, fd):
        role = self.live.pop(fd, None)
        self.close_attempts.append((role, fd))
        self.test.assertIsNotNone(role, f"close of unowned or recycled descriptor {fd}")
        try:
            self.record("before_close", role, fd)
        except BaseException:
            self.uncertain.add(fd)
            raise
        CLOSE(fd)
        self.record("close", role, fd)

    def forbid(self, *_args, **_kwargs):
        self.events.append(("forbidden", None, None))
        self.test.fail("unexpected descriptor mutation or child creation")

    @contextmanager
    def observe(self):
        with ExitStack() as stack:
            for module, name, wrapper in (
                (os, "pipe", self.pipe),
                (os, "close", self.close),
                (os, "set_blocking", self.set_blocking),
                (os, "get_blocking", lambda fd: not self.get_fl(fd) & os.O_NONBLOCK),
                (os, "get_inheritable", lambda fd: not self.get_fd(fd) & fcntl.FD_CLOEXEC),
                (os, "set_inheritable", self.forbid),
                (os, "dup", self.forbid),
                (os, "dup2", self.forbid),
                (os, "closerange", self.forbid),
                (os, "posix_spawn", self.forbid),
                (subprocess, "Popen", self.forbid),
                (fcntl, "fcntl", self.fcntl),
            ):
                stack.enter_context(patch.object(module, name, wrapper))
            yield

    def assert_released(self):
        self.test.assertEqual(Counter(self.close_attempts), Counter(self.acquired))
        self.test.assertFalse(self.live)
        self.test.assertFalse(self.faults)
        self.test.assertNotIn(("forbidden", None, None), self.events)
        for _, fd in self.acquired:
            if fd in self.uncertain:
                # The injected interruption reported failure without releasing
                # the kernel reference. The abandoned number was never retried.
                FCNTL(fd, fcntl.F_GETFD)
                continue
            if fd in self.sentinels:
                continue
            assert_closed(self.test, fd)
        for fd, (identity, original_flags) in self.sentinels.items():
            current = os.fstat(fd)
            self.test.assertEqual((current.st_dev, current.st_ino, current.st_mode),
                                  (identity.st_dev, identity.st_ino, identity.st_mode))
            self.test.assertEqual(flags(fd), original_flags)
            self.test.assertEqual(os.read(fd, len(SAMPLE)), SAMPLE)
            self.test.assertEqual(os.read(fd, 1), b"")

    def teardown(self):
        # Recover fixture descriptors if an assertion or the owner fails.
        for fd in self.live.keys() | self.sentinels.keys() | self.uncertain:
            try:
                CLOSE(fd)
            except OSError as error:
                if error.errno != errno.EBADF:
                    raise


class ParentPipeTests(unittest.TestCase):
    @contextmanager
    def case(self, slot):
        # Clean each subtest before the next one, including assertion failures.
        assert_closed(self, slot)
        rig = Syscalls(self, slot)
        try:
            yield rig
        finally:
            rig.teardown()

    def rejected_prepare(self, edge, rig, error=Exception):
        # Allow a specific documented refusal class or a native syscall error.
        # Never count a test assertion raised by the interposer as a refusal.
        with rig.observe(), self.assertRaises(error) as caught:
            delivery_pipe.prepare(edge)
        self.assertNotIsInstance(caught.exception, AssertionError)
        rig.assert_released()

    def assert_spent(self, owner):
        with self.assertRaises(Exception) as caught:
            owner.pass_fds()
        self.assertNotIsInstance(caught.exception, AssertionError)
        owner.close()
        owner.close()

    @isolated
    def test_prepare_borrows_exact_noninheritable_writer_and_context_releases(self):
        for edge, slot in EDGES:
            with self.subTest(edge=edge), self.case(slot) as rig:
                rig.sentinel(121 - slot)
                rig.sentinel()
                with rig.observe():
                    owner = delivery_pipe.prepare(edge)
                    with owner as entered:
                        self.assertIs(entered, owner)
                        passed = owner.pass_fds()
                        self.assertIs(type(passed), tuple)
                        self.assertEqual(passed, (slot,))
                        read = dict(rig.acquired)["R"]
                        self.assertEqual(rig.live, {read: "R", slot: "T"})
                        self.assertEqual([role for role, _ in rig.close_attempts], ["W"])
                        assert_closed(self, dict(rig.acquired)["W"])

                        self.assertEqual(rig.events[:4], [
                            ("getfd", "slot", slot), ("pipe", None, None),
                            ("acquire", "R", read), ("acquire", "W", dict(rig.acquired)["W"]),
                        ])
                        lift = next(i for i, event in enumerate(rig.events)
                                    if event[:2] == ("duplicate", "W"))
                        for role in ("R", "W"):
                            prior = [op for op, ref, _ in rig.events[:lift] if ref == role]
                            change = prior.index("setfl")
                            self.assertIn("getfl", prior[change + 1:])
                            self.assertIn("getfd", prior)
                        for fd, access in ((read, os.O_RDONLY), (slot, os.O_WRONLY)):
                            status, descriptor = flags(fd)
                            self.assertEqual(status & os.O_ACCMODE, access)
                            self.assertTrue(status & os.O_NONBLOCK)
                            self.assertTrue(descriptor & fcntl.FD_CLOEXEC)
                            self.assertTrue(stat.S_ISFIFO(os.fstat(fd).st_mode))
                        writer = os.fstat(slot)
                        self.assertEqual((writer.st_dev, writer.st_ino),
                                         (rig.writer_identity.st_dev, rig.writer_identity.st_ino))
                        self.assertEqual(os.write(slot, SAMPLE), len(SAMPLE))
                        self.assertEqual(os.read(read, len(SAMPLE)), SAMPLE)
                        with self.assertRaises(BlockingIOError):
                            os.read(read, 1)
                        display = (repr(owner), str(owner))
                        for text in display:
                            self.assertNotIn(SAMPLE.decode(), text)
                            self.assertNotIn(str(passed), text)
                            self.assertNotIn("fd=", text)
                        for copier in (copy.copy, copy.deepcopy):
                            with self.assertRaises(Exception) as caught:
                                copier(owner)
                            self.assertNotIsInstance(caught.exception, AssertionError)
                    self.assertEqual((repr(owner), str(owner)), display)
                    self.assert_spent(owner)
                rig.assert_released()

    @isolated
    def test_two_abandoned_owners_hold_disjoint_pipes(self):
        with self.case(61) as delivery, self.case(60) as export:
            with delivery.observe():
                first = delivery_pipe.prepare(1)
                self.assertEqual(first.pass_fds(), (61,))
            with export.observe():
                second = delivery_pipe.prepare(2)
                self.assertEqual(second.pass_fds(), (60,))
                self.assertEqual(export.events[:2], [("getfd", "slot", 60), ("pipe", None, None)])
            delivery_read = dict(delivery.acquired)["R"]
            export_read = dict(export.acquired)["R"]
            self.assertEqual(os.write(61, b"d"), 1)
            self.assertEqual(os.write(60, b"e"), 1)
            self.assertEqual(os.read(delivery_read, 1), b"d")
            self.assertEqual(os.read(export_read, 1), b"e")
            with delivery.observe():
                first.close()
                self.assert_spent(first)
            self.assertEqual(os.write(60, b"e"), 1)
            self.assertEqual(os.read(export_read, 1), b"e")
            with export.observe():
                second.close()
                self.assert_spent(second)
            # The second pipe may have reused W from the first setup.
            delivery.assert_released()
            export.assert_released()

    @isolated
    def test_invalid_edges_have_no_descriptor_effect(self):
        for edge in (True, False, 0, 3, -1, 1.0, 2.0, "1", None):
            with self.subTest(edge=edge), self.case(61) as rig:
                self.rejected_prepare(edge, rig)
                self.assertEqual(rig.events, [])

    @isolated
    def test_target_occupied_or_indeterminate_stops_before_pipe(self):
        for edge, slot in EDGES:
            for cause in ("occupied", errno.EIO, errno.EINTR):
                with self.subTest(edge=edge, cause=cause), self.case(slot) as rig:
                    rig.sentinel(121 - slot)
                    if cause == "occupied":
                        rig.sentinel(slot)
                    else:
                        rig.faults["getfd", "slot"] = fail(cause)
                    self.rejected_prepare(edge, rig)
                    self.assertEqual(rig.events, [("getfd", "slot", slot)])

    @isolated
    def test_real_soft_limit_below_exact_transfer_number(self):
        for edge, slot in EDGES:
            with self.subTest(edge=edge), self.case(slot) as rig:
                soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
                self.assertTrue(soft == resource.RLIM_INFINITY or soft > slot)
                resource.setrlimit(resource.RLIMIT_NOFILE, (slot, hard))
                try:
                    self.rejected_prepare(edge, rig)
                    self.assertIn(("duplicate", "W", dict(rig.acquired)["W"]), rig.events)
                    self.assertEqual([role for role, _ in rig.acquired], ["R", "W"])
                finally:
                    resource.setrlimit(resource.RLIMIT_NOFILE, (soft, hard))

    @isolated
    def test_pipe_and_duplicate_failures_before_acquisition(self):
        for edge, slot in EDGES:
            for op, role, expected in (("pipe", None, []),
                                       ("duplicate", "W", ["R", "W"])):
                for code in (errno.EMFILE, errno.EIO, errno.EINTR, None):
                    with self.subTest(edge=edge, op=op, code=code), self.case(slot) as rig:
                        rig.faults[op, role] = interrupted if code is None else fail(code)
                        self.rejected_prepare(edge, rig, KeyboardInterrupt if code is None else Exception)
                        self.assertEqual([ref for ref, _ in rig.acquired], expected)

    @isolated
    def test_interruption_after_pipe_return_cleans_both_ends(self):
        for edge, slot in EDGES:
            with self.subTest(edge=edge), self.case(slot) as rig:
                # Raise at the first flag syscall after the real pipe tuple returned.
                for op in ("getfd", "readfl", "getfl", "setfl"):
                    for role in ("R", "W"):
                        rig.faults[op, role] = interrupted_once(rig)
                self.rejected_prepare(edge, rig, KeyboardInterrupt)
                self.assertEqual([ref for ref, _ in rig.acquired], ["R", "W"])
                self.assertEqual(len([op for op, _, _ in rig.events
                                      if op in ("getfd", "readfl", "getfl", "setfl")]), 2)

    @isolated
    def test_reserved_landing_for_each_end_and_either_slot(self):
        for edge, slot in EDGES:
            for role in ("R", "W"):
                for reserved in sorted(SLOTS):
                    with self.subTest(edge=edge, role=role, reserved=reserved), self.case(slot) as rig:
                        assert_closed(self, reserved)
                        rig.landing = role, reserved
                        self.rejected_prepare(edge, rig)
                        self.assertEqual(dict(rig.acquired)[role], reserved)
                        self.assertEqual(rig.events[:2], [("getfd", "slot", slot), ("pipe", None, None)])
                        self.assertEqual(len(rig.acquired), 2)
                        self.assertEqual({op for op, _, _ in rig.events[2:]},
                                         {"acquire", "before_close", "close"})

    @isolated
    def test_each_flag_syscall_error_stops_before_lift(self):
        for edge, slot in EDGES:
            for role in ("R", "W"):
                for op in ("setfl", "getfl", "getfd"):
                    with self.subTest(edge=edge, role=role, op=op), self.case(slot) as rig:
                        rig.faults[op, role] = fail(errno.EIO)
                        self.rejected_prepare(edge, rig)
                        self.assertEqual([ref for ref, _ in rig.acquired], ["R", "W"])
                        self.assertFalse(any(op == "duplicate" for op, _, _ in rig.events))

    @isolated
    def test_wrong_flag_samples_refuse_before_lift(self):
        for edge, slot in EDGES:
            for role in ("R", "W"):
                for op, mutate in (("getfl", SET_BLOCKING), ("getfd", SET_INHERITABLE)):
                    with self.subTest(edge=edge, role=role, op=op), self.case(slot) as rig:
                        def corrupt():
                            mutate(dict(rig.acquired)[role], True)
                        rig.faults[op, role] = corrupt
                        self.rejected_prepare(edge, rig)
                        self.assertEqual([ref for ref, _ in rig.acquired], ["R", "W"])
                        self.assertFalse(any(op == "duplicate" for op, _, _ in rig.events))

    @isolated
    def test_wrong_duplicate_is_real_and_released(self):
        for edge, slot in EDGES:
            with self.subTest(edge=edge), self.case(slot) as rig:
                rig.wrong_lift = True
                self.rejected_prepare(edge, rig)
                self.assertEqual([ref for ref, _ in rig.acquired], ["R", "W", "T"])
                duplicate = dict(rig.acquired)["T"]
                self.assertNotIn(duplicate, SLOTS)
                assert_closed(self, slot)

    @isolated
    def test_interruption_at_drop_w_after_lift_cleans_all_ends(self):
        for edge, slot in EDGES:
            with self.subTest(edge=edge), self.case(slot) as rig:
                # The lift returned before the surfaced interruption at the W
                # close boundary. Even with an uncertain W, both R and T unwind.
                rig.faults["before_close", "W"] = interrupted
                self.rejected_prepare(edge, rig, KeyboardInterrupt)
                self.assertEqual([ref for ref, _ in rig.acquired], ["R", "W", "T"])
                self.assertEqual(rig.close_attempts[0][0], "W")
                self.assertEqual(rig.uncertain, {dict(rig.acquired)["W"]})

    @isolated
    def test_drop_w_failure_with_reuse_and_two_failing_unwind_closes(self):
        for edge, slot in EDGES:
            for code in (errno.EIO, errno.EINTR):
                with self.subTest(edge=edge, code=code), self.case(slot) as rig:
                    def reuse_writer():
                        rig.sentinel(dict(rig.acquired)["W"])
                        fail(code)()
                    rig.faults["close", "W"] = reuse_writer
                    rig.faults["close", "R"] = fail(errno.EINTR)
                    rig.faults["close", "T"] = fail(errno.EIO)
                    self.rejected_prepare(edge, rig)
                    self.assertEqual(rig.close_attempts[0][0], "W")
                    self.assertEqual([ref for ref, _ in rig.acquired], ["R", "W", "T"])

    @isolated
    def test_public_close_and_context_exit_report_faults_and_never_retry(self):
        for edge, slot in EDGES:
            for context in (False, True):
                for failures in (("R",), ("T",), ("R", "T")):
                    for code in (errno.EIO, errno.EINTR):
                        with self.subTest(edge=edge, context=context, failures=failures,
                                          code=code), self.case(slot) as rig, rig.observe():
                            owner = delivery_pipe.prepare(edge)

                            def replace_and_fail(role):
                                rig.sentinel(dict(rig.acquired)[role])
                                fail(code)()

                            for role in failures:
                                rig.faults["close", role] = lambda role=role: replace_and_fail(role)

                            def transfer_is_already_invalid():
                                with self.assertRaises(Exception) as spent:
                                    owner.pass_fds()
                                self.assertNotIsInstance(spent.exception, AssertionError)

                            rig.faults["before_close", "T"] = transfer_is_already_invalid
                            with self.assertRaises(Exception) as caught:
                                if context:
                                    with owner:
                                        pass
                                else:
                                    owner.close()
                            self.assertNotIsInstance(caught.exception, AssertionError)
                            self.assert_spent(owner)
                            rig.assert_released()

    @isolated
    def test_context_body_error_is_propagated_with_checked_cleanup(self):
        class BodyError(Exception):
            pass

        for edge, slot in EDGES:
            with self.subTest(edge=edge), self.case(slot) as rig, rig.observe():
                owner = delivery_pipe.prepare(edge)
                problem = BodyError()
                with self.assertRaises(BodyError) as caught:
                    with owner:
                        raise problem
                self.assertIs(caught.exception, problem)
                self.assert_spent(owner)
                rig.assert_released()


def interrupted_once(rig):
    def stop():
        rig.faults.clear()
        raise KeyboardInterrupt
    return stop


if __name__ == "__main__":
    if sys.argv[1:2] == ["--fixture"]:
        FIXTURE = True
        del sys.argv[1]
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import delivery_pipe

    unittest.main()
