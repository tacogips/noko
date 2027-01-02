"""Journal and kernel-operation checks for X race evidence."""

from dataclasses import dataclass
from hashlib import sha256
import hmac

from race_oracle_events import ZERO, require

PREVIEW, CONSUMED, ACTION, CLAIM, RECEIPT, RESOLUTION = range(1, 7)
RECORD_SIZE = 951
CLOCK_SIZE, KEY_SIZE = 16, 32
JOURNAL_KEY = b"x-journal-key"
RECORD_DOMAINS = (2, 12, *range(3, 12), 13)
ENOENT, EINTR, EIO, EEXIST, EWOULDBLOCK, ELOOP = 2, 4, 5, 17, 35, 62
NOFOLLOW, CLOEXEC, NONBLOCK = 0x100, 0x1000000, 4
READ_CLOCK = NOFOLLOW | CLOEXEC | NONBLOCK
READ_RECORD = READ_CLOCK | 2
OPEN_LOCK = READ_RECORD | 0x200
OPEN_LOCK_EXCLUSIVE = OPEN_LOCK | 0x800
CREATE = NOFOLLOW | CLOEXEC | 0x200 | 0x800 | 1


def commitment(nonce, domain, data):
    """Fixture-side opaque comparison. Only the resulting digest enters slots."""
    require(type(nonce) is bytes and len(nonce) == 32 and nonce != ZERO
            and type(data) is bytes and 1 <= domain <= 14
            and (domain == 1 and 0 < len(data) < 128 and b"\0" not in data
                 or domain in (2, 12) and len(data) == 16
                 or (3 <= domain <= 11 or domain == 14) and len(data) == 32
                 or domain == 13 and len(data) <= 512), "commitment input bounds")
    return hmac.digest(nonce, bytes([domain]) + data, "sha256")


@dataclass(frozen=True)
class Metadata:
    device: int
    inode: int
    mode: int
    uid: int
    links: int
    size: int
    extended_acl: bool = False

    def scalars(self):
        return (self.device, self.inode, self.mode, self.uid, self.links, self.size)


@dataclass(frozen=True)
class Entry:
    """An independently inventoried leaf, named only by domain-1 commitment.

    fingerprint is SHA-256 of the exact bytes for a file, including empty
    locks, or of the link target for the separately provisioned symlink fault.
    """
    metadata: Metadata
    fingerprint: bytes


@dataclass(frozen=True)
class Record:
    """Independent expected record, containing only its scoped commitments."""
    leaf: bytes
    commitments: tuple
    fingerprint: bytes
    parent_as_tag: bytes


def _framed_digest(*fields):
    digest = sha256()
    for field in fields:
        digest.update(len(field).to_bytes(8, "little"))
        digest.update(field)
    return digest.hexdigest().encode("ascii")


def fixture_leaves(preview_prefix):
    """Reconstruct the private fixture coordinates from canonical Preview bytes."""
    require(type(preview_prefix) is bytes and len(preview_prefix) == RECORD_SIZE - 32,
            "preview prefix extent")
    intent = preview_prefix[12:28].hex().encode("ascii")
    shared = (bytes((1,)) + bytes(7), preview_prefix[44:76], preview_prefix[140:172])
    action = _framed_digest(b"noko.social.action.v1", *shared, preview_prefix[172:204])
    resource = _framed_digest(b"noko.social.resource.v1", *shared)
    leaves = {kind: b"social-v1-" + intent + b"-" + str(kind).encode("ascii")
              for kind in (PREVIEW, CONSUMED, CLAIM, RECEIPT, RESOLUTION, 7)}
    for kind in (CLAIM, RECEIPT, RESOLUTION):
        leaves[kind] += b"00000001"
    leaves[ACTION] = b"social-action-v1-" + action + preview_prefix[28:44].hex().encode("ascii")
    leaves["clock"] = b"x-time-" + intent
    leaves["resource"] = b"social-lock-v1-" + resource
    leaves["submission"] = leaves.pop(7)
    return leaves


