"""Offline controls for the independent Private_Copy oracle."""

import ctypes
from dataclasses import replace
import errno
from hashlib import sha256
from io import BytesIO
import os
from pathlib import Path
import shutil
import stat
import struct
import sys
from tempfile import TemporaryDirectory
from unittest import TestCase, mock, skipUnless
import zlib

import private_copy_oracle as oracle
import test_offline_source_readers as seed


ATTEMPT = bytes.fromhex("102132435465768798a9bacbdcedfe0f")
CASE_BYTES = ATTEMPT + b"\0\0\0\x13"
PROVENANCE = b"com.apple.provenance"
TICKET = b"org.example.test-ticket"
# Pinned test input so discovery does not need a materialized packaging tree.
TEMPLATE = b'''\
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>noko-app</string>
<key>CFBundleIdentifier</key><string>com.tacogips.noko.app</string>
<key>CFBundleName</key><string>Noko</string>
<key>CFBundleDisplayName</key><string>Noko</string>
<key>CFBundleIconFile</key><string>NokoAppIcon</string>
<key>CFBundleShortVersionString</key><string>%s</string>
<key>CFBundleVersion</key><string>%d</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Noko sends Apple events when you authorize a workflow to control another app.</string>
<key>NSContactsUsageDescription</key><string>Noko reads contacts when you authorize a workflow to look up a person.</string>
<key>NSCalendarsUsageDescription</key><string>Noko reads your calendar for calendar actions you authorize.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>Noko changes calendar events when you authorize a workflow to manage them.</string>
<key>NSRemindersUsageDescription</key><string>Noko reads your reminders for reminder actions you authorize.</string>
<key>NSRemindersFullAccessUsageDescription</key><string>Noko manages reminders when you authorize a workflow to create or change them.</string>
<key>NSMicrophoneUsageDescription</key><string>Noko uses your microphone for audio capture you start.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Noko transcribes speech when you request a transcription.</string>
</dict></plist>
'''


def wire(sequence, kind, body=b""):
    return b"NOKOCPT1" + struct.pack(">IIB", 5 + len(body), sequence, kind) + body


def exact_body(expected):
    def verify(actual):
        if actual != expected:
            raise oracle.ReaderError("unexpected synthetic body")
    return verify


