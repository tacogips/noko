"""Content manifests for installed tools. Receipts are hints, never verdicts."""

from contextlib import contextmanager
import ctypes
import fcntl
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import time

import formal_evidence as evidence

VERSION = 1
SKIP = {".git", ".raven", "__pycache__"}
# Leave room for timestamp quantization and small wall-clock adjustments.
CLOCK_MARGIN = 2_000_000_000
READ_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


def encoded(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def identity(info):
    return (info.st_dev, info.st_ino, info.st_ctime_ns, info.st_size, info.st_mtime_ns, info.st_mode)


def clock():
    return time.time_ns(), time.monotonic_ns()


def same_clock(earlier, later):
    wall, mono = earlier
    return 0 <= later[1] - mono and abs((later[0] - wall) - (later[1] - mono)) < CLOCK_MARGIN // 2


def local_filesystem(path, device):
    """Only trust inode change timestamps on known local filesystems."""
    if sys.platform == "darwin":
        class StatFS(ctypes.Structure):
            _fields_ = [
                ("bsize", ctypes.c_uint32), ("iosize", ctypes.c_int32),
                ("counts", ctypes.c_uint64 * 5), ("fsid", ctypes.c_int32 * 2),
                ("owner_type_flags_subtype", ctypes.c_uint32 * 4),
                ("kind", ctypes.c_char * 16), ("paths", ctypes.c_char * 2048),
                ("reserved", ctypes.c_uint32 * 8),
            ]
        result = StatFS()
        statfs = ctypes.CDLL(None, use_errno=True).statfs
        # Darwin's header redirects statfs to the 64-bit-inode symbol on x86.
        if os.uname().machine == "x86_64":
            try:
                statfs = getattr(ctypes.CDLL(None), "statfs$INODE64")
            except AttributeError:
                return False
        statfs.argtypes = [ctypes.c_char_p, ctypes.POINTER(StatFS)]
        statfs.restype = ctypes.c_int
        local = 0x00001000  # MNT_LOCAL
        return (statfs(os.fsencode(path), ctypes.byref(result)) == 0
                and bool(result.owner_type_flags_subtype[2] & local) and result.kind == b"apfs")
    if sys.platform == "linux":
        try:
            dev = f"{os.major(device)}:{os.minor(device)}"
            types = {tail.split()[0] for head, _, tail in
                     (line.partition(" - ") for line in Path("/proc/self/mountinfo").read_text().splitlines())
                     if head.split()[2] == dev}
            return len(types) == 1 and types <= {"ext4", "xfs", "btrfs", "tmpfs"}
        except (OSError, IndexError):
            return False
    return False


class Scan:
    """Observe logical paths, symlink hops and physical directory membership."""

    def __init__(self):
        self.nodes = {}
        self.members = {}
        self.resolved = {}

    def node(self, path):
        if path not in self.nodes:
            try:
                info = path.lstat()
            except (FileNotFoundError, NotADirectoryError):
                self.nodes[path] = (None, None)
            else:
                target = os.readlink(path) if stat.S_ISLNK(info.st_mode) else None
                self.nodes[path] = (identity(info), target)
        return self.nodes[path]

    def resolve(self, path, active=frozenset()):
        if path in self.resolved:
            return self.resolved[path]
        if path in active or len(active) >= 40:
            raise ValueError(f"cyclic or excessive installed tool symlinks: {path}")
        if path == path.parent:
            result = path, ()
        else:
            parent, links = self.resolve(path.parent, active)
            if path.name == ".." and not stat.S_ISDIR(self.mode(parent)):
                raise ValueError(f"invalid installed tool ancestor: {path.parent}")
            physical = parent.parent if path.name == ".." else parent / path.name
            _, target = self.node(physical)
            if target is None:
                result = physical, links
            else:
                endpoint, hops = self.resolve(parent / target, active | {path})
                result = endpoint, (*links, (physical, target), *hops)
        self.resolved[path] = result
        return result

    def mode(self, path):
        info, _ = self.node(path)
        return info[-1] if info else 0

    def entries(self, directory):
        if directory not in self.members:
            with os.scandir(directory) as entries:
                self.members[directory] = tuple(sorted(item.name for item in entries))
        return self.members[directory]

    def signature(self):
        # An unrelated sibling can change an ancestor's timestamps. Only
        # directories whose membership we use need their full timestamps.
        nodes = {
            path: ((info[0], info[1], info[-1]), None)
            if info and stat.S_ISDIR(info[-1]) and path not in self.members else (info, target)
            for path, (info, target) in self.nodes.items()
        }
        return nodes, self.members


class View:
    def __init__(self, scan):
        self.scan = scan
        self.files = {}
        self.links = {}

    def resolve(self, path):
        physical, links = self.scan.resolve(path)
        self.links.update(links)
        return physical

    def candidates(self, directory, match):
        physical = self.resolve(directory)
        if stat.S_ISDIR(self.scan.mode(physical)):
            for name in self.scan.entries(physical):
                if match(name):
                    yield directory / name

    def tree(self, root, suffixes=()):
        physical = self.resolve(root)
        mode = self.scan.mode(physical)
        if stat.S_ISREG(mode):
            self.files[root] = physical
        elif stat.S_ISDIR(mode):
            self.visit(root, physical, suffixes, set())

    def visit(self, logical, physical, suffixes, ancestors):
        info, _ = self.scan.node(physical)
        directory = info[:2]
        if directory in ancestors:
            raise ValueError(f"cyclic installed tool directory: {logical}")
        ancestors.add(directory)
        try:
            for name in self.scan.entries(physical):
                if name in SKIP:
                    continue
                child = logical / name
                target = physical / name
                info, link = self.scan.node(target)
                if link is not None:
                    target = self.resolve(child)
                    info, _ = self.scan.node(target)
                mode = info[-1] if info else 0
                if stat.S_ISDIR(mode):
                    self.visit(child, target, suffixes, ancestors)
                elif not suffixes or name.endswith(suffixes):
                    if not stat.S_ISREG(mode):
                        raise ValueError(f"installed tool input is not a regular file: {child}")
                    self.files[child] = target
        finally:
            ancestors.remove(directory)


def private_file(path, flags=READ_FLAGS):
    fd = os.open(path, flags, 0o600)
    info = os.fstat(fd)
    if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
            or info.st_uid != os.getuid() or info.st_mode & 0o077):
        os.close(fd)
        raise ValueError(f"expected private installed-tool evidence file: {path}")
    return fd