def record_evidence(*, nonce, leaf, expected_prefix, observed, key):
    """Compare packed record fields and authenticate the independently read leaf.

    expected_prefix is the 919 canonical bytes before tag reconstructed from
    fixture semantics. observed is the exact inspector read of the leaf.
    key is the isolated synthetic journal key, never serialized or returned.
    """
    require(type(key) is bytes and len(key) == 32 and key != ZERO
            and type(expected_prefix) is bytes and len(expected_prefix) == RECORD_SIZE - 32
            and type(observed) is bytes and len(observed) == RECORD_SIZE
            and observed[:-32] == expected_prefix
            and observed[:8] == b"NOKOSOC\x01" and observed[9:12] == b"\x01\x12\x00"
            and observed[12:28] != bytes(16) and observed[28:44] == bytes(16)
            and observed[388:392] == (1).to_bytes(4, "little"),
            "independent record fields")
    tag = hmac.digest(key, expected_prefix, "sha256")
    require(hmac.compare_digest(tag, observed[-32:]), "independent record authentication")
    kind = observed[8]
    require(PREVIEW <= kind <= RECEIPT and
            int.from_bytes(observed[392:396], "little") == int(kind in (CLAIM, RECEIPT))
            and observed[396:404] == bytes(8) and observed[404] == (5 if kind == RECEIPT else 0)
            and int.from_bytes(observed[405:407], "little") <= 512, "one-phase record coordinates")
    correlation = b"81" if kind == RECEIPT else b""
    require(observed[405:-32] == len(correlation).to_bytes(2, "little") + correlation.ljust(512, b"\0"),
            "record correlation differs from selected post")
    require(leaf == fixture_leaves(expected_prefix)[kind], "authenticated record is on the wrong leaf")
    data = {
        2: observed[12:28], 3: observed[204:236], 4: tag,
        5: observed[268:300], 6: observed[108:140], 7: observed[300:332],
        8: observed[332:364], 9: observed[236:268], 10: observed[44:76],
        11: observed[76:108], 12: observed[28:44],
    }
    return Record(commitment(nonce, 1, leaf),
                  tuple(commitment(nonce, i, data[i]) for i in range(2, 13)),
                  fingerprint(observed), commitment(nonce, 4, data[5]))


def fingerprint(data):
    return sha256(data).digest()


def ordered(*operations):
    require(all(a.end.ticket < b.begin.ticket for a, b in zip(operations, operations[1:])),
            "impossible synchronous operation order")


def only(items, reason):
    require(len(items) == 1, reason)
    return items[0]


def good(op):
    require(op.result == 0 and op.errno == 0, "failed syscall")


@dataclass
class FileAccess:
    scope: object
    opened: object
    stat: object = None
    close: object = None
    io: tuple = ()
    flock: object = None
    state: str = ""
    directory_sync: object = None
    lock_opens: tuple = ()


