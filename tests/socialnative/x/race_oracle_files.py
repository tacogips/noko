"""Journal and kernel-operation checks for X race evidence."""

from dataclasses import dataclass
from hashlib import sha256
import hmac

from race_oracle_events import ZERO, require

PREVIEW, CONSUMED, ACTION, CLAIM, RECEIPT, RESOLUTION = range(1, 7)
RECORD_SIZE = 919
ENOENT, EINTR, EIO, EEXIST, EWOULDBLOCK, ELOOP = 2, 4, 5, 17, 35, 62
NOFOLLOW, CLOEXEC, NONBLOCK = 0x100, 0x1000000, 4
READ_CLOCK = NOFOLLOW | CLOEXEC | NONBLOCK
READ_RECORD = READ_CLOCK | 2
OPEN_LOCK = READ_RECORD | 0x200
CREATE = NOFOLLOW | CLOEXEC | 0x200 | 0x800 | 1


def commitment(nonce, domain, data):
    """Fixture-side opaque comparison. Only the resulting digest enters slots."""
    require(type(nonce) is bytes and len(nonce) == 32 and nonce != ZERO
            and type(data) is bytes and 1 <= domain <= 12
            and (domain == 1 and 0 < len(data) < 128 and b"\0" not in data
                 or domain in (2, 12) and len(data) == 16
                 or 3 <= domain <= 11 and len(data) == 32), "commitment input bounds")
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

    expected_prefix is the 887 canonical bytes before tag reconstructed from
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
    if kind == RECEIPT:
        require(observed[405:409] == b"\x02\x0081", "receipt correlation differs from selected post")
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
        return self.take(only(self.nested(scope, code), "missing or duplicated scoped file operation"))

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
        checks = tuple(self.take(op) for op in self.nested(check_scope, 10))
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
        acl = self.nested(check_scope, 11)
        frees = self.nested(check_scope, 12)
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
        require(scope.begin.fd_id == 0, "pinned directory lifetime encoding")
        _, stat, failure = self.metadata(scope, scope, None, directory=True)
        require(not failure, "unsafe pinned directory")
        return stat.args[0]

    def open(self, scope, leaf, flags, mode):
        opened = self.one(scope, 8)
        require(opened.begin.commitment == leaf and opened.args == (self.fixture.directory_fd[self.stream.binding.role - 1],
                                                                    flags, mode), "open leaf, flags or directory")
        return opened

    def sync_dir(self, scope):
        synced = self.one(scope, 19)
        good(synced)
        require(synced.args == (self.fixture.directory_fd[self.stream.binding.role - 1],),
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
        opened = self.open(scope, leaf, OPEN_LOCK, 0o600)
        access = FileAccess(scope, opened)
        directory = only(self.nested(scope, 6), "missing lock directory check")
        ordered(directory, opened)
        if opened.result < 0:
            require(scope.result == -1, "failed lock open reported acquired")
            access.state = "lock-symlink" if opened.errno == ELOOP else "lock-open-io"
            return access
        access.close = self.fd(opened, 18)
        regular, access.stat, failure = self.regular(scope, opened, 0)
        ordered(opened, regular)
        if failure:
            ordered(regular, access.close)
            require(scope.result == -1, "unsafe lock reported acquired")
            access.state = "lock-unsafe-mode" if failure == 4 else "lock-unsafe"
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
        return access

    def publish(self, scope, leaf):
        self.take(scope)
        create = self.one(scope, 4)
        require(create.args == (RECORD_SIZE,) and create.begin.commitment == leaf
                and scope.begin.commitment == leaf, "create extent or leaf")
        opened = self.open(create, leaf, CREATE, 0o600)
        access = FileAccess(scope, opened)
        if opened.result < 0:
            require(opened.errno == EEXIST and create.result == scope.result == 1,
                    "uncertain or misreported publication")
            access.state = "exists"
            return access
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
        ordered(opened, chmod, *access.io, regular, synced, access.close, access.directory_sync)
        require(create.result == scope.result == 2, "publication is not durable")
        access.state = "durable"
        return access

    def read(self, scope, leaf, kind=None):
        self.take(scope)
        size = 16 if kind is None else RECORD_SIZE
        raw_scope = self.one(scope, 3) if kind is None else scope
        require(raw_scope.begin.commitment == leaf and raw_scope.args ==
                ((size,) if kind is None else (kind, size)), "read leaf, kind or extent")
        opened = self.open(raw_scope, leaf, READ_CLOCK if kind is None else READ_RECORD, 0)
        access = FileAccess(scope, opened)
        if opened.result < 0:
            expected = int(opened.errno != ENOENT)
            require(kind is not None and scope.result == expected, "read open incorrectly classified")
            access.state = "missing" if opened.errno == ENOENT else "read-open-io"
            return access

        regular, access.stat, failure = self.regular(raw_scope, opened, size)
        access.close = self.fd(opened, 18)
        checks = tuple(self.take(op) for op in self.nested(scope, 20))
        values = tuple((op.args[0], op.result) for op in checks)
        require(all(op.args[1] == kind for op in checks), "record check kind")
        if not failure:
            access.io = self.chunks(opened, 16, size)
        ordered(opened, regular, *access.io, access.close)
        if kind is None:
            require(not failure and raw_scope.result == scope.result == 1 and not checks,
                    "unverified approval clock")
            access.directory_sync = self.sync_dir(raw_scope)
            ordered(access.close, access.directory_sync)
            access.state = "verified"
            return access

        # The read_open result follows the actual read. A failed shape/MAC
        # check short-circuits later checks, whereas close always executes.
        record_checks = tuple(op for op in checks if 1 <= op.args[0] <= 7)
        read_open = only(tuple(op for op in checks if op.args[0] == 8), "read_open result missing")
        ordered(access.io[-1] if access.io else regular, read_open, *record_checks, access.close)
        if failure:
            expected = ((8, 0), (9, -1), (10, 1), (11, -1))
            access.state = "short" if failure == 3 and access.stat.data[5] < size else "bad-metadata"
        elif any(op.result == 0 for op in record_checks):
            failed = next(op.args[0] for op in record_checks if op.result == 0)
            expected = ((8, 1),) + tuple((i, int(i != failed)) for i in range(1, failed + 1))
            expected += ((9, -1), (10, 1), (11, -1))
            access.state = "bad-mac" if failed == 7 else "bad-record"
        else:
            expected = ((8, 1),) + tuple((i, 1) for i in range(1, 8))
            expected += ((9, 1), (10, 1), (11, 1))
            synced = self.fd(opened, 17)
            good(synced)
            require(synced.args == (opened.result, 51), "reader full sync command")
            access.directory_sync = self.sync_dir(scope)
            ordered(record_checks[-1] if record_checks else read_open, synced, access.close, access.directory_sync)
            access.state = "verified"
        checks_by_site = {op.args[0]: op for op in checks}
        if 9 in checks_by_site:
            ordered(checks_by_site[9], access.close)
        if 10 in checks_by_site:
            ordered(access.close, checks_by_site[10])
        if access.state == "verified" and {9, 10, 11} <= checks_by_site.keys():
            ordered(synced, checks_by_site[9], access.close, checks_by_site[10],
                    access.directory_sync, checks_by_site[11])
        # Both ABI forms carry the same information: explicit skips or
        # absence downstream of the observed short-circuit.
        require(all(row in expected for row in values)
                and tuple(row for row in expected if row[1] != -1 or row in values) == values,
                "record validation, sync or cleanup checks")
        require(scope.result == (2 if access.state == "verified" else 1), "journal summary disagrees with raw read")
        return access
