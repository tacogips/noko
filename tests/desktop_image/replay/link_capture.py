"""Private filesystem evidence for the closed image link diagnostic."""
from collections import deque
from dataclasses import dataclass
from errno import ENOENT
import hashlib
import os
from pathlib import Path
import re
import stat

from held import DIR_FLAGS, Mark, READ_FLAGS, directory, identity, read
from inventory import Input, Rejected, _require, canonical_operand
import proof_dispatch as dispatch


# Darwin's MAXSYMLINKS in <sys/param.h>, counted across the entire lookup.
MAX_LOOKUP_HOPS = 32


@dataclass(frozen=True)
class Slot:
    root: Path
    binary: Path
    graph: Path
    dep: Path


@dataclass(frozen=True)
class Hop:
    path: Path
    id: tuple[int, ...]
    text: bytes


@dataclass(frozen=True)
class Lookup:
    operand: Path
    hops: tuple[Hop, ...]
    parent: Path
    parent_id: tuple[int, ...]
    missing_suffix: tuple[str, ...]
    physical: Path | None


@dataclass(frozen=True)
class Snapshot:
    files: tuple[Mark, ...]
    lookups: tuple[Lookup, ...]


def absolute_operand(path):
    _require(isinstance(path, Path) and path.anchor == "/" and ".." not in path.parts
             and "\0" not in str(path), f"expected an absolute lookup operand: {path}")


def _named_id(path, parent):
    return identity(os.stat(path.name, dir_fd=parent, follow_symlinks=False))


def file_id(path):
    with directory(path.parent) as parent:
        return _named_id(path, parent)


def _lookup(operand):
    absolute_operand(operand)
    # A Path marker ends the expansion of one symlink. ENOENT inside an
    # expansion denotes a dangling link, even if the operand has no suffix.
    pending: deque[str | Path] = deque(operand.parts[1:])
    active: set[Path] = set()
    hops: list[Hop] = []
    visited: dict[Path, tuple[int, ...]] = {}
    root = Path("/")
    current = parent_path = root
    with directory(root) as fd:
        current_id = parent_id = visited[root] = identity(os.fstat(fd))

    def remember(path, observed):
        _require(visited.setdefault(path, observed) == observed, f"lookup changed: {path}")
        return observed

    while pending:
        name = pending.popleft()
        if isinstance(name, Path):
            active.remove(name)
            continue
        _require(stat.S_ISDIR(current_id[2]), f"non-directory lookup component: {current}")
        if name in (".", ".."):
            if name == "..":
                current = current.parent
                current_id = visited[current]
            continue

        child = current / name
        with directory(current) as fd:
            remember(current, identity(os.fstat(fd)))
            try:
                named = _named_id(child, fd)
            except OSError as error:
                if error.errno != ENOENT:
                    raise
                _require(not active, f"dangling lookup link: {child}")
                _require(identity(os.fstat(fd)) == current_id, f"lookup parent changed: {current}")
                suffix = (name, *(part for part in pending if isinstance(part, str)))
                return Lookup(operand, tuple(hops), current, current_id, suffix, None), visited
            remember(child, named)
            if stat.S_ISLNK(named[2]):
                _require(child not in active, f"lookup link cycle: {child}")
                _require(len(hops) < MAX_LOOKUP_HOPS, f"lookup link limit exceeded: {child}")
                raw = os.readlink(os.fsencode(name), dir_fd=fd)
                _require(raw and _named_id(child, fd) == named, f"lookup link changed: {child}")
                hops.append(Hop(child, named, raw))
                active.add(child)
                parts = [part for part in os.fsdecode(raw).split("/") if part]
                if raw.endswith(b"/"):
                    parts.append(".")  # A trailing slash requires a directory.
                pending.extendleft(reversed((*parts, child)))
                if raw.startswith(b"/"):
                    current, current_id = root, visited[root]
                continue
        parent_path, parent_id = current, current_id
        current, current_id = child, named

    if stat.S_ISDIR(current_id[2]):
        # Retain the identity of the search root itself, even for an empty suffix.
        with directory(current) as fd:
            remember(current, identity(os.fstat(fd)))
        parent_path, parent_id = current, current_id
    return Lookup(operand, tuple(hops), parent_path, parent_id, (), current), visited


