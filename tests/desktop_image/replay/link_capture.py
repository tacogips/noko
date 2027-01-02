"""Private filesystem evidence for the closed image link diagnostic."""
from collections import deque
from dataclasses import dataclass
from enum import Enum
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


# Historical none/replay witness L from desktop-image-link-reader.md.
# This scope leaves check.LOG_LIMIT in its owner. The offline tests bind the
# same 16 MiB limit here without importing check back into this module.
_D_LIMIT = 16 * 1024 * 1024
_D_LENGTH = 55997
_D_WITNESS = (
    b"/Users/taco/noko-recovery-20261227-0838.1rUWluyB/finish-20261231/irimi183"
    b"/.raven/imex189.AOQNG70T/witness"
)
_D_DEVELOPER = b"/Applications/Xcode.app/Contents/Developer"
_D_SDK = _D_DEVELOPER + b"/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.3.sdk"
_D_ARCHIVE = (_D_DEVELOPER + b"/Toolchains/XcodeDefault.xctoolchain/usr"
              b"/lib/clang/21/lib/darwin/libclang_rt.osx.a")
_D_OBJECT_PREFIX = _D_WITNESS + b"/tmp/odin-6l4d2Q/link-closure-"
_D_OBJECT_SUFFIXES = tuple(b"""
strconv-generic_float-12639a560.o strconv_decimal-12639c7e0.o
runtime-udivmod128-126399420.o runtime-dynamic_map_internal-126394ad0.o
libc-1263a5ed0.o math_bits-12639cc30.o compress_deflate-deflate$3-1263b5d40.o
compress_lzma-common$1-1263b6e80.o compress_xz-1263ab510.o slice-1263a4d90.o
runtime-os_specific-126396900.o strconv-deprecated-12639a110.o
compress_filters-common-1263ac650.o runtime-print-1263971a0.o
compress_deflate-deflate$6-1263b6a30.o mem-12639dd70.o
compress_deflate-common-1263a0440.o compress_deflate-deflate$2-1263b58f0.o
compress_filters-swap-1263acaa0.o unicode-doc-12639d4d0.o runtime-core-126392400.o
compress_lzma-common-1263aac70.o runtime-error_checks-126395370.o
compress_lzma-common$2-1263b72d0.o hash-crc32-1263a2b10.o
archive_tar-common-1263a8e40.o desktopimage-12639ae00.o unicode-inrange-12639d920.o
os-12639ea60.o compress_deflate-deflate$4-1263b6190.o encoding_endian-1263acef0.o
utf8-12639e610.o compress_bzip2-compress-1263a9f80.o unix-1263a7460.o
compress_bzip2-common-1263a9b30.o math-1263a78b0.o strconv-zmij-12639a9b0.o
archive-1263a85a0.o compress_lz4-1263aa3d0.o runtime-core_builtin-126392850.o
xxhash-1263b2dd0.o sha2-1263a19d0.o runtime-default_temp_allocator_arena-126393990.o
posix-1263a33b0.o bytes-12639f750.o compress_filters-bcj2-1263ac200.o
compress_deflate-deflate$5-1263b65e0.o runtime-procs-1263975f0.o main-126399870.o
hash-adler32_arm64-1263a26c0.o runtime-internal-126396060.o
runtime-os_specific_darwin-126396d50.o runtime-internal_i128-1263964b0.o
compress_deflate-deflate$1-1263b54a0.o strconv-zmij$2-1263b5050.o bufio-1263ad340.o
runtime-default_allocators_nil-126393540.o quint_odin-12639b250.o
compress_deflate-deflate-1263a0890.o
runtime-random_generator_chacha8_simd128-126398b80.o fmt-fmt_os-12639c390.o
runtime-internal$1-1263b7720.o compress-12639fba0.o hash-crc32_arm64-1263a2f60.o
runtime-random_generator_chacha8-1263982e0.o io-1263a1130.o
runtime-thread_management-126398fd0.o strings-12639eeb0.o strconv-zmij$1-1263b4c00.o
fmt-doc-12639bf40.o runtime-heap_allocator-1263957c0.o reflect-1263a8150.o
builtin-12638f910.o runtime-default_temporary_allocator-126393de0.o
runtime-entry_unix-126394f20.o compress_lzma-lzip-1263ab0c0.o sysinfo-1263b1840.o
time-1263a6bc0.o utf16-12639f300.o crypto-1263a5a80.o simd_arm-1263b13f0.o
runtime-heap_allocator_unix-126395c10.o
""".split())
_D_SYSTEM_STEMS = tuple(b"""
libcache libcopyfile libkeymgr libmacho libquarantine libcommonCrypto libdyld
libcompiler_rt libremovefile libdispatch libsystem_blocks libsystem_collections
libsystem_asl libsystem_configuration libsystem_darwindirectory
libsystem_coreservices libsystem_darwin libsystem_dnssd libsystem_eligibility
libsystem_featureflags libsystem_networkextension libsystem_malloc libsystem_notify
libsystem_containermanager libcorecrypto libsystem_info libsystem_m
libsystem_pthread libsystem_secinit libsystem_sanitizers libsystem_platform
libsystem_symptoms libsystem_sandbox libsystem_trial libunwind libsystem_trace
libsystem_c libsystem_kernel libxpc
""".split())


