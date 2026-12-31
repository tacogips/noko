"""Business evidence emitted by the native, 951-byte journal ABI."""

from race_oracle_events import require
from race_oracle_files import CLAIM, PREVIEW, RECORD_SIZE, commitment, only, ordered

NATIVE_RECORD_SIZE = RECORD_SIZE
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
        return commitment(self.stream.binding.nonce, domain, value)

    def authorization_operands(self, auth):
        preview = self.preview
        wire = self.fixture.records[CLAIM].commitments[5] if auth.args[5] == 3 else preview[5]
        return self.commitments(auth, ((2, preview[0]), (9, preview[7]), (7, wire),
                                       (6, preview[4]), (10, preview[8]), (11, preview[9])))

    def live(self, parent):
        shared = self.site(parent, 27, (1,), result=1)
        self.site(shared, 27, (2,), result=1)
        return shared
