"""Regression vectors for the packed Darwin ABI emitted by intentstore."""

from contextlib import contextmanager
from types import SimpleNamespace
import unittest

from race_oracle_events import AuditError, Binding, FILE_SIZE, HEADER, SLOT, ZERO, decode_events
from race_oracle_files import (
    CLAIM, CONSUMED, CREATE, EINTR, ENOENT, EEXIST, JOURNAL_KEY, KEY_SIZE, READ_CLOCK, READ_RECORD,
    RECEIPT, RECORD_DOMAINS, RECORD_SIZE, Entry, FileAudit, Metadata, Record, commitment, fingerprint,
)


BINDING = Binding(1, b"n" * 32, b"i" * 32, b"b" * 32, 9, 12)
UID, DIRECTORY, FD = 501, 3, 7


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