def _dependency_records() -> tuple[tuple[int, bytes], ...]:
    lib = _D_SDK + b"/usr/lib/"
    frameworks = _D_SDK + b"/System/Library/Frameworks/"
    core_foundation = frameworks + b"CoreFoundation.framework/Versions/A/CoreFoundation.tbd"
    foundation = frameworks + b"Foundation.framework/Foundation.tbd"
    stubs = (core_foundation, core_foundation, foundation, lib + b"libSystem.tbd",
             lib + b"libm.tbd", lib + b"libobjc.A.tbd", lib + b"libobjc.A.tbd")
    system_stubs = tuple(lib + b"system/" + stem + b".tbd"
                         for stem in sorted(_D_SYSTEM_STEMS) for _ in range(2))
    objects = sorted(_D_OBJECT_PREFIX + suffix for suffix in _D_OBJECT_SUFFIXES)
    homebrew = b"/opt/homebrew/lib/"
    pair = (b".dylib", b".tbd")
    misses = (
        _D_SDK + _D_ARCHIVE, _D_SDK + _D_ARCHIVE.removesuffix(b".a") + b".tbd",
        core_foundation.removesuffix(b".tbd"), foundation.removesuffix(b".tbd"),
        *(lib + stem + ext for stem in _D_SYSTEM_STEMS for ext in pair),
        *(lib + stem + b".dylib" for stem in (b"libSystem", b"libm", b"libobjc.A")),
        *(lib + b"swift/" + stem + ext for stem in _D_SYSTEM_STEMS for ext in pair),
        *(lib + b"system/" + stem + b".dylib" for stem in _D_SYSTEM_STEMS),
        *(homebrew + stem + ext for stem in (*_D_SYSTEM_STEMS, b"libobjc.A") for ext in pair),
        *(homebrew + stem + ext for stem in (b"libSystem", b"libm")
          for ext in (b".a", b".dylib", b".so", b".tbd")),
    )
    return (
        (0x00, b"@(#)PROGRAM:ld PROJECT:ld-27200\n"),
        *((0x10, path) for path in (*stubs, *system_stubs, _D_ARCHIVE, *objects)),
        *((0x11, path) for path in sorted(misses)),
        (0x40, _D_WITNESS + b"/link-closure"),
    )


_D_RECORDS = _dependency_records()
Row = tuple[int, int, bytes]


def _read_d_rows(dep: bytes) -> tuple[Row, ...]:
    """Walk L's fixed records after the caller checks type and extent."""
    offset = 0
    size = len(dep)
    rows: list[Row] = []
    for tag, expected in _D_RECORDS:
        end = offset + 1 + len(expected)
        if end >= size:
            raise Rejected(f"truncated dependency record at byte {offset}")
        if dep[offset] != tag:
            raise Rejected(f"unexpected dependency tag at byte {offset}")
        payload = dep[offset + 1:end]
        if payload != expected:
            raise Rejected(f"unexpected dependency payload at byte {offset}")
        if dep[end] != 0:
            raise Rejected(f"missing dependency terminator at byte {end}")
        rows.append((offset, tag, payload))
        offset = end + 1
    _require(offset == size, "trailing dependency bytes")
    return tuple(rows)


def _read_d(dep: bytes) -> tuple[Row, ...]:
    """Read only the exact binary dependency channel of historical witness L."""
    _require(type(dep) is bytes, "dependency data must be exact bytes")
    _require(len(dep) <= _D_LIMIT, "dependency data exceeds the log limit")
    _require(len(dep) == _D_LENGTH, "unexpected dependency witness length")
    return _read_d_rows(dep)