class FramingTests(TestCase):
    def test_frame_exact_bounds_and_short_reads(self):
        raw = wire(65536, 9, bytes(1048571))
        source = BytesIO(raw)
        interrupted = False

        def read(size):
            nonlocal interrupted
            if not interrupted:
                interrupted = True
                raise InterruptedError
            return source.read(min(449, size))

        frame = oracle.decode_frame(read)
        self.assertEqual((frame.sequence, frame.kind, len(frame.body)), (65536, 9, 1048571))
        self.assertEqual(oracle.encode_frame(frame), raw)
        empty = wire(1, 1)
        self.assertEqual(oracle.encode_frame(oracle.decode_frame(BytesIO(empty).read)), empty)
        malformed = (
            b"BADMAGIC" + empty[8:], empty[:-1], wire(0, 1), wire(65537, 1),
            wire(1, 0), wire(1, 10),
            b"NOKOCPT1" + struct.pack(">I", 4),
            b"NOKOCPT1" + struct.pack(">I", 1048577),
            wire(2, 4, b"payload")[:-1],
        )
        for raw in malformed:
            with self.subTest(header=raw[:17]), self.assertRaises(oracle.ReaderError):
                oracle.decode_frame(BytesIO(raw).read)

    def test_exact_paired_transcript_and_repeated_current(self):
        events = (("current", 1), ("current", 2))
        trace = oracle.Transcript(ATTEMPT, 19, (1, 5, 5, 9), events)
        requests = BytesIO(wire(1, 1) + wire(2, 5, CASE_BYTES + b"A")
                           + wire(3, 5, CASE_BYTES + b"B") + wire(4, 9, CASE_BYTES))
        for sequence, kind, body in ((1, 1, b""), (2, 5, b"A"), (3, 5, b"B"), (4, 9, b"")):
            trace.request(requests.read, kind, exact_body(body))
            if kind == 5:
                trace.event(("current", sequence - 1))
            trace.reply(oracle.Frame(sequence, kind, CASE_BYTES + b"ack"), exact_body(b"ack"))
        trace.finish(requests.read)

    def test_transcript_refuses_wrong_binding_reply_and_incomplete_or_extra_data(self):
        def begin(plan=(1, 9), events=()):
            trace = oracle.Transcript(ATTEMPT, 19, plan, events)
            trace.request(BytesIO(wire(1, 1)).read, 1, exact_body(b""))
            trace.reply(oracle.Frame(1, 1, CASE_BYTES), exact_body(b""))
            return trace

        for kind, request in ((9, wire(3, 9, CASE_BYTES)), (9, wire(2, 8, CASE_BYTES)),
                              (9, wire(2, 9, CASE_BYTES[:-1])), (5, wire(2, 5, CASE_BYTES)),
                              (9, wire(2, 9, CASE_BYTES + b"extra"))):
            with self.subTest(kind=kind, request=request):
                trace = begin()
                with self.assertRaises(oracle.ReaderError):
                    trace.request(BytesIO(request).read, kind, exact_body(b""))
                with self.assertRaisesRegex(oracle.ReaderError, "failed transcript"):
                    trace.request(BytesIO(wire(2, 9, CASE_BYTES)).read, 9, exact_body(b""))

        for reply in (oracle.Frame(1, 9, CASE_BYTES), oracle.Frame(2, 8, CASE_BYTES),
                      oracle.Frame(2, 9, bytes(20))):
            trace = begin()
            trace.request(BytesIO(wire(2, 9, CASE_BYTES)).read, 9, exact_body(b""))
            with self.assertRaises(oracle.ReaderError):
                trace.reply(reply, exact_body(b""))

        for events, tail, message in (((("current", 1),), b"", "incomplete"),
                                      ((), b"x", "trailing")):
            trace = begin(events=events)
            trace.request(BytesIO(wire(2, 9, CASE_BYTES)).read, 9, exact_body(b""))
            trace.reply(oracle.Frame(2, 9, CASE_BYTES), exact_body(b""))
            with self.assertRaisesRegex(oracle.ReaderError, message):
                trace.finish(BytesIO(tail).read)

        trace = begin(events=(("current", 1), ("current", 2)))
        trace.event(("current", 1))
        with self.assertRaisesRegex(oracle.ReaderError, "transcript event"):
            trace.event(("current", 1))

    def test_control_and_data_pair_limits(self):
        oracle.Transcript(ATTEMPT, 19, (1,) + (7,) * 18627 + (5,) * 46907 + (9,), ())
        for kinds in ((1,) + (7,) * 18628 + (9,), (1,) + (5,) * 46908 + (9,)):
            with self.assertRaisesRegex(oracle.ReaderError, "budget"):
                oracle.Transcript(ATTEMPT, 19, kinds, ())

    def test_projected_parts_at_cap_and_reject_changed_offsets_or_words(self):
        words = (b"produce", b"--build", b"1" * 32 + b":" + b"a" * 64, b"--bundle",
                 b"2" * 32 + b":" + b"b" * 64, b"--request", b"52" * 32)
        open_bytes = b"O" * 1048576
        first, second = b"R" * 32, b"P" * 32
        body = seed.text(open_bytes) + first + second + b"".join(map(seed.text, words))
        self.assertEqual(len(body), 1048961)

        def parts(raw):
            return [struct.pack(">II", len(raw), offset) + raw[offset:offset + 262144]
                    for offset in range(0, len(raw), 262144)]

        chunks = parts(body)
        self.assertEqual(oracle.decode_projected(chunks, words), (open_bytes, first, second))
        for malformed in (chunks[:-1], chunks + chunks[-1:], chunks[1:], [chunks[0][:-1], *chunks[1:]],
                          parts(body + b"."), parts(body[:-1] + b"d"),
                          parts(struct.pack(">I", 1048577) + body[4:])):
            with self.assertRaises(oracle.ReaderError):
                oracle.decode_projected(malformed, words)

    def test_data_frame_role_bounds_and_nil_slots(self):
        good = struct.pack(">BBQ", 3, 7, (16 << 20) - 262144) + b"a" * 262144
        self.assertEqual(oracle.decode_chunk(good).offset, (16 << 20) - 262144)
        for view, index, offset, size in ((1, 0, 0, 1), (1, 2, 0, 1), (4, 1, 0, 1),
                                          (2, 1, 262144, 1), (2, 3, 1, 1), (3, 3, 0, 0),
                                          (3, 3, 0, 262145)):
            with self.subTest(view=view, index=index, offset=offset, size=size):
                with self.assertRaises(oracle.ReaderError):
                    oracle.decode_chunk(struct.pack(">BBQ", view, index, offset) + b"x" * size)