class FileAudit:
    def __init__(self, stream, fixture):
        self.stream = stream
        self.fixture = fixture
        self.used = set()

    def take(self, op):
        require(op.begin.op not in self.used, "operation attributed twice")
        self.used.add(op.begin.op)
        return op

    def nested(self, scope, code, *, recursive=True):
        return self.stream.within(scope, code=code, recursive=recursive)

    def one(self, scope, code):
        return self.take(only(self.nested(scope, code, recursive=False),
                              "missing or duplicated scoped file operation"))

    def related_fd(self, opened, code):
        return tuple(op for op in self.stream.all(code) if op.begin.fd_id == opened.begin.op)

    def fd(self, opened, code):
        return self.take(only(self.related_fd(opened, code), "missing or duplicated descriptor operation"))

    def metadata(self, scope, access, size, *, directory=False):
        check_scope = self.one(scope, 6 if directory else 7) if scope.code not in (6, 7) else scope
        stat = self.one(check_scope, 9)
        good(stat)
        require(stat.begin.fd_id == access.begin.fd_id and stat.args == access.args[:1],
                "metadata descriptor mismatch")
        device, inode, mode, uid, links, observed = stat.data
        require(device == self.stream.binding.device and inode > 0 and observed >= 0
                and uid >= 0 and mode >= 0 and links >= 0, "unexpected fstat identity")
        if directory:
            require(inode == self.stream.binding.inode, "fstat on unpinned directory")
        require(directory or inode != self.stream.binding.inode, "regular file aliases pinned directory")
        checks = tuple(self.take(op) for op in self.nested(check_scope, 10, recursive=False))
        expected = ((4, mode, 0o40700), (1, uid, self.fixture.uid)) if directory else (
            (1, uid, self.fixture.uid), (2, links, 1), (3, observed, size), (4, mode, 0o100600),
        )
        taken = []
        for row in expected:
            taken.append(row)
            if row[1] != row[2]:
                break
        require(tuple(op.args for op in checks) == tuple(taken)
                and all(op.result == int(op.args[1] == op.args[2]) for op in checks),
                "metadata check order, values or result")
        acl = self.nested(check_scope, 11, recursive=False)
        frees = self.nested(check_scope, 12, recursive=False)
        failure = taken[-1][0] if taken[-1][1] != taken[-1][2] else 0
        if failure:
            require(not acl and not frees, "ACL after failed metadata")
            ordered(stat, *checks)
        else:
            lookup = self.take(only(acl, "missing or duplicated ACL lookup"))
            require(lookup.args == (access.args[0], 0x100)
                    and lookup.begin.fd_id == access.begin.fd_id, "ACL descriptor or kind")
            ordered(stat, *checks, lookup)
            if lookup.result == 1:
                require(lookup.errno == 0, "ACL pointer with errno")
                free = self.take(only(frees, "ACL free missing or duplicated"))
                good(free)
                ordered(lookup, free)
                failure = 5
            else:
                require(lookup.result == 0 and not frees, "invalid ACL lookup")
                if lookup.errno != ENOENT:
                    failure = 5
        require(check_scope.result == int(failure == 0), "metadata summary disagrees with checks")
        return check_scope, stat, failure

    def directory(self, scope):
        require(scope.code == 6 and scope.begin.fd_id == 0
                and scope.args == (self.stream.directory_fd,), "pinned directory lifetime encoding")
        _, stat, failure = self.metadata(scope, scope, None, directory=True)
        require(not failure, "unsafe pinned directory")
        self.complete(scope)
        return stat.args[0]

    def ready(self, scope):
        require(scope.code == 43 and scope.result == 1, "journal readiness failed")
        self.directory(self.one(scope, 6))
        self.complete(scope)
        return scope

    def open(self, scope, leaf, flags, mode):
        opened = self.one(scope, 8)
        self._open_operands(opened, leaf, flags, mode)
        return opened

    def _open_operands(self, opened, leaf, flags, mode):
        require(opened.begin.commitment == leaf and opened.args == (self.stream.directory_fd, flags, mode),
                "open leaf, flags or directory")

    def _submission_opens(self, scope, leaf):
        role = self.stream.binding.role
        require(self.stream.directory_fd == self.fixture.directory_fd[role - 1],
                "exclusive submission used a different directory descriptor than its inherited pin")
        opens = self.nested(scope, 8, recursive=False)
        require(bool(opens), "missing exclusive submission open")
        first = opens[0]
        self._open_operands(first, leaf, OPEN_LOCK_EXCLUSIVE, 0o600)
        fallback = (first.result, first.errno) == (-1, EEXIST)
        require(len(opens) == 1 + fallback, "submission lookup must occur exactly once iff exclusive create returned EEXIST")
        if fallback:
            self._open_operands(opens[1], leaf, READ_RECORD, 0)
        return tuple(self.take(opened) for opened in opens)

    def sync_dir(self, scope):
        synced = self.one(scope, 19)
        good(synced)
        require(synced.args == (self.stream.directory_fd,),
                "sync on unpinned directory")
        return synced

    def chunks(self, opened, code, size):
        actual = tuple(self.take(op) for op in self.related_fd(opened, code))
        offset = 0
        for chunk in actual:
            require(offset < size and chunk.args == (opened.result, size - offset, offset),
                    "nonmonotone or extra payload I/O")
            if chunk.result == -1 and chunk.errno == EINTR:
                continue
            require(chunk.errno == 0 and 0 < chunk.result <= size - offset, "payload I/O failure")
            offset += chunk.result
        require(offset == size, "incomplete payload I/O")
        ordered(opened, *actual)
        return actual

    def regular(self, scope, opened, size):
        regular = self.one(scope, 7)
        require(regular.args == (opened.result, size) and regular.begin.fd_id == opened.begin.op,
                "regular check on wrong descriptor or extent")
        return self.metadata(regular, regular, size)

    def locks(self, scope, leaf):
        self.take(scope)
        exclusive = self.stream.binding.lock_grammar == 2 and scope.args == (1,)
        opens = self._submission_opens(scope, leaf) if exclusive else (self.open(scope, leaf, OPEN_LOCK, 0o600),)
        opened = opens[-1]
        access = FileAccess(scope, opened, lock_opens=opens)
        directory = self.one(scope, 6)
        self.directory(directory)
        ordered(directory, *opens)
        if opened.result < 0:
            require(scope.result == -1, "failed lock open reported acquired")
            symlink = opened.errno == ELOOP and (not exclusive or len(opens) == 2)
            access.state = "lock-symlink" if symlink else "lock-open-io"
            self.complete(scope)
            return access
        access.close = self.fd(opened, 18)
        regular, access.stat, failure = self.regular(scope, opened, 0)
        ordered(opened, regular)
        if failure:
            ordered(regular, access.close)
            require(scope.result == -1, "unsafe lock reported acquired")
            access.state = "lock-unsafe-mode" if failure == 4 else "lock-unsafe"
            self.complete(scope)
            return access
        access.flock = self.fd(opened, 13)
        require(access.flock.args == (opened.result, 6), "flock is not exclusive nonblocking")
        ordered(regular, access.flock, access.close)
        require(access.flock.end.ticket < scope.end.ticket, "flock outside lock scope")
        if access.flock.result == 0:
            require(access.flock.errno == 0 and scope.result == opened.result
                    and scope.end.ticket < access.close.begin.ticket, "lock acquire return")
            access.state = "held"
        else:
            require(access.flock.result == -1 and access.flock.errno > 0 and scope.result == -1
                    and access.close.end.ticket < scope.end.ticket, "failed flock return or cleanup")
            access.state = "busy" if access.flock.errno == EWOULDBLOCK else "flock-io"
        self.complete(scope)
        return access

    def complete(self, scope):
        require(all(op.begin.op in self.used for op in self.stream.within(scope, recursive=True)),
                "unaccounted scoped file evidence")

    def record(self, scope, kind, *, active):
        values = self.nested(scope, 21, recursive=False)
        fields = self.nested(scope, 37, recursive=False)
        if not active:
            require(not values and not fields, "record fields after unsuccessful read")
            return ()
        expected = self.fixture.records.get(kind)
        require(expected is not None and expected.leaf == scope.begin.commitment
                and len(expected.commitments) == 11, "record lacks independent operands")
        correlation = b"81" if kind == RECEIPT else b""
        by_domain = dict(zip(range(2, 13), expected.commitments))
        by_domain[13] = commitment(self.stream.binding.nonce, 13, correlation)
        require(tuple((op.args[0], op.begin.commitment) for op in values) ==
                tuple((domain, by_domain[domain]) for domain in RECORD_DOMAINS),
                "record commitment order, count or operand")
        field = only(fields, "missing or duplicated record fields")
        require(field.args == (kind, int(kind in (CLAIM, RECEIPT)), 1, self.fixture.issued,
                               self.fixture.expires, 0)
                and field.result == (5 if kind == RECEIPT else 0), "record fields differ from fixture")
        ordered(*values, field)
        return tuple(self.take(op) for op in (*values, field))

    def publish(self, scope, leaf):
        self.take(scope)
        kind = scope.args[0]
        require(scope.code == 2 and kind in (CONSUMED, ACTION, CLAIM, RECEIPT)
                and scope.args == (kind, int(kind in (CLAIM, RECEIPT)), RECORD_SIZE),
                "journal create coordinates")
        readiness = self.ready(self.one(scope, 43))
        record = self.record(scope, kind, active=True)
        create = self.one(scope, 4)
        require(create.args == (RECORD_SIZE,) and create.begin.commitment == leaf
                and scope.begin.commitment == leaf, "create extent or leaf")
        ordered(readiness, *record, create)
        opened = self.open(create, leaf, CREATE, 0o600)
        access = FileAccess(scope, opened)
        steps = tuple(self.take(op) for op in self.nested(create, 44, recursive=False))
        require(tuple(op.args for op in steps) == tuple((n,) for n in range(1, 7)),
                "create step order or count")
        if opened.result < 0:
            ordered(opened, *steps)
            require(all(op.result == -1 for op in steps)
                    and opened.errno == EEXIST and create.result == scope.result == 1,
                    "uncertain or misreported publication")
            access.state = "exists"
        else:
            chmod = self.fd(opened, 14)
            require(chmod.args == (opened.result, 0o600), "publication chmod")
            good(chmod)
            access.io = self.chunks(opened, 15, RECORD_SIZE)
            regular, access.stat, failure = self.regular(create, opened, RECORD_SIZE)
            require(not failure, "unsafe publication")
            synced = self.fd(opened, 17)
            good(synced)
            require(synced.args == (opened.result, 51), "publication full sync command")
            access.close = self.fd(opened, 18)
            access.directory_sync = self.sync_dir(create)
            chmod_done, write_done, regular_done, sync_done, close_done, dir_done = steps
            ordered(opened, chmod, chmod_done, *access.io, write_done, regular, regular_done,
                    synced, sync_done, access.close, close_done, access.directory_sync, dir_done)
            require(all(op.result == 1 for op in steps) and create.result == scope.result == 2,
                    "publication is not durable")
            access.state = "durable"
        self.complete(scope)
        return access

    def private_read(self, scope, leaf, size):
        require(scope.code == 3 and scope.begin.commitment == leaf and scope.args == (size,),
                "private read leaf or extent")
        opened = self.open(scope, leaf, READ_CLOCK, 0)
        require(opened.result >= 0, "private read failed to open")
        regular, stat, failure = self.regular(scope, opened, size)
        require(not failure, "unsafe private read")
        chunks = self.chunks(opened, 16, size)
        close = self.fd(opened, 18)
        sync = self.sync_dir(scope)
        ordered(opened, regular, *chunks, close, sync)
        require(scope.result == 1, "private read did not complete")
        self.complete(scope)
        return FileAccess(scope, opened, stat, close, chunks, state="verified", directory_sync=sync)

    def read_key(self):
        """Bind the driver's journal key read to the pinned setup inventory."""
        scope = self.take(only(tuple(op for op in self.stream.all(3) if not op.begin.scope),
                               "missing or extra journal key read"))
        directory = self.take(only(tuple(op for op in self.stream.all(6) if not op.begin.scope),
                                   "missing or extra journal key directory check"))
        self.directory(directory)
        leaf = commitment(self.stream.binding.nonce, 1, JOURNAL_KEY)
        access = self.private_read(scope, leaf, KEY_SIZE)
        key = self.fixture.initial.get(leaf)
        require(key is not None and key == self.fixture.final.get(leaf)
                and access.stat.data == key.metadata.scalars() and not key.metadata.extended_acl,
                "journal key inode or metadata differs from pinned inventory")
        ordered(directory, scope, *self.stream.all(22))
        return access

    def driver_output(self, *, required, expected_size=None, separate_lf=None):
        """Account for writes made by fixture_write_output after the invocation."""
        writes = tuple(self.take(op) for op in self.stream.all(15) if not op.begin.scope)
        require(bool(writes) == required, "missing or unexpected driver stdout writes")
        if not writes:
            require(expected_size in (None, 0), "driver stdout extent")
            return writes
        size = writes[0].args[1]
        require(0 < size <= 32768, "driver stdout extent")
        offset = 0
        trailer = False
        for chunk in writes:
            if offset == size:
                require(not trailer and chunk.args == (1, 1, 0), "extra driver stdout write")
                trailer = True
                size, offset = 1, 0
            require(chunk.args == (1, size - offset, offset), "driver stdout offset or remaining count")
            if chunk.result == -1 and chunk.errno == EINTR:
                continue
            require(chunk.errno == 0 and 0 < chunk.result <= size - offset, "driver stdout write failed")
            offset += chunk.result
        total = sum(op.result for op in writes if op.result > 0)
        require(offset == size and expected_size in (None, total), "incomplete driver stdout")
        require(separate_lf is None or trailer == separate_lf, "driver stdout newline write shape")
        ordered(*writes)
        write_ids = {op.begin.op for op in writes}
        require(all(op.end.ticket < writes[0].begin.ticket for op in self.stream.operations
                    if op.begin.op not in write_ids), "driver stdout precedes invocation cleanup")
        return writes

    def read(self, scope, leaf, kind=None):
        self.take(scope)
        if kind is None:
            require(scope.code == 24 and scope.result == 1
                    and scope.data == (self.fixture.issued, self.fixture.expires),
                    "unverified approval clock")
            intent = self.take(only(self.nested(scope, 21, recursive=False), "clock intent missing or duplicated"))
            preview = self.fixture.records[PREVIEW]
            require(intent.args == (2,) and intent.begin.commitment == preview.commitments[0],
                    "clock read for different intent")
            raw_scope = self.one(scope, 3)
            ordered(intent, raw_scope)
            access = self.private_read(raw_scope, leaf, CLOCK_SIZE)
            access.scope = scope
            self.complete(scope)
            return access

        require(scope.code == 1 and scope.begin.commitment == leaf and scope.args == (kind, RECORD_SIZE)
                and PREVIEW <= kind <= RESOLUTION, "read leaf, kind or extent")
        readiness = self.ready(self.one(scope, 43))
        opened = self.open(scope, leaf, READ_RECORD, 0)
        ordered(readiness, opened)
        access = FileAccess(scope, opened)
        if opened.result < 0:
            expected = int(opened.errno != ENOENT)
            require(scope.result == expected, "read open incorrectly classified")
            access.state = "missing" if opened.errno == ENOENT else "read-open-io"
            self.record(scope, kind, active=False)
            self.complete(scope)
            return access

        regular, access.stat, failure = self.regular(scope, opened, RECORD_SIZE)
        access.close = self.fd(opened, 18)
        checks = tuple(self.take(op) for op in self.nested(scope, 20, recursive=False))
        require(tuple(op.args for op in checks) == tuple((i, kind) for i in (8, *range(1, 8), 9, 10, 11)),
                "record check order, kind or count")
        read_open, *shape, payload_sync, close, directory_sync = checks
        if not failure:
            access.io = self.chunks(opened, 16, RECORD_SIZE)
        ordered(opened, regular, *access.io, read_open, *shape, payload_sync, access.close, close, directory_sync)
        require(read_open.result == int(not failure) and close.result == 1, "record read or close check")
        if failure:
            expected = (-1,) * 7
            access.state = "short" if failure == 3 and access.stat.data[5] < RECORD_SIZE else "bad-metadata"
        elif any(op.result == 0 for op in shape):
            failed = next(i for i, op in enumerate(shape) if op.result == 0)
            expected = (1,) * failed + (0,) + (-1,) * (6 - failed)
            access.state = "bad-mac" if failed == 6 else "bad-record"
        else:
            expected = (1,) * 7
            access.state = "verified"
        require(tuple(op.result for op in shape) == expected, "record shape check or skip")
        verified = access.state == "verified"
        require((payload_sync.result, directory_sync.result) == ((1, 1) if verified else (-1, -1))
                and scope.result == (2 if verified else 1), "journal summary disagrees with raw read")
        record = self.record(scope, kind, active=verified)
        if verified:
            synced = self.fd(opened, 17)
            good(synced)
            require(synced.args == (opened.result, 51), "reader full sync command")
            access.directory_sync = self.sync_dir(scope)
            ordered(shape[-1], synced, payload_sync)
            ordered(close, access.directory_sync, directory_sync, *record)
        self.complete(scope)
        return access