# Stdout has its own object order, independent of the driver and D.
_LOAD_OBJECT_SUFFIXES = tuple(b"""
libc-1263a5ed0.o strconv_decimal-12639c7e0.o math_bits-12639cc30.o
runtime-udivmod128-126399420.o slice-1263a4d90.o strconv-generic_float-12639a560.o
runtime-os_specific-126396900.o compress_deflate-deflate$3-1263b5d40.o
runtime-dynamic_map_internal-126394ad0.o compress_lzma-common$1-1263b6e80.o
strconv-deprecated-12639a110.o compress_xz-1263ab510.o
compress_deflate-deflate$6-1263b6a30.o runtime-print-1263971a0.o mem-12639dd70.o
compress_filters-common-1263ac650.o compress_filters-swap-1263acaa0.o
compress_deflate-common-1263a0440.o compress_deflate-deflate$2-1263b58f0.o
runtime-core-126392400.o unicode-doc-12639d4d0.o compress_lzma-common$2-1263b72d0.o
compress_lzma-common-1263aac70.o runtime-error_checks-126395370.o
hash-crc32-1263a2b10.o desktopimage-12639ae00.o unicode-inrange-12639d920.o
utf8-12639e610.o compress_deflate-deflate$4-1263b6190.o unix-1263a7460.o
encoding_endian-1263acef0.o compress_bzip2-common-1263a9b30.o
compress_bzip2-compress-1263a9f80.o os-12639ea60.o strconv-zmij-12639a9b0.o
compress_lz4-1263aa3d0.o archive_tar-common-1263a8e40.o sha2-1263a19d0.o
archive-1263a85a0.o xxhash-1263b2dd0.o posix-1263a33b0.o bytes-12639f750.o
runtime-core_builtin-126392850.o runtime-default_temp_allocator_arena-126393990.o
compress_filters-bcj2-1263ac200.o runtime-procs-1263975f0.o
hash-adler32_arm64-1263a26c0.o runtime-os_specific_darwin-126396d50.o
runtime-internal_i128-1263964b0.o compress_deflate-deflate$5-1263b65e0.o
runtime-internal-126396060.o bufio-1263ad340.o strconv-zmij$2-1263b5050.o
compress_deflate-deflate$1-1263b54a0.o runtime-default_allocators_nil-126393540.o
runtime-internal$1-1263b7720.o runtime-random_generator_chacha8_simd128-126398b80.o
fmt-fmt_os-12639c390.o main-126399870.o compress-12639fba0.o
compress_deflate-deflate-1263a0890.o quint_odin-12639b250.o
runtime-random_generator_chacha8-1263982e0.o hash-crc32_arm64-1263a2f60.o
io-1263a1130.o strings-12639eeb0.o runtime-thread_management-126398fd0.o
strconv-zmij$1-1263b4c00.o runtime-heap_allocator-1263957c0.o
runtime-entry_unix-126394f20.o runtime-default_temporary_allocator-126393de0.o
time-1263a6bc0.o sysinfo-1263b1840.o reflect-1263a8150.o utf16-12639f300.o
compress_lzma-lzip-1263ab0c0.o fmt-doc-12639bf40.o crypto-1263a5a80.o math-1263a78b0.o
simd_arm-1263b13f0.o runtime-heap_allocator_unix-126395c10.o builtin-12638f910.o
""".split())
_LOAD_MEMBERS = tuple(b"""
trunctfbf2.c.o truncsfbf2.c.o truncxfbf2.c.o truncdfbf2.c.o extendbfsf2.c.o
chkstk_darwin2.S.o chkstk_darwin.S.o outline_atomic_ldset8_5.S.o
outline_atomic_ldset8_4.S.o outline_atomic_ldset8_3.S.o outline_atomic_ldset8_2.S.o
outline_atomic_ldset8_1.S.o outline_atomic_ldset4_5.S.o outline_atomic_ldset4_4.S.o
outline_atomic_ldset4_3.S.o outline_atomic_ldset4_2.S.o outline_atomic_ldset4_1.S.o
outline_atomic_ldset2_5.S.o outline_atomic_ldset2_4.S.o outline_atomic_ldset2_3.S.o
outline_atomic_ldset2_2.S.o outline_atomic_ldset2_1.S.o outline_atomic_ldset1_5.S.o
outline_atomic_ldset1_4.S.o outline_atomic_ldset1_3.S.o outline_atomic_ldset1_2.S.o
outline_atomic_ldset1_1.S.o outline_atomic_ldeor8_5.S.o outline_atomic_ldeor8_4.S.o
outline_atomic_ldeor8_3.S.o outline_atomic_ldeor8_2.S.o outline_atomic_ldeor8_1.S.o
outline_atomic_ldeor4_5.S.o outline_atomic_ldeor4_4.S.o outline_atomic_ldeor4_3.S.o
outline_atomic_ldeor4_2.S.o outline_atomic_ldeor4_1.S.o outline_atomic_ldeor2_5.S.o
outline_atomic_ldeor2_4.S.o outline_atomic_ldeor2_3.S.o outline_atomic_ldeor2_2.S.o
outline_atomic_ldeor2_1.S.o outline_atomic_ldeor1_5.S.o outline_atomic_ldeor1_4.S.o
outline_atomic_ldeor1_3.S.o outline_atomic_ldeor1_2.S.o outline_atomic_ldeor1_1.S.o
outline_atomic_ldclr8_5.S.o outline_atomic_ldclr8_4.S.o outline_atomic_ldclr8_3.S.o
outline_atomic_ldclr8_2.S.o outline_atomic_ldclr8_1.S.o outline_atomic_ldclr4_5.S.o
outline_atomic_ldclr4_4.S.o outline_atomic_ldclr4_3.S.o outline_atomic_ldclr4_2.S.o
outline_atomic_ldclr4_1.S.o outline_atomic_ldclr2_5.S.o outline_atomic_ldclr2_4.S.o
outline_atomic_ldclr2_3.S.o outline_atomic_ldclr2_2.S.o outline_atomic_ldclr2_1.S.o
outline_atomic_ldclr1_5.S.o outline_atomic_ldclr1_4.S.o outline_atomic_ldclr1_3.S.o
outline_atomic_ldclr1_2.S.o outline_atomic_ldclr1_1.S.o outline_atomic_ldadd8_5.S.o
outline_atomic_ldadd8_4.S.o outline_atomic_ldadd8_3.S.o outline_atomic_ldadd8_2.S.o
outline_atomic_ldadd8_1.S.o outline_atomic_ldadd4_5.S.o outline_atomic_ldadd4_4.S.o
outline_atomic_ldadd4_3.S.o outline_atomic_ldadd4_2.S.o outline_atomic_ldadd4_1.S.o
outline_atomic_ldadd2_5.S.o outline_atomic_ldadd2_4.S.o outline_atomic_ldadd2_3.S.o
outline_atomic_ldadd2_2.S.o outline_atomic_ldadd2_1.S.o outline_atomic_ldadd1_5.S.o
outline_atomic_ldadd1_4.S.o outline_atomic_ldadd1_3.S.o outline_atomic_ldadd1_2.S.o
outline_atomic_ldadd1_1.S.o outline_atomic_swp8_5.S.o outline_atomic_swp8_4.S.o
outline_atomic_swp8_3.S.o outline_atomic_swp8_2.S.o outline_atomic_swp8_1.S.o
outline_atomic_swp4_5.S.o outline_atomic_swp4_4.S.o outline_atomic_swp4_3.S.o
outline_atomic_swp4_2.S.o outline_atomic_swp4_1.S.o outline_atomic_swp2_5.S.o
outline_atomic_swp2_4.S.o outline_atomic_swp2_3.S.o outline_atomic_swp2_2.S.o
outline_atomic_swp2_1.S.o outline_atomic_swp1_5.S.o outline_atomic_swp1_4.S.o
outline_atomic_swp1_3.S.o outline_atomic_swp1_2.S.o outline_atomic_swp1_1.S.o
outline_atomic_cas16_5.S.o outline_atomic_cas16_4.S.o outline_atomic_cas16_3.S.o
outline_atomic_cas16_2.S.o outline_atomic_cas16_1.S.o outline_atomic_cas8_5.S.o
outline_atomic_cas8_4.S.o outline_atomic_cas8_3.S.o outline_atomic_cas8_2.S.o
outline_atomic_cas8_1.S.o outline_atomic_cas4_5.S.o outline_atomic_cas4_4.S.o
outline_atomic_cas4_3.S.o outline_atomic_cas4_2.S.o outline_atomic_cas4_1.S.o
outline_atomic_cas2_5.S.o outline_atomic_cas2_4.S.o outline_atomic_cas2_3.S.o
outline_atomic_cas2_2.S.o outline_atomic_cas2_1.S.o outline_atomic_cas1_5.S.o
outline_atomic_cas1_4.S.o outline_atomic_cas1_3.S.o outline_atomic_cas1_2.S.o
outline_atomic_cas1_1.S.o arm_apple_sme_abi.s.o fp_mode.c.o emupac.cpp.o aarch64.c.o
clear_cache.c.o gcc_personality_v0.c.o atomic_thread_fence.c.o atomic_signal_fence.c.o
atomic_flag_test_and_set_explicit.c.o atomic_flag_test_and_set.c.o
atomic_flag_clear_explicit.c.o atomic_flag_clear.c.o eprintf.c.o
enable_execute_stack.c.o emutls.c.o umodti3.c.o umodsi3.c.o umoddi3.c.o udivti3.c.o
udivsi3.c.o udivmodti4.c.o udivmodsi4.c.o udivmoddi4.c.o udivdi3.c.o ucmpti2.c.o
ucmpdi2.c.o truncsfhf2.c.o truncdfsf2.c.o truncdfhf2.c.o subvti3.c.o subvsi3.c.o
subvdi3.c.o subsf3.c.o subdf3.c.o powisf2.c.o powidf2.c.o popcountti2.c.o
popcountsi2.c.o popcountdi2.c.o parityti2.c.o paritysi2.c.o paritydi2.c.o
os_version_check.c.o negvti2.c.o negvsi2.c.o negvdi2.c.o negti2.c.o negsf2.c.o
negdi2.c.o negdf2.c.o mulvti3.c.o mulvsi3.c.o mulvdi3.c.o multi3.c.o mulsf3.c.o
mulsc3.c.o muloti4.c.o mulosi4.c.o mulodi4.c.o muldi3.c.o muldf3.c.o muldc3.c.o
modti3.c.o modsi3.c.o moddi3.c.o lshrti3.c.o lshrdi3.c.o int_util.c.o floatuntisf.c.o
floatuntidf.c.o floatunsisf.c.o floatunsidf.c.o floatundisf.c.o floatundidf.c.o
floattisf.c.o floattidf.c.o floatsisf.c.o floatsidf.c.o floatdisf.c.o floatdidf.c.o
fixunssfti.c.o fixunssfsi.c.o fixunssfdi.c.o fixunsdfti.c.o fixunsdfsi.c.o
fixunsdfdi.c.o fixsfti.c.o fixsfsi.c.o fixsfdi.c.o fixdfti.c.o fixdfsi.c.o fixdfdi.c.o
ffsti2.c.o ffssi2.c.o ffsdi2.c.o extendhfdf2.c.o extendhfsf2.c.o extendsfdf2.c.o
divti3.c.o divsi3.c.o divsf3.c.o divsc3.c.o divmodti4.c.o divmodsi4.c.o divmoddi4.c.o
divdi3.c.o divdf3.c.o divdc3.c.o ctzti2.c.o ctzsi2.c.o ctzdi2.c.o comparesf2.c.o
comparedf2.c.o cmpti2.c.o cmpdi2.c.o clzti2.c.o clzsi2.c.o clzdi2.c.o bswapsi2.c.o
bswapdi2.c.o ashrti3.c.o ashrdi3.c.o ashlti3.c.o ashldi3.c.o addvti3.c.o addvsi3.c.o
addvdi3.c.o addsf3.c.o adddf3.c.o absvti2.c.o absvsi2.c.o absvdi2.c.o trunctfsf2.c.o
trunctfhf2.c.o trunctfdf2.c.o multc3.c.o floatuntitf.c.o floatunsitf.c.o
floatunditf.c.o floattitf.c.o floatsitf.c.o floatditf.c.o fixunstfti.c.o fixunstfsi.c.o
fixunstfdi.c.o fixtfti.c.o fixtfsi.c.o fixtfdi.c.o extendsftf2.c.o extendhftf2.c.o
extenddftf2.c.o divtc3.c.o comparetf2.c.o
""".split())
_LOAD_LENGTH = 60902


