"""Provision the five reviewed inert inputs for the Darwin work measurement.

The coordinator supplies a held checkout directory and a fresh, held 0700
seed directory with exclusive custody. It owns both descriptors and the run
isolation, read-only handoff, descriptor census and subsequent teardown.
This module has no command-line entry point.
"""

from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
from hashlib import sha256
import fcntl
from importlib.util import module_from_spec, spec_from_file_location
import os
from pathlib import Path
import stat
import sys
import zlib

import offline_reader_files as files

# Independently reviewed at 9a3072a4b471795f9fddd29ac992555173fd4770.
# Pin generator SHA-256: 88aca091ed56253c0208c1d66dc6806edd126594b661709b8b85273ff27edcc9
_TEMPLATE = b"packaging/desktop/stage-info.plist.in"
_TEMPLATE_PIN = (1753, "42af56dfddce7798ce8a394abfbc209f829da056e6fa05343c03913b77ce455c")
_FROZEN_CHECK = b"tests/desktop_image_seed_v1/check.py"
_FROZEN_SEED = b"tests/desktop_image_seed_v1/test_offline_source_readers.py"
_SOURCES = (
    (_TEMPLATE, _TEMPLATE_PIN[1]),
    (_FROZEN_CHECK, "f9d1033e2eab03badcac3b73a058d510374204766f69d57e2ce1ad5d7a9d7927"),
    (b"tests/desktop_image/offline_final_records.py", "5bd984c71828079e365b5a8e289fb4a175751f0259862e077e493d66d84ec96f"),
    (b"tests/desktop_image/offline_reader_files.py", "ebece1aa2fd7bc8c74f1b0ead0c5deab8a5f173c249ca67df991de38ee19f9d5"),
    (b"tests/desktop_image/private_copy_fixture.py", "483e793964f3a50b62085486bddf285edd9a7a6502bdd5a819f940f4209b3e1e"),
    (_FROZEN_SEED, "8f994ab0ec8d67ad66875585ecb492995da24ef3753d1b8ad025e9b723d879be"),
    (b"tests/desktop_image/work-measure.md", "d39adb2aae31166e0f64fd3ab812340f4e21cf1e21be755ef62537dbafc67430"),
)
_SLOTS = (
    (b"main.bin", 304, "2997013840974c9f9b6de1a31de0aab51628c1a547322e89063a29ef0986d79c"),
    (b"cli.bin", 304, "d4a1cc1f469e1f42dfab1368f7b37952e665a702b2e048a78a3b35d2f8093284"),
    (b"storage.bin", 304, "e4eeb0cff311600c8370a8485dbb4b2de3c3091993c8ae9866d884e34b6f11ba"),
    (b"Info.plist", 1756, "78ace65beb6f824721ecbc6c2fbb68ec2be08a95610b8a72c322683e4dba992b"),
    (b"icon.bin", 2534, "d3fe3564f7fdebecf11f6e898b4504a708065f4d44a002be337253ea5ea23f2d"),
)
_SOURCE_SNAPSHOT = "61e637f82eb7f4198f49da1455bb7176dd1305e900f5022314b4ad94d04cce47"
_TOOL_SNAPSHOT = "05d779d422b2170ad37718a2353b4c9cf2bdc2a73e12d20815e2b26d1937d276"
_COMPONENTS = (
    (b"emaki", "84134c1dff7468e08c6e6cd62dc1c143fa8aefbe959ac1f2d525b4ff3f18971b"),
    (b"hako-sqlite", "78bb8590d0ca9e16c69b3acfa821edc476cdbd92b861e5c377998f247260284f"),
    (b"http-tls", "91532ca16b97971bd122a5e439ccc9260d5c002160522e6478ee422473ff55b1"),
    (b"soko", "7344c830dac0d0a90027fd5cdfc4b3746c66861a5dfea91026960f1c3a472ff3"),
)
_ZLIB = "1.2.12"
_LIMIT = 131072
_OPEN = os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
_DIR = _OPEN | os.O_RDONLY | os.O_DIRECTORY
_F_GETPATH = 50

SeedError = files.ReaderError
_need = files.need


@contextmanager
def _module_binding(name, module):
    missing = object()
    previous = sys.modules.get(name, missing)
    sys.modules[name] = module
    try:
        yield
    finally:
        if previous is missing:
            sys.modules.pop(name, None)
        else:
            sys.modules[name] = previous