def read_private(path):
    with os.fdopen(private_file(path), "rb") as stream:
        return stream.read()


def atomic(path, data):
    pending = None
    try:
        with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".pending-", delete=False) as stream:
            pending = Path(stream.name)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(pending, path)
        evidence.sync_dir(path.parent)
    finally:
        if pending is not None:
            pending.unlink(missing_ok=True)


@contextmanager
def locked(path):
    with os.fdopen(private_file(path, READ_FLAGS | os.O_CREAT), "rb") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        if not os.path.samestat(os.fstat(stream.fileno()), path.lstat()):
            raise ValueError(f"installed-tool lock was replaced: {path}")
        yield


def authentication_key(folder):
    path = folder / "seal.key"
    try:
        secret = read_private(path)
        if len(secret) == 32:
            return secret
    except (OSError, ValueError):
        pass
    with locked(folder / "seal.lock"):
        try:
            secret = read_private(path)
            if len(secret) == 32:
                return secret
        except (OSError, ValueError):
            pass
        secret = os.urandom(32)
        atomic(path, secret)
        return secret


def receipt(path, secret, slot):
    try:
        seal, payload = read_private(path).split(b"\n", 1)
        if not hmac.compare_digest(seal, hmac.digest(secret, payload, "sha256").hex().encode()):
            return None
        row = json.loads(payload, object_pairs_hook=evidence.unique_object)
        anchor = row["clock"]
        if (row["slot"] == slot and isinstance(row["files"], dict) and isinstance(row["manifests"], dict)
                and isinstance(anchor, list)
                and len(anchor) == 2 and all(type(value) is int for value in anchor)):
            return row
    except (OSError, ValueError, TypeError, KeyError):
        pass
    return None


def receipt_matches(row, info):
    return (isinstance(row, list) and len(row) == 3 and isinstance(row[0], list)
            and tuple(row[0]) == info and valid_digest(row[1]) and type(row[2]) is int
            and info[2] < row[2] - CLOCK_MARGIN)


def hash_file(path, expected):
    with os.fdopen(os.open(path, READ_FLAGS), "rb") as stream:
        if identity(os.fstat(stream.fileno())) != expected:
            raise ValueError(f"installed tool input changed before reading: {path}")
        result = hashlib.file_digest(stream, "sha256").hexdigest()
        if identity(os.fstat(stream.fileno())) != expected:
            raise ValueError(f"installed tool input changed while reading: {path}")
    return result


def evidence_folder(store):
    folder = store / "installed-tools-v1"
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = folder.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError(f"expected private installed-tool evidence directory: {folder}")
    return folder


def manifest(folder, row):
    data = encoded(row)
    digest = hashlib.sha256(data).hexdigest()
    path = folder / f"manifest-{digest}.json"
    try:
        intact = read_private(path) == data
    except (OSError, ValueError):
        intact = False
    if not intact:
        atomic(path, data)
    return {"format": VERSION, "sha256": digest}


def valid_digest(digest):
    return isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest) is not None