@dataclass(frozen=True)
class Load:
    offset: int
    path: Path
    member: bytes | None


def _load_entries() -> tuple[tuple[bytes, bytes | None], ...]:
    lib = _D_SDK + b"/usr/lib/"
    frameworks = _D_SDK + b"/System/Library/Frameworks/"
    system_stubs = tuple((lib + b"system/" + stem + b".tbd", None) for stem in _D_SYSTEM_STEMS)
    members = tuple((_D_ARCHIVE, member) for member in _LOAD_MEMBERS)
    return (
        *((_D_OBJECT_PREFIX + suffix, None) for suffix in _LOAD_OBJECT_SUFFIXES),
        *members[:129],
        (lib + b"libSystem.tbd", None),
        *members[129:257],
        (lib + b"libm.tbd", None),
        *members[257:],
        (frameworks + b"Foundation.framework/Foundation.tbd", None),
        *system_stubs[:7],
        (lib + b"libobjc.A.tbd", None),
        *system_stubs[7:38],
        (frameworks + b"CoreFoundation.framework/Versions/A/CoreFoundation.tbd", None),
        system_stubs[38],
    )


_LOAD_ENTRIES = _load_entries()
_LOAD_PAYLOADS = tuple(path if member is None else path + b"(" + member + b")"
                       for path, member in _LOAD_ENTRIES)