def _frozen_module(name, relative):
    path = Path(__file__).resolve().parents[2] / os.fsdecode(relative)
    with path.open("rb") as source:
        data = source.read(_LIMIT + 1)
    _need(len(data) <= _LIMIT and sha256(data).hexdigest() == dict(_SOURCES)[relative],
          f"seed source pin {relative!r}")
    # Execute the checked source bytes directly, regardless of any bytecode cache.
    return module_from_spec(spec_from_file_location(name, path)), compile(data, str(path), "exec")


def _load_frozen_seed():
    reader, reader_code = _frozen_module("_noko_work_measure_check_v1", _FROZEN_CHECK)
    fixture, fixture_code = _frozen_module("_noko_work_measure_seed_v1", _FROZEN_SEED)
    # The reader's dataclasses need its private name during execution.
    with _module_binding(reader.__name__, reader):
        exec(reader_code, reader.__dict__)
    with _module_binding(fixture.__name__, fixture), _module_binding("check", reader):
        exec(fixture_code, fixture.__dict__)
    return fixture


seed = _load_frozen_seed()


def _retry(operation, *args):
    for _ in range(8):
        try:
            return operation(*args)
        except InterruptedError:
            continue
    raise SeedError("seed syscall interrupted eight times")


@contextmanager
def _opened(name, flags, parent=None):
    fd = os.open(name, flags, dir_fd=parent)
    try:
        yield fd
    except BaseException as primary:
        try:
            os.close(fd)
        except OSError as error:
            primary.add_note(f"seed close {name!r}: {error}")
        raise
    else:
        os.close(fd)


def _path(fd):
    raw = _retry(fcntl.fcntl, fd, _F_GETPATH, bytes(files.PATH_CAP)).split(b"\0", 1)[0]
    return files.absolute_path(raw)


def _id(info):
    return info.st_dev, info.st_ino


def _fixed(info):
    return (_id(info), info.st_mode, info.st_uid, info.st_gid, getattr(info, "st_flags", 0),
            getattr(info, "st_gen", 0),
            getattr(info, "st_birthtime_ns", getattr(info, "st_birthtime", None)))


def _stable(info):
    return _fixed(info), info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _check_route(fd, route):
    _need(_path(fd) == route, "seed directory route changed")
    with ExitStack() as stack:
        current = stack.enter_context(_opened(b"/", _DIR))
        path = b""
        edges = []
        for leaf in route[1:].split(b"/"):
            parent = current
            named = files.lookup(parent, leaf)
            _need(stat.S_ISDIR(named.st_mode), "seed route component is not a directory")
            current = stack.enter_context(_opened(leaf, _DIR, parent))
            path += b"/" + leaf
            _need(_id(os.fstat(current)) == _id(named) == _id(files.lookup(parent, leaf))
                  and _path(current) == path, "seed route component changed")
            edges.append((parent, leaf, current, _id(named), path))
        for parent, leaf, child, identity, path in edges:
            _need(_id(os.fstat(child)) == _id(files.lookup(parent, leaf)) == identity
                  and _path(child) == path, "seed route edge drift")
        _need(_stable(os.fstat(current)) == _stable(os.fstat(fd)) and _path(fd) == route,
              "seed directory named and held route differ")


def _read(fd, size):
    _need(0 <= size <= _LIMIT, "seed read bound")
    result = bytearray()
    while len(result) < size:
        remaining = size - len(result)
        part = _retry(os.pread, fd, remaining, len(result))
        _need(0 < len(part) <= remaining, "seed short read")
        result.extend(part)
    _need(_retry(os.pread, fd, 1, size) == b"", "seed EOF")
    return bytes(result)


@contextmanager
def _source(checkout, route, relative):
    with ExitStack() as stack:
        parent = checkout
        *parts, leaf = relative.split(b"/")
        for part in parts:
            parent = stack.enter_context(_opened(part, _DIR, parent))
        named = files.lookup(parent, leaf)
        _need(stat.S_ISREG(named.st_mode) and named.st_nlink == 1
              and 0 < named.st_size <= _LIMIT, f"seed source kind or size {relative!r}")
        fd = stack.enter_context(_opened(leaf, _OPEN | os.O_RDONLY, parent))
        before = _stable(named)
        _need(_stable(os.fstat(fd)) == before and _path(fd) == route + b"/" + relative,
              f"seed source route {relative!r}")
        yield _read(fd, named.st_size)
        _need(_stable(os.fstat(fd)) == _stable(files.lookup(parent, leaf)) == before
              and _path(fd) == route + b"/" + relative, f"seed source drift {relative!r}")