class SyntheticMetadata:
    """Bounded libc-shaped test responses, without reading host metadata."""

    def __init__(self):
        self.values = {}
        self.hidden = {}
        self.list_override = {}
        self.probes = []
        self.paths = {}
        self.acl_error = False

    def remember(self, path):
        for item in (path, *path.parents):
            self.paths[seed.disk_id(item)] = os.fsencode(item)

    def path(self, fd):
        return self.paths[oracle.files.identity(os.fstat(fd))]

    def stat(self, fd, leaf=None, *, info=None):
        current = os.fstat(fd) if leaf is None else oracle.files.lookup(fd, leaf)
        values = oracle.files.stable(current)
        if info is not None:
            oracle.need(values == oracle.files.stable(info), "synthetic descriptor stat")
        return values

    def no_acl(self, fd):
        if self.acl_error:
            raise oracle.ReaderError("synthetic ACL")

    def list(self, fd, out, size, flags):
        node = oracle.files.identity(os.fstat(fd))
        names = self.values.get(node, {})
        visible = self.hidden.get(node, {}) if flags == 0x0020 else {}
        raw = self.list_override.get(flags, b"".join(name + b"\0" for name in (*names, *visible)))
        if out is not None:
            ctypes.memmove(out, raw, min(size, len(raw)))
        return len(raw)

    def get(self, fd, name, out, size, position, flags):
        node = oracle.files.identity(os.fstat(fd))
        self.probes.append((name, position, flags))
        raw = self.values.get(node, {}).get(name)
        if raw is None and flags == 0x0020:
            raw = self.hidden.get(node, {}).get(name)
        if raw is None:
            ctypes.set_errno(93)
            return -1
        if out is not None:
            ctypes.memmove(out, raw, min(size, len(raw)))
        return len(raw)


class MetadataTests(TestCase):
    def setUp(self):
        base = Path(self.enterContext(TemporaryDirectory(prefix="copy metadata ")))
        self.path = base / "sample"
        self.path.write_bytes(b"fixture only")
        self.id = seed.disk_id(self.path)
        self.md = SyntheticMetadata()
        handle = self.enterContext(self.path.open("rb"))
        self.fd = handle.fileno()

    def test_repeated_absence_and_stamp_at_cap(self):
        self.assertIsNone(oracle._metadata(self.md, self.fd, TICKET))
        self.assertEqual(self.md.probes, [(PROVENANCE, 0, 0), (TICKET, 0, 0), (TICKET, 0, 32)] * 2)
        raw = bytes(range(256)) * 16
        self.md.values[self.id] = {PROVENANCE: raw}
        self.assertEqual(oracle._metadata(self.md, self.fd, TICKET), raw)
        self.md.values[self.id][PROVENANCE] += b"z"
        with self.assertRaisesRegex(oracle.ReaderError, "provenance bound"):
            oracle._metadata(self.md, self.fd)

    def test_hidden_extra_unlisted_probes_malformed_list_and_acl(self):
        self.md.hidden[self.id] = {b"com.apple.decmpfs": b"inert"}
        with self.assertRaisesRegex(oracle.ReaderError, "unsigned xattr set"):
            oracle._metadata(self.md, self.fd)
        self.md.hidden.clear()
        self.md.values[self.id] = {PROVENANCE: b"inert"}
        self.md.list_override = {0: b"x" * 150}
        with self.assertRaisesRegex(oracle.ReaderError, "xattr list bound"):
            oracle._metadata(self.md, self.fd)
        for malformed in (PROVENANCE, PROVENANCE + b"\0\0", (PROVENANCE + b"\0") * 2):
            self.md.list_override = {0: malformed}
            with self.assertRaisesRegex(oracle.ReaderError, "list framing"):
                oracle._metadata(self.md, self.fd)
        self.md.list_override = {0: b"", 32: b""}
        with self.assertRaisesRegex(oracle.ReaderError, "absence probe"):
            oracle._metadata(self.md, self.fd)
        self.md.values[self.id] = {TICKET: b"unlisted forbidden ticket"}
        with self.assertRaisesRegex(oracle.ReaderError, "absence probe"):
            oracle._metadata(self.md, self.fd, TICKET)
        self.md.acl_error = True
        with self.assertRaisesRegex(oracle.ReaderError, "synthetic ACL"):
            oracle._metadata(self.md, self.fd)

    def test_same_length_provenance_changes_and_linux_errno_is_not_absence(self):
        use = self.md.get
        self.md.values[self.id] = {PROVENANCE: b"first"}
        calls = 0

        def drift(fd, name, out, size, position, flags):
            nonlocal calls
            calls += 1
            if calls == 4:
                self.md.values[self.id][name] = b"later"
            return use(fd, name, out, size, position, flags)

        with mock.patch.object(self.md, "get", drift):
            with self.assertRaisesRegex(oracle.ReaderError, "unstable raw metadata"):
                oracle._metadata(self.md, self.fd)

        def denied(*args):
            ctypes.set_errno(errno.EACCES)
            return -1

        self.md.values.clear()
        with mock.patch.object(self.md, "get", denied):
            with self.assertRaisesRegex(oracle.ReaderError, "absence probe"):
                oracle._metadata(self.md, self.fd)