def _read_load_lines(stdout: bytes) -> tuple[Load, ...]:
    """Walk L's fixed stdout lines after the caller checks type and extent."""
    offset = 0
    size = len(stdout)
    offsets: list[int] = []
    for expected in _LOAD_PAYLOADS:
        end = offset + len(expected)
        if end >= size:
            raise Rejected(f"truncated load line at byte {offset}")
        if not stdout.startswith(expected, offset):
            raise Rejected(f"unexpected load payload at byte {offset}")
        if stdout[end] != 0x0A:
            raise Rejected(f"missing load LF at byte {end}")
        offsets.append(offset)
        offset = end + 1
    _require(offset == size, "trailing load bytes")
    # Only the exact absolute ASCII spellings above can reach Path.
    return tuple(Load(start, Path(path.decode("ascii")), member)
                 for start, (path, member) in zip(offsets, _LOAD_ENTRIES, strict=True))


def _read_loads(stdout: bytes) -> tuple[Load, ...]:
    """Read only the exact stdout channel of historical witness L."""
    _require(type(stdout) is bytes, "load data must be exact bytes")
    _require(len(stdout) <= _D_LIMIT, "load data exceeds the log limit")
    _require(len(stdout) == _LOAD_LENGTH, "unexpected stdout witness length")
    return _read_load_lines(stdout)


class Case(Enum):
    P = "P"
    L = "L"


@dataclass(frozen=True)
class Line:
    offset: int
    raw: bytes


@dataclass(frozen=True)
class Commands:
    lines: tuple[Line, ...]
    driver: tuple[bytes, ...]
    ld: tuple[bytes, ...]