def _payloads(checkout):
    route = _path(checkout)
    _check_route(checkout, route)
    with ExitStack() as sources:
        template = None
        for path, expected in _SOURCES:
            data = sources.enter_context(_source(checkout, route, path))
            _need(sha256(data).hexdigest() == expected, f"seed source pin {path!r}")
            if path == _TEMPLATE:
                template = data
        _need(template is not None and (len(template), sha256(template).hexdigest()) == _TEMPLATE_PIN,
              "seed template pin")
        _need(seed.fixture_snapshot(seed.SOURCE_FILES).hex() == _SOURCE_SNAPSHOT, "seed source snapshot")
        _need(seed.fixture_snapshot(seed.TOOL_FILES).hex() == _TOOL_SNAPSHOT, "seed tool snapshot")
        _need(tuple((name, digest.hex()) for name, digest in seed.fixture_components()) == _COMPONENTS,
              "seed ordered component digests")
        _need(zlib.ZLIB_RUNTIME_VERSION == _ZLIB, "seed zlib runtime")
        payloads = (*(seed.macho(marker) for marker in (1, 2, 3)), template % (b"2.4.7", 93), seed.icon())
        _need(len(_SLOTS) == len({name for name, _, _ in _SLOTS})
              == len({digest for _, _, digest in _SLOTS}) == 5, "seed slot identity")
        for (name, size, expected), data in zip(_SLOTS, payloads, strict=True):
            _need(files.valid_leaf(name) and type(data) is bytes and 0 < len(data) <= _LIMIT
                  and len(data) == size and sha256(data).hexdigest() == expected, f"seed payload pin {name!r}")
    _check_route(checkout, route)
    return payloads


@dataclass
class _Created:
    name: bytes
    data: bytes
    fd: int | None = None
    observed: tuple | None = None
    written: int = 0

    def close(self):
        if self.fd is not None:
            fd, self.fd = self.fd, None
            os.close(fd)

    def check(self, directory, fd, route):
        path = route + b"/" + self.name
        named = _stable(files.lookup(directory, self.name))
        _need(_stable(os.fstat(fd)) == named == self.observed and _path(fd) == path,
              f"seed file substitution {self.name!r}")
        _need(_read(fd, self.written) == self.data[:self.written], f"seed file bytes {self.name!r}")
        _need(_stable(os.fstat(fd)) == _stable(files.lookup(directory, self.name)) == self.observed
              and _path(fd) == path,
              f"seed file drift {self.name!r}")

    def create(self, directory, route, device, identities, metadata):
        self.fd = os.open(self.name, _OPEN | os.O_RDWR | os.O_CREAT | os.O_EXCL,
                          0o600, dir_fd=directory)
        info = os.fstat(self.fd)
        _need(stat.S_ISREG(info.st_mode) and info.st_dev == device and info.st_ino > 0
              and info.st_uid == os.geteuid() and _id(info) not in identities
              and info.st_nlink == 1 and info.st_size == 0, f"seed creation identity {self.name!r}")
        self.observed = _stable(info)
        _need(stat.S_IMODE(info.st_mode) == 0o600 and getattr(info, "st_flags", 0) == 0,
              f"seed file mode or flags {self.name!r}")
        metadata.no_acl(self.fd)
        self.check(directory, self.fd, route)
        identities.add(_id(info))
        while self.written < len(self.data):
            remaining = self.data[self.written:]
            count = _retry(os.write, self.fd, remaining)
            _need(0 < count <= len(remaining), f"seed short write {self.name!r}")
            self.written += count
            info = os.fstat(self.fd)
            _need(_fixed(info) == self.observed[0] and info.st_nlink == 1 and info.st_size == self.written,
                  f"seed written extent {self.name!r}")
            self.observed = _stable(info)
        _retry(os.fsync, self.fd)
        self.check(directory, self.fd, route)

    def remove(self, directory, fd, route):
        self.check(directory, fd, route)
        os.unlink(self.name, dir_fd=directory)
        _need(os.fstat(fd).st_nlink == 0, f"seed unlink identity {self.name!r}")
        try:
            files.lookup(directory, self.name)
        except FileNotFoundError:
            return
        raise SeedError(f"seed name present after unlink {self.name!r}")


