"""Regression vectors for the packed Darwin ABI emitted by intentstore."""

from contextlib import contextmanager
from dataclasses import replace
from types import SimpleNamespace
import unittest

from race_oracle_events import AuditError, Binding, FILE_SIZE, HEADER, SLOT, ZERO, decode_events
from race_oracle_files import (
    CLAIM, CONSUMED, CREATE, EINTR, ENOENT, EEXIST, JOURNAL_KEY, KEY_SIZE, READ_CLOCK, READ_RECORD,
    RECEIPT, RECORD_DOMAINS, RECORD_SIZE, Entry, FileAudit, Metadata, Record, commitment, fingerprint,
)


BINDING = Binding(1, b"n" * 32, b"i" * 32, b"b" * 32, 9, 12)
UID, DIRECTORY, FD = 501, 3, 7
SUBMISSION_CREATE = (0x01000B06, 0o600, 0)
SUBMISSION_EXISTS = (0x01000B06, 0o600, 17)
SUBMISSION_LOOKUP = (0x01000106, 0, 0)
EXCLUSIVE_BINDING = replace(BINDING, lock_grammar=2)


class Capture:
    def __init__(self):
        self.rows = []
        self.scope = 0
        self.fixture = SimpleNamespace(uid=UID, directory_fd=(DIRECTORY,), issued=100, expires=400,
                                       initial={}, final={}, records={})

    def slot(self, code, stage, args=(), *, op=None, fd=0, result=0, errno=0, tag=ZERO):
        index = len(self.rows) + 1
        self.rows.append((index, index, index if op is None else op, self.scope, fd, code, stage,
                          result, errno, *args, *([0] * (6 - len(args))), tag, bytes(16)))
        return index

    @contextmanager
    def span(self, code, args=(), *, fd=0, result=0, errno=0, data=(), tag=ZERO):
        op = self.slot(code, 1, args, fd=fd, tag=tag)
        outer, self.scope = self.scope, op
        yield op
        self.scope = outer
        self.slot(code, 2, data, op=op, fd=op if code == 8 and result >= 0 else fd,
                  result=result, errno=errno)

    def call(self, code, args=(), **kwargs):
        with self.span(code, args, **kwargs) as op:
            return op

    def point(self, code, args, result=1, *, tag=ZERO):
        self.slot(code, 3, args, result=result, tag=tag)

    def raw(self):
        b = BINDING
        header = HEADER.pack(b"NXRAUD01", 1, b.role, b.nonce, b.invocation, b.binary_sha256,
                             b.device, b.inode, len(self.rows), 0, 1, bytes(40))
        return (header + b"".join(SLOT.pack(*row) for row in self.rows)).ljust(FILE_SIZE, b"\0")

    def metadata(self, *, fd=0, size=None, actual=None):
        directory = size is None
        number = DIRECTORY if directory else FD
        inode, mode, links = (12, 0o40700, 2) if directory else (27, 0o100600, 1)
        observed = 512 if directory else size if actual is None else actual
        with self.span(6 if directory else 7, (number,) if directory else (number, size),
                       fd=fd, result=int(directory or observed == size)):
            self.call(9, (number,), fd=fd, data=(9, inode, mode, UID, links, observed))
            checks = ((4, mode, 0o40700), (1, UID, UID)) if directory else (
                (1, UID, UID), (2, links, 1), (3, observed, size), (4, mode, 0o100600))
            for check in checks:
                self.point(10, check, int(check[1] == check[2]))
                if check[1] != check[2]:
                    return
            self.call(11, (number, 256), fd=fd, errno=ENOENT)

    def ready(self):
        with self.span(43, result=1):
            self.metadata()

    def open(self, leaf, flags, mode=0, *, error=0):
        return self.call(8, (DIRECTORY, flags, mode), result=-1 if error else FD, errno=error, tag=leaf)

    def record(self, kind):
        leaf = commitment(BINDING.nonce, 1, f"record-{kind}".encode())
        values = tuple(bytes([domain]) * 32 for domain in range(2, 13))
        item = Record(leaf, values, b"f" * 32, values[2])
        self.fixture.records[kind] = item
        return item

    def fields(self, kind):
        current = self.fixture.records[kind]
        correlation = b"81" if kind == RECEIPT else b""
        for domain in RECORD_DOMAINS:
            value = (commitment(BINDING.nonce, 13, correlation) if domain == 13
                     else current.commitments[domain - 2])
            self.point(21, (domain,), 0, tag=value)
        ordinal = int(kind in (CLAIM, RECEIPT))
        self.point(37, (kind, ordinal, 1, 100, 400, 0), 5 if kind == RECEIPT else 0)

    def publish(self, kind, *, exists=False):
        leaf = self.record(kind).leaf
        result = 1 if exists else 2
        with self.span(2, (kind, int(kind in (CLAIM, RECEIPT)), RECORD_SIZE), result=result, tag=leaf):
            self.ready()
            self.fields(kind)
            with self.span(4, (RECORD_SIZE,), result=result, tag=leaf):
                fd = self.open(leaf, CREATE, 0o600, error=EEXIST if exists else 0)
                if exists:
                    for step in range(1, 7):
                        self.point(44, (step,), -1)
                    return
                self.call(14, (FD, 0o600), fd=fd)
                self.point(44, (1,))
                self.call(15, (FD, RECORD_SIZE, 0), fd=fd, result=-1, errno=EINTR)
                self.call(15, (FD, RECORD_SIZE, 0), fd=fd, result=10)
                self.call(15, (FD, RECORD_SIZE - 10, 10), fd=fd, result=RECORD_SIZE - 10)
                self.point(44, (2,))
                self.metadata(fd=fd, size=RECORD_SIZE)
                self.point(44, (3,))
                self.call(17, (FD, 51), fd=fd)
                self.point(44, (4,))
                self.call(18, (FD,), fd=fd)
                self.point(44, (5,))
                self.call(19, (DIRECTORY,))
                self.point(44, (6,))

    def short_read(self):
        leaf = self.record(CONSUMED).leaf
        with self.span(41):
            with self.span(1, (CONSUMED, RECORD_SIZE), result=1, tag=leaf):
                self.ready()
                fd = self.open(leaf, READ_RECORD)
                self.metadata(fd=fd, size=RECORD_SIZE, actual=10)
                self.point(20, (8, CONSUMED), 0)
                for step in range(1, 10):
                    if step != 8:
                        self.point(20, (step, CONSUMED), -1)
                self.call(18, (FD,), fd=fd)
                self.point(20, (10, CONSUMED))
                self.point(20, (11, CONSUMED), -1)

    def key(self):
        leaf = commitment(BINDING.nonce, 1, JOURNAL_KEY)
        entry = Entry(Metadata(9, 27, 0o100600, UID, 1, KEY_SIZE), fingerprint(b"k" * KEY_SIZE))
        self.fixture.initial[leaf] = self.fixture.final[leaf] = entry
        self.metadata()
        with self.span(3, (KEY_SIZE,), result=1, tag=leaf):
            fd = self.open(leaf, READ_CLOCK)
            self.metadata(fd=fd, size=KEY_SIZE)
            self.call(16, (FD, KEY_SIZE, 0), fd=fd, result=KEY_SIZE)
            self.call(18, (FD,), fd=fd)
            self.call(19, (DIRECTORY,))