_P_OBJECT_SUFFIXES = tuple(b"""
hash-crc32-16e51b8b0.o compress_filters-swap-16e525840.o
compress_lzma-common-16e5235c0.o compress_lzma-common$1-16e530070.o fmt-doc-16e513ff0.o
xxhash-16e527f10.o runtime-internal-16e50ee00.o strconv-deprecated-16e512eb0.o
archive-16e51fdb0.o os-16e5180a0.o compress_deflate-deflate$6-16e52f7d0.o
runtime-internal$1-16e52fc20.o utf16-16e517800.o archive_tar-common-16e520650.o
encoding_endian-16e521340.o mem-16e515130.o hash-adler32_arm64-16e51b460.o
runtime-error_checks-16e50e110.o compress_bzip2-common-16e521be0.o
compress_deflate-deflate$3-16e52eae0.o strconv-generic_float-16e513300.o
compress_filters-bcj2-16e524fa0.o runtime-default_temp_allocator_arena-16e50c730.o
runtime-internal_i128-16e50f250.o posix-16e51ce40.o
runtime-heap_allocator_unix-16e50e9b0.o slice-16e51db30.o
compress_deflate-deflate$1-16e52e240.o compress_deflate-deflate$5-16e52f380.o
compress_deflate-common-16e519a80.o fmt-fmt_os-16e514440.o unicode-inrange-16e515e20.o
runtime-core_builtin-16e50b5f0.o compress_xz-16e523e60.o crypto-16e520ef0.o
unix-16e51f510.o unicode-doc-16e5159d0.o compress_deflate-deflate$2-16e52e690.o
runtime-udivmod128-16e5121c0.o bufio-16e5166c0.o
runtime-dynamic_map_internal-16e50d870.o runtime-thread_management-16e511d70.o
runtime-os_specific_darwin-16e50faf0.o runtime-core-16e50b1a0.o
desktopimage-16e51c150.o compress_bzip2-compress-16e522030.o quint_odin-16e5191e0.o
io-16e516f60.o simd_arm-16e522d20.o runtime-heap_allocator-16e50e560.o
runtime-random_generator_chacha8_simd128-16e511920.o compress_lz4-16e5228d0.o
strconv_decimal-16e514890.o math-16e517c50.o compress_lzma-common$2-16e5304c0.o
main-16e512610.o sysinfo-16e524700.o compress-16e518d90.o
runtime-entry_unix-16e50dcc0.o runtime-os_specific-16e50f6a0.o
strconv-zmij$2-16e52ddf0.o runtime-random_generator_chacha8-16e511080.o
math_bits-16e514ce0.o strconv-zmij-16e513750.o hash-crc32_arm64-16e51bd00.o
strings-16e5173b0.o time-16e51abc0.o compress_deflate-deflate$4-16e52ef30.o
runtime-default_allocators_nil-16e50c2e0.o sha2-16e51a770.o strconv-zmij$1-16e52d9a0.o
libc-16e51df80.o builtin-16e5086b0.o reflect-16e5184f0.o
runtime-default_temporary_allocator-16e50cb80.o compress_filters-common-16e5253f0.o
runtime-print-16e50ff40.o utf8-16e516b10.o compress_lzma-lzip-16e523a10.o
bytes-16e518940.o compress_deflate-deflate-16e519ed0.o runtime-procs-16e510390.o
""".split())
_P_OBJECTS = tuple(_D_WITNESS + b"/tmp/odin-3iOn6n/preflight-" + suffix
                   for suffix in _P_OBJECT_SUFFIXES)
_L_OBJECTS = tuple(_D_OBJECT_PREFIX + suffix for suffix in _D_OBJECT_SUFFIXES)
_P_OUTPUT = _D_WITNESS + b"/preflight"
_L_OUTPUT = _D_WITNESS + b"/link-closure"
_L_DEP = _D_WITNESS + b"/link.d"
_LD_FLAGS = b"-Wl,-t,-dependency_info," + _L_DEP
_TOOLCHAIN = _D_DEVELOPER + b"/Toolchains/XcodeDefault.xctoolchain/usr"
_TARGET = b"arm64-apple-macosx"
_SEARCH = (b"-L/usr/local/lib", b"-L/opt/homebrew/lib")
_P_STDERR_LENGTH = 13920
_L_STDERR_LENGTH = 28847


def _command_request(output: bytes, graph: bytes) -> tuple[bytes, ...]:
    root = _D_WITNESS.removesuffix(b"/.raven/imex189.AOQNG70T/witness")
    return (
        b"/Volumes/NVME 4TB/builds/mise/installs/odin/dev-2026-12/odin",
        b"build", root + b"/tests/desktop_image/replay", b"-o:none", b"-vet",
        b"-vet-nil-deref", b"-vet-uninitialized", b"-vet-atomic-access",
        b"-out:" + output, b"-export-dependencies:json",
        b"-export-dependencies-file:" + _D_WITNESS + b"/" + graph, b"-show-system-calls",
    )


_P_ARGV = _command_request(_P_OUTPUT, b"dependencies.json")
_L_ARGV = (*_command_request(_L_OUTPUT, b"link-deps.json"), b"-extra-linker-flags:-v " + _LD_FLAGS)


def _driver_words(objects: tuple[bytes, ...], output: bytes,
                  extra: tuple[bytes, ...]) -> tuple[bytes, ...]:
    return (
        b"clang", b"-Wno-unused-command-line-argument", *objects,
        b"-o", output, b"--sysroot", _D_SDK, *_SEARCH, b"-framework", b"Foundation",
        b"-lm", b"-target", _TARGET, *extra, b"-e", b"_main", b"-Wl,-rpath,@loader_path",
    )


_P_DRIVER = _driver_words(_P_OBJECTS, _P_OUTPUT, ())
_L_DRIVER = _driver_words(_L_OBJECTS, _L_OUTPUT, (b"-v", _LD_FLAGS))
_L_LD = (
    _TOOLCHAIN + b"/bin/ld", b"-demangle", b"-lto_library", _TOOLCHAIN + b"/lib/libLTO.dylib",
    b"-dynamic", b"-arch", b"arm64", b"-platform_version", b"macos", b"27.0.0", b"27.3",
    b"-syslibroot", _D_SDK, b"-mllvm", b"-enable-linkonceodr-outlining",
    b"-o", _L_OUTPUT, *_SEARCH, *_L_OBJECTS, b"-framework", b"Foundation", b"-lm",
    b"-t", b"-dependency_info", _L_DEP, b"-e", b"_main", b"-rpath", b"@loader_path",
    b"-lSystem", _D_ARCHIVE,
)


