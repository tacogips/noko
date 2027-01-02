"""Hold and recheck archive identities while creating private replay snapshots."""
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
import fcntl
import os
from pathlib import Path
import stat
import sys

from proof_dispatch import Input, Rejected, _require, _directory, _mkdir, snapshot

from inventory import HERE, MAX_BYTES, canonical_operand, digest

sys.path.insert(0, str(HERE.parents[1] / "desktop_delivery/image"))
from alias_evidence import EvidenceError, canonical, read_trace
from derive_inventory import decode


DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
READ_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


def identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_uid, info.st_gid,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns)


@contextmanager
def directory(path):
    """Walk from the root with no-follow opens and recheck each named link."""
    canonical_operand(path)
    with ExitStack() as stack:
        fd = os.open(path.anchor, DIR_FLAGS)
        stack.callback(os.close, fd)
        links = []
        for name in path.parts[1:]:
            child = os.open(name, DIR_FLAGS, dir_fd=fd)
            stack.callback(os.close, child)
            links.append((fd, name, child))
            fd = child
        yield fd
        for parent, name, child in links:
            _require(os.path.samestat(os.stat(name, dir_fd=parent, follow_symlinks=False), os.fstat(child)),
                     f"directory replaced: {path}")


def sync_directory(path):
    with directory(path) as fd:
        os.fsync(fd)


@dataclass(frozen=True)
class Mark:
    path: Path
    identity: tuple[int, ...]
    sha256: str

    def evidence(self):
        return {"path": str(self.path), "identity": self.identity,
                "length": self.identity[6], "sha256": self.sha256}


def read(path, *, expected=None, cap=MAX_BYTES, empty=False, private=False):
    with directory(path.parent) as parent:
        named = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
        _require(stat.S_ISREG(named.st_mode) and named.st_nlink == 1 and int(not empty) <= named.st_size <= cap,
                 f"invalid bounded regular file: {path}")
        with os.fdopen(os.open(path.name, READ_FLAGS, dir_fd=parent), "rb") as stream:
            before = os.fstat(stream.fileno())
            mark = identity(before)
            _require(mark == identity(named), f"file replaced at open: {path}")
            if private:
                _require(before.st_uid == os.geteuid() and stat.S_IMODE(before.st_mode) == 0o600,
                         f"expected private regular file: {path}")
            raw = stream.read(before.st_size + 1)
            _require(len(raw) == before.st_size, f"short or growing file: {path}")
            _require(mark == identity(os.fstat(stream.fileno()))
                     == identity(os.stat(path.name, dir_fd=parent, follow_symlinks=False)),
                     f"file changed during read: {path}")
    result = Mark(path, mark, digest(raw))
    if expected is not None:
        _require(result.sha256 == expected, f"pinned input changed: {path}")
    return result, raw


def recheck(mark, *, private=False):
    current, _ = read(mark.path, expected=mark.sha256, cap=mark.identity[6], empty=True, private=private)
    _require(current == mark, f"evidence identity changed: {mark.path}")


def listing(path, names):
    with directory(path) as fd:
        before = identity(os.fstat(fd))
        _require(set(os.listdir(fd)) == set(names), f"unexpected directory inventory: {path}")
        _require(identity(os.fstat(fd)) == before, f"directory changed during listing: {path}")
        return before


@contextmanager
def custody(archive):
    """The coordinator owns the mount and excludes writers through completion."""
    with directory(archive) as fd:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        before = identity(os.fstat(fd))
        def check_mounts():
            _require(os.fstatvfs(fd).f_flag & os.ST_RDONLY, f"archive mount is writable: {archive}")
            for name in ("directed", "sim"):
                with directory(archive / name) as lane:
                    _require(os.fstat(lane).st_dev == before[0] and os.fstatvfs(lane).f_flag & os.ST_RDONLY,
                             f"archive lane is outside the read-only mount: {name}")
        check_mounts()
        yield
        check_mounts()
        _require(identity(os.fstat(fd)) == before, f"archive root changed: {archive}")


def decode_snapshot(raw, entry, source):
    try:
        doc = decode(raw)
        rows = read_trace(raw)
        _require(doc["#meta"].get("source") == source, f"wrong ITF source for {entry.case.name}")
        _require(len(rows) == entry.case.rows and all(row["s"]["origInstall"] <= 2 for row in rows)
                 and digest(canonical(rows)) == entry.rows_sha256,
                 f"decoded row count, bounds or digest changed: {entry.case.name}")
    except (EvidenceError, ValueError, KeyError, RecursionError) as error:
        raise Rejected(f"invalid ITF for {entry.case.name}: {error}") from error


class Archive:
    def __init__(self, root, plan):
        self.root = root
        self.plan = plan
        self.directories = self.closed_listings(root, ("directed", "sim"))
        self.files = {}
        identities = set()
        for logical, physical in (("directed", "directed"), ("random", "sim")):
            lane = root / physical
            for entry in getattr(plan, logical):
                key = logical, entry.case.name
                mark, _ = read(lane / entry.case.name, expected=entry.file_sha256)
                _require(mark.identity[:2] not in identities and mark.identity[0] == self.directories[0][0],
                         f"archive alias or nested mount: {mark.path}")
                identities.add(mark.identity[:2])
                self.files[key] = mark
        _require(self.directories == self.closed_listings(root, ("directed", "sim")), "archive directory drift")

    def closed_listings(self, root, physical):
        return (listing(root, physical),
                *(listing(root / path, (entry.case.name for entry in getattr(self.plan, logical)))
                  for logical, path in zip(("directed", "random"), physical, strict=True)))

    def copy(self, dest, staging, sources):
        copies = {}
        _mkdir(dest)
        _mkdir(staging)
        for logical in ("directed", "random"):
            lane = dest / logical
            _mkdir(lane)
            for ordinal, entry in enumerate(getattr(self.plan, logical)):
                key = logical, entry.case.name
                original = self.files[key]
                recheck(original)
                slot = staging / f"{logical}-{ordinal}"
                _mkdir(slot)
                saved = snapshot(Input(original.path, entry.file_sha256), slot, max_bytes=MAX_BYTES)
                recheck(original)
                staged, raw = read(Path(saved["path"]), expected=entry.file_sha256, private=True)
                source = sources[logical].replace("{test}", entry.case.name.removesuffix(".itf.json"))
                decode_snapshot(raw, entry, source)
                # A private output copied from the held snapshot. O_EXCL prevents
                # replacement and creates a distinct, singly linked inode.
                path = lane / entry.case.name
                with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as output:
                    _require(output.write(raw) == len(raw), f"short snapshot write: {path}")
                    output.flush()
                    os.fsync(output.fileno())
                copies[key] = read(path, expected=entry.file_sha256, private=True)[0]
                recheck(staged, private=True)
                recheck(original)
                staged.path.unlink()
                slot.rmdir()
            sync_directory(lane)
            _directory(lane)
        staging.rmdir()
        sync_directory(dest)
        sync_directory(dest.parent)
        directories = self.closed_listings(dest, ("directed", "random"))
        self.recheck(dest, directories, copies)
        return directories, copies

    def recheck(self, dest, directories, copies):
        _require(self.directories == self.closed_listings(self.root, ("directed", "sim"))
                 and directories == self.closed_listings(dest, ("directed", "random")),
                 "archive or snapshot listings changed")
        _require(copies.keys() == self.files.keys(), "incomplete snapshot inventory")
        for key, original in self.files.items():
            recheck(original)
            recheck(copies[key], private=True)
