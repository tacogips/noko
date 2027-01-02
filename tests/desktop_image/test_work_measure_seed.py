"""Offline tests of the held-directory seed entry point."""

import builtins
import errno
from hashlib import sha256
import os
from pathlib import Path
import stat
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import work_measure_seed as measure

CHECKOUT = Path(__file__).resolve().parents[2]
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
NAMES = ("main.bin", "cli.bin", "storage.bin", "Info.plist", "icon.bin")
PINS = (
    (304, "2997013840974c9f9b6de1a31de0aab51628c1a547322e89063a29ef0986d79c"),
    (304, "d4a1cc1f469e1f42dfab1368f7b37952e665a702b2e048a78a3b35d2f8093284"),
    (304, "e4eeb0cff311600c8370a8485dbb4b2de3c3091993c8ae9866d884e34b6f11ba"),
    (1756, "78ace65beb6f824721ecbc6c2fbb68ec2be08a95610b8a72c322683e4dba992b"),
    (2534, "d3fe3564f7fdebecf11f6e898b4504a708065f4d44a002be337253ea5ea23f2d"),
)


class WorkMeasureSeedImportTests(unittest.TestCase):
    def test_frozen_imports_use_exact_paths_and_restore_live_modules(self):
        import check as live_reader
        import test_offline_source_readers as live_seed

        frozen = CHECKOUT / "tests/desktop_image_seed_v1"
        for fixture in (measure.seed, measure._load_frozen_seed()):
            self.assertEqual(Path(fixture.__file__), frozen / "test_offline_source_readers.py")
            self.assertEqual(Path(fixture.reader.__file__), frozen / "check.py")
            self.assertEqual(fixture.TEMPLATE, CHECKOUT / "packaging/desktop/stage-info.plist.in")
            self.assertIsNot(fixture, live_seed)
            self.assertIsNot(fixture.reader, live_reader)
            self.assertIs(fixture.reader.ReaderError, measure.SeedError)
            self.assertIs(type(fixture.wire_pin(b"generation", b"data")), fixture.reader.Pin)
            self.assertNotIn(fixture.__name__, sys.modules)
            self.assertNotIn(fixture.reader.__name__, sys.modules)
        self.assertIs(sys.modules["check"], live_reader)
        self.assertIs(sys.modules["test_offline_source_readers"], live_seed)

    def test_failed_frozen_import_restores_check_binding(self):
        import check as live_reader

        original_import = builtins.__import__

        def fail(name, *args, **kwargs):
            if name == "check":
                self.assertEqual(Path(sys.modules["check"].__file__),
                                 CHECKOUT / "tests/desktop_image_seed_v1/check.py")
                raise ImportError("injected frozen seed import failure")
            return original_import(name, *args, **kwargs)

        for present in (False, True):
            with self.subTest(present=present), patch.dict(sys.modules):
                if not present:
                    del sys.modules["check"]
                with patch.object(builtins, "__import__", side_effect=fail):
                    with self.assertRaisesRegex(ImportError, "injected frozen seed import failure"):
                        measure._load_frozen_seed()
                if present:
                    self.assertIs(sys.modules["check"], live_reader)
                else:
                    self.assertNotIn("check", sys.modules)
                self.assertNotIn(measure.seed.__name__, sys.modules)
                self.assertNotIn(measure.seed.reader.__name__, sys.modules)