@skipUnless(sys.platform == "darwin", "requires native Darwin stat and private fixtures")
class DarwinStatTests(TestCase):
    def setUp(self):
        fixture = seed.OfflineSourceFixture()
        self.addCleanup(fixture.doCleanups)
        with mock.patch.object(seed, "TEMPLATE", mock.Mock(read_bytes=mock.Mock(return_value=TEMPLATE))):
            fixture.prepare_fixture(host=True)
        self.fixture = fixture
        self.path = fixture.app / "Contents/Info.plist"

    def source(self):
        f = self.fixture
        return oracle.hold_source(f.workspace_root, f.store_root, f.build_pin, f.stage_pin, f.tree,
                                  f.review, canonical_icon=f.icon, ticket=(b"", TICKET))

    def plist_node(self, baseline):
        return next(node for node in baseline.nodes if node.path == os.fsencode(self.path))

    def test_public_hold_uses_exact_darwin_birth_on_private_file(self):
        birth = (1_700_000_000, 123_456_789)
        # Fixture-only setter, independent of the stat structures under test.
        # attrlist requests only ATTR_CMN_CRTIME, with a single LP64 timespec.
        attributes = ctypes.create_string_buffer(struct.pack("=HHIIIII", 5, 0, 0x200, 0, 0, 0, 0), 24)
        value = ctypes.create_string_buffer(struct.pack("=qq", *birth), 16)
        set_attrs = ctypes.CDLL(None, use_errno=True).fsetattrlist
        set_attrs.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p,
                              ctypes.c_size_t, ctypes.c_uint]
        set_attrs.restype = ctypes.c_int
        with self.path.open("r+b") as fixture_file:
            result = set_attrs(fixture_file.fileno(), attributes, value, len(value), 0)
            self.assertEqual(result, 0, os.strerror(ctypes.get_errno()))

        with self.source() as baseline:
            node = self.plist_node(baseline)
            md = baseline._metadata
            info = self.path.lstat()
            expected = (seed.disk_id(self.path), info.st_mode, info.st_uid, info.st_gid,
                        info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns,
                        birth, info.st_flags, info.st_gen)
            self.assertEqual(node.stats, expected)
            self.assertEqual(md.stat(node.fd), expected)
            self.assertEqual(md.stat(node.parent, node.leaf), expected)
            self.assertEqual(md.path(node.fd), os.fsencode(self.path))
            self.assertEqual(node.raw, seed.DarwinCreationMetadata(self).read_provenance(node.fd))
            baseline.recheck(deep=True)

    def test_public_recheck_rejects_birth_only_and_malformed_native_values(self):
        for nsec, reason in ((None, "changed named or held node"),
                             (-1, "Darwin stat nanoseconds"),
                             (1_000_000_000, "Darwin stat nanoseconds")):
            with self.subTest(nsec=nsec), self.source() as baseline:
                node = self.plist_node(baseline)
                md = baseline._metadata
                native_held = md._fstat
                native_named = md._fstatat

                def change_birth(out):
                    birth = ctypes.cast(out, ctypes.POINTER(oracle._DarwinStat)).contents.birth
                    birth.nsec = (birth.nsec + 1) % 1_000_000_000 if nsec is None else nsec

                def held(fd, out):
                    result = native_held(fd, out)
                    if result == 0 and fd == node.fd:
                        change_birth(out)
                    return result

                def named(parent, leaf, out, flags):
                    result = native_named(parent, leaf, out, flags)
                    if result == 0 and nsec is None and (parent, leaf) == (node.parent, node.leaf):
                        change_birth(out)
                    return result

                with (mock.patch.object(md, "_fstat", held), mock.patch.object(md, "_fstatat", named),
                      self.assertRaisesRegex(oracle.ReaderError, reason)):
                    baseline.recheck()
                with self.assertRaisesRegex(oracle.ReaderError, "earlier original custody failure"):
                    baseline.recheck()

    def test_public_recheck_rejects_replacement_between_named_samples(self):
        f = self.fixture
        replacement = f.base / "same bytes"
        shutil.copy2(self.path, replacement)
        with self.source() as baseline:
            node = self.plist_node(baseline)
            md = baseline._metadata
            native = md._fstatat

            def replace_before_native(parent, leaf, out, flags):
                if (parent, leaf) == (node.parent, node.leaf):
                    os.replace(replacement, self.path)
                return native(parent, leaf, out, flags)

            with mock.patch.object(md, "_fstatat", replace_before_native):
                with self.assertRaisesRegex(oracle.ReaderError, "Darwin stat fields disagree"):
                    baseline.recheck()
            self.assertNotEqual(seed.disk_id(self.path), node.id)
            self.assertEqual(self.path.read_bytes(), f.plist)

    def test_public_stat_failures_unwind_retained_descriptors(self):
        for operation in ("fstat", "fstatat"):
            with self.subTest(operation=operation):
                def denied(*args):
                    ctypes.set_errno(errno.EIO)
                    return -1

                with self.assertRaisesRegex(oracle.ReaderError, f"Darwin {operation} failed"):
                    with self.source() as baseline:
                        retained = [item.fd for item in (*baseline.roots, *baseline.nodes)]
                        with mock.patch.object(baseline._metadata, "_" + operation, denied):
                            baseline.recheck()
                for fd in retained:
                    with self.assertRaises(OSError) as closed:
                        os.fstat(fd)
                    self.assertEqual(closed.exception.errno, errno.EBADF)

    def test_named_stat_is_nofollow_and_rejects_non_leaf_inputs(self):
        alias = self.fixture.base / "alias"
        alias.symlink_to(self.path)
        parent = os.open(self.fixture.base, oracle.OPEN_DIR)
        self.addCleanup(os.close, parent)
        md = oracle._DarwinObservation()
        self.assertEqual(stat.S_IFMT(md.stat(parent, b"alias")[1]), stat.S_IFLNK)
        for leaf in (b"", b".", b"..", b"alias/extra", b"alias\0extra", b"/alias", "alias"):
            with self.subTest(leaf=leaf), self.assertRaisesRegex(oracle.ReaderError, "Darwin stat leaf"):
                md.stat(parent, leaf)
        with self.assertRaisesRegex(oracle.ReaderError, "Darwin stat descriptor"):
            md.stat(-2, b"alias")