def _directory(directory, route, fixed, expected, metadata):
    _check_route(directory, route)
    before = _stable(os.fstat(directory))
    _need(before[0] == fixed, "seed directory identity or mode changed")
    metadata.no_acl(directory)
    _need(files.names(directory, len(expected)) == sorted(expected), "seed directory membership")
    _need(_stable(os.fstat(directory)) == before and _path(directory) == route, "seed directory drift")
    return before


def _rollback(directory, route, fixed, attempted, primary):
    for entry in reversed(attempted):
        try:
            _check_route(directory, route)
            _need(_fixed(os.fstat(directory)) == fixed, "seed cleanup directory changed")
            if entry.fd is None and entry.observed is None:
                try:
                    files.lookup(directory, entry.name)
                except FileNotFoundError:
                    continue
            _need(entry.observed is not None, "seed creation identity unproven")
            if entry.fd is not None:
                entry.remove(directory, entry.fd, route)
            else:
                # Refuse special files and replacements before opening.
                _need(_stable(files.lookup(directory, entry.name)) == entry.observed,
                      "seed cleanup name changed")
                with _opened(entry.name, _OPEN | os.O_RDONLY, directory) as fd:
                    entry.remove(directory, fd, route)
        except (OSError, SeedError) as error:
            primary.add_note(f"seed cleanup {entry.name!r}: {error}")
        finally:
            try:
                entry.close()
            except OSError as error:
                primary.add_note(f"seed close {entry.name!r}: {error}")
    try:
        _check_route(directory, route)
        _need(_fixed(os.fstat(directory)) == fixed, "seed cleanup directory changed")
        _retry(os.fsync, directory)
        _need(not files.names(directory, 0), "seed cleanup directory not empty")
    except (OSError, SeedError) as error:
        primary.add_note(f"seed cleanup directory: {error}")


def prepare_seed(checkout_fd, directory_fd):
    """Write the literal seed into a caller-held, exclusively owned directory.

    Both descriptors remain with the caller. A failure raises, with secondary
    cleanup failures attached as exception notes. Retain suspect residue for
    inspection if custody or entry identity cannot be established.
    """
    _need(sys.platform == "darwin", "seed provisioning requires Darwin")
    _need(all(type(fd) is int and 0 <= fd < 2**31 for fd in (checkout_fd, directory_fd)),
          "seed directory descriptors")
    checkout, directory = os.fstat(checkout_fd), os.fstat(directory_fd)
    _need(stat.S_ISDIR(checkout.st_mode) and stat.S_ISDIR(directory.st_mode)
          and _id(checkout) != _id(directory)
          and all(value > 0 for value in (*_id(checkout), *_id(directory)))
          and directory.st_uid == os.geteuid() and stat.S_IMODE(directory.st_mode) == 0o700
          and getattr(directory, "st_flags", 0) == 0, "seed private directory")
    route = _path(directory_fd)
    fixed = _fixed(directory)
    metadata = files.DarwinMetadata()
    initial = _directory(directory_fd, route, fixed, [], metadata)
    payloads = _payloads(checkout_fd)
    _need(_directory(directory_fd, route, fixed, [], metadata) == initial, "seed preflight drift")

    entries = [_Created(name, data) for (name, _, _), data in zip(_SLOTS, payloads, strict=True)]
    for entry in entries:
        files.absolute_path(route + b"/" + entry.name)
    identities = {_id(directory)}
    attempted = []
    expected = []
    try:
        for entry in entries:
            attempted.append(entry)
            entry.create(directory_fd, route, directory.st_dev, identities, metadata)
            expected.append(entry.name)
            _directory(directory_fd, route, fixed, expected, metadata)
        _retry(os.fsync, directory_fd)
        baseline = _directory(directory_fd, route, fixed, expected, metadata)
        for entry in entries:
            entry.check(directory_fd, entry.fd, route)
        for entry in reversed(entries):
            entry.close()
        for entry in entries:
            _need(_stable(files.lookup(directory_fd, entry.name)) == entry.observed,
                  f"seed final named file drift {entry.name!r}")
        _need(_directory(directory_fd, route, fixed, expected, metadata) == baseline,
              "seed final directory drift")
    except BaseException as primary:
        _rollback(directory_fd, route, fixed, attempted, primary)
        raise