@unittest.skipUnless(sys.platform == "darwin", "requires native Darwin descriptor routes")
class WorkMeasureSeedTests(unittest.TestCase):
    def setUp(self):
        scratch = self.enterContext(TemporaryDirectory(prefix="noko work measure ", dir=os.environ["TMP"]))
        self.base = Path(scratch).resolve(strict=True)
        self.output = self.base / "seed inputs"
        self.output.mkdir(mode=0o700)
        self.output.chmod(0o700)
        self.directory = self.hold(self.output)
        self.checkout = self.hold(CHECKOUT)

    def hold(self, path):
        fd = os.open(path, DIR_FLAGS)
        self.addCleanup(os.close, fd)
        return fd

    def prepare(self, checkout=None):
        return measure.prepare_seed(self.checkout if checkout is None else checkout, self.directory)

    def assert_empty(self):
        self.assertEqual(list(self.output.iterdir()), [])
        self.assertTrue(stat.S_ISDIR(os.fstat(self.directory).st_mode))
        self.assertTrue(stat.S_ISDIR(os.fstat(self.checkout).st_mode))

    def assert_preflight_error(self, error, checkout=None):
        original = os.open

        def read_only(name, flags, *args, **kwargs):
            self.assertFalse(flags & os.O_CREAT, f"created {name!r} before rejecting {error}")
            return original(name, flags, *args, **kwargs)

        with patch.object(measure.os, "open", side_effect=read_only):
            with self.assertRaisesRegex(measure.SeedError, error):
                self.prepare(checkout)
        self.assert_empty()

    def assert_seed(self):
        self.assertEqual(sorted(os.listdir(self.directory)), sorted(NAMES))
        directory = os.fstat(self.directory)
        identities = {(directory.st_dev, directory.st_ino)}
        for name, (length, digest) in zip(NAMES, PINS, strict=True):
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=self.directory)
            try:
                before = os.fstat(fd)
                named = os.stat(name, dir_fd=self.directory, follow_symlinks=False)
                identity = before.st_dev, before.st_ino
                self.assertNotIn(identity, identities)
                identities.add(identity)
                self.assertEqual(identity, (named.st_dev, named.st_ino))
                self.assertGreater(before.st_ino, 0)
                self.assertEqual((before.st_dev, before.st_uid, before.st_mode, before.st_nlink, before.st_size),
                                 (directory.st_dev, os.geteuid(), stat.S_IFREG | 0o600, 1, length))
                data = bytearray()
                while len(data) < length:
                    part = os.pread(fd, length - len(data), len(data))
                    self.assertTrue(part)
                    data.extend(part)
                self.assertEqual(os.pread(fd, 1, length), b"")
                self.assertEqual(sha256(data).hexdigest(), digest)
                self.assertEqual(os.fstat(fd).st_ctime_ns, before.st_ctime_ns)
            finally:
                os.close(fd)

    def test_five_reviewed_files_in_creation_order(self):
        opened = []
        original = os.open

        def record(name, flags, *args, **kwargs):
            if flags & os.O_CREAT:
                self.assertEqual(kwargs["dir_fd"], self.directory)
                self.assertTrue(flags & os.O_EXCL and flags & os.O_NOFOLLOW)
                opened.append(os.fsdecode(name))
            return original(name, flags, *args, **kwargs)

        with patch.object(measure.os, "open", side_effect=record):
            self.assertIsNone(self.prepare())
        self.assertEqual(tuple(opened), NAMES)
        self.assert_seed()
        with self.assertRaisesRegex(measure.SeedError, "directory entry bound"):
            self.prepare()
        self.assert_seed()

    def test_invalid_descriptors_and_directory_mode(self):
        for checkout, output in ((True, self.directory), (self.checkout, -1),
                                 (str(CHECKOUT), self.directory), (self.directory, self.directory)):
            with self.subTest(checkout=checkout, output=output):
                with self.assertRaisesRegex(measure.SeedError, "seed (private directory|directory descriptors)"):
                    measure.prepare_seed(checkout, output)
        with (CHECKOUT / "tests/desktop_image/work-measure.md").open("rb") as source:
            with self.assertRaisesRegex(measure.SeedError, "seed private directory"):
                measure.prepare_seed(self.checkout, source.fileno())
        self.output.chmod(0o750)
        with self.assertRaisesRegex(measure.SeedError, "seed private directory"):
            self.prepare()
        self.assert_empty()

    def test_stale_symlink_and_foreign_entry_are_never_taken_over(self):
        foreign = self.base / "foreign target"
        foreign.write_bytes(b"keep")
        leaf = self.output / NAMES[0]
        leaf.symlink_to(foreign)
        with self.assertRaisesRegex(measure.SeedError, "directory entry bound"):
            self.prepare()
        self.assertTrue(leaf.is_symlink())
        self.assertEqual(foreign.read_bytes(), b"keep")
        leaf.unlink()
        leaf.write_bytes(b"foreign seed")
        before = leaf.stat().st_ino
        with self.assertRaisesRegex(measure.SeedError, "directory entry bound"):
            self.prepare()
        self.assertEqual((leaf.stat().st_ino, leaf.read_bytes()), (before, b"foreign seed"))

    def test_export_and_ordered_component_substitutions_precede_creation(self):
        archive = "vendor/hako/.raven/libhako_sqlite.a"
        tools = dict(measure.seed.TOOL_FILES, odin=b"compiler replacement")
        source = dict(measure.seed.SOURCE_FILES)
        source[archive] = b"unreviewed archive"
        for field, replacement, error in (("SOURCE_FILES", source, "source snapshot"),
                                           ("TOOL_FILES", tools, "tool snapshot")):
            with self.subTest(field=field), patch.object(measure.seed, field, replacement):
                self.assert_preflight_error(error)

        components = measure.seed.fixture_components()
        for replacement in (components[::-1], (*components[:1], (components[1][0], sha256(source[archive]).digest()),
                                                *components[2:])):
            with self.subTest(components=replacement):
                with patch.object(measure.seed, "fixture_components", return_value=replacement):
                    self.assert_preflight_error("ordered component digests")

    def test_wrong_zlib_swapped_roles_and_bad_icon_bytes(self):
        with patch.object(measure.zlib, "ZLIB_RUNTIME_VERSION", "0.0.0"):
            self.assert_preflight_error("zlib runtime")
        with patch.object(measure.seed, "macho", return_value=measure.seed.macho(2)):
            self.assert_preflight_error("payload pin.*main.bin")
        canonical = measure.seed.icon()
        for icon in (b"", bytes(131073), canonical + b"!", canonical[:-1] + bytes([canonical[-1] ^ 1])):
            with self.subTest(length=len(icon)), patch.object(measure.seed, "icon", return_value=icon):
                self.assert_preflight_error("payload pin.*icon.bin")

    def copy_reviewed_sources(self):
        checkout = self.base / "source checkout"
        for relative, _ in measure._SOURCES:
            relative = os.fsdecode(relative)
            target = checkout / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes((CHECKOUT / relative).read_bytes())
        return checkout

    def test_template_and_helper_drift_rejected_before_write(self):
        checkout = self.copy_reviewed_sources()
        held = self.hold(checkout)
        for path in ("packaging/desktop/stage-info.plist.in",
                     "tests/desktop_image_seed_v1/check.py",
                     "tests/desktop_image_seed_v1/test_offline_source_readers.py"):
            with self.subTest(path=path):
                target = checkout / path
                original = target.read_bytes()
                target.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
                self.assert_preflight_error(f"seed source pin.*{path}", held)
                target.write_bytes(original)
        target = checkout / "packaging/desktop/stage-info.plist.in"
        target.unlink()
        target.symlink_to(CHECKOUT / "packaging/desktop/stage-info.plist.in")
        self.assert_preflight_error("seed source kind", held)

    def test_source_replaced_after_preflight_read_with_equal_bytes(self):
        checkout = self.copy_reviewed_sources()
        held = self.hold(checkout)
        template = checkout / "packaging/desktop/stage-info.plist.in"
        original = measure.seed.icon

        def replace():
            data = template.read_bytes()
            template.rename(template.with_suffix(".saved"))
            template.write_bytes(data)
            return original()

        with patch.object(measure.seed, "icon", side_effect=replace):
            self.assert_preflight_error("source drift", held)

    def test_short_io_and_single_eintr_make_progress(self):
        pread, write, fsync = os.pread, os.write, os.fsync
        interrupted = set()

        def short(kind, operation, *args):
            if kind not in interrupted:
                interrupted.add(kind)
                raise InterruptedError(errno.EINTR, kind)
            return operation(*args)

        with (patch.object(measure.os, "pread", side_effect=lambda fd, size, off:
                           short("pread", pread, fd, min(257, size), off)),
              patch.object(measure.os, "write", side_effect=lambda fd, data:
                           short("write", write, fd, data[:71])),
              patch.object(measure.os, "fsync", side_effect=lambda fd: short("fsync", fsync, fd))):
            self.prepare()
        self.assertEqual(interrupted, {"pread", "write", "fsync"})
        self.assert_seed()

    def test_premature_eof_false_eof_and_bounded_eintr(self):
        for injected, error, count in ((b"", "short read", 1), (None, "EOF", 2),
                                       (InterruptedError(errno.EINTR, "read"), "eight times", 8)):
            with self.subTest(error=error):
                original = os.pread

                def read(fd, size, offset):
                    if injected is None:
                        return original(fd, size, offset) if offset == 0 else b"x"
                    if isinstance(injected, OSError):
                        raise injected
                    return injected

                with patch.object(measure.os, "pread", side_effect=read) as mocked:
                    with self.assertRaisesRegex(measure.SeedError, error):
                        self.prepare()
                    self.assertEqual(mocked.call_count, count)
                self.assert_empty()

    def test_partial_write_then_zero_rolls_back_in_reverse_order(self):
        write, unlink = os.write, os.unlink
        removed = []
        calls = 0

        def partial(fd, data):
            nonlocal calls
            calls += 1
            if calls == 2:
                return write(fd, data[:5])
            return 0 if calls == 3 else write(fd, data)

        def remove(name, *, dir_fd):
            self.assertEqual(dir_fd, self.directory)
            removed.append(name)
            return unlink(name, dir_fd=dir_fd)

        with (patch.object(measure.os, "write", side_effect=partial),
              patch.object(measure.os, "unlink", side_effect=remove)):
            with self.assertRaisesRegex(measure.SeedError, "short write.*cli.bin"):
                self.prepare()
        self.assertEqual(removed, [b"cli.bin", b"main.bin"])
        self.assert_empty()

    def test_exclusive_open_collision_preserves_foreign_file(self):
        original = os.open
        foreign = self.output / "cli.bin"

        def collide(name, flags, *args, **kwargs):
            if flags & os.O_EXCL and name == b"cli.bin":
                with foreign.open("xb") as stream:
                    stream.write(b"keep")
            return original(name, flags, *args, **kwargs)

        with patch.object(measure.os, "open", side_effect=collide):
            with self.assertRaises(FileExistsError) as result:
                self.prepare()
        self.assertIn("creation identity unproven", " ".join(result.exception.__notes__))
        self.assertEqual(os.listdir(self.directory), ["cli.bin"])
        self.assertEqual(foreign.read_bytes(), b"keep")

    def test_equal_byte_replacement_is_preserved_after_named_substitution(self):
        original = os.fsync
        leaf = self.output / "main.bin"
        held = self.base / "renamed input"

        def substitute(fd):
            original(fd)
            if not held.exists():
                data = leaf.read_bytes()
                leaf.rename(held)
                leaf.write_bytes(data)
                leaf.chmod(0o600)

        with patch.object(measure.os, "fsync", side_effect=substitute):
            with self.assertRaisesRegex(measure.SeedError, "file substitution.*main.bin") as result:
                self.prepare()
        self.assertIn("cleanup b'main.bin'", " ".join(result.exception.__notes__))
        self.assertEqual(os.listdir(self.directory), ["main.bin"])
        self.assertNotEqual(leaf.stat().st_ino, held.stat().st_ino)
        self.assertEqual(leaf.read_bytes(), held.read_bytes())

    def test_foreign_write_or_hard_link_stays_unclaimed(self):
        original = os.fsync
        leaf = self.output / "main.bin"
        alias = self.base / "external alias"
        for hard_link in (False, True):
            with self.subTest(hard_link=hard_link):
                changed = False

                def alter(fd):
                    nonlocal changed
                    original(fd)
                    if fd == self.directory and not changed:
                        changed = True
                        if hard_link:
                            os.link(leaf, alias)
                        else:
                            with leaf.open("r+b") as stream:
                                stream.write(b"foreign")

                with patch.object(measure.os, "fsync", side_effect=alter):
                    with self.assertRaisesRegex(measure.SeedError, "file (substitution|bytes).*main.bin"):
                        self.prepare()
                self.assertEqual(os.listdir(self.directory), ["main.bin"])
                if hard_link:
                    self.assertEqual(alias.stat().st_ino, leaf.stat().st_ino)
                    alias.unlink()
                else:
                    self.assertTrue(leaf.read_bytes().startswith(b"foreign"))
                leaf.unlink()

    def test_renamed_directory_and_replacement_route_are_fenced(self):
        original = os.fsync
        moved = self.base / "moved seed"

        def rename(fd):
            original(fd)
            if not moved.exists():
                self.output.rename(moved)
                self.output.mkdir(mode=0o700)
                (self.output / "foreign").write_bytes(b"keep")

        with patch.object(measure.os, "fsync", side_effect=rename):
            with self.assertRaisesRegex(measure.SeedError, "file substitution|seed .*route") as result:
                self.prepare()
        self.assertIn("cleanup b'main.bin'", " ".join(result.exception.__notes__))
        self.assertEqual(os.listdir(self.directory), ["main.bin"])
        self.assertEqual((self.output / "foreign").read_bytes(), b"keep")

    def test_file_and_directory_sync_failures_preserve_primary(self):
        original = os.fsync
        for at_directory in (False, True):
            with self.subTest(directory=at_directory):
                def fail(fd):
                    if at_directory or fd != self.directory:
                        raise OSError(errno.EIO, "injected sync")
                    return original(fd)

                with patch.object(measure.os, "fsync", side_effect=fail):
                    with self.assertRaisesRegex(OSError, "injected sync") as result:
                        self.prepare()
                if at_directory:
                    self.assertIn("cleanup directory", " ".join(result.exception.__notes__))
                self.assert_empty()

    def test_close_failure_is_reported_without_retrying_closed_descriptor(self):
        original_open, original_close = os.open, os.close
        closing = None
        failed = False

        def capture(name, flags, *args, **kwargs):
            nonlocal closing
            fd = original_open(name, flags, *args, **kwargs)
            if name == b"icon.bin" and flags & os.O_EXCL:
                closing = fd
            return fd

        def close(fd):
            nonlocal failed
            os.fstat(fd)
            original_close(fd)
            if fd == closing and not failed:
                failed = True
                raise OSError(errno.EIO, "injected close")

        with (patch.object(measure.os, "open", side_effect=capture),
              patch.object(measure.os, "close", side_effect=close)):
            with self.assertRaisesRegex(OSError, "injected close") as result:
                self.prepare()
        self.assertEqual(getattr(result.exception, "__notes__", []), [])
        self.assertTrue(failed)
        self.assert_empty()

    def test_acquired_but_unidentified_file_is_fenced_and_closed_once(self):
        original_open, original_stat, original_close = os.open, os.fstat, os.close
        acquisition = None
        closed = []

        def capture(name, flags, *args, **kwargs):
            nonlocal acquisition
            fd = original_open(name, flags, *args, **kwargs)
            if name == b"cli.bin" and flags & os.O_EXCL:
                acquisition = fd
            return fd

        def fstat(fd):
            if fd == acquisition and not closed:
                raise OSError(errno.EIO, "injected creation stat")
            return original_stat(fd)

        def close(fd):
            if fd == acquisition and not closed:
                closed.append(fd)
            return original_close(fd)

        with (patch.object(measure.os, "open", side_effect=capture),
              patch.object(measure.os, "fstat", side_effect=fstat),
              patch.object(measure.os, "close", side_effect=close),
              patch.object(measure.os, "unlink", wraps=os.unlink) as unlink):
            with self.assertRaisesRegex(OSError, "injected creation stat") as result:
                self.prepare()
        self.assertEqual(closed, [acquisition])
        self.assertIn("creation identity unproven", " ".join(result.exception.__notes__))
        unlink.assert_called_once_with(b"main.bin", dir_fd=self.directory)
        self.assertEqual(os.listdir(self.directory), ["cli.bin"])

    def test_unlink_failure_keeps_primary_and_continues_cleanup(self):
        original_sync, original_unlink = os.fsync, os.unlink
        failed = False

        def sync(fd):
            nonlocal failed
            if fd == self.directory and not failed:
                failed = True
                raise OSError(errno.EIO, "primary sync fault")
            return original_sync(fd)

        def unlink(name, *, dir_fd):
            if name == b"storage.bin":
                raise PermissionError(errno.EACCES, "cleanup unlink fault")
            return original_unlink(name, dir_fd=dir_fd)

        with (patch.object(measure.os, "fsync", side_effect=sync),
              patch.object(measure.os, "unlink", side_effect=unlink)):
            with self.assertRaisesRegex(OSError, "primary sync fault") as result:
                self.prepare()
        self.assertIn("cleanup unlink fault", " ".join(result.exception.__notes__))
        self.assertEqual(os.listdir(self.directory), ["storage.bin"])