def read_manifest(store, reference):
    digest = reference["sha256"]
    if reference["format"] != VERSION or not valid_digest(digest):
        raise ValueError("invalid installed-tool manifest reference")
    data = read_private(store / "installed-tools-v1" / f"manifest-{digest}.json")
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError("damaged installed-tool manifest")
    return json.loads(data, object_pairs_hook=evidence.unique_object)


def capture(store, checkout, kind, root, selectors, *, relocatable=False, partial=False):
    """Return a manifest reference per view, sharing reads of overlapping files.

    The stable slot identifies the logical installation and selection policy.
    The sealed receipt records hashes only for files eligible for stat reuse.
    Each call repeats discovery and compares two observations around hashing.
    """
    root = Path(root).absolute()
    resolved, _ = Scan().resolve(root)
    if store.resolve().is_relative_to(resolved):
        raise ValueError(f"installed-tool evidence overlaps the input root: {root}")
    folder = evidence_folder(store)
    # Veil's search view is a subset of its bounded input walk, apart from
    # exclusions specific to the selected view. Both can reuse the same files.
    policy = ["veil"] if kind == "veil" else sorted(selectors)
    slot = evidence.key([VERSION, kind, str(root), policy])
    path = folder / f"receipt-{slot}.json"
    secret = authentication_key(folder)

    def discover():
        scan = Scan()
        views = {}
        for name, select in selectors.items():
            view = View(scan)
            select(view, root)
            views[name] = view
        physical_root, _ = scan.resolve(root)
        return scan, views, physical_root

    def working_tree(scan, directory, known):
        if directory not in known:
            marker = scan.mode(directory / ".git")
            known[directory] = (
                directory.is_relative_to(checkout)
                or marker != 0
                or (directory != directory.parent and working_tree(scan, directory.parent, known))
            )
        return known[directory]

    with locked(folder / f"slot-{slot}.lock"):
        start = clock()
        old = receipt(path, secret, slot)
        prior = old["files"] if old and same_clock(old["clock"], start) else {}
        before, views, physical_root = discover()
        if any(folder.is_relative_to(directory) for directory in before.members):
            raise ValueError(f"installed-tool evidence overlaps the input walk: {root}")
        hashes, eligible, devices = {}, {}, {}
        trees = {}
        reused = False
        files = {file for view in views.values() for file in view.files.values()}
        logical_checkout = working_tree(before, root, trees)
        for file in sorted(files):
            info, _ = before.node(file)
            dev, ino, changed, _, modified, _ = info
            reusable = False
            if (not logical_checkout and not working_tree(before, file.parent, trees)
                    and file.is_relative_to(physical_root) and dev > 0 and ino > 0
                    and 0 < changed <= start[0] and 0 < modified <= start[0]
                    and changed % 1_000_000_000):
                if dev not in devices:
                    devices[dev] = local_filesystem(file, dev)
                reusable = devices[dev]
            cached = prior.get(str(file)) if reusable else None
            if receipt_matches(cached, info):
                hashes[file] = cached[1]
                eligible[str(file)] = cached
                reused = True
            else:
                hashes[file] = hash_file(file, info)
                if reusable:
                    eligible[str(file)] = [list(info), hashes[file], start[0]]
        after, _, _ = discover()
        for directory in trees:
            after.node(directory / ".git")
        end = clock()
        if before.signature() != after.signature() or (reused and not same_clock(start, end)):
            raise ValueError(f"installed tool inputs changed during capture: {root}")

        def logical_name(file):
            return str(file.relative_to(root)) if relocatable else str(file)

        def physical_name(file):
            if relocatable and file.is_relative_to(physical_root):
                return str(file.relative_to(physical_root))
            return str(file)

        refs = {}
        for name, view in views.items():
            row = {"version": VERSION, "kind": kind, "view": name,
                   "files": {logical_name(logical): [physical_name(file), hashes[file]]
                             for logical, file in view.files.items()},
                   "links": {physical_name(link): target for link, target in view.links.items()}}
            if not relocatable:
                row["root"] = str(root)
                row["resolved"] = str(physical_root)
            refs[name] = manifest(folder, row)

        if partial:
            # A narrow view must not evict hashes for the unseen bounded files.
            eligible = {name: row for name, row in prior.items() if Path(name) not in files} | eligible
        sealed_views = old["manifests"] if old else {}
        current_views = sealed_views | refs if partial else refs
        if (eligible or prior) and (eligible != prior or current_views != sealed_views) and same_clock(start, end):
            payload = encoded({"slot": slot, "clock": old["clock"] if prior else start,
                               "files": eligible, "manifests": current_views})
            atomic(path, hmac.digest(secret, payload, "sha256").hex().encode() + b"\n" + payload)
        return refs