def _driver_payload(words: tuple[bytes, ...], case: Case) -> bytes:
    spacing = {84: 2, 86: 2, 90: 4, 93: 3, 95: 5 if case is Case.P else 3, 97: 2}
    # Index 97 is the P rpath word, but the L entry introducer.
    if case is Case.P:
        del spacing[97]
    return b"".join(
        b" " * (spacing.get(index, 1) if index else 0)
        + (b'"' + word + b'"' if 2 <= index < 84 or index in (85, 87, 91) else word)
        for index, word in enumerate(words)
    ) + b"  "


_COMMAND_HEADER = (
    b"[SYSTEM CALL OUTPUT] xcrun --sdk macosx --show-sdk-path -> " + _D_SDK,
    b"", b"[SYSTEM CALL] ld-link",
)
_P_COMMAND_PAYLOADS = (*_COMMAND_HEADER, _driver_payload(_P_DRIVER, Case.P), b"")
_L_COMMAND_PAYLOADS = (
    *_COMMAND_HEADER, _driver_payload(_L_DRIVER, Case.L), b"",
    b"Apple clang version 21.0.0 (clang-2100.5.3.3)",
    b"Target: " + _TARGET, b"Thread model: posix", b"InstalledDir: " + _TOOLCHAIN + b"/bin",
    b" " + b" ".join(
        b'"' + word.replace(b"$", b"\\$") + b'"'
        if index == 0 or (19 <= index < 101 and b"$" in word) else word
        for index, word in enumerate(_L_LD)
    ),
)


def _read_command_lines(case: Case, stderr: bytes) -> tuple[Line, ...]:
    """Walk the fixed stderr schedule after the caller checks type and extent."""
    payloads = _P_COMMAND_PAYLOADS if case is Case.P else _L_COMMAND_PAYLOADS
    offset = 0
    size = len(stderr)
    lines = []
    for payload in payloads:
        end = offset + len(payload)
        if end >= size:
            raise Rejected(f"truncated command line at byte {offset}")
        if not stderr.startswith(payload, offset):
            raise Rejected(f"unexpected command payload at byte {offset}")
        if stderr[end] != 0x0A:
            raise Rejected(f"missing command LF at byte {end}")
        lines.append(Line(offset, stderr[offset:end + 1]))
        offset = end + 1
    _require(offset == size, "trailing command bytes")
    return tuple(lines)


def _require_command_words(words: tuple[bytes, ...], count: int, label: str) -> None:
    _require(type(words) is tuple, f"{label} must be an exact tuple")
    _require(len(words) == count, f"unexpected {label} arity")
    _require(all(type(word) is bytes for word in words), f"{label} words must be exact bytes")


def _read_commands(case: Case, argv: tuple[bytes, ...], stderr: bytes) -> Commands:
    """Read only the selected historical request and stderr."""
    _require(type(case) is Case, "command case must be exact Case")
    if case is Case.P:
        expected, length, driver, ld = _P_ARGV, _P_STDERR_LENGTH, _P_DRIVER, ()
    else:
        expected, length, driver, ld = _L_ARGV, _L_STDERR_LENGTH, _L_DRIVER, _L_LD
    _require_command_words(argv, len(expected), "command argv")
    _require(type(stderr) is bytes, "command stderr must be exact bytes")
    _require(len(stderr) <= _D_LIMIT, "command stderr exceeds the log limit")
    _require(len(stderr) == length, "unexpected command stderr witness length")
    _require(all(len(word) == len(literal) for word, literal in zip(argv, expected, strict=True))
             and argv == expected, "unexpected command argv")
    return Commands(_read_command_lines(case, stderr), driver, ld)


@dataclass(frozen=True)
class Split:
    commands: Commands
    rows: tuple[Row, ...]
    loaded: tuple[Load, ...]
    stdout: bytes
    dep: bytes


_LOAD_PATH_TYPE = type(Path("/"))
_LOAD_PATH_TEXT = tuple(path.decode("ascii") for path, _ in _LOAD_ENTRIES)
_SINGLE_STUB_ORDINALS = (212, 341, 370)


def _join_read_buckets(rows: tuple[Row, ...]) -> tuple[dict[bytes, list[int]], int]:
    """Validate decoded record framing and retain each read occurrence."""
    reads: dict[bytes, list[int]] = {}
    offset = 0
    for row in rows:
        _require(type(row) is tuple and len(row) == 3, "split join row must be an exact triple")
        start, tag, payload = row
        _require(type(start) is int and type(tag) is int and type(payload) is bytes,
                 "split join row fields must have exact types")
        _require(start == offset, "split join dependency offset mismatch")
        _require(0 <= tag <= 0xFF and bool(payload), "split join invalid dependency record")
        offset += len(payload) + 2
        _require(offset <= _D_LIMIT, "split join dependency exceeds the log limit")
        if tag == 0x10:
            reads.setdefault(payload, []).append(start)
    return reads, offset


