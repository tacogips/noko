"""Check the offline dependency reader and closed link diagnostic."""
from collections import Counter
from contextlib import ExitStack, redirect_stderr
from dataclasses import FrozenInstanceError, asdict, replace
from enum import Enum
from errno import EACCES, ENOTDIR
from io import StringIO
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import tomllib
import unittest
from unittest.mock import patch

import check
import check_modes
from derive_inventory import digest
from inventory import Command, Input, Rejected
import link_capture
import review_schema_v1 as schema


CHECKED, SPEED = check_modes.given(("none", "speed"))


REVISION = "1" * 40
RAVEN = "2" * 40
LOG = b"synthetic driver\nsynthetic linker\n"
GRAPH = b'{"source_files":[],"load_files":[]}\n'
DEP = b"\x00synthetic dependency bytes\x00"
TARGETS = {
    "replay": ("tests/desktop_image/replay", "desktop-image-replay", "dependencies.json"),
    "desktopimageTests": ("odin/desktopimage", "desktopimage-tests", "desktopimageTests-dependencies.json"),
    "replayTests": ("tests/desktop_image/replay", "desktop-image-replay-tests", "replayTests-dependencies.json"),
}
TEST_FLAGS = ("-build-mode:test", "-define:ODIN_TEST_THREADS=1",
              "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_LOG_STATE_CHANGES=true")


def original_build(root, compiler, directory, mode, target, inputs):
    package, executable, graph = TARGETS[target]
    binary, graph = directory / executable, directory / graph
    flags = () if target == "replay" else TEST_FLAGS
    home, tmp = directory / "home", directory / "tmp"
    env = (("HOME", str(home)), ("TMPDIR", str(tmp)), ("TMP", str(tmp)), ("TEMP", str(tmp)),
           ("PATH", os.defpath), ("LC_ALL", "C"), ("NO_COLOR", "1"),
           ("XDG_CONFIG_HOME", str(home / "config")), ("XDG_DATA_HOME", str(home / "data")),
           ("XDG_CACHE_HOME", str(home / "cache")), ("XDG_STATE_HOME", str(home / "state")))
    return Command(f"{mode}-build-{target}",
                   (str(compiler), "build", str(root / package), f"-o:{mode}", "-vet", "-vet-nil-deref",
                    "-vet-uninitialized", "-vet-atomic-access", *flags, f"-out:{binary}",
                    "-export-dependencies:json", f"-export-dependencies-file:{graph}"),
                   root, env, inputs, 180, outputs=(binary, graph), mode=mode)


def pin(path):
    return {"path": str(path), "sha256": digest(path.read_bytes())}


class DependencyReaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Serialize the reviewed literals without the reader. The independent
        # witness pin fixes every byte even if the reader's tables drift.
        cls.raw, cls.rows = dependency_fixture()

    def test_pinned_witness_decodes_every_row_and_round_trips(self):
        self.assertEqual(len(self.raw), 55997)
        self.assertEqual(digest(self.raw), "13351337ceb98e772d9504b35535b9774f1cd0c4ae9d3582d36e213b7c06ad49")
        rows = link_capture._read_d(self.raw)
        self.assertIs(type(rows), tuple)
        self.assertEqual(len(rows), 460)
        self.assertTrue(all(type(row) is tuple for row in rows))
        self.assertEqual(rows, self.rows)
        self.assertEqual(tuple(tag for _, tag, _ in rows),
                         (0x00,) + (0x10,) * 168 + (0x11,) * 290 + (0x40,))
        self.assertEqual(rows[0], (0, 0x00, b"@(#)PROGRAM:ld PROJECT:ld-27200\n"))
        checkpoints = {2: 34, 86: 11483, 87: 11609, 88: 11735, 91: 12212, 169: 25072,
                       170: 25227, 372: 52409, 459: 55847, 460: 55877}
        for ordinal, offset in checkpoints.items():
            self.assertEqual(rows[ordinal - 1][0], offset, ordinal)
        self.assertTrue(rows[90][2].endswith(b"/odin-6l4d2Q/link-closure-builtin-12638f910.o"))
        self.assertEqual(rows[1][2], rows[2][2])
        self.assertEqual(rows[6][2], rows[7][2])
        for first in range(8, 86, 2):
            self.assertEqual(rows[first][2], rows[first + 1][2])
        self.assertEqual(len({payload for _, _, payload in rows[169:459]}), 290)
        self.assertEqual(b"".join(bytes((tag,)) + payload + b"\0" for _, tag, payload in rows), self.raw)

    def test_every_proper_prefix_fails_at_both_length_and_cursor_guards(self):
        records = iter(self.rows)
        offset, _, payload = next(records)
        end = offset + len(payload) + 2
        for length in range(len(self.raw)):
            if length == end:
                offset, _, payload = next(records)
                end = offset + len(payload) + 2
            prefix = self.raw[:length]
            with self.subTest(length=length):
                with self.assertRaisesRegex(Rejected, "^unexpected dependency witness length$"):
                    link_capture._read_d(prefix)
                with self.assertRaisesRegex(Rejected, f"^truncated dependency record at byte {offset}$"):
                    link_capture._read_d_rows(prefix)

    def test_every_byte_position_rejects_an_equal_length_mutation(self):
        for offset, byte in enumerate(self.raw):
            with self.subTest(offset=offset), self.assertRaises(Rejected):
                link_capture._read_d(self.raw[:offset] + bytes((byte ^ 1,)) + self.raw[offset + 1:])

    def test_extended_input_fails_at_both_length_and_eof_guards(self):
        for trailer in (b"x", b"\0", self.raw[:34], b"\x11/opt/homebrew/lib/unreviewed.tbd\0", self.raw[55877:]):
            with self.subTest(trailer=trailer):
                with self.assertRaisesRegex(Rejected, "^unexpected dependency witness length$"):
                    link_capture._read_d(self.raw + trailer)
                with self.assertRaisesRegex(Rejected, "^trailing dependency bytes$"):
                    link_capture._read_d_rows(self.raw + trailer)

    def test_malformed_records_reach_cursor_at_the_approved_length(self):
        first_stub = self.rows[1][2]
        builtin = self.rows[90][2]
        first_homebrew_miss = self.rows[371][2]
        output = self.rows[-1][2]
        for label, offset, replacement, error in (
            ("unknown tag", 34, b"\xff", "unexpected dependency tag at byte 34"),
            ("moved tag", 34, b"/\x10", "unexpected dependency tag at byte 34"),
            ("CRLF replacing version LF and NUL", 32, b"\r\n", "unexpected dependency payload at byte 0"),
            ("missing version NUL", 33, b"\n", "missing dependency terminator at byte 33"),
            ("empty payload", 35, b"\0", "unexpected dependency payload at byte 34"),
            ("injected NUL", 36, b"\0", "unexpected dependency payload at byte 34"),
            ("truncated stub with filler", 35, first_stub[:-4] + b"\0xxx",
             "unexpected dependency payload at byte 34"),
            ("raw stub alias", 35, first_stub.replace(b"/Versions/A/", b"/Versions/./"),
             "unexpected dependency payload at byte 34"),
            ("changed object parent", 12213, builtin.replace(b"odin-6l4d2Q", b"odin-6l4d2R"),
             "unexpected dependency payload at byte 12212"),
            ("changed object suffix", 12213, builtin[:-2] + b".a",
             "unexpected dependency payload at byte 12212"),
            ("new miss replacing an approved spelling", 52410, first_homebrew_miss[:-1] + b"x",
             "unexpected dependency payload at byte 52409"),
            ("wrong output", 55878, output[:-1] + b"x", "unexpected dependency payload at byte 55877"),
            ("unterminated output", 55996, b"x", "missing dependency terminator at byte 55996"),
        ):
            data = self.raw[:offset] + replacement + self.raw[offset + len(replacement):]
            self.assertEqual(len(data), len(self.raw))
            with self.subTest(label=label), self.assertRaisesRegex(Rejected, f"^{error}$"):
                link_capture._read_d(data)

    def test_reordered_and_duplicate_replacement_records_fail(self):
        for first, second in ((87, 90), (169, 170), (371, 372)):
            left, _, left_payload = self.rows[first]
            right, _, right_payload = self.rows[second]
            left_end = left + len(left_payload) + 2
            right_end = right + len(right_payload) + 2
            reordered = (self.raw[:left] + self.raw[right:right_end] + self.raw[left_end:right]
                         + self.raw[left:left_end] + self.raw[right_end:])
            with self.subTest(first=first, second=second), self.assertRaises(Rejected):
                link_capture._read_d(reordered)

        # Copy one complete equal-length object over a different one.
        left, _, left_payload = self.rows[90]  # builtin
        right, _, right_payload = self.rows[87]  # archive object
        self.assertEqual(len(left_payload), len(right_payload))
        length = len(left_payload) + 2
        with self.assertRaisesRegex(Rejected, "^unexpected dependency payload at byte 12212$"):
            link_capture._read_d(self.raw[:left] + self.raw[right:right + length] + self.raw[left + length:])

    def test_deleted_records_fail_including_all_misses_and_repeated_reads(self):
        for offset, _, payload in self.rows:
            end = offset + len(payload) + 2
            with self.subTest(offset=offset), self.assertRaisesRegex(Rejected, "^unexpected dependency witness length$"):
                link_capture._read_d(self.raw[:offset] + self.raw[end:])

    def test_exact_type_and_size_guard_refuse_before_grammar(self):
        class BytesSubclass(bytes):
            pass

        for data in (bytearray(self.raw), memoryview(self.raw), BytesSubclass(self.raw), "", None):
            with self.subTest(kind=type(data)), self.assertRaisesRegex(Rejected, "^dependency data must be exact bytes$"):
                link_capture._read_d(data)
        limit = 16 * 1024 * 1024
        self.assertEqual(check.LOG_LIMIT, limit)
        for size, error in ((0, "unexpected dependency witness length"),
                            (limit - 1, "unexpected dependency witness length"),
                            (limit, "unexpected dependency witness length"),
                            (limit + 1, "dependency data exceeds the log limit")):
            with self.subTest(size=size), self.assertRaisesRegex(Rejected, f"^{error}$"):
                link_capture._read_d(b"x" * size)
        with self.assertRaisesRegex(Rejected, "^unexpected dependency tag at byte 0$"):
            link_capture._read_d(b"x" * len(self.raw))


def load_fixture():
    # The appendix tables supply names. The test owns ordering and framing.
    sdk = (b"/Applications/Xcode.app/Contents/Developer/Platforms/"
           b"MacOSX.platform/Developer/SDKs/MacOSX27.3.sdk")
    lib = sdk + b"/usr/lib/"
    frameworks = sdk + b"/System/Library/Frameworks/"
    archive = (b"/Applications/Xcode.app/Contents/Developer/Toolchains/"
               b"XcodeDefault.xctoolchain/usr/lib/clang/21/lib/darwin/libclang_rt.osx.a")
    objects = (b"/Users/taco/noko-recovery-20261227-0838.1rUWluyB/finish-20261231/irimi183/"
               b".raven/imex189.AOQNG70T/witness/tmp/odin-6l4d2Q/link-closure-")
    stubs = {
        212: lib + b"libSystem.tbd",
        341: lib + b"libm.tbd",
        370: frameworks + b"Foundation.framework/Foundation.tbd",
        378: lib + b"libobjc.A.tbd",
        410: frameworks + b"CoreFoundation.framework/Versions/A/CoreFoundation.tbd",
    }
    system_ordinals = (*range(371, 378), *range(379, 410), 411)
    stubs.update((ordinal, lib + b"system/" + stem + b".tbd")
                 for ordinal, stem in zip(system_ordinals, link_capture._D_SYSTEM_STEMS, strict=True))
    non_stubs = iter((
        *(objects + suffix for suffix in link_capture._LOAD_OBJECT_SUFFIXES),
        *(archive + b"(" + name + b")" for name in link_capture._LOAD_MEMBERS),
    ))
    lines = tuple((stubs[ordinal] if ordinal in stubs else next(non_stubs)) + b"\n"
                  for ordinal in range(1, 412))
    return lines, archive


class LoadReaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.lines, cls.archive = load_fixture()
        cls.raw = b"".join(cls.lines)
        offsets = []
        offset = 0
        for line in cls.lines:
            offsets.append(offset)
            offset += len(line)
        cls.offsets = tuple(offsets)

    def test_pinned_stdout_decodes_all_paths_members_and_offsets(self):
        self.assertEqual(len(self.raw), 60902)
        self.assertEqual(digest(self.raw), "8a0aa4ffea5def43092be73202adae03e81bfed292b398395e23318695f998cf")
        loads = link_capture._read_loads(self.raw)
        self.assertIs(type(loads), tuple)
        self.assertEqual(len(loads), 411)
        self.assertTrue(all(type(load) is link_capture.Load for load in loads))
        self.assertEqual(tuple(load.offset for load in loads), self.offsets)
        checkpoints = {
            1: 0, 82: 13255, 83: 13410, 211: 32962, 212: 33114, 213: 33235,
            340: 51030, 341: 51168, 342: 51284, 369: 55054, 370: 55195,
            377: 56134, 378: 56260, 379: 56381, 409: 60462, 410: 60597, 411: 60777,
        }
        for ordinal, offset in checkpoints.items():
            self.assertEqual(loads[ordinal - 1].offset, offset, ordinal)
        member_ordinals = (*range(83, 212), *range(213, 341), *range(342, 370))
        self.assertEqual(tuple(ordinal for ordinal, load in enumerate(loads, 1)
                               if load.member is not None), member_ordinals)
        self.assertEqual(tuple(loads[ordinal - 1].member for ordinal in member_ordinals),
                         link_capture._LOAD_MEMBERS)
        self.assertEqual(len({load.member for load in loads if load.member is not None}), 285)
        self.assertEqual(len({load.path for load in loads[:82]}), 82)
        self.assertEqual(len({load.path for load in loads[369:]}), 42)
        self.assertEqual(len({load.path for load in loads if load.member is None}), 126)
        self.assertEqual({str(load.path).encode("ascii") for load in loads if load.member is not None},
                         {self.archive})
        self.assertTrue(loads[81].path.name.endswith("-builtin-12638f910.o"))
        self.assertEqual(loads[211].path.name, "libSystem.tbd")
        self.assertEqual(loads[340].path.name, "libm.tbd")
        round_trip = []
        for load in loads:
            path = str(load.path).encode("ascii")
            self.assertTrue(path.startswith(b"/"))
            self.assertTrue(all(part not in (b"", b".", b"..") for part in path[1:].split(b"/")))
            self.assertTrue(all(0x21 <= byte <= 0x7E for byte in path))
            self.assertIsInstance(load.path, Path)
            if load.member is not None:
                self.assertIs(type(load.member), bytes)
                path += b"(" + load.member + b")"
            round_trip.append(path + b"\n")
        self.assertEqual(tuple(round_trip), self.lines)

    def test_every_proper_prefix_fails_at_both_length_and_cursor_guards(self):
        for offset, line in zip(self.offsets, self.lines, strict=True):
            for length in range(offset, offset + len(line)):
                prefix = self.raw[:length]
                with self.subTest(length=length):
                    with self.assertRaisesRegex(Rejected, "^unexpected stdout witness length$"):
                        link_capture._read_loads(prefix)
                    with self.assertRaisesRegex(Rejected, f"^truncated load line at byte {offset}$"):
                        link_capture._read_load_lines(prefix)

    def test_every_byte_position_rejects_an_equal_length_mutation(self):
        for start, line in zip(self.offsets, self.lines, strict=True):
            for position, byte in enumerate(line):
                offset = start + position
                error = (f"missing load LF at byte {offset}" if position == len(line) - 1
                         else f"unexpected load payload at byte {start}")
                with self.subTest(offset=offset), self.assertRaisesRegex(Rejected, f"^{error}$"):
                    link_capture._read_loads(self.raw[:offset] + bytes((byte ^ 1,)) + self.raw[offset + 1:])

    def test_trailers_fail_at_both_length_and_eof_guards(self):
        for trailer in (b"x", b"\0", b"\n", self.lines[0], self.lines[82], self.lines[-1]):
            with self.subTest(trailer=trailer):
                with self.assertRaisesRegex(Rejected, "^unexpected stdout witness length$"):
                    link_capture._read_loads(self.raw + trailer)
                with self.assertRaisesRegex(Rejected, "^trailing load bytes$"):
                    link_capture._read_load_lines(self.raw + trailer)

    def test_every_line_deletion_and_duplication_fails(self):
        for offset, line in zip(self.offsets, self.lines, strict=True):
            prefix, suffix = self.raw[:offset], self.raw[offset + len(line):]
            for replacement in (b"", line * 2):
                with self.subTest(offset=offset, replacement=replacement):
                    with self.assertRaisesRegex(Rejected, "^unexpected stdout witness length$"):
                        link_capture._read_loads(prefix + replacement + suffix)

    def test_equal_length_permutations_and_duplicate_replacements_fail(self):
        # Adjacent exchanges include both directions around the embedded stubs
        # and each transition between objects, members, and SDK stubs.
        for index in range(len(self.lines) - 1):
            left, right = self.lines[index:index + 2]
            start = self.offsets[index]
            end = start + len(left) + len(right)
            with self.subTest(exchange=index + 1), self.assertRaisesRegex(
                    Rejected, f"^unexpected load payload at byte {start}$"):
                link_capture._read_loads(self.raw[:start] + right + left + self.raw[end:])
        for replaced, copied in ((8, 13), (83, 84), (371, 374)):
            old, duplicate = self.lines[replaced - 1], self.lines[copied - 1]
            self.assertEqual(len(old), len(duplicate))
            start = self.offsets[replaced - 1]
            with self.subTest(replaced=replaced), self.assertRaisesRegex(
                    Rejected, f"^unexpected load payload at byte {start}$"):
                link_capture._read_loads(self.raw[:start] + duplicate + self.raw[start + len(old):])

    def test_malformed_line_framing_and_members_reach_the_cursor(self):
        member = self.lines[82]
        for ordinal, replacement, wrong_lf in (
            (1, b"\n", False),
            (1, self.lines[0][:-1] + b"\r\n", True),
            (1, self.lines[0][:-1], True),
            (2, b"\n" + self.lines[1], False),
            (1, self.lines[0][:15] + b"\n", False),
            (1, self.lines[0].replace(b".o\n", b"\0\n"), False),
            (83, self.archive + b"\n", False),
            (83, self.archive + b"()\n", False),
            (83, member.replace(b"(", b" ("), False),
            (83, member.replace(b"(", b"["), False),
            (83, member.replace(b")", b"]"), False),
            (83, member.replace(b")", b""), False),
            (83, member.replace(b"trunctfbf2.c.o", b"trunctfbf2.c.x"), False),
            (83, member.replace(b"(trunc", b"(dir/trunc"), False),
            (83, member[:-1] + b" ", True),
            (212, b"/opt/homebrew/lib/libSystem.tbd\n", False),
            (212, b"/usr/local/lib/libSystem.tbd\n", False),
        ):
            start = self.offsets[ordinal - 1]
            end = start + len(self.lines[ordinal - 1])
            error = (f"missing load LF at byte {end - 1}" if wrong_lf
                     else f"unexpected load payload at byte {start}")
            data = self.raw[:start] + replacement + self.raw[end:]
            with self.subTest(ordinal=ordinal, replacement=replacement):
                with self.assertRaisesRegex(Rejected, f"^{error}$"):
                    link_capture._read_load_lines(data)
                outer_error = error if len(data) == len(self.raw) else "unexpected stdout witness length"
                with self.assertRaisesRegex(Rejected, f"^{outer_error}$"):
                    link_capture._read_loads(data)

    def test_raw_aliases_refuse_before_path_construction(self):
        first = self.lines[0]
        stub = self.lines[409]
        system = self.lines[211]
        with patch.object(link_capture, "Path", side_effect=AssertionError("constructed a Path")):
            for ordinal, alias in (
                (1, first[1:]),
                (1, b"/" + first),
                (1, first.replace(b"/tmp/", b"/./tmp/")),
                (1, first.replace(b"/tmp/", b"/alias/../tmp/")),
                (1, first.replace(b"/tmp/", b"//tmp/")),
                (1, first[:-1] + b"/\n"),
                (1, first.replace(b"/Users/", b"/users/")),
                (1, first.replace(b"/Users/", b"/Users\t/")),
                (1, first.replace(b"/odin-6l4d2Q/", b"/odin-6l4d2R/")),
                (1, first.replace(b"libc-", b"%6cibc-")),
                (1, first.replace(b"libc-", b"\xffibc-")),
                (1, b'"' + first[:-1] + b'"\n'),
                (212, system.replace(b"/MacOSX27.3.sdk/", b"/MacOSX.sdk/")),
                (212, self.lines[340]),  # libm is a distinct spelling.
                (410, stub.replace(b"/Versions/A/", b"/Versions/./")),
                (410, stub.replace(b"/Versions/A/", b"/Versions/Current/")),
            ):
                start = self.offsets[ordinal - 1]
                end = start + len(self.lines[ordinal - 1])
                data = self.raw[:start] + alias + self.raw[end:]
                cursor_error = (f"missing load LF at byte {end - 1}" if alias == first[:-1] + b"/\n"
                                else f"unexpected load payload at byte {start}")
                with self.subTest(ordinal=ordinal, alias=alias):
                    with self.assertRaisesRegex(Rejected, f"^{cursor_error}$"):
                        link_capture._read_load_lines(data)
                    error = cursor_error if len(alias) == end - start else "unexpected stdout witness length"
                    with self.assertRaisesRegex(Rejected, f"^{error}$"):
                        link_capture._read_loads(data)

    def test_exact_type_and_size_guards_and_in_bound_garbage(self):
        class BytesSubclass(bytes):
            pass

        for data in (bytearray(self.raw), memoryview(self.raw), BytesSubclass(self.raw), "", None):
            with self.subTest(kind=type(data)), self.assertRaisesRegex(Rejected, "^load data must be exact bytes$"):
                link_capture._read_loads(data)
        limit = 16 * 1024 * 1024
        self.assertEqual(check.LOG_LIMIT, limit)
        for size, error in ((0, "unexpected stdout witness length"),
                            (limit - 1, "unexpected stdout witness length"),
                            (limit, "unexpected stdout witness length"),
                            (limit + 1, "load data exceeds the log limit")):
            with self.subTest(size=size), self.assertRaisesRegex(Rejected, f"^{error}$"):
                link_capture._read_loads(b"x" * size)
        with self.assertRaisesRegex(Rejected, "^unexpected load payload at byte 0$"):
            link_capture._read_loads(b"x" * len(self.raw))