def mutate(raw, index, field, value):
    altered = bytearray(raw)
    offset = HEADER.size + (index - 1) * SLOT.size
    row = list(SLOT.unpack_from(altered, offset))
    row[field] = value
    SLOT.pack_into(altered, offset, *row)
    return bytes(altered)


class RaceABITest(unittest.TestCase):
    def lock_capture(self, attempts, *, kind=1, flock_errno=0, open_first=False,
                     skip_regular=False, extra=False, closes=1):
        capture = Capture()
        leaf = commitment(BINDING.nonce, 1, b"social-v1-69696969696969696969696969696969-7")
        opened = any(not row[2] for row in attempts)
        acquired = opened and not flock_errno
        with capture.span(40):
            with capture.span(5, (kind,), result=FD if acquired else -1, tag=leaf):
                if not open_first:
                    capture.metadata()
                for flags, mode, error in attempts:
                    attempt = capture.open(leaf, flags, mode, error=error)
                    if not error:
                        fd = attempt
                if open_first:
                    capture.metadata()
                if opened:
                    if not skip_regular:
                        capture.metadata(fd=fd, size=0)
                    capture.call(13, (FD, 6), fd=fd, result=-1 if flock_errno else 0, errno=flock_errno)
                    if not acquired:
                        for _ in range(closes):
                            capture.call(18, (FD,), fd=fd)
                if extra:
                    capture.call(22, (0, 0))
            if acquired:
                for _ in range(closes):
                    capture.call(18, (FD,), fd=fd)
        return capture, leaf

    def audit_lock(self, raw, fixture, leaf):
        stream = decode_events(raw, EXCLUSIVE_BINDING)
        scope, = stream.all(5)
        return FileAudit(stream, fixture).locks(scope, leaf)

    def test_exclusive_lock_keeps_each_open_result_and_owns_only_the_success(self):
        for attempts in ((SUBMISSION_CREATE,), (SUBMISSION_EXISTS, SUBMISSION_LOOKUP)):
            with self.subTest(attempts=attempts):
                capture, leaf = self.lock_capture(attempts)
                access = self.audit_lock(capture.raw(), capture.fixture, leaf)
                self.assertEqual(access.state, "held")
                self.assertEqual(tuple(op.errno for op in access.lock_opens), tuple(row[2] for row in attempts))
                self.assertEqual(access.opened, access.lock_opens[-1])
                for use in (access.stat, access.flock, access.close):
                    self.assertEqual(use.begin.fd_id, access.opened.begin.op)
                if len(attempts) == 2:
                    first = access.lock_opens[0]
                    self.assertEqual((first.result, first.end.fd_id), (-1, 0))

    def test_exclusive_lock_distinguishes_open_refusals(self):
        for attempts, errnos, state in (
            (((0x01000B06, 0o600, 2),), (2,), "lock-open-io"),
            (((0x01000B06, 0o600, 62),), (62,), "lock-open-io"),
            ((SUBMISSION_EXISTS, (0x01000106, 0, 2)), (17, 2), "lock-open-io"),
            ((SUBMISSION_EXISTS, (0x01000106, 0, 17)), (17, 17), "lock-open-io"),
            ((SUBMISSION_EXISTS, (0x01000106, 0, 62)), (17, 62), "lock-symlink"),
        ):
            with self.subTest(attempts=attempts):
                capture, leaf = self.lock_capture(attempts)
                access = self.audit_lock(capture.raw(), capture.fixture, leaf)
                self.assertEqual(access.state, state)
                self.assertEqual(tuple(op.errno for op in access.lock_opens), errnos)
                self.assertEqual(access.opened.errno, errnos[-1])
                self.assertIsNone(access.close)
                self.assertIsNone(access.flock)

    def test_exclusive_lock_rejects_missing_extra_and_illegal_fallback(self):
        for label, attempts in (
            ("no exclusive open", ()),
            ("only existing open", (SUBMISSION_LOOKUP,)),
            ("missing fallback", (SUBMISSION_EXISTS,)),
            ("duplicated exclusive open", (SUBMISSION_EXISTS, SUBMISSION_EXISTS, SUBMISSION_LOOKUP)),
            ("duplicated fallback", (SUBMISSION_EXISTS, (0x01000106, 0, 2), SUBMISSION_LOOKUP)),
            ("reversed opens", ((0x01000106, 0, 2), SUBMISSION_CREATE)),
            ("fallback after ENOENT", ((0x01000B06, 0o600, 2), SUBMISSION_LOOKUP)),
            ("fallback after success", (SUBMISSION_CREATE, (0x01000106, 0, 2))),
        ):
            with self.subTest(label=label):
                capture, leaf = self.lock_capture(attempts)
                with self.assertRaises(AuditError):
                    self.audit_lock(capture.raw(), capture.fixture, leaf)
        for options in ({"open_first": True}, {"skip_regular": True}, {"extra": True}):
            with self.subTest(options=options):
                capture, leaf = self.lock_capture((SUBMISSION_EXISTS, SUBMISSION_LOOKUP), **options)
                with self.assertRaises(AuditError):
                    self.audit_lock(capture.raw(), capture.fixture, leaf)
        capture, leaf = self.lock_capture(((0x01000306, 0o600, 0),), kind=2)
        self.assertEqual(self.audit_lock(capture.raw(), capture.fixture, leaf).state, "held")
        capture, leaf = self.lock_capture((SUBMISSION_EXISTS, SUBMISSION_LOOKUP), kind=2)
        with self.assertRaises(AuditError):
            self.audit_lock(capture.raw(), capture.fixture, leaf)

    def test_exclusive_lock_rejects_mutated_operands_and_lifetimes(self):
        capture, leaf = self.lock_capture((SUBMISSION_EXISTS, SUBMISSION_LOOKUP), flock_errno=35)
        raw = capture.raw()
        access = self.audit_lock(raw, capture.fixture, leaf)
        self.assertEqual(access.state, "busy")
        first, lookup = access.lock_opens
        stream = decode_events(raw, EXCLUSIVE_BINDING)
        directory = stream.all(9)[0]
        for slot, field, value in (
            (first.begin, 9, DIRECTORY + 1), (lookup.begin, 9, DIRECTORY + 1),
            (first.begin, 10, 0x01000306), (lookup.begin, 10, 0x01000306),
            (first.begin, 11, 0o644), (lookup.begin, 11, 0o600),
            (first.begin, 15, b"f" * 32), (lookup.begin, 15, b"f" * 32),
            (first.end, 4, first.begin.op), (first.end, 8, 2),
            (lookup.end, 4, first.begin.op), (lookup.end, 8, 17),
            (lookup.begin, 3, 1), (directory.end, 10, 99),
            (access.flock.begin, 10, 2), (access.stat.begin, 4, first.begin.op),
        ):
            with self.subTest(slot=slot.index, field=field), self.assertRaises(AuditError):
                self.audit_lock(mutate(raw, slot.index, field, value), capture.fixture, leaf)
        renamed = raw
        for op in (access.scope, first, lookup):
            renamed = mutate(renamed, op.begin.index, 15, b"f" * 32)
        with self.assertRaisesRegex(AuditError, "^open leaf, flags or directory$"):
            self.audit_lock(renamed, capture.fixture, leaf)
        for flock_errno in (0, 35):
            with self.subTest(flock_errno=flock_errno):
                capture, leaf = self.lock_capture((SUBMISSION_EXISTS, SUBMISSION_LOOKUP), flock_errno=flock_errno)
                raw = capture.raw()
                access = self.audit_lock(raw, capture.fixture, leaf)
                broken = mutate(mutate(raw, access.close.end.index, 7, -1), access.close.end.index, 8, 5)
                with self.assertRaisesRegex(AuditError, "missing, duplicated or failed close"):
                    self.audit_lock(broken, capture.fixture, leaf)
                for closes in (0, 2):
                    capture, leaf = self.lock_capture((SUBMISSION_EXISTS, SUBMISSION_LOOKUP),
                                                      flock_errno=flock_errno, closes=closes)
                    with self.assertRaisesRegex(AuditError, "missing, duplicated or failed close"):
                        self.audit_lock(capture.raw(), capture.fixture, leaf)

    def publication(self, *, exists=False):
        capture = Capture()
        with capture.span(40):
            capture.publish(RECEIPT, exists=exists)
        return capture

    def audit_publication(self, raw, fixture):
        stream = decode_events(raw, BINDING)
        scope, = stream.all(2)
        return FileAudit(stream, fixture).publish(scope, fixture.records[RECEIPT].leaf)

    def test_pinned_key_uses_inherited_descriptor_and_parent_inode(self):
        capture = Capture()
        capture.key()
        capture.call(15, (1, 3, 0), result=3)
        raw = capture.raw()
        stream = decode_events(raw, BINDING)
        self.assertEqual(stream.directory_fd, capture.fixture.directory_fd[BINDING.role - 1])
        files = FileAudit(stream, capture.fixture)
        self.assertEqual(files.read_key().state, "verified")
        files.driver_output(required=True, expected_size=3)
        pinned = next(op for op in stream.all(9) if op.begin.fd_id == 0)
        for slot, field, value in ((pinned.end, 10, 99), (pinned.begin, 9, 13),
                                   (stream.all(19)[0].begin, 9, 13)):
            with self.subTest(slot=slot.index), self.assertRaises(AuditError):
                decode_events(mutate(raw, slot.index, field, value), BINDING)

    def test_publication_binds_create_steps_and_record_operands(self):
        capture = self.publication()
        raw = capture.raw()
        stream = decode_events(raw, BINDING)
        self.assertEqual(self.audit_publication(raw, capture.fixture).state, "durable")
        step = stream.all(44)[1].begin
        correlation = next(op.begin for op in stream.all(21) if op.args == (13,))
        checks = (
            (step, 7, 0), (step, 9, 1), (step, 3, stream.all(2)[0].begin.op),
            (correlation, 15, b"X" * 32), (stream.all(37)[0].begin, 13, 401),
            (stream.all(14)[0].begin, 10, 0o644),
            (stream.all(8)[0].begin, 4, stream.all(8)[0].begin.op),
        )
        for slot, field, value in checks:
            with self.subTest(slot=slot.index, field=field), self.assertRaises(AuditError):
                self.audit_publication(mutate(raw, slot.index, field, value), capture.fixture)

    def test_exists_needs_all_skips_and_pre_open_record_fields(self):
        capture = self.publication(exists=True)
        raw = capture.raw()
        stream = decode_events(raw, BINDING)
        self.assertEqual(self.audit_publication(raw, capture.fixture).state, "exists")
        for op in (stream.all(44)[-1], stream.all(37)[0]):
            with self.subTest(code=op.code), self.assertRaises(AuditError):
                self.audit_publication(mutate(raw, op.begin.index, 7, 1), capture.fixture)

    def test_same_number_reopen_cannot_reuse_previous_lifetime(self):
        capture = Capture()
        with capture.span(40):
            capture.publish(CONSUMED)
            capture.publish(RECEIPT)
        raw = capture.raw()
        stream = decode_events(raw, BINDING)
        first, second = stream.all(8)
        self.assertEqual(first.result, second.result)
        first_id = first.begin.op
        second_chmod = stream.all(14)[1]
        tampered = mutate(raw, second_chmod.begin.index, 4, first_id)
        tampered = mutate(tampered, second_chmod.end.index, 4, first_id)
        with self.assertRaises(AuditError):
            decode_events(tampered, BINDING)

    def test_short_record_requires_explicit_skips_under_its_read(self):
        capture = Capture()
        capture.short_read()
        raw = capture.raw()
        stream = decode_events(raw, BINDING)
        scope, = stream.all(1)
        leaf = capture.fixture.records[CONSUMED].leaf
        self.assertEqual(FileAudit(stream, capture.fixture).read(scope, leaf, CONSUMED).state, "short")
        skip = stream.all(20)[1].begin
        altered = decode_events(mutate(raw, skip.index, 7, 1), BINDING)
        with self.assertRaises(AuditError):
            FileAudit(altered, capture.fixture).read(altered.all(1)[0], leaf, CONSUMED)


if __name__ == "__main__":
    unittest.main()