def _join_load_paths(loaded: tuple[Load, ...]) -> tuple[tuple[str, ...], int]:
    paths = []
    offset = 0
    for load in loaded:
        _require(type(load) is Load, "split join load must be exact Load")
        _require(type(load.offset) is int and type(load.path) is _LOAD_PATH_TYPE
                 and (load.member is None or type(load.member) is bytes),
                 "split join load fields must have exact types")
        _require(load.offset == offset, "split join load offset mismatch")
        path = str(load.path)
        _require(path.isascii(), "split join load path must be ASCII")
        offset += len(path) + 1
        if load.member is not None:
            offset += len(load.member) + 2
        _require(offset <= _D_LIMIT, "split join stdout exceeds the log limit")
        paths.append(path)
    return tuple(paths), offset


def _join_split(argv: tuple[bytes, ...], commands: Commands, rows: tuple[Row, ...],
                loaded: tuple[Load, ...]) -> None:
    """Join decoded L occurrences before checking the complete literal schedules."""
    _require_command_words(argv, len(_L_ARGV), "split join argv")
    _require(type(commands) is Commands, "split join commands must be exact Commands")
    driver, ld = commands.driver, commands.ld
    _require_command_words(driver, len(_L_DRIVER), "split join driver")
    _require_command_words(ld, len(_L_LD), "split join ld")
    _require(type(rows) is tuple and len(rows) == len(_D_RECORDS), "unexpected split join rows shape")
    _require(type(loaded) is tuple and len(loaded) == len(_LOAD_ENTRIES),
             "unexpected split join loads shape")
    _require(sum(map(len, argv + driver + ld)) <= _D_LIMIT, "split join words exceed the log limit")
    reads, dep_length = _join_read_buckets(rows)
    paths, stdout_length = _join_load_paths(loaded)

    binary = ld[16]
    _require(ld[15] == b"-o" and driver[84:86] == (b"-o", binary)
             and argv[8] == b"-out:" + binary and rows[459][1:] == (0x40, binary),
             "split join output mismatch")
    _require(sum(tag == 0x40 for _, tag, _ in rows) == 1, "split join output count mismatch")
    dependency = ld[106]
    flag = b"-Wl,-t,-dependency_info," + dependency
    _require(ld[104:106] == (b"-t", b"-dependency_info") and driver[95:97] == (b"-v", flag)
             and argv[12] == b"-extra-linker-flags:-v " + flag, "split join dependency flag mismatch")
    archive = ld[112]
    _require(rows[86][1:] == (0x10, archive) and len(reads.pop(archive, ())) == 1,
             "split join archive read mismatch")

    objects = {}
    for driver_index in range(2, 84):
        ld_index = driver_index + 17
        path = driver[driver_index]
        _require(path == ld[ld_index], "split join object operand mismatch")
        _require(path not in objects, "split join duplicate object operand")
        objects[path] = (driver_index, ld_index)
    members = set()
    for ordinal, (path_text, load) in enumerate(zip(paths, loaded, strict=True), 1):
        path = path_text.encode("ascii")
        if ordinal <= 82:
            _require(load.member is None and objects.pop(path, None) is not None,
                     "split join object trace mismatch")
            _require(len(reads.pop(path, ())) == 1, "split join object read mismatch")
        elif 83 <= ordinal <= 369 and ordinal not in _SINGLE_STUB_ORDINALS:
            _require(path == archive and bool(load.member), "split join archive member mismatch")
            _require(load.member not in members, "split join duplicate archive member")
            members.add(load.member)
        else:
            _require(load.member is None, "split join expected plain stub")
            count = 1 if ordinal in _SINGLE_STUB_ORDINALS else 2
            _require(len(reads.pop(path, ())) == count, "split join stub read multiplicity mismatch")
    _require(not objects, "split join unused object operands")
    _require(not reads, "split join unused dependency reads")

    # The buckets prove occurrence correspondence. Only the literal schedules
    # can reject a coordinated edit that satisfies all of those relationships.
    _require(argv == _L_ARGV and driver == _L_DRIVER and ld == _L_LD,
             "split join literal command mismatch")
    _require(dep_length == _D_LENGTH
             and all(row[1:] == expected for row, expected in zip(rows, _D_RECORDS, strict=True)),
             "split join literal dependency mismatch")
    _require(stdout_length == _LOAD_LENGTH and paths == _LOAD_PATH_TEXT
             and all(load.member == member for load, (_, member) in zip(loaded, _LOAD_ENTRIES, strict=True)),
             "split join literal load mismatch")


def _read_split(argv: tuple[bytes, ...], stderr: bytes, stdout: bytes, dep: bytes) -> Split:
    """Read L's three separate historical channels in memory."""
    streams = (("stderr", stderr, _L_STDERR_LENGTH), ("stdout", stdout, _LOAD_LENGTH),
               ("dependency", dep, _D_LENGTH))
    for name, stream, _ in streams:
        _require(type(stream) is bytes, f"split {name} must be exact bytes")
    for name, stream, _ in streams:
        _require(len(stream) <= _D_LIMIT, f"split {name} exceeds the log limit")
    for name, stream, size in streams:
        _require(len(stream) == size, f"unexpected split {name} witness length")
    commands = _read_commands(Case.L, argv, stderr)
    loaded = _read_loads(stdout)
    rows = _read_d(dep)
    _join_split(argv, commands, rows, loaded)
    return Split(commands, rows, loaded, stdout, dep)