def command_fixture(closure):
    """Render the appendix as text independently of the byte reader."""
    root = "/Users/taco/noko-recovery-20261227-0838.1rUWluyB/finish-20261231/irimi183"
    witness = f"{root}/.raven/imex189.AOQNG70T/witness"
    xcode = "/Applications/Xcode.app/Contents/Developer"
    sdk = f"{xcode}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.3.sdk"
    toolchain = f"{xcode}/Toolchains/XcodeDefault.xctoolchain/usr"
    output, graph, slot, suffixes = (
        ("link-closure", "link-deps.json", "odin-6l4d2Q", link_capture._D_OBJECT_SUFFIXES)
        if closure else ("preflight", "dependencies.json", "odin-3iOn6n", link_capture._P_OBJECT_SUFFIXES)
    )
    objects = tuple(f"{witness}/tmp/{slot}/{output}-{suffix.decode('ascii')}" for suffix in suffixes)
    binary, dep = f"{witness}/{output}", f"{witness}/link.d"
    request = (
        "/Volumes/NVME 4TB/builds/mise/installs/odin/dev-2026-12/odin",
        "build", f"{root}/tests/desktop_image/replay", "-o:none", "-vet", "-vet-nil-deref",
        "-vet-uninitialized", "-vet-atomic-access", f"-out:{binary}",
        "-export-dependencies:json", f"-export-dependencies-file:{witness}/{graph}", "-show-system-calls",
    )
    extra = f"-Wl,-t,-dependency_info,{dep}"
    if closure:
        request += (f"-extra-linker-flags:-v {extra}",)
    home, tmp = f"{witness}/home", f"{witness}/tmp"
    env = {
        "HOME": home, "TMPDIR": tmp, "TMP": tmp, "TEMP": tmp, "PATH": "/bin:/usr/bin",
        "LC_ALL": "C", "NO_COLOR": "1", "XDG_CONFIG_HOME": f"{home}/config",
        "XDG_DATA_HOME": f"{home}/data", "XDG_CACHE_HOME": f"{home}/cache",
        "XDG_STATE_HOME": f"{home}/state",
    }
    context = json.dumps(dict(argv=request, env=env, revision="b71aef2486a1f58b642deea21eb588c166e1f4c0",
                              cwd=root), indent=2).encode("ascii")

    driver = (
        "clang", "-Wno-unused-command-line-argument", *objects, "-o", binary, "--sysroot", sdk,
        "-L/usr/local/lib", "-L/opt/homebrew/lib", "-framework", "Foundation", "-lm", "-target",
        "arm64-apple-macosx", *(("-v", extra) if closure else ()), "-e", "_main", "-Wl,-rpath,@loader_path",
    )
    quoted = " ".join(f'"{path}"' for path in objects)
    verbose = f"-v {extra}" if closure else ""
    lines = [
        f"[SYSTEM CALL OUTPUT] xcrun --sdk macosx --show-sdk-path -> {sdk}\n",
        "\n", "[SYSTEM CALL] ld-link\n",
        f'clang -Wno-unused-command-line-argument {quoted}  -o "{binary}"  --sysroot "{sdk}"'
        ' -L/usr/local/lib -L/opt/homebrew/lib    -framework "Foundation" -lm'
        f"   -target arm64-apple-macosx   {verbose}  -e _main -Wl,-rpath,@loader_path  \n",
        "\n",
    ]
    ld = ()
    if closure:
        program = f"{toolchain}/bin/ld"
        lto = f"{toolchain}/lib/libLTO.dylib"
        archive = f"{toolchain}/lib/clang/21/lib/darwin/libclang_rt.osx.a"
        ld = (
            program, "-demangle", "-lto_library", lto, "-dynamic", "-arch", "arm64",
            "-platform_version", "macos", "27.0.0", "27.3", "-syslibroot", sdk,
            "-mllvm", "-enable-linkonceodr-outlining", "-o", binary, "-L/usr/local/lib",
            "-L/opt/homebrew/lib", *objects, "-framework", "Foundation", "-lm", "-t",
            "-dependency_info", dep, "-e", "_main", "-rpath", "@loader_path", "-lSystem", archive,
        )
        escaped = (path.replace("$", "\\$") for path in objects)
        rendered = " ".join('"' + path + '"' if "$" in path else path for path in escaped)
        lines.extend((
            "Apple clang version 21.0.0 (clang-2100.5.3.3)\n",
            "Target: arm64-apple-macosx\n", "Thread model: posix\n", f"InstalledDir: {toolchain}/bin\n",
            f' "{program}" -demangle -lto_library {lto} -dynamic -arch arm64'
            f" -platform_version macos 27.0.0 27.3 -syslibroot {sdk} -mllvm -enable-linkonceodr-outlining"
            f" -o {binary} -L/usr/local/lib -L/opt/homebrew/lib {rendered}"
            f" -framework Foundation -lm -t -dependency_info {dep} -e _main -rpath @loader_path -lSystem {archive}\n",
        ))
    raw = bytearray()
    expected_lines = []
    for line in lines:
        encoded = line.encode("ascii")
        expected_lines.append(link_capture.Line(len(raw), encoded))
        raw.extend(encoded)
    argv = tuple(word.encode("ascii") for word in request)
    commands = link_capture.Commands(tuple(expected_lines), tuple(word.encode("ascii") for word in driver),
                                     tuple(word.encode("ascii") for word in ld))
    return argv, bytes(raw), commands, context


class Hostile:
    def __eq__(self, other):
        raise AssertionError("compared hostile value")

    def __len__(self):
        raise AssertionError("measured hostile value")


class HostileBytes(Hostile, bytes):
    pass


class HostileTuple(Hostile, tuple):
    pass


def replace_at(items, index, value):
    return items[:index] + (value,) + items[index + 1:]


def dependency_fixture():
    """Serialize the binary appendix without using the production row schedule."""
    _, _, commands, _ = command_fixture(True)
    loads, archive = load_fixture()
    sdk = commands.ld[12]
    lib = sdk + b"/usr/lib/"
    cf, fn, sy, math, objc = (loads[index - 1][:-1] for index in (410, 370, 212, 341, 378))
    stems = link_capture._D_SYSTEM_STEMS
    reads = [cf, cf, fn, sy, math, objc, objc]
    for stem in sorted(stems):
        path = lib + b"system/" + stem + b".tbd"
        reads.extend((path, path))
    reads.append(archive)
    reads.extend(sorted(commands.driver[2:84]))

    misses = [sdk + archive, sdk + archive[:-2] + b".tbd", cf[:-4], fn[:-4]]
    for stem in stems:
        misses.extend((lib + stem + b".dylib", lib + stem + b".tbd",
                       lib + b"swift/" + stem + b".dylib", lib + b"swift/" + stem + b".tbd",
                       lib + b"system/" + stem + b".dylib"))
    for stem in (b"libSystem", b"libm", b"libobjc.A"):
        misses.append(lib + stem + b".dylib")
    for stem in (*stems, b"libobjc.A"):
        misses.extend(b"/opt/homebrew/lib/" + stem + ext for ext in (b".dylib", b".tbd"))
    for stem in (b"libSystem", b"libm"):
        misses.extend(b"/opt/homebrew/lib/" + stem + ext for ext in (b".a", b".dylib", b".so", b".tbd"))
    entries = (
        (0, b"@(#)PROGRAM:ld PROJECT:ld-27200\n"),
        *((0x10, path) for path in reads),
        *((0x11, path) for path in sorted(misses)),
        (0x40, commands.driver[85]),
    )
    raw = bytearray()
    rows = []
    for tag, payload in entries:
        rows.append((len(raw), tag, payload))
        raw.extend(bytes((tag,)) + payload + b"\0")
    return bytes(raw), tuple(rows)


class CommandReaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.p = command_fixture(False)
        cls.l = command_fixture(True)

    def fixtures(self):
        return ((link_capture.Case.P, self.p), (link_capture.Case.L, self.l))

    def test_independent_context_and_stderr_pins_and_exact_records(self):
        pins = (
            (1950, "5aeb3f37d407e0c8f3884914c229366426d85426173ed885a0949e00a59efe28",
             13920, "eb9645a11885a152db71015e68a73240279adee1ec431ac7163daac2375494e1",
             (0, 158, 159, 181, 13919, 13920), (12, 98, 0)),
            (2117, "1660ea9d67c974062cb1c0cd39e34d0e50892c673f98bcc5481ec5247a45e913",
             28847, "de38b13b321a2db8fdf389c2bac0f49bf5c047c74f1e3acab6d48cad0cedfa27",
             (0, 158, 159, 181, 14307, 14308, 14354, 14381, 14401, 14502, 28847), (13, 100, 113)),
        )
        stdout = b""
        self.assertEqual((len(stdout), digest(stdout)),
                         (0, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"))
        for (case, (argv, raw, expected, context)), pin_values in zip(self.fixtures(), pins, strict=True):
            context_size, context_hash, size, raw_hash, offsets, arities = pin_values
            with self.subTest(case=case):
                self.assertEqual((len(context), digest(context)), (context_size, context_hash))
                self.assertEqual((len(raw), digest(raw)), (size, raw_hash))
                actual = link_capture._read_commands(case, argv, raw)
                self.assertIs(type(actual), link_capture.Commands)
                self.assertEqual(actual, expected)
                self.assertEqual((len(argv), len(actual.driver), len(actual.ld)), arities)
                self.assertEqual((*[line.offset for line in actual.lines], len(raw)), offsets)
                for vector in (actual.lines, actual.driver, actual.ld):
                    self.assertIs(type(vector), tuple)
                for word in actual.driver + actual.ld:
                    self.assertIs(type(word), bytes)
                for line in actual.lines:
                    self.assertIs(type(line), link_capture.Line)
                    self.assertIs(type(line.offset), int)
                    self.assertIs(type(line.raw), bytes)
                self.assertEqual(b"".join(line.raw for line in actual.lines), raw)
                with self.assertRaises(FrozenInstanceError):
                    actual.ld = ()
                with self.assertRaises(FrozenInstanceError):
                    actual.lines[0].offset = 1

    def test_case_is_selected_independently_of_request_and_stderr(self):
        for (case, (argv, raw, _, _)), (_, (other_argv, other_raw, _, _)) in (
            self.fixtures(), self.fixtures()[::-1],
        ):
            for args, err in ((argv, other_raw), (other_argv, raw), (other_argv, other_raw)):
                with self.subTest(case=case, arity=len(args), size=len(err)), self.assertRaises(Rejected):
                    link_capture._read_commands(case, args, err)

    def test_exact_types_before_hostile_hooks(self):
        class Foreign(Enum):
            P = "P"

        case = link_capture.Case.P
        argv, raw, _, _ = self.p
        for bad in ("P", 0, True, None, Foreign.P, Hostile()):
            with self.assertRaisesRegex(Rejected, "^command case must be exact Case$"):
                link_capture._read_commands(bad, argv, raw)
        for bad in (list(argv), iter(argv), HostileTuple(argv), Hostile(), None):
            with self.assertRaisesRegex(Rejected, "^command argv must be an exact tuple$"):
                link_capture._read_commands(case, bad, raw)
        for bad in (HostileBytes(argv[-1]), bytearray(argv[-1]), memoryview(argv[-1]), "", None, Hostile()):
            with self.assertRaisesRegex(Rejected, "^command argv words must be exact bytes$"):
                link_capture._read_commands(case, (*argv[:-1], bad), raw)
        for bad in (HostileBytes(raw), bytearray(raw), memoryview(raw), "", None, Hostile()):
            with self.assertRaisesRegex(Rejected, "^command stderr must be exact bytes$"):
                link_capture._read_commands(case, argv, bad)

    def test_argv_rejections_precede_stderr_cursor(self):
        with patch.object(link_capture, "_read_command_lines", side_effect=AssertionError("entered cursor")):
            for case, (argv, raw, _, _) in self.fixtures():
                garbage = b"?" * len(raw)
                arity_errors = (
                    *(argv[:count] for count in range(len(argv))), argv + (b"",),
                    tuple(word for word in argv if word != b"-vet"),
                    (*argv[0].split(b" ", 1), *argv[1:]), (argv[0] + b" " + argv[1], *argv[2:]),
                    (*argv[:8], b"-build-mode:test", *argv[8:]),
                )
                if case is link_capture.Case.L:
                    arity_errors += ((*argv[:-1], *argv[-1].split(b" ")),)
                for candidate in arity_errors:
                    with self.assertRaisesRegex(Rejected, "^unexpected command argv arity$"):
                        link_capture._read_commands(case, candidate, garbage)
                for candidate in (
                    *(replace_at(argv, index, b"?" + word[1:]) for index, word in enumerate(argv)),
                    (argv[1], argv[0], *argv[2:]), replace_at(argv, 3, b"-o:speed"),
                    replace_at(argv, 3, b"-build-mode:test"), replace_at(argv, 0, b"odin"),
                    replace_at(argv, 2, b"odin/desktopimage"),
                ):
                    with self.assertRaisesRegex(Rejected, "^unexpected command argv$"):
                        link_capture._read_commands(case, candidate, garbage)

    def test_cap_extent_and_exact_length_garbage(self):
        limit = 16 * 1024 * 1024
        self.assertEqual((check.LOG_LIMIT, link_capture._D_LIMIT), (limit, limit))
        for case, (argv, raw, _, _) in self.fixtures():
            with patch.object(link_capture, "_read_command_lines", side_effect=AssertionError("entered cursor")):
                for size in (0, limit - 1, limit, limit + 1):
                    error = ("command stderr exceeds the log limit" if size > limit
                             else "unexpected command stderr witness length")
                    with self.subTest(case=case, size=size), self.assertRaisesRegex(Rejected, f"^{error}$"):
                        link_capture._read_commands(case, argv, b"?" * size)
            with self.assertRaisesRegex(Rejected, "^unexpected command payload at byte 0$"):
                link_capture._read_commands(case, argv, b"?" * len(raw))

    def test_every_prefix_at_guard_and_cursor(self):
        for case, (argv, raw, commands, _) in self.fixtures():
            for line in commands.lines:
                for end in range(line.offset, line.offset + len(line.raw)):
                    prefix = raw[:end]
                    with self.subTest(case=case, end=end):
                        with self.assertRaisesRegex(Rejected, "^unexpected command stderr witness length$"):
                            link_capture._read_commands(case, argv, prefix)
                        with self.assertRaisesRegex(Rejected, f"^truncated command line at byte {line.offset}$"):
                            link_capture._read_command_lines(case, prefix)

    def test_every_stderr_byte_rejects_same_size_substitution(self):
        for case, (argv, raw, commands, _) in self.fixtures():
            for line in commands.lines:
                for index, byte in enumerate(line.raw):
                    offset = line.offset + index
                    error = (f"missing command LF at byte {offset}" if index == len(line.raw) - 1
                             else f"unexpected command payload at byte {line.offset}")
                    candidate = raw[:offset] + bytes((byte ^ 1,)) + raw[offset + 1:]
                    with self.subTest(case=case, offset=offset), self.assertRaisesRegex(Rejected, f"^{error}$"):
                        link_capture._read_commands(case, argv, candidate)

    def test_nonliteral_spellings_and_extra_events(self):
        truncated_offsets = []
        padded_controls = 0
        for case, (argv, raw, commands, _) in self.fixtures():
            driver = commands.lines[3]
            ld = commands.lines[-1]
            changes = [
                (driver, b'"/Users/', b'"/users/'), (driver, b'"/Users/', b'"//Users/'),
                (driver, b"/tmp/", b"/./tmp/"), (driver, b"/tmp/", b"/a/../tmp/"),
                (driver, b'.o"', b'.o/"'), (driver, b'"/Users/', b"/Users/"),
                (driver, b"$", b"\\$"), (driver, b" -Wno", b"\t-Wno"),
                (driver, b" -Wno", b"\0-Wno"), (driver, b" -Wno", b"\xff-Wno"),
                (driver, b"clang ", b"clang @response "), (driver, b"clang ", b"clang -filelist list "),
                (driver, b"clang ", b"clang ; echo "),
            ]
            if case is link_capture.Case.L:
                changes.extend(((ld, b"\\$", b"$"), (ld, b"\\$", b"\\\\$"), (ld, b".o ", b'.o" '),
                                (ld, b"-lto_library", b'"-lto_library"')))
            for line, vector, index in ((driver, commands.driver, 2), (ld, commands.ld, 19)):
                if not vector:
                    continue
                first, second = vector[index:index + 2]
                if line is driver:
                    first, second = b'"' + first + b'"', b'"' + second + b'"'
                changes.extend(((line, first + b" " + second, second + b" " + first),
                                (line, first + b" " + second, first + b" " + first)))
            builtin = commands.driver[74]
            changes.append((driver, b'"' + builtin + b'" ', b''))
            for line, old, new in changes:
                changed = line.raw.replace(old, new, 1)
                self.assertNotEqual(changed, line.raw)
                end = line.offset + len(line.raw)
                candidate = raw[:line.offset] + changed + raw[end:]
                with self.subTest(case=case, old=old, new=new):
                    payload_error = f"^unexpected command payload at byte {line.offset}$"
                    full_error = (payload_error if len(candidate) == len(raw)
                                  else "^unexpected command stderr witness length$")
                    with self.assertRaisesRegex(Rejected, full_error):
                        link_capture._read_commands(case, argv, candidate)
                    if len(candidate) < end:
                        with self.assertRaisesRegex(Rejected, f"^truncated command line at byte {line.offset}$"):
                            link_capture._read_command_lines(case, candidate)
                        truncated_offsets.append((case, line.offset))

                        # Restore the witness extent without changing the mutation or its offset.
                        candidate += b" " * (len(raw) - len(candidate))
                        self.assertEqual(len(candidate), len(raw))
                        with self.assertRaisesRegex(Rejected, payload_error):
                            link_capture._read_commands(case, argv, candidate)
                        padded_controls += 1
                    with self.assertRaisesRegex(Rejected, payload_error):
                        link_capture._read_command_lines(case, candidate)
            for line in commands.lines:
                start, end = line.offset, line.offset + len(line.raw)
                for replacement in (b"warning: extra diagnostic\n" + line.raw, line.raw[:-1] + b"\r\n",
                                    line.raw[:-1] + b"?", b"?" * len(line.raw), line.raw[:-1]):
                    with self.subTest(case=case, start=start, replacement_length=len(replacement)):
                        candidate = raw[:start] + replacement + raw[end:]
                        with self.assertRaises(Rejected):
                            link_capture._read_command_lines(case, candidate)
                        with self.assertRaises(Rejected):
                            link_capture._read_commands(case, argv, candidate)
            for trailer in (b"\0", b"\n", driver.raw, raw):
                with self.assertRaisesRegex(Rejected, "^trailing command bytes$"):
                    link_capture._read_command_lines(case, raw + trailer)
                with self.assertRaisesRegex(Rejected, "^unexpected command stderr witness length$"):
                    link_capture._read_commands(case, argv, raw + trailer)
        self.assertEqual(truncated_offsets, [
            (link_capture.Case.P, 181), (link_capture.Case.P, 181), (link_capture.Case.L, 14502),
        ])
        self.assertEqual(padded_controls, 3)


class SplitReaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.argv, cls.stderr, cls.commands, _ = command_fixture(True)
        cls.dep, cls.rows = dependency_fixture()
        lines, cls.archive = load_fixture()
        cls.stdout = b"".join(lines)
        cls.streams = (cls.stderr, cls.stdout, cls.dep)
        cls.names = ("stderr", "stdout", "dependency")
        loads = []
        offset = 0
        for line in lines:
            path, delimiter, member = line[:-1].partition(b"(")
            loads.append(link_capture.Load(offset, Path(path.decode("ascii")),
                                           member[:-1] if delimiter else None))
            offset += len(line)
        cls.loaded = tuple(loads)

    def assert_join_fails(self, reason, *, argv=None, commands=None, rows=None, loaded=None):
        with self.assertRaisesRegex(Rejected, f"^{reason}$"):
            link_capture._join_split(self.argv if argv is None else argv,
                                     self.commands if commands is None else commands,
                                     self.rows if rows is None else rows,
                                     self.loaded if loaded is None else loaded)

    def change_row(self, index, *, tag=None, payload=None):
        """Preserve decoded framing while changing one D occurrence."""
        offset, old_tag, old = self.rows[index]
        payload = old if payload is None else payload
        delta = len(payload) - len(old)
        return (*self.rows[:index], (offset, old_tag if tag is None else tag, payload),
                *((start + delta, kind, data) for start, kind, data in self.rows[index + 1:]))

    def change_load(self, index, **fields):
        """Preserve decoded framing while changing one stdout occurrence."""
        old = self.loaded[index]
        new = replace(old, **fields)
        delta = len(str(new.path)) - len(str(old.path))
        delta += 0 if new.member is None else len(new.member) + 2
        delta -= 0 if old.member is None else len(old.member) + 2
        return (*self.loaded[:index], new,
                *(replace(load, offset=load.offset + delta) for load in self.loaded[index + 1:]))

    def test_split_preserves_full_records_and_independent_occurrence_orders(self):
        self.assertEqual((len(self.dep), digest(self.dep)),
                         (55997, "13351337ceb98e772d9504b35535b9774f1cd0c4ae9d3582d36e213b7c06ad49"))
        self.assertEqual((len(self.stdout), digest(self.stdout)),
                         (60902, "8a0aa4ffea5def43092be73202adae03e81bfed292b398395e23318695f998cf"))
        actual = link_capture._read_split(self.argv, *self.streams)
        self.assertIs(type(actual), link_capture.Split)
        self.assertEqual((actual.commands, actual.rows, actual.loaded), (self.commands, self.rows, self.loaded))
        self.assertIs(actual.stdout, self.stdout)
        self.assertIs(actual.dep, self.dep)
        for vector in (actual.rows, actual.loaded):
            self.assertIs(type(vector), tuple)
        for row in actual.rows:
            self.assertIs(type(row), tuple)
            self.assertEqual(tuple(map(type, row)), (int, int, bytes))
        for load in actual.loaded:
            self.assertIs(type(load), link_capture.Load)
            self.assertIs(type(load.offset), int)
            self.assertIs(type(load.path), type(Path("/")))
            self.assertIs(type(load.member), type(None) if load.member is None else bytes)
        with self.assertRaises(FrozenInstanceError):
            actual.stdout = b""
        link_capture._join_split(self.argv, self.commands, self.rows, self.loaded)

        operands = self.commands.driver[2:84]
        trace_objects = tuple(str(load.path).encode("ascii") for load in actual.loaded[:82])
        d_objects = tuple(row[2] for row in actual.rows[87:169])
        self.assertEqual(operands, self.commands.ld[19:101])
        self.assertEqual(d_objects, tuple(sorted(operands)))
        self.assertEqual(Counter(trace_objects), Counter(operands))
        self.assertEqual(len(set(operands)), 82)
        self.assertNotEqual(trace_objects, operands)
        self.assertNotEqual(trace_objects, d_objects)
        self.assertNotEqual(operands, d_objects)
        self.assertEqual((operands[72], self.commands.ld[91], trace_objects[81], d_objects[3]),
                         (operands[72],) * 4)
        self.assertEqual((actual.loaded[81].offset, actual.rows[90][0]), (13255, 12212))
        self.assertEqual(actual.rows[86], (11609, 0x10, self.archive))
        self.assertEqual(actual.rows[-1], (55877, 0x40, self.commands.ld[16]))
        stub_counts = Counter(row[2] for row in actual.rows[1:86])
        stubs = [str(load.path).encode("ascii") for load in actual.loaded[82:] if load.member is None]
        self.assertEqual(len(stubs), 44)
        self.assertEqual(stub_counts, Counter({
            stub: 1 if stub.rsplit(b"/", 1)[-1] in (b"Foundation.tbd", b"libSystem.tbd", b"libm.tbd") else 2
            for stub in stubs
        }))
        members = [(ordinal, load) for ordinal, load in enumerate(actual.loaded, 1) if load.member is not None]
        self.assertEqual([ordinal for ordinal, _ in members],
                         [*range(83, 212), *range(213, 341), *range(342, 370)])
        self.assertEqual(tuple(load.member for _, load in members), link_capture._LOAD_MEMBERS)
        self.assertTrue(all(str(load.path).encode("ascii") == self.archive for _, load in members))

    def test_split_forwards_actual_decoded_inputs_and_propagates_join_failure(self):
        error = Rejected("sentinel split join refusal")
        with patch.object(link_capture, "_read_commands", return_value=self.commands) as command_reader, \
                patch.object(link_capture, "_read_loads", return_value=self.loaded) as load_reader, \
                patch.object(link_capture, "_read_d", return_value=self.rows) as dep_reader, \
                patch.object(link_capture, "_join_split", side_effect=error) as joiner:
            with self.assertRaises(Rejected) as failure:
                link_capture._read_split(self.argv, *self.streams)
            self.assertIs(failure.exception, error)
        command_reader.assert_called_once_with(link_capture.Case.L, self.argv, self.stderr)
        load_reader.assert_called_once_with(self.stdout)
        dep_reader.assert_called_once_with(self.dep)
        joiner.assert_called_once()
        for actual, expected in zip(joiner.call_args.args,
                                    (self.argv, self.commands, self.rows, self.loaded), strict=True):
            self.assertIs(actual, expected)

    def test_split_preflights_every_stream_before_any_cursor(self):
        limit = check.LOG_LIMIT
        with ExitStack() as stack:
            for cursor in ("_read_command_lines", "_read_load_lines", "_read_d_rows"):
                stack.enter_context(patch.object(link_capture, cursor, side_effect=AssertionError(cursor)))
            for index, name in enumerate(self.names):
                raw = self.streams[index]
                for bad in (HostileBytes(raw), bytearray(raw), memoryview(raw), "", None, Hostile()):
                    with self.assertRaisesRegex(Rejected, f"^split {name} must be exact bytes$"):
                        link_capture._read_split(self.argv, *replace_at(self.streams, index, bad))
                for size in (0, limit - 1, limit, limit + 1):
                    error = (f"split {name} exceeds the log limit" if size > limit
                             else f"unexpected split {name} witness length")
                    with self.subTest(stream=name, size=size), self.assertRaisesRegex(Rejected, f"^{error}$"):
                        link_capture._read_split(self.argv, *replace_at(self.streams, index, b"?" * size))
            with self.assertRaisesRegex(Rejected, "^split dependency exceeds the log limit$"):
                link_capture._read_split(self.argv, b"", self.stdout, b"?" * (limit + 1))
            with self.assertRaisesRegex(Rejected, "^split dependency must be exact bytes$"):
                link_capture._read_split(self.argv, b"?" * (limit + 1), self.stdout, Hostile())

            for index, (name, raw) in enumerate(zip(self.names, self.streams, strict=True)):
                for end in range(len(raw)):
                    with self.subTest(stream=name, end=end), self.assertRaisesRegex(
                            Rejected, f"^unexpected split {name} witness length$"):
                        link_capture._read_split(self.argv, *replace_at(self.streams, index, raw[:end]))

    def test_split_refuses_other_channels_and_independent_in_bound_corruptions(self):
        p_argv, p_stderr, _, _ = command_fixture(False)
        for args in ((p_argv, p_stderr, b"", self.dep), (self.argv, self.stdout, self.stderr, self.dep),
                     (self.argv, self.stderr, self.dep, self.stdout),
                     (self.argv, self.stderr + self.stdout, self.stdout, self.dep)):
            with self.assertRaises(Rejected):
                link_capture._read_split(*args)
        errors = ("unexpected command payload", "unexpected load payload", "unexpected dependency tag")
        for index, error in enumerate(errors):
            with self.assertRaisesRegex(Rejected, f"^{error} at byte 0$"):
                link_capture._read_split(self.argv, *replace_at(self.streams, index, b"?" * len(self.streams[index])))
        for index, tag, payload in ((169, 0x11, b"?" + self.rows[169][2][1:]),
                                    (86, 0x11, self.archive), (169, 0x40, self.rows[169][2])):
            start = self.rows[index][0]
            candidate = self.dep[:start] + bytes((tag,)) + payload + self.dep[start + 1 + len(payload):]
            with self.assertRaisesRegex(Rejected, f"^unexpected dependency (payload|tag) at byte {start}$"):
                link_capture._read_split(self.argv, self.stderr, self.stdout, candidate)

    def test_join_checks_exact_shapes_types_and_offsets_before_consuming(self):
        offset, tag, path = self.rows[90]
        builtin = self.loaded[81]
        for bad in (HostileTuple(self.argv), list(self.argv)):
            self.assert_join_fails("split join argv must be an exact tuple", argv=bad)
        self.assert_join_fails("unexpected split join argv arity", argv=self.argv[:-1])
        self.assert_join_fails("split join argv words must be exact bytes",
                               argv=replace_at(self.argv, 8, HostileBytes(self.argv[8])))
        self.assert_join_fails("split join commands must be exact Commands", commands=Hostile())
        self.assert_join_fails("split join driver must be an exact tuple",
                               commands=replace(self.commands, driver=HostileTuple(self.commands.driver)))
        self.assert_join_fails("unexpected split join ld arity", commands=replace(self.commands, ld=()))
        self.assert_join_fails("split join ld words must be exact bytes",
                               commands=replace(self.commands, ld=replace_at(self.commands.ld, 91, Hostile())))
        self.assert_join_fails("unexpected split join rows shape", rows=self.rows[:-1])
        self.assert_join_fails("unexpected split join loads shape", loaded=HostileTuple(self.loaded))
        for bad in (HostileTuple(self.rows[90]), list(self.rows[90]), (offset, tag)):
            self.assert_join_fails("split join row must be an exact triple", rows=replace_at(self.rows, 90, bad))
        for bad in ((True, tag, path), (offset, True, path), (offset, tag, HostileBytes(path))):
            self.assert_join_fails("split join row fields must have exact types",
                                   rows=replace_at(self.rows, 90, bad))
        self.assert_join_fails("split join dependency offset mismatch",
                               rows=replace_at(self.rows, 90, (offset + 1, tag, path)))
        self.assert_join_fails("split join load must be exact Load", loaded=replace_at(self.loaded, 81, Hostile()))
        for bad in (replace(builtin, offset=True), replace(builtin, path=str(builtin.path)),
                    replace(builtin, member=HostileBytes(b"x"))):
            self.assert_join_fails("split join load fields must have exact types",
                                   loaded=replace_at(self.loaded, 81, bad))
        self.assert_join_fails("split join load offset mismatch",
                               loaded=replace_at(self.loaded, 81, replace(builtin, offset=builtin.offset + 1)))

    def test_direct_object_join_rejects_each_missing_builtin_and_duplicate(self):
        driver, ld = self.commands.driver, self.commands.ld
        builtin = self.rows[90][2]
        changed = builtin.replace(b"builtin", b"Builtin")
        for field, vector, index in (("driver", driver, 74), ("ld", ld, 91)):
            self.assert_join_fails("split join object operand mismatch",
                                   commands=replace(self.commands, **{field: replace_at(vector, index, changed)}))
        self.assert_join_fails("split join object operand mismatch",
                               commands=replace(self.commands, ld=(*ld[:19], ld[20], ld[19], *ld[21:])))
        self.assert_join_fails("split join object trace mismatch", loaded=self.change_load(81, path=Path(changed.decode())))
        self.assertEqual(len(self.rows[87][2]), len(builtin))
        self.assert_join_fails("split join object read mismatch", rows=self.change_row(90, payload=self.rows[87][2]))
        self.assert_join_fails("split join object trace mismatch", loaded=self.change_load(81, path=self.loaded[0].path))
        self.assert_join_fails("split join duplicate object operand", commands=replace(
            self.commands, driver=replace_at(driver, 74, driver[2]), ld=replace_at(ld, 91, ld[19])))

    def test_direct_join_consumes_stub_and_archive_reads_with_multiplicity(self):
        objc = self.rows[6][2]
        self.assert_join_fails("split join stub read multiplicity mismatch", rows=self.change_row(2, tag=0x11))
        self.assert_join_fails("split join stub read multiplicity mismatch",
                               rows=self.change_row(2, payload=objc))
        self.assert_join_fails("split join stub read multiplicity mismatch",
                               loaded=self.change_load(211, path=self.loaded[340].path))
        alias = str(self.loaded[211].path).replace("MacOSX27.3.sdk", "MacOSX.sdk")
        self.assert_join_fails("split join stub read multiplicity mismatch",
                               loaded=self.change_load(211, path=Path(alias)))
        for substituted in (self.rows[169][2], self.rows[-1][2], self.commands.ld[3]):
            self.assert_join_fails("split join stub read multiplicity mismatch",
                                   loaded=self.change_load(211, path=Path(substituted.decode("ascii"))))
        self.assert_join_fails("split join stub read multiplicity mismatch",
                               loaded=self.change_load(211, path=Path("/@(#)PROGRAM:ld PROJECT:ld-27200")))
        self.assert_join_fails("split join stub read multiplicity mismatch", loaded=self.change_load(
            369, path=self.loaded[377].path))
        self.assert_join_fails("split join archive read mismatch", rows=self.change_row(86, tag=0x11))
        self.assert_join_fails("split join archive read mismatch",
                               rows=self.change_row(169, tag=0x10, payload=self.archive))
        self.assert_join_fails("split join archive read mismatch", commands=replace(
            self.commands, ld=replace_at(self.commands.ld, 112, self.archive[:-1] + b"x")))
        self.assert_join_fails("split join unused dependency reads", rows=self.change_row(169, tag=0x10))
        self.assert_join_fails("split join output count mismatch", rows=self.change_row(169, tag=0x40))

    def test_direct_join_checks_members_and_both_embedded_stubs(self):
        self.assert_join_fails("split join archive member mismatch", loaded=self.change_load(82, member=None))
        self.assert_join_fails("split join archive member mismatch", loaded=self.change_load(82, member=b""))
        self.assert_join_fails("split join archive member mismatch",
                               loaded=self.change_load(82, path=self.loaded[0].path))
        self.assert_join_fails("split join duplicate archive member",
                               loaded=self.change_load(82, member=self.loaded[83].member))
        self.assert_join_fails("split join literal load mismatch",
                               loaded=self.change_load(82, member=b"trunctfbf2.c.x"))
        first, second = self.loaded[82:84]
        self.assertEqual(len(first.member), len(second.member))
        exchanged = (*self.loaded[:82], replace(first, member=second.member),
                     replace(second, member=first.member), *self.loaded[84:])
        self.assert_join_fails("split join literal load mismatch", loaded=exchanged)
        for index in (211, 340):
            left, right = self.loaded[index - 1:index + 1]
            moved = (*self.loaded[:index - 1], replace(right, offset=left.offset),
                     replace(left, offset=left.offset + len(str(right.path)) + 1), *self.loaded[index + 1:])
            self.assert_join_fails("split join archive member mismatch", loaded=moved)
            self.assert_join_fails("split join expected plain stub", loaded=self.change_load(index, member=b"x"))

    def test_direct_join_binds_output_and_dependency_at_each_position(self):
        for vector, indices, reason in (
            ("argv", (8,), "output mismatch"), ("argv", (12,), "dependency flag mismatch"),
            ("driver", (84, 85), "output mismatch"), ("driver", (95, 96), "dependency flag mismatch"),
            ("ld", (15, 16), "output mismatch"), ("ld", (104, 105, 106), "dependency flag mismatch"),
        ):
            words = self.argv if vector == "argv" else getattr(self.commands, vector)
            for index in indices:
                changed = replace_at(words, index, b"?" + words[index][1:])
                kwargs = ({"argv": changed} if vector == "argv"
                          else {"commands": replace(self.commands, **{vector: changed})})
                with self.subTest(vector=vector, index=index):
                    self.assert_join_fails(f"split join {reason}", **kwargs)
        self.assert_join_fails("split join output mismatch",
                               rows=self.change_row(459, payload=self.rows[459][2][:-1] + b"x"))
        self.assert_join_fails("split join output mismatch", rows=self.change_row(459, tag=0x11))

    def test_coordinated_mutations_reach_literal_checks_in_direct_join(self):
        builtin = self.rows[90][2]
        wrong = builtin.replace(b"builtin", b"Builtin")
        self.assert_join_fails(
            "split join literal command mismatch",
            commands=replace(self.commands, driver=replace_at(self.commands.driver, 74, wrong),
                             ld=replace_at(self.commands.ld, 91, wrong)),
            rows=self.change_row(90, payload=wrong),
            loaded=self.change_load(81, path=Path(wrong.decode("ascii"))),
        )
        binary = self.commands.ld[16]
        wrong_binary = binary[:-1] + b"x"
        self.assert_join_fails(
            "split join literal command mismatch",
            argv=replace_at(self.argv, 8, b"-out:" + wrong_binary),
            commands=replace(self.commands, driver=replace_at(self.commands.driver, 85, wrong_binary),
                             ld=replace_at(self.commands.ld, 16, wrong_binary)),
            rows=self.change_row(459, payload=wrong_binary),
        )
        dep = self.commands.ld[106]
        wrong_dep = dep[:-1] + b"x"
        self.assert_join_fails(
            "split join literal command mismatch",
            argv=replace_at(self.argv, 12, self.argv[12].replace(dep, wrong_dep)),
            commands=replace(self.commands, driver=replace_at(
                self.commands.driver, 96, self.commands.driver[96].replace(dep, wrong_dep)),
                ld=replace_at(self.commands.ld, 106, wrong_dep)),
        )
        self.assert_join_fails("split join literal dependency mismatch",
                               rows=self.change_row(169, payload=b"?" + self.rows[169][2][1:]))
        # Exchanging two two-read stub loads keeps all buckets exhausted.
        left, right = self.loaded[370:372]
        rhs_start = left.offset + len(str(right.path)) + 1
        reordered = (*self.loaded[:370], replace(right, offset=left.offset),
                     replace(left, offset=rhs_start), *self.loaded[372:])
        self.assert_join_fails("split join literal load mismatch", loaded=reordered)

    def test_coordinated_raw_output_dependency_and_object_changes_are_refused(self):
        for old, new, changes in (
            (self.commands.ld[16], self.commands.ld[16][:-1] + b"x", (1, 2, 0, 1)),
            (self.commands.ld[106], self.commands.ld[106][:-1] + b"x", (1, 2, 0, 0)),
            (self.rows[90][2], self.rows[90][2].replace(b"builtin", b"Builtin"), (0, 2, 1, 1)),
        ):
            with self.subTest(path=old):
                self.assertEqual(len(old), len(new))
                self.assertEqual((sum(word.count(old) for word in self.argv),
                                  *(stream.count(old) for stream in self.streams)), changes)
                argv = tuple(word.replace(old, new) for word in self.argv)
                streams = tuple(stream.replace(old, new) for stream in self.streams)
                error = "^unexpected command argv$" if changes[0] else "^unexpected command payload at byte 181$"
                with self.assertRaisesRegex(Rejected, error):
                    link_capture._read_split(argv, *streams)
                with self.assertRaisesRegex(Rejected, "^unexpected command payload at byte 181$"):
                    link_capture._read_commands(link_capture.Case.L, self.argv, streams[0])
                if changes[2]:
                    with self.assertRaisesRegex(Rejected, "^unexpected load payload at byte 13255$"):
                        link_capture._read_loads(streams[1])
                if changes[3]:
                    offset = 12212 if changes[2] else 55877
                    with self.assertRaisesRegex(Rejected, f"^unexpected dependency payload at byte {offset}$"):
                        link_capture._read_d(streams[2])


class OwnerCommandTests(unittest.TestCase):
    def test_owner_plan_matches_original_commands_in_both_policies(self):
        with tempfile.TemporaryDirectory(prefix="image-command-") as scratch:
            work = Path(scratch).resolve()
            run, mutations = work / "run", work / "mutations"
            compiler = work / "odin"
            compiler.write_bytes(b"inert compiler")
            compiler_pin = pin(compiler)
            probe_file = check.HERE / "probes.py"
            fixture = work / "fixture"
            fixture.write_bytes(check.probes.fixture((check.HERE / "replay_test.odin").read_text()))
            version = tomllib.loads((check.ROOT / "mise.toml").read_text())["tools"]["odin"]
            source = check.HERE / "main.odin"
            inputs = tuple(sorted((Input(compiler, compiler_pin["sha256"]), Input(source, pin(source)["sha256"])),
                                  key=lambda item: item.path))
            closure = {"source_files": {str(source): pin(source)["sha256"]}, "load_files": {}}
            roster = {"desktopimage": check.IMAGE_TESTS, "replay": schema.REPLAY_TESTS}
            inventory = check.expected_inventory()

            def old_factory(compiler, package, mode, target, slot, inputs):
                return original_build(check.ROOT, compiler, slot.binary.parent, mode, target, inputs)

            for release, modes in (("", ("none",)), ("1", (CHECKED, SPEED))):
                with self.subTest(release=release), patch.dict(os.environ, ODIN_CHECK_RELEASE=release):
                    review = {
                        "builds": {"compiler": compiler_pin, "toolchain": [compiler_pin],
                                   "compilerVersion": version, "byMode": {
                                       mode: {target: {"dependencies": closure} for target in TARGETS}
                                       for mode in modes}},
                        "rosters": {
                            "probeSource": pin(probe_file), "probeFixture": pin(fixture),
                            "byMode": dict.fromkeys(modes, roster),
                            "controls": [dict(zip(("name", "count", "exit", "site", "row", "field"), row,
                                                  strict=True)) for row in schema.CONTROLS],
                            "guards": [dict(zip(("effect", "observation", "afterFailure", "admit",
                                                "match", "claim"), row, strict=True)) for row in schema.GUARDS],
                        },
                        "diagnostic": {"refusal": dict.fromkeys(check.REFUSALS, "synthetic refusal")},
                    }
                    with patch.object(check, "build_command", side_effect=old_factory):
                        original = check.owner_plan(run, inventory, modes, review, mutations)
                    actual = check.owner_plan(run, inventory, modes, review, mutations)
                    self.assertEqual(actual, original)
                    self.assertEqual(tuple(cmd for cmd in actual.commands if "-build-" in cmd.label),
                                     tuple(original_build(check.ROOT, compiler, run / mode, mode, target, inputs)
                                           for mode in modes for target in TARGETS))
        path = str((check.HERE / "link_capture.py").relative_to(check.ROOT))
        self.assertEqual(check.BOUND_FILES.count(path), 1)


class ObservationTests(unittest.TestCase):
    def setUp(self):
        scratch = self.enterContext(tempfile.TemporaryDirectory(prefix="image-lookup-"))
        self.root = Path(scratch).resolve()
        self.sdk = self.root / "SDK.v1"
        self.lib = self.sdk / "usr" / "lib"
        self.lib.mkdir(parents=True)
        self.file = self.lib / "libSystem.tbd"
        self.file.write_bytes(b"synthetic stub")
        self.pin = Input(self.file, digest(b"synthetic stub"))

    def test_shared_target_and_raw_sdk_hops_hash_one_physical_pin(self):
        selected = self.root / "SDK"
        selected.symlink_to("./SDK.v1")
        alias = self.lib / "libm.tbd"
        alias.symlink_to(b"../lib/./libSystem.tbd")
        absolute = self.root / "absolute.tbd"
        absolute.symlink_to(self.file)
        raw = selected / "usr/lib/libm.tbd"
        with patch.object(link_capture, "file_mark", wraps=link_capture.file_mark) as mark:
            snapshot = link_capture.observe((self.pin, self.pin), (raw, absolute, self.file, selected))
        mark.assert_called_once_with(self.file, expected=self.pin.sha256)
        first, second, direct, sdk = snapshot.lookups
        self.assertEqual([entry.operand for entry in snapshot.lookups], [raw, absolute, self.file, selected])
        self.assertEqual([entry.physical for entry in (first, second, direct)], [self.file] * 3)
        self.assertEqual(first.hops, (
            link_capture.Hop(selected, check.identity(selected.lstat()), b"./SDK.v1"),
            link_capture.Hop(alias, check.identity(alias.lstat()), b"../lib/./libSystem.tbd"),
        ))
        self.assertEqual(second.hops[0].text, os.fsencode(self.file))
        self.assertFalse(direct.hops)
        self.assertEqual((sdk.physical, sdk.parent_id), (self.sdk, check.identity(self.sdk.stat())))
        self.assertEqual(first.parent, self.lib)
        self.assertEqual(first.parent_id, check.identity(self.lib.stat()))

    def test_missing_ancestor_and_absent_search_root_keep_entire_suffix(self):
        selected = self.root / "selected"
        selected.symlink_to(self.sdk)
        paths = (selected / "usr/lib/missing/libm.tbd", self.root / "opt/lib")
        before = link_capture.observe((), paths)
        first, second = before.lookups
        self.assertEqual((first.parent, first.missing_suffix, first.physical),
                         (self.lib, ("missing", "libm.tbd"), None))
        self.assertEqual(first.parent_id, check.identity(self.lib.stat()))
        self.assertEqual((second.parent, second.missing_suffix, second.physical),
                         (self.root, ("opt", "lib"), None))
        (self.root / "opt").mkdir()
        after = link_capture.observe((), paths)
        self.assertEqual(after.lookups[1].missing_suffix, ("lib",))
        self.assertNotEqual(before, after)
        (self.lib / "missing").mkdir()
        (self.lib / "missing/libm.tbd").write_bytes(b"unreviewed")
        with self.assertRaisesRegex(Rejected, "unreviewed or changed lookup file"):
            link_capture.observe((), paths)

    def test_dangling_cycles_and_nonterminal_files_are_not_missing(self):
        dangling, loop, second, trailing = (self.root / name for name in ("dangling", "loop", "second", "trailing"))
        dangling.symlink_to("unavailable/SDK")
        loop.symlink_to(second)
        second.symlink_to(loop)
        trailing.symlink_to(os.fsencode(self.file) + b"/")
        for path, reason in ((dangling, "dangling"), (dangling / "lib", "dangling"),
                             (loop, "cycle"), (self.file / "child", "non-directory"),
                             (trailing, "non-directory")):
            with self.subTest(path=path), self.assertRaisesRegex(Rejected, reason):
                link_capture.observe((self.pin,), (path,))

    def test_darwin_link_limit_and_first_over(self):
        links = [self.root / f"link-{index}" for index in range(33)]
        for source, target in zip(links, (*links[1:], self.file), strict=True):
            source.symlink_to(target)
        observation = link_capture.observe((self.pin,), (links[1],)).lookups[0]
        self.assertEqual([hop.path for hop in observation.hops], links[1:])
        self.assertEqual(observation.physical, self.file)
        with self.assertRaisesRegex(Rejected, f"lookup link limit exceeded: {links[-1]}"):
            link_capture.observe((self.pin,), (links[0],))

    def test_darwin_link_limit_counts_each_repeated_expansion(self):
        alias = self.root / "again"
        alias.symlink_to(".")
        suffix = self.file.relative_to(self.root)
        at_limit = self.root.joinpath(*([alias.name] * 32), suffix)
        over_limit = alias / at_limit.relative_to(self.root)
        observation = link_capture.observe((self.pin,), (at_limit,)).lookups[0]
        self.assertEqual([hop.path for hop in observation.hops], [alias] * 32)
        self.assertEqual(observation.physical, self.file)
        with self.assertRaisesRegex(Rejected, "lookup link limit exceeded"):
            link_capture.observe((self.pin,), (over_limit,))

    def test_denied_and_enotdir_stat_are_not_missing(self):
        path = self.lib / "unreadable"
        named_id = link_capture._named_id
        for code in (EACCES, ENOTDIR):
            def failed_stat(candidate, parent):
                if candidate == path:
                    raise OSError(code, "synthetic failed stat")
                return named_id(candidate, parent)

            with self.subTest(code=code), patch.object(link_capture, "_named_id", side_effect=failed_stat), \
                 self.assertRaisesRegex(Rejected, "synthetic failed stat"):
                link_capture.observe((), (path,))

    def test_changed_readlink_is_refused_between_equal_stat_checks(self):
        alias = self.root / "alias"
        alias.symlink_to(self.sdk)
        alternate = self.root / "replacement"
        alternate.symlink_to(self.sdk)
        readlink = os.readlink

        def replace_after_read(name, *, dir_fd=None):
            raw = readlink(name, dir_fd=dir_fd)
            if name == b"alias":
                alternate.replace(alias)
            return raw

        with patch.object(os, "readlink", side_effect=replace_after_read), \
             self.assertRaisesRegex(Rejected, "lookup link changed"):
            link_capture.observe((), (alias,))

    def test_lookup_refuses_when_the_first_missing_component_appears_during_sampling(self):
        parent = self.lib / "new"
        path = parent / "libm.tbd"
        lookup = link_capture._lookup

        def appearance(operand):
            observation = lookup(operand)
            if not parent.exists():
                parent.mkdir()
            return observation

        with patch.object(link_capture, "_lookup", side_effect=appearance), \
             self.assertRaisesRegex(Rejected, "lookup changed during observation"):
            link_capture.observe((), (path,))

    def test_same_byte_replacement_or_new_link_during_observation_refuses(self):
        replacement = self.lib / "replacement"
        replacement.write_bytes(self.file.read_bytes())
        mark_file = link_capture.file_mark
        for action in (lambda: replacement.replace(self.file), lambda: os.link(self.file, replacement)):
            def change_after_hash(*args, **kwargs):
                mark = mark_file(*args, **kwargs)
                action()
                return mark

            with patch.object(link_capture, "file_mark", side_effect=change_after_hash), \
                 self.assertRaisesRegex(Rejected, "lookup pin changed"):
                link_capture.observe((self.pin,), ())
        with self.assertRaisesRegex(Rejected, "invalid evidence file"):
            link_capture.observe((self.pin, Input(replacement, self.pin.sha256)), ())

    def test_pin_cannot_use_an_alias_or_conflict_with_another_digest(self):
        alias = self.root / "alias"
        alias.symlink_to(self.file)
        with self.assertRaisesRegex(Rejected, "canonical absolute operand"):
            link_capture.observe((Input(alias, self.pin.sha256),), (alias,))
        with self.assertRaisesRegex(Rejected, "conflicting lookup pins"):
            link_capture.observe((self.pin, Input(self.file, "0" * 64)), ())


class CaptureTests(unittest.TestCase):
    def setUp(self):
        scratch = self.enterContext(tempfile.TemporaryDirectory(prefix="image-link-"))
        self.work = Path(scratch).resolve()
        self.checkout = self.work / "checkout"
        self.here = self.checkout / TARGETS["replay"][0]
        self.here.mkdir(parents=True)
        (self.checkout / TARGETS["desktopimageTests"][0]).mkdir(parents=True)
        self.managed = self.checkout / ".raven"
        check.dispatch._mkdir(self.managed)
        self.compiler, self.linker = self.work / "odin", self.work / "ld"
        for path in (self.compiler, self.linker):
            path.write_bytes(b"inert tool")
            path.chmod(0o700)
        self.count = 0
        self.dirty = False
        self.enterContext(patch.multiple(check, ROOT=self.checkout, HERE=self.here, git=self.git))
        self.popen = self.enterContext(patch.object(subprocess, "Popen", side_effect=self.child))
        self.kill = self.enterContext(patch.object(os, "killpg"))
        self.enterContext(patch.dict(os.environ, ODIN_CHECK_RELEASE=""))
        self.expected_modes = ["none"]
        self.new_capture()

    def new_capture(self, *, mode="none", target="replay", fault=None):
        self.count += 1
        self.run = self.managed / f"run-{self.count}"
        self.mutations = self.work / f"mutations-{self.count}"
        check.dispatch._mkdir(self.mutations)
        self.mode, self.target, self.fault = mode, target, fault
        self.folder = self.run / mode / "logs/link-capture"
        self.manifest = self.folder / "link-diagnostic.json"
        self.slot = self.run / mode / "slots" / target
        self.popen.reset_mock()
        self.kill.reset_mock()

    def git(self, checkout, *args):
        self.assertEqual(checkout, self.checkout)
        return {
            ("rev-parse", "--show-toplevel"): os.fsencode(self.checkout) + b"\n",
            ("rev-parse", "HEAD"): REVISION.encode() + b"\n",
            ("status", "--porcelain", "--untracked-files=all"): b" M dirty\n" if self.dirty else b"",
            ("ls-tree", "-z", REVISION, "--", "vendor/raven"):
                f"160000 commit {RAVEN}\tvendor/raven\0".encode(),
            ("ls-tree", "-rz", "--name-only", REVISION, "--", schema.IMAGE_PACKAGE[1:],
             schema.REPLAY_PACKAGE[1:]): b"",
        }[args]

    def args(self):
        return (self.run, REVISION, self.mode, self.target, self.compiler, (self.linker,),
                self.mutations, b"synthetic fixture\n")

    def capture(self):
        # This is the real foreground protocol. Popen and group signals are
        # intercepted for the entire test, including unexpected paths.
        def foreground(command, folder):
            outcome = check.dispatch._foreground(command, folder)
            if self.fault == "changed-log":
                (folder / "child.log").write_bytes(LOG + b"extra log\n")
            return outcome

        return check._collect(*self.args(), foreground=foreground)

    def child(self, argv, *, cwd, env, stdin, stdout, stderr, process_group):
        dep = self.slot / "link.d"
        expected = original_build(self.checkout, self.compiler, self.run / self.mode, self.mode, self.target, ())
        extra = ("-show-system-calls", f"-extra-linker-flags:-v -Wl,-t,-dependency_info,{dep}")
        expected_env = dict(expected.env) | dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(self.slot))
        self.assertEqual((argv, cwd, env, stdin, stderr, process_group),
                         ((*expected.argv, *extra), self.checkout, expected_env,
                          subprocess.DEVNULL, subprocess.STDOUT, 0))
        self.assertEqual(sorted(self.slot.iterdir()), [])
        self.assertEqual(self.slot.stat().st_mode & 0o777, 0o700)
        request = json.loads((self.folder / "request.json").read_bytes())
        self.assertFalse(request["accepted"])
        self.assertEqual((request["revision"], request["raven"]), (REVISION, RAVEN))
        self.assertEqual(request["modes"], self.expected_modes)
        self.assertEqual(request["slotBefore"]["entries"], [])
        self.assertEqual(request["absentOutputs"], [str(path) for path in (*expected.outputs, dep)])
        command = asdict(expected) | {"argv": argv, "env": tuple(expected_env.items()),
                                      "outputs": (*expected.outputs, dep)}
        self.assertEqual(request["command"], check.evidence_value(command))
        self.assertEqual(request["toolsObserved"], [
            {"path": str(path), "length": len(b"inert tool"), "sha256": digest(b"inert tool"),
             "identity": list(check.identity(path.stat()))} for path in (self.compiler, self.linker)
        ])
        self.assertEqual(request["toolIdentitiesBefore"], [
            {"path": str(path), "identity": list(check.identity(path.stat()))}
            for path in (self.compiler, self.linker)
        ])
        mode_path = self.run / self.mode
        self.assertEqual(request["modeBefore"]["entries"], [
            {"path": str(mode_path / name), "identity": list(check.identity((mode_path / name).lstat())),
             "expected": True}
            for name in ("home", "home/cache", "home/config", "home/data", "home/state", "logs", "slots", "tmp")
        ])
        self.assertEqual((self.mutations / self.mode / "fixture.itf.json").read_bytes(), b"synthetic fixture\n")
        self.assertFalse(self.manifest.exists())
        if self.fault == "spawn-error":
            raise OSError("synthetic spawn failure")

        log = b"x" * (check.LOG_LIMIT + 1) if self.fault == "large-log" else LOG
        stdout.write(log)
        binary, graph = expected.outputs
        for name, path, data in (("binary", binary, b"inert binary"), ("graph", graph, GRAPH), ("dep", dep, DEP)):
            if self.fault == f"missing-{name}":
                continue
            if self.fault == f"empty-{name}":
                data = b""
            elif self.fault == f"large-{name}":
                data = b"x" * (check.LOG_LIMIT + 1)
            elif self.fault == "bad-graph" and name == "graph":
                data = b'{"source_files":[],"source_files":[],"load_files":[]}\n'
            path.write_bytes(data)
        if binary.exists():
            binary.chmod(0o700)
        if self.fault in ("retained", "deleted", "empty-object-dir", "two-object-dirs"):
            objects = self.slot / "odin-Ab12"
            objects.mkdir()
            obj = objects / "runtime-name$1.o"
            obj.write_bytes(b"inert object")
            if self.fault in ("deleted", "empty-object-dir"):
                obj.unlink()
            if self.fault == "deleted":
                objects.rmdir()
            if self.fault == "two-object-dirs":
                (self.slot / "odin-De34").mkdir()
        if self.fault == "unreviewed":
            (self.slot / "unexpected").write_bytes(b"unreviewed leftover")
        if self.fault == "unreviewed-mode":
            (binary.parent / "leftover.o").write_bytes(b"unreviewed mode leftover")
        if self.fault == "unreviewed-private":
            for name in ("home/cache/store/leftover", "tmp/work/nested/leftover"):
                leftover = binary.parent / name
                leftover.parent.mkdir(parents=True)
                leftover.write_bytes(b"unreviewed private leftover")
        if self.fault == "unsafe-private":
            cache = binary.parent / "home/cache"
            outside = self.work / "outside"
            outside.mkdir()
            (outside / "sentinel").write_bytes(b"outside the capture")
            cache.rmdir()
            cache.symlink_to(outside, target_is_directory=True)
            tmp = binary.parent / "tmp"
            (tmp / "loop").symlink_to(tmp, target_is_directory=True)
            (tmp / "dangling").symlink_to("absent")
            os.mkfifo(tmp / "pipe")
        if self.fault == "symlink":
            (self.slot / "unexpected").symlink_to(self.compiler)
        if self.fault == "hardlink":
            os.link(dep, self.slot / "unexpected")
        if self.fault == "fifo":
            os.mkfifo(self.slot / "unexpected")
        if self.fault in ("changed-request", "changed-tool"):
            original = self.folder / "request.json" if self.fault == "changed-request" else self.linker
            replacement = self.work / "replacement"
            replacement.write_bytes(original.read_bytes())
            replacement.chmod(original.stat().st_mode & 0o777)
            replacement.replace(original)
        if self.fault == "linked-tool":
            os.link(self.linker, self.work / "linked-tool")
        if self.fault == "dirty-child":
            self.dirty = True
        if self.fault == "changed-slot":
            parked = self.work / "parked-slot"
            self.slot.rename(parked)
            self.slot.mkdir(mode=0o700)
            (parked / dep.name).rename(dep)
        return SyntheticChild(self.fault)

    def evidence(self, status, code, *, success, log_complete=True):
        report = json.loads(self.manifest.read_bytes())
        self.assertEqual((report["accepted"], report["result"], report["exit"]),
                         (False, "complete" if success else "failed", code))
        outcome = json.loads((self.folder / "outcome.json").read_bytes())
        self.assertEqual((outcome["state"], outcome["exit"]), (status, code))
        self.assertEqual(report["outcome"], outcome)
        self.assertEqual(report["logComplete"], log_complete)
        for key in ("request", "log", "outcomeFile"):
            entry = report[key]
            raw = Path(entry["path"]).read_bytes()
            self.assertEqual((entry["length"], entry["sha256"]), (len(raw), digest(raw)))
        if self.fault == "large-log":
            self.assertEqual(Path(report["log"]["path"]).read_bytes(), b"x" * (check.LOG_LIMIT + 1))
        elif self.fault == "spawn-error":
            self.assertEqual(Path(report["log"]["path"]).read_bytes(), b"\nsynthetic spawn failure\n")
        elif self.fault == "sigterm":
            self.assertEqual(Path(report["log"]["path"]).read_bytes(),
                             LOG + f"\nreceived signal {signal.SIGTERM}\n".encode())
        elif self.fault == "changed-log":
            self.assertEqual(Path(report["log"]["path"]).read_bytes(), LOG + b"extra log\n")
        else:
            self.assertEqual(Path(report["log"]["path"]).read_bytes(), LOG)
        self.assertEqual(report["slotAfter"]["path"], str(self.slot))
        for entry in report["products"].values():
            if entry is not None:
                path = Path(entry["path"])
                raw = path.read_bytes()
                self.assertEqual((entry["length"], entry["sha256"]), (len(raw), digest(raw)))
                self.assertEqual(entry["identity"], list(check.identity(path.stat())))
        self.popen.assert_called_once()
        return report

    def test_public_entry_refuses_before_any_work_and_cli_has_no_route(self):
        with patch.object(check, "_collect", side_effect=AssertionError("opened collector")):
            with self.assertRaisesRegex(Rejected, "no authorized launch"):
                check.collect(*self.args())
            stderr = StringIO()
            with patch.object(sys, "argv", ["check.py", "--collect"]), redirect_stderr(stderr), \
                 self.assertRaises(SystemExit) as error:
                check.main()
            self.assertEqual(error.exception.code, 2)
            self.assertIn("unrecognized arguments: --collect", stderr.getvalue())
        self.popen.assert_not_called()
        self.assertFalse(self.run.exists())

    def test_refuses_invalid_capture_before_launch(self):
        with self.assertRaisesRegex(Rejected, "clean"):
            self.dirty = True
            self.capture()
        self.dirty = False
        for mode in ("unknown", SPEED):
            self.new_capture(mode=mode)
            with self.assertRaisesRegex(Rejected, "unknown capture mode"):
                self.capture()
        self.new_capture(target="../other")
        with self.assertRaisesRegex(Rejected, "unknown image build target"):
            self.capture()
        self.new_capture()
        self.run = self.managed / "bad, slot"
        with self.assertRaisesRegex(Rejected, "unsafe capture slot"):
            self.capture()
        self.new_capture()
        self.run.symlink_to(self.mutations, target_is_directory=True)
        with self.assertRaisesRegex(Rejected, "canonical absolute operand"):
            self.capture()
        self.new_capture()
        self.slot.mkdir(parents=True)
        with self.assertRaisesRegex(Rejected, "existing capture slot"):
            self.capture()
        self.new_capture()
        self.slot.parent.mkdir(parents=True)
        existing = self.run / self.mode / "desktop-image-replay"
        existing.write_bytes(b"existing")
        with self.assertRaisesRegex(Rejected, "existing capture output"):
            self.capture()
        self.assertEqual(existing.read_bytes(), b"existing")
        self.new_capture()
        self.run.mkdir()
        with self.assertRaisesRegex(Rejected, "existing capture run"):
            self.capture()
        self.popen.assert_not_called()

    def test_arbitrary_capture_flags_refuse(self):
        package, slot = check._build_slot(self.run / "none", self.target, capture=True)
        extra = (*link_capture.capture_flags(slot), "-unreviewed-capture-flag")
        with self.assertRaisesRegex(Rejected, "unexpected capture flags"):
            check.build_command(self.compiler, package, "none", self.target, slot, (), extra)
        self.popen.assert_not_called()

    def test_default_policy_accepts_empty_temporary_object_directory(self):
        self.new_capture(fault="empty-object-dir")
        self.assertEqual(self.capture(), self.manifest)
        report = self.evidence("exited", 0, success=True)
        self.assertEqual(report["issues"], [])
        entries = report["slotAfter"]["entries"]
        self.assertEqual([(Path(entry["path"]).name, entry["kind"], entry["expected"])
                          for entry in entries], [("link.d", "file", True), ("odin-Ab12", "directory", True)])

    def test_success_all_targets_and_modes_and_raw_retention(self):
        with patch.dict(os.environ, ODIN_CHECK_RELEASE="1"):
            self.expected_modes = [CHECKED, SPEED]
            for mode in (CHECKED, SPEED):
                for target, fault in zip(TARGETS, (None, "retained", "deleted"), strict=True):
                    with self.subTest(mode=mode, target=target):
                        self.new_capture(mode=mode, target=target, fault=fault)
                        self.assertEqual(self.capture(), self.manifest)
                        report = self.evidence("exited", 0, success=True)
                        self.assertEqual(report["issues"], [])
                        entries = report["slotAfter"]["entries"]
                        self.assertEqual([Path(entry["path"]).relative_to(self.slot).as_posix()
                                          for entry in entries],
                                         ["link.d", "odin-Ab12", "odin-Ab12/runtime-name$1.o"]
                                         if fault == "retained" else ["link.d"])
                        if fault == "retained":
                            self.assertEqual(entries[-1]["sha256"], digest(b"inert object"))
                            self.assertTrue(entries[-1]["expected"])
                        self.assertEqual((self.slot / "link.d").read_bytes(), DEP)
                        self.kill.assert_not_called()
                        with self.assertRaisesRegex(Rejected, "existing capture output"):
                            self.capture()
                        self.popen.assert_called_once()

    def test_nonzero_timeout_and_interruption_keep_numeric_exit_and_evidence(self):
        for fault, state, code in (("nonzero", "exited", 17), ("timeout", "timeout", -signal.SIGKILL),
                                   ("interrupted", "interrupted", -signal.SIGKILL),
                                   ("sigterm", "interrupted", -signal.SIGKILL)):
            with self.subTest(fault=fault):
                self.new_capture(fault=fault)
                prior = signal.getsignal(signal.SIGTERM)
                with self.assertRaisesRegex(Rejected, "evidence:"):
                    self.capture()
                self.assertEqual(signal.getsignal(signal.SIGTERM), prior)
                report = self.evidence(state, code, success=False)
                self.assertIn("failure" if fault != "nonzero" else "issues", report)
                if fault == "nonzero":
                    self.kill.assert_not_called()
                else:
                    self.kill.assert_called_once_with(SyntheticChild.pid, signal.SIGKILL)

    def test_hardlinked_tools_leave_all_identities_before_refusing(self):
        os.link(self.compiler, self.work / "shared-odin")
        with self.assertRaisesRegex(Rejected, "invalid evidence file"):
            self.capture()
        self.popen.assert_not_called()
        report = json.loads(self.manifest.read_bytes())
        self.assertEqual((report["accepted"], report["result"], report["exit"]), (False, "failed", None))
        self.assertEqual(report["toolIdentitiesBefore"], [
            {"path": str(path), "identity": list(check.identity(path.lstat()))}
            for path in (self.compiler, self.linker)
        ])
        self.assertEqual([entry["identity"][3] for entry in report["toolIdentitiesBefore"]], [2, 1])
        self.assertFalse((self.folder / "child.log").exists())

    def test_distinct_tool_paths_with_shared_identity_refuse_before_child(self):
        shim = self.work / "shim"
        os.link(self.linker, shim)
        run, revision, mode, target, compiler, _, mutations, fixture = self.args()
        with self.assertRaisesRegex(Rejected, "reused tool identity"):
            check._collect(run, revision, mode, target, compiler, (self.linker, shim), mutations, fixture,
                           foreground=check.dispatch._foreground)
        self.popen.assert_not_called()
        report = json.loads(self.manifest.read_bytes())
        self.assertFalse(report["accepted"])
        _, linker, shim_entry = report["toolIdentitiesBefore"]
        self.assertEqual(linker["identity"], shim_entry["identity"])
        self.assertEqual(shim_entry["identity"][3], 2)

    def test_changes_during_child_keep_failed_evidence(self):
        controls = {
            "changed-request": "capture request changed during launch",
            "changed-tool": "observed capture tools changed",
            "linked-tool": "invalid evidence file in capture tools",
            "changed-log": "capture log differs from foreground outcome",
            "dirty-child": "clean",
            "changed-slot": "capture slot identity changed",
        }
        for fault, reason in controls.items():
            with self.subTest(fault=fault):
                self.new_capture(fault=fault)
                with self.assertRaisesRegex(Rejected, reason):
                    self.capture()
                report = self.evidence("exited", 0, success=False, log_complete=fault != "changed-log")
                self.assertTrue(any(reason in message for message in [report.get("failure", ""), *report["issues"]]))
                if fault == "changed-request":
                    self.assertNotEqual(report["request"]["identity"],
                                        list(check.identity((self.folder / "request.json").stat())))
                if fault in ("changed-tool", "linked-tool"):
                    before, after = (report[f"toolIdentities{when}"][1]["identity"] for when in ("Before", "After"))
                    self.assertNotEqual(before[:2] if fault == "changed-tool" else before[3],
                                        after[:2] if fault == "changed-tool" else after[3])
                if fault == "linked-tool":
                    (self.work / "linked-tool").unlink()
                self.dirty = False

    def test_private_leftovers_are_recorded_and_refused_before_child(self):
        prepare = check.prepare_mode

        def with_leftovers(*args):
            result = prepare(*args)
            leftover = self.run / self.mode / "home/cache/preexisting"
            leftover.write_bytes(b"unexpected before launch")
            return result

        with patch.object(check, "prepare_mode", side_effect=with_leftovers), \
             self.assertRaisesRegex(Rejected, "unexpected capture mode inventory"):
            self.capture()
        self.popen.assert_not_called()
        report = json.loads(self.manifest.read_bytes())
        entries = self.assert_unreviewed_private_entries(report, "modeBefore", ("home/cache/preexisting",))
        self.assertIn("home/cache", entries)
        self.assertEqual((report["accepted"], report["result"], report["exit"]), (False, "failed", None))
        self.assertNotIn("modeAfter", report)

    def assert_unreviewed_private_entries(self, report, snapshot, names):
        mode = self.run / self.mode
        entries = {Path(entry["path"]).relative_to(mode).as_posix(): entry
                   for entry in report[snapshot]["entries"]}
        self.assertEqual([name for name, entry in entries.items() if not entry["expected"]], list(names))
        for name in names:
            path = mode / name
            self.assertEqual(entries[name]["identity"], list(check.identity(path.lstat())))
            self.assertIn(f"unreviewed capture mode entry: {path}", report["issues"])
        return entries

    def test_nested_home_and_tmp_leftovers_are_all_recorded_and_refused(self):
        self.new_capture(fault="unreviewed-private")
        with self.assertRaisesRegex(Rejected, "unreviewed capture mode entry"):
            self.capture()
        report = self.evidence("exited", 0, success=False)
        before = self.assert_unreviewed_private_entries(report, "modeBefore", ())
        after = self.assert_unreviewed_private_entries(report, "modeAfter", (
            "home/cache/store", "home/cache/store/leftover", "tmp/work", "tmp/work/nested",
            "tmp/work/nested/leftover",
        ))
        request = json.loads((self.folder / "request.json").read_bytes())
        self.assertEqual(report["modeBefore"], request["modeBefore"])
        for parent in ("home/cache", "tmp"):
            self.assertEqual(before[parent]["identity"][:3], after[parent]["identity"][:3])
        for name in ("home/cache/store/leftover", "tmp/work/nested/leftover"):
            self.assertEqual((self.run / self.mode / name).read_bytes(), b"unreviewed private leftover")

    def test_private_inventory_does_not_follow_links_or_open_special_files(self):
        self.new_capture(fault="unsafe-private")
        with self.assertRaisesRegex(Rejected, "unreviewed capture mode entry"):
            self.capture()
        report = self.evidence("exited", 0, success=False)
        before = self.assert_unreviewed_private_entries(report, "modeBefore", ())
        after = self.assert_unreviewed_private_entries(
            report, "modeAfter", ("home/cache", "tmp/dangling", "tmp/loop", "tmp/pipe"),
        )
        self.assertNotEqual(before["home/cache"]["identity"], after["home/cache"]["identity"])
        self.assertIn("capture mode directory identity changed", report["issues"])
        self.assertFalse(any(name.startswith(("home/cache/", "tmp/loop/")) for name in after))

    def test_spawn_error_has_log_and_outcome_without_an_invented_exit(self):
        self.new_capture(fault="spawn-error")
        with self.assertRaisesRegex(Rejected, "evidence:"):
            self.capture()
        report = self.evidence("interrupted", None, success=False)
        self.assertEqual(report["products"], dict.fromkeys(("binary", "graph", "dependencyInfo")))
        self.kill.assert_not_called()

    def test_rejected_files_leave_all_available_products_and_raw_slot_entries(self):
        controls = {
            "unreviewed": "unreviewed capture slot entry",
            "unreviewed-mode": "unreviewed capture mode entry",
            "two-object-dirs": "multiple temporary object directories",
            "symlink": "unsafe capture slot entry",
            "hardlink": "invalid evidence file",
            "fifo": "unsafe capture slot entry",
            "bad-graph": "duplicate",
            **{f"missing-{name}": "invalid capture file" for name in ("binary", "graph", "dep")},
            **{f"empty-{name}": "empty capture file" for name in ("binary", "graph", "dep")},
            **{f"large-{name}": "oversized capture file" for name in ("log", "graph", "dep")},
        }
        for fault, issue in controls.items():
            with self.subTest(fault=fault):
                self.new_capture(fault=fault)
                with self.assertRaisesRegex(Rejected, "evidence:"):
                    self.capture()
                report = self.evidence("exited", 0, success=False)
                self.assertTrue(any(issue in item for item in report["issues"]), report)
                if fault == "unreviewed":
                    entry = report["slotAfter"]["entries"][-1]
                    self.assertFalse(entry["expected"])
                    self.assertEqual(entry["sha256"], digest(b"unreviewed leftover"))
                if fault == "unreviewed-mode":
                    leftover = self.run / self.mode / "leftover.o"
                    self.assertNotIn(str(leftover), {entry["path"] for entry in report["modeBefore"]["entries"]})
                    entry = next(entry for entry in report["modeAfter"]["entries"] if entry["path"] == str(leftover))
                    self.assertFalse(entry["expected"])
                    self.assertEqual(entry["identity"], list(check.identity(leftover.lstat())))
                    self.assertEqual(leftover.read_bytes(), b"unreviewed mode leftover")
                if fault.startswith("large-") and fault != "large-log":
                    name = "dependencyInfo" if fault == "large-dep" else "graph"
                    self.assertEqual(report["products"][name]["length"], check.LOG_LIMIT + 1)


class SyntheticChild:
    pid = 98765

    def __init__(self, fault):
        self.fault = fault

    def wait(self, timeout=None):
        if timeout is None:
            return -signal.SIGKILL
        if timeout != 180:
            raise AssertionError(f"wrong child timeout: {timeout}")
        if self.fault == "interrupted":
            raise KeyboardInterrupt
        if self.fault == "sigterm":
            handler = signal.getsignal(signal.SIGTERM)
            if not callable(handler):
                raise AssertionError("collector did not install a SIGTERM handler")
            handler(signal.SIGTERM, None)
        if self.fault == "timeout":
            raise subprocess.TimeoutExpired("synthetic", timeout)
        return 17 if self.fault == "nonzero" else 0


if __name__ == "__main__":
    unittest.main()