def observe(files: tuple[Input, ...], paths: tuple[Path, ...]) -> Snapshot:
    """Sample independent physical pins and explicitly supplied lookup operands."""
    try:
        pins = {}
        for item in files:
            absolute_operand(item.path)
            _require(pins.setdefault(item.path, item.sha256) == item.sha256,
                     f"conflicting lookup pins: {item.path}")
        marks = {path: file_mark(path, expected=sha) for path, sha in pins.items()}
        _require(len({mark.identity[:2] for mark in marks.values()}) == len(marks),
                 "reused lookup pin identity")
        # These chains are evidence for comparison against a reviewed mapping.
        # They cannot introduce new pins or authorize aliases of pinned paths.
        observations = tuple(_lookup(path) for path in paths)
        for path, (lookup, visited) in zip(paths, observations, strict=True):
            physical = lookup.physical
            if physical is not None and not stat.S_ISDIR(visited[physical][2]):
                _require(physical in marks and marks[physical].identity == visited[physical],
                         f"unreviewed or changed lookup file: {physical}")
            _require(_lookup(path) == (lookup, visited), f"lookup changed during observation: {path}")
        for path, mark in marks.items():
            _require(file_id(path) == mark.identity, f"lookup pin changed during observation: {path}")
        return Snapshot(tuple(marks.values()), tuple(lookup for lookup, _ in observations))
    except (OSError, RuntimeError) as error:
        raise Rejected(f"filesystem observation failed: {error}") from error


def capture_flags(slot):
    canonical_operand(slot.root)
    _require(re.fullmatch(r"/[A-Za-z0-9/._-]+", str(slot.root))
             and slot.dep == slot.root / "link.d", f"unsafe capture slot: {slot.root}")
    return ("-show-system-calls", f"-extra-linker-flags:-v -Wl,-t,-dependency_info,{slot.dep}")


def require_absent(path, role):
    try:
        path.lstat()
    except FileNotFoundError:
        return
    raise Rejected(f"existing {role}: {path}")


def file_mark(path, *, expected=None, empty=False, private=False):
    canonical_operand(path)
    with directory(path.parent) as parent:
        before = _named_id(path, parent)
        _require(stat.S_ISREG(before[2]) and before[3] == 1 and (empty or before[6] > 0),
                 f"invalid evidence file: {path}")
        with os.fdopen(os.open(path.name, READ_FLAGS, dir_fd=parent), "rb") as stream:
            info = os.fstat(stream.fileno())
            _require(identity(info) == before, f"evidence replaced at open: {path}")
            if private:
                _require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o600,
                         f"expected private evidence file: {path}")
            sha = hashlib.file_digest(stream, "sha256").hexdigest()
            _require(identity(os.fstat(stream.fileno())) == before == _named_id(path, parent),
                     f"evidence changed during read: {path}")
    _require(expected is None or sha == expected, f"reviewed build input changed: {path}")
    return Mark(path, before, sha)


def tool_identities(paths, issues):
    entries = []
    for path in paths:
        try:
            entries.append({"path": path, "identity": file_id(path)})
        except (OSError, ValueError, RuntimeError) as error:
            issues.append(f"invalid capture tool {path}: {error}")
            entries.append({"path": path, "identity": None})
    return entries


def observed_tools(paths, entries):
    identities = tuple(entry["identity"] for entry in entries)
    _require(all(mark is not None and stat.S_ISREG(mark[2]) for mark in identities),
             "invalid evidence file in capture tools")
    _require(len({mark[:2] for mark in identities}) == len(identities), "reused tool identity")
    _require(all(mark[3] == 1 for mark in identities), "invalid evidence file in capture tools")
    marks = tuple(file_mark(path) for path in paths)
    _require(tuple(mark.identity for mark in marks) == identities, "observed capture tools changed")
    return marks


