"""Private raw evidence helpers for the closed image link diagnostic."""
from dataclasses import dataclass
import os
from pathlib import Path
import re
import stat

from held import Mark, directory, identity, read
from inventory import Rejected, _require, canonical_operand
import proof_dispatch as dispatch


@dataclass(frozen=True)
class Slot:
    root: Path
    binary: Path
    graph: Path
    dep: Path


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


def file_mark(path, *, empty=False, private=False):
    with directory(path.parent):
        before = identity(path.lstat())
        entry = dispatch._describe(path, empty=empty, private=private)
        _require(identity(path.lstat()) == before, f"capture file changed during read: {path}")
    return Mark(path, before, entry["sha256"])


def observed_tools(paths):
    marks = tuple(file_mark(path) for path in paths)
    _require(len({mark.identity[:2] for mark in marks}) == len(marks), "reused tool identity")
    return marks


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