class PayloadTests(TestCase):
    def test_plist_exact_xml_duplicate_keys_and_numeric_core(self):
        good = TEMPLATE % (b"2.4.7", 93)
        parse = oracle.check.inspect_plist
        parse(good, TEMPLATE, b"2.4.7-rc.3+offline", 93)
        for bad, reason in (
            (good.replace(b"</dict>", b"<key>CFBundleName</key><string>Noko</string></dict>"),
             "duplicate plist key"),
            (good.replace(b"<string>93</string>", b"<string>093</string>"), "plist dictionary"),
            (good.replace(b"<string>2.4.7</string>", b"<string>2.4.7-rc.3</string>"), "plist dictionary"),
            (good + b"\n", "exact Darwin plist XML"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(oracle.ReaderError, reason):
                parse(bad, TEMPLATE, b"2.4.7-rc.3+offline", 93)

    def test_macho_header_commands_signature_dyld_and_libraries(self):
        good = seed.macho(7)
        oracle.check.inspect_macho(good)
        extra = struct.pack("<II", 0x1234, 8)
        cases = (
            (seed.macho(subtype=2), "thin arm64 executable"),
            (seed.macho(platform=2), "macOS build version"),
            (seed.macho(tools=2), "tool array"),
            (seed.macho(build_size=31), "command size"),
            (seed.macho(signature_delta=1), "signature range"),
            (seed.macho(dyld_count=2), "command cardinality"),
            (seed.macho(libraries=(seed.dylib(0xC, b"/tmp/lib.dylib"),)), "system library"),
            (seed.macho(libraries=(seed.dylib(0xC, b"/usr/lib/../odd"),)), "system library"),
            (seed.macho(extra=extra), "command allowlist"),
            (seed.macho(unused=bytes(8)), "exact command consumption"),
        )
        for bad, reason in cases:
            with self.subTest(reason=reason), self.assertRaisesRegex(oracle.ReaderError, reason):
                oracle.check.inspect_macho(bad)

    def test_icns_exact_bytes_and_independent_png_controls(self):
        good = seed.icon()
        oracle.inspect_fixture_icon(good, sha256(good).digest(), good)

        def chunk(kind, data):
            return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

        def first_png(data=None, *, ending=b""):
            first_size = struct.unpack_from(">I", good, 12)[0]
            first_end = 8 + first_size
            header = good[16:49]
            if data is None:
                png = good[16:first_end] + ending
            else:
                png = header + chunk(b"IDAT", data) + chunk(b"IEND", b"") + ending
            entries = b"icp4" + struct.pack(">I", 8 + len(png)) + png + good[first_end:]
            return b"icns" + struct.pack(">I", 8 + len(entries)) + entries

        harmless = first_png(zlib.compress(bytes(272), level=0))
        with self.assertRaisesRegex(oracle.ReaderError, "canonical fixture icon bytes"):
            oracle.inspect_fixture_icon(harmless, sha256(harmless).digest(), good)
        crc = bytearray(good)
        crc[48] ^= 1
        for bad, reason in (
            (bytes(crc), "PNG CRC"),
            (first_png(zlib.compress(bytes(273))), "decompression bound"),
            (first_png(zlib.compress(bytes(271))), "decompressed size"),
            (first_png(zlib.compress(bytes(272)) + b"x"), "trailing stream"),
            (first_png(zlib.compress(b"\x01" + bytes(271))), "scanline filter"),
            (first_png(ending=b"x"), "trailing wire"),
        ):
            # Pin the modified fixture separately to isolate the PNG guard.
            with self.subTest(reason=reason), self.assertRaisesRegex(oracle.ReaderError, reason):
                oracle.inspect_fixture_icon(bad, sha256(bad).digest(), bad)


class PathAndCopyTests(TestCase):
    def setUp(self):
        fixture = seed.OfflineSourceFixture()
        self.addCleanup(fixture.doCleanups)
        with mock.patch.object(seed, "TEMPLATE", mock.Mock(read_bytes=mock.Mock(return_value=TEMPLATE))):
            fixture.prepare_fixture()
        self.fixture = fixture
        self.md = SyntheticMetadata()
        self.parent = fixture.base / "release parent"
        self.parent.mkdir(mode=0o700)
        (self.parent / "sentinel").write_bytes(b"keep")
        (self.parent / "sentinel").chmod(0o600)
        self.candidate = self.parent / ("candidate-" + ATTEMPT.hex())
        self.copy = self.candidate / "SOURCE" / "Noko.app"
        for path in fixture.base.rglob("*"):
            self.md.remember(path)

    def source(self, *, mode=2, workspace=None):
        f = self.fixture
        return oracle._hold_source(workspace or f.workspace_root, f.store_root, f.build_pin,
                                   f.stage_pin, f.tree, f.review, f.icon, (b"", TICKET), mode, self.md)

    def release_parent(self, baseline):
        return oracle.hold_parent(baseline, self.fixture.root(self.parent), ((b"sentinel", b"keep"),))

    def copy_stage(self):
        self.candidate.mkdir(mode=0o700)
        self.copy.parent.mkdir(mode=0o700)
        shutil.copytree(self.fixture.app, self.copy)
        for path in self.parent.rglob("*"):
            self.md.remember(path)

    def chunks(self, view):
        for index, (*_, data) in enumerate(self.fixture.rows):
            for offset in range(0, len(data), 262144):
                raw = struct.pack(">BBQ", view, index, offset) + data[offset:offset + 262144]
                yield oracle.decode_chunk(raw)

    def test_canonical_path_bytes_and_bounds(self):
        self.assertEqual(oracle.canonical_path("/private/a path/日本"), "/private/a path/日本".encode())
        at_cap = b"/" + b"/".join((b"a" * 255,) * 3 + (b"b" * 254,))
        self.assertEqual(len(oracle.canonical_path(at_cap)), 1023)
        for fail in (b"/", b"relative", b"/two//names", b"/two/./names", b"/two/../names",
                     b"/trailing/", b"/a\0b", b"/a\x7fb", b"/a\xffb", b"/" + b"x" * 256,
                     b"/a/\xc2\x85", at_cap + b"x"):
            with self.subTest(path=fail), self.assertRaises(oracle.ReaderError):
                oracle.canonical_path(fail)

    def test_source_and_two_disks_agree_and_containment_leaves_sentinel(self):
        f = self.fixture
        f.seal(("Contents/Info.plist", b"test source stamp"))
        plist = f.app / "Contents/Info.plist"
        self.md.values[seed.disk_id(plist)] = {PROVENANCE: b"test source stamp"}
        with self.source() as baseline, self.release_parent(baseline) as parent:
            self.assertEqual(baseline.bundle.tree, f.tree)
            for view in (1, 2):
                actual = oracle.SourceRead(f.build_pin, f.stage_pin, seed.REVISION, b"darwin-arm64",
                                           baseline.bundle, 0x45, self.chunks(view))
                oracle.compare_source(baseline, actual, view)
            self.copy_stage()
            self.md.values[seed.disk_id(self.copy)] = {PROVENANCE: b"distinct fixture stamp"}
            first = oracle.observe_copy(baseline, parent, ATTEMPT)
            self.assertEqual(first.root, seed.disk_id(self.copy))
            actual = oracle.Walk(seed.disk_id(self.copy), baseline.bundle.members, 0x45, self.chunks(3))
            oracle.compare_copy(baseline, parent, ATTEMPT, actual, first=first)
            baseline.recheck(deep=True)
            shutil.rmtree(self.candidate)
            oracle.check_contained(baseline, parent)
            baseline.recheck(deep=True)

    def test_wrong_source_pin_nil_and_path_alias(self):
        f = self.fixture
        alias = f.store / "separate alias"
        alias.symlink_to(f.workspace, target_is_directory=True)
        with self.assertRaisesRegex(oracle.ReaderError, "route directory kind"):
            with self.source(workspace=f.root(alias)):
                self.fail("symlink route accepted")
        with self.source() as baseline:
            good = oracle.SourceRead(f.build_pin, f.stage_pin, seed.REVISION, b"darwin-arm64",
                                     baseline.bundle, 0x45, self.chunks(1))
            wrong_pin = replace(f.build_pin, digest=bytes(32))
            for variant, reason in ((replace(good, build=wrong_pin), "source description"),
                                    (replace(good, nil_bitmap=0), "source nil bitmap")):
                with self.assertRaisesRegex(oracle.ReaderError, reason):
                    oracle.compare_source(baseline, variant, 1)
            case_variant = oracle.check.Root(str(f.workspace).upper(), f.workspace_root.id)
            with self.assertRaisesRegex(oracle.ReaderError, "canonical named spelling"):
                with oracle._route(case_variant, self.md):
                    self.fail("case alias accepted")

    def test_copy_rejects_replacement_even_when_bytes_and_record_rows_match(self):
        with self.source() as baseline, self.release_parent(baseline) as parent:
            self.copy_stage()
            first = oracle.observe_copy(baseline, parent, ATTEMPT)
            path = self.copy / "Contents/MacOS/noko"
            replacement = self.fixture.base / "replacement"
            shutil.copy2(path, replacement)
            os.replace(replacement, path)
            self.md.remember(path)
            actual = oracle.Walk(first.root, first.members, 0x45, self.chunks(3))
            with self.assertRaisesRegex(oracle.ReaderError, "copy changed since first disk observation"):
                oracle.compare_copy(baseline, parent, ATTEMPT, actual, first=first)

    def test_same_byte_evidence_replacement_keeps_baseline_failed(self):
        f = self.fixture
        with self.source() as baseline:
            replacement = f.base / "replacement evidence"
            shutil.copy2(f.evidence, replacement)
            os.replace(replacement, f.evidence)
            self.md.remember(f.evidence)
            for _ in range(2):
                with self.assertRaisesRegex(oracle.ReaderError, "changed named or held node"):
                    baseline.recheck(deep=True)

    def test_resealed_bad_creation_slot_and_disjoint_root(self):
        f = self.fixture
        with self.source() as baseline:
            with self.assertRaisesRegex(oracle.ReaderError, "disjoint identities"):
                with oracle.hold_parent(baseline, f.workspace_root):
                    self.fail("source reused as release parent")
        rows = list(f.creation_rows)
        first = rows[0]
        rows[0] = first[:8] + bytes(8) + first[16:]
        f.seal_creation(rows)
        with self.assertRaisesRegex(oracle.ReaderError, "creation identity"):
            with self.source():
                self.fail("resealed invalid slot accepted")

    def test_copy_rejects_extra_signature_mode_drift_and_hard_link(self):
        f = self.fixture
        with self.source() as baseline, self.release_parent(baseline) as parent:
            self.copy_stage()
            signature = self.copy / "Contents/_CodeSignature"
            signature.mkdir()
            with self.assertRaisesRegex(oracle.ReaderError, "exact unsigned directory membership"):
                oracle.observe_copy(baseline, parent, ATTEMPT)
            signature.rmdir()
            leaf = self.copy / "Contents/MacOS/noko"
            leaf.chmod(0o744)
            with self.assertRaisesRegex(oracle.ReaderError, "file identity or mode"):
                oracle.observe_copy(baseline, parent, ATTEMPT)
            leaf.unlink()
            os.link(f.app / "Contents/MacOS/noko", leaf)
            with self.assertRaisesRegex(oracle.ReaderError, "file identity or mode"):
                oracle.observe_copy(baseline, parent, ATTEMPT)

    def test_check_mode_disk_observation_is_explicit(self):
        f = self.fixture
        vectors = tuple(vector[:13] + (b"-o:none",) + vector[14:] for vector in f.vectors)
        f.build_wire_bytes = f.build_wire(vectors=vectors, mode=1)
        f.build_pin = seed.wire_pin(seed.BUILD_ID, f.build_wire_bytes)
        seed.write(f.build / "build.record", f.build_wire_bytes, 0o600)
        f.stage_wire_bytes = f.stage_wire()
        f.stage_pin = seed.wire_pin(seed.STAGE_ID, f.stage_wire_bytes)
        seed.write(f.stage / "bundle.record", f.stage_wire_bytes, 0o600)
        f.seal()
        with self.assertRaisesRegex(oracle.ReaderError, "release build mode"):
            with self.source():
                self.fail("check-mode release admission")
        with self.source(mode=1) as baseline:
            baseline.recheck(deep=True)


class ChunkTests(TestCase):
    def test_full_chunks_last_byte_and_malformed_observations(self):
        by_index = (None, b"plist", None, b"C" * 262145, b"app", b"storage", None, b"icon")
        rows = tuple(oracle.check.Member(path.encode(), kind, role, mode, len(raw or b""),
                                         sha256(raw).digest() if raw else bytes(32))
                     for (path, kind, role, mode), raw in zip(seed.STAGE_ROWS, by_index, strict=True))
        good = (oracle.ByteChunk(1, 1, 0, b"plist"), oracle.ByteChunk(1, 3, 0, b"C" * 262144),
                oracle.ByteChunk(1, 3, 262144, b"C"), oracle.ByteChunk(1, 4, 0, b"app"),
                oracle.ByteChunk(1, 5, 0, b"storage"), oracle.ByteChunk(1, 7, 0, b"icon"))
        measured = []
        oracle.compare_stream(rows, by_index, iter(good), 1, lambda *args: measured.append(args))
        self.assertTrue(all(matched for _, _, _, matched in measured))
        self.assertEqual([(idx, size) for idx, size, _, _ in measured],
                         [(1, 5), (3, 262145), (4, 3), (5, 7), (7, 4)])
        for broken in (good[:-1], good + (None,), (good[1], good[0], *good[2:]),
                       (*good[:2], replace(good[2], offset=262143), *good[3:]),
                       (*good[:2], replace(good[2], data=b"D"), *good[3:]),
                       (replace(good[0], view=2), *good[1:]),
                       (good[0], replace(good[1], data=b"C" * 262143), *good[2:])):
            with self.assertRaises(oracle.ReaderError):
                oracle.compare_stream(rows, by_index, iter(broken), 1)
        partial = []
        with self.assertRaisesRegex(oracle.ReaderError, "chunk order or length"):
            oracle.compare_stream(rows, by_index, iter(good[:2]), 1, lambda *args: partial.append(args))
        self.assertEqual(partial[-1], (3, 262144, sha256(b"C" * 262144).digest(), False))


class ObservationWireTests(TestCase):
    def test_observations_use_approval_widths_but_bind_the_darwin_tree(self):
        rows = tuple((*layout, bytes([index + 1]) if layout[1] != 1 else b"")
                     for index, layout in enumerate(seed.STAGE_ROWS))
        wide_rows = b"".join(seed.member_wire(row) for row in rows)
        thin_rows = b"".join(seed.member_wire(row, portable=True) for row in rows)
        tree = sha256(seed.text(b"noko-desktop-tree/v1") + struct.pack(">I", 8) + wide_rows).digest()
        build_digest = b"B" * 32
        stage_digest = b"S" * 32
        description = (build_digest + seed.text(b"2.4.7-rc.3+offline") + struct.pack(">QI", 93, 8)
                       + thin_rows + tree)
        inspected = oracle.decode_inspected(description)
        self.assertEqual((inspected.tree, inspected.number, inspected.members[3].mode), (tree, 93, 0o755))
        source = (b"\x01" + seed.BUILD_ID + build_digest + seed.STAGE_ID + stage_digest
                  + seed.REVISION + seed.text(b"darwin-arm64") + description + b"\x45")
        actual = oracle.decode_source_header(source, 1, iter(()))
        self.assertEqual((actual.description, actual.bundle.digest), (inspected, stage_digest))
        walk = b"\x03" + struct.pack(">QQI", 16, 17, 8) + thin_rows + b"\x45"
        observed = oracle.decode_walk_header(walk, iter(()))
        self.assertEqual((observed.root, observed.members), ((16, 17), inspected.members))
        for bad in (source + b"x", source[:-1] + b"\0", source.replace(b"darwin-arm64", b"darwin_arm64"),
                    source.replace(thin_rows, wide_rows)):
            with self.assertRaises(oracle.ReaderError):
                oracle.decode_source_header(bad, 1, iter(()))
        with self.assertRaisesRegex(oracle.ReaderError, "disjoint identities"):
            oracle.decode_walk_header(b"\x03" + bytes(8) + walk[9:], iter(()))

    def test_current_bracket_rollback_and_shared_deadline(self):
        oracle.check_current(4, 5, 6, 5, 7, 9)
        oracle.check_current(4, 5, 6, 5, 7, 7)
        for times in ((4, 0, 6, 0, 7, 9), (4, 4, 6, 5, 7, 9), (6, 5, 6, 4, 7, 9),
                      (4, 7, 7, 5, 7, 9), (4, 7, 7, 5, 7, 7), (4, 5, 6, 5, 9, 7),
                      (4, 5, 6, 5, 9, 2**64)):
            with self.subTest(times=times), self.assertRaises(oracle.ReaderError):
                oracle.check_current(*times)