def mode_inventory(slot, issues, *, products):
    mode = slot.binary.parent
    private_roots = {mode / "home", mode / "tmp"}
    directories = private_roots | {mode / "logs", mode / "slots"}
    prepared = directories | {mode / "home" / name for name in ("config", "data", "cache", "state")}
    entries = []
    result = {"path": str(mode), "entries": entries}

    def walk(path, fd, before, ancestors):
        names = sorted(os.listdir(fd))
        for name in names:
            child = path / name
            try:
                mark = _named_id(child, fd)
            except OSError as error:
                issues.append(f"invalid capture mode entry {child}: {error}")
                entries.append({"path": str(child), "identity": None, "expected": False})
                continue

            is_directory = stat.S_ISDIR(mark[2])
            expected = (is_directory and child in prepared
                        or products and stat.S_ISREG(mark[2]) and child in (slot.binary, slot.graph))
            entries.append({"path": str(child), "identity": mark, "expected": expected})
            if not expected:
                issues.append(f"unreviewed capture mode entry: {child}")
            if is_directory and (path != mode or child in private_roots):
                # Descend from the held parent so replacement cannot redirect the walk.
                try:
                    _require(mark[0] == before[0] and mark[:2] not in ancestors,
                             f"unsafe capture mode directory: {child}")
                    nested = os.open(name, DIR_FLAGS, dir_fd=fd)
                    try:
                        _require(identity(os.fstat(nested)) == mark,
                                 f"capture mode directory changed at open: {child}")
                        walk(child, nested, mark, ancestors | {mark[:2]})
                        _require(_named_id(child, fd) == mark,
                                 f"capture mode directory replaced during inventory: {child}")
                    finally:
                        os.close(nested)
                except (OSError, ValueError, RuntimeError) as error:
                    issues.append(f"invalid capture mode directory {child}: {error}")
        if path == mode:
            for missing in sorted(directories.difference(path / name for name in names)):
                issues.append(f"missing capture mode directory: {missing}")
        _require(identity(os.fstat(fd)) == before and sorted(os.listdir(fd)) == names,
                 f"capture mode directory changed during inventory: {path}")

    try:
        dispatch._directory(mode)
        with directory(mode) as fd:
            before = identity(os.fstat(fd))
            walk(mode, fd, before, {before[:2]})
        result["identity"] = before
    except (OSError, ValueError, RuntimeError) as error:
        issues.append(str(error))
    return result


def _slot_entries(path, slot, entries, issues):
    with directory(path) as fd:
        before = identity(os.fstat(fd))
        names = sorted(os.listdir(fd))
        for name in names:
            child = path / name
            try:
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                mark = identity(info)
                kind = ("directory" if stat.S_ISDIR(info.st_mode)
                        else "file" if stat.S_ISREG(info.st_mode) else "unsafe")
                entry = {"path": str(child), "kind": kind, "identity": mark,
                         "length": info.st_size, "sha256": None, "expected": False}
                entries.append(entry)
                _require(name.isascii() and name.isprintable() and kind != "unsafe",
                         f"unsafe capture slot entry: {child}")
                if kind == "directory":
                    entry["expected"] = path == slot.root and bool(re.fullmatch(r"odin-[A-Za-z0-9]+", name))
                    _slot_entries(child, slot, entries, issues)
                else:
                    contents = file_mark(child, empty=True)
                    _require(contents.identity == mark, f"slot entry changed during read: {child}")
                    entry.update(contents.evidence())
                    entry["expected"] = child == slot.dep or (
                        path.parent == slot.root and bool(re.fullmatch(r"odin-[A-Za-z0-9]+", path.name))
                        and child.suffix == ".o")
                if not entry["expected"]:
                    issues.append(f"unreviewed capture slot entry: {child}")
            except (OSError, ValueError, RuntimeError) as error:
                issues.append(str(error))
        _require(identity(os.fstat(fd)) == before and sorted(os.listdir(fd)) == names
                 and identity(path.lstat()) == before, f"capture directory changed during inventory: {path}")
    return before


def slot_inventory(slot, issues):
    result = {"path": str(slot.root), "entries": []}
    try:
        dispatch._directory(slot.root)
        result["identity"] = _slot_entries(slot.root, slot, result["entries"], issues)
        object_dirs = [entry for entry in result["entries"] if entry["expected"] and entry["kind"] == "directory"]
        if len(object_dirs) > 1:
            issues.append(f"multiple temporary object directories: {slot.root}")
    except (OSError, ValueError, RuntimeError) as error:
        issues.append(str(error))
    return result


def inspected_file(path, issues, *, cap=None, empty=False, private=False):
    """Keep the complete file and its mark even when its extent fails admission."""
    try:
        mark = file_mark(path, empty=True, private=private)
    except (OSError, ValueError, RuntimeError) as error:
        issues.append(f"invalid capture file {path}: {error}")
        return None
    size = mark.identity[6]
    if not empty and size == 0:
        issues.append(f"empty capture file: {path}")
    if cap is not None and size > cap:
        issues.append(f"oversized capture file: {path}")
    return mark


def marked_bytes(mark, cap, *, private=False):
    current, data = read(mark.path, cap=cap, private=private)
    _require(current == mark, f"capture file changed before decoding: {mark.path}")
    return data
