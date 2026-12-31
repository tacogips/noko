"""Business evidence emitted by the native, 951-byte journal ABI."""

import hmac

from race_oracle_events import ZERO, require
from race_oracle_files import CLAIM, PREVIEW, RECEIPT, READ_CLOCK, FileAccess, commitment, only, ordered

NATIVE_RECORD_SIZE = 951
LEGACY_RECORD_SIZE = 919


class NativeEvidence:
    def __init__(self, stream, fixture, files):
        self.stream = stream
        self.fixture = fixture
        self.files = files
        self.preview = fixture.records[PREVIEW].commitments

    def children(self, parent, code):
        scope_id = 0 if parent is None else parent.begin.op
        return tuple(op for op in self.stream.all(code) if op.begin.scope == scope_id)

    def site(self, parent, code, args=(), result=0):
        matches = tuple(op for op in self.children(parent, code) if op.args == args)
        op = self.files.take(only(matches, "missing or duplicated scoped business operation"))
        require(op.result == result, "scoped business result disagrees with fixture")
        return op

    def commitments(self, parent, expected):
        observed = tuple(self.files.take(op) for op in self.children(parent, 21))
        require(tuple((op.args[0], op.begin.commitment) for op in observed) == tuple(expected),
                "live operand commitments disagree with fixture")
        ordered(*observed)
        return observed

    def fixed_commitment(self, domain, value):
        """Commit a fixed standalone vector operand from domains 13 and 14."""
        return hmac.digest(self.stream.binding.nonce, bytes([domain]) + value, "sha256")

    def directory(self, parent):
        directory = self.files.take(only(self.children(parent, 6), "missing or duplicated pinned directory check"))
        require(self.files.directory(directory) == self.fixture.directory_fd[self.stream.binding.role - 1],
                "unexpected directory descriptor")
        return directory

    def key_read(self, bind_identity):
        """Bind the driver's pre-admission private key read to the pinned inventory."""
        leaf = commitment(self.stream.binding.nonce, 1, b"x-journal-key")
        entry = self.fixture.initial.get(leaf)
        require(entry is not None and entry.metadata.size == 32 and not entry.metadata.extended_acl,
                "missing or unsafe inventoried journal key")
        scope = self.site(None, 3, (32,), result=1)
        require(scope.begin.commitment == leaf, "unexpected driver key leaf")
        opened = self.files.open(scope, leaf, READ_CLOCK, 0)
        require(opened.result >= 0, "driver journal key did not open")
        regular, stat, failure = self.files.regular(scope, opened, 32)
        require(not failure, "unsafe driver journal key")
        io = self.files.chunks(opened, 16, 32)
        close = self.files.fd(opened, 18)
        sync = self.files.sync_dir(scope)
        ordered(opened, regular, *io, close, sync)
        bind_identity(FileAccess(scope, opened, stat=stat), self.fixture.initial, leaf)
        return scope

    def readiness(self, parent):
        ready = self.site(parent, 43, result=1)
        self.directory(ready)
        return ready

    def record(self, scope, kind, active, *, after, before=None):
        if not active:
            self.commitments(scope, ())
            require(not self.children(scope, 37), "fields on an unverified record")
            return
        record = self.fixture.records[kind]
        domains = (2, 12, 3, 4, 5, 6, 7, 8, 9, 10, 11)
        expected = [(domain, record.commitments[domain - 2]) for domain in domains]
        expected.append((13, self.fixed_commitment(13, b"81" if kind == RECEIPT else b"")))
        operands = self.commitments(scope, expected)
        fields = self.site(scope, 37, (kind, int(kind in (CLAIM, RECEIPT)), 1,
                                     self.fixture.issued, self.fixture.expires, 0),
                           result=5 if kind == RECEIPT else 0)
        ordered(after, *operands, fields, *((before,) if before is not None else ()))

    def authorization_operands(self, auth):
        preview = self.preview
        wire = self.fixture.records[CLAIM].commitments[5] if auth.args[5] == 3 else preview[5]
        return self.commitments(auth, ((2, preview[0]), (9, preview[7]), (7, wire),
                                       (6, preview[4]), (10, preview[8]), (11, preview[9])))

    def live(self, parent):
        shared = self.site(parent, 27, (1,), result=1)
        self.site(shared, 27, (2,), result=1)
        return shared
