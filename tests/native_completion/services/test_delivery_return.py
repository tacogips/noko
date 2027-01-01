"""Independent offline vectors for both private return edges."""

from dataclasses import FrozenInstanceError, fields, replace
from hashlib import sha256
from io import BytesIO
import json
import os
from pathlib import Path
import struct
import sys
import unittest
from unittest.mock import patch

SERVICES = Path(__file__).resolve().parent
sys.path[:0] = [str(SERVICES), str(SERVICES.parents[2] / "odin/cmd/noko-desktop-delivery")]

import delivery_anchors as anchors
import delivery_readback as reader
import delivery_return as codec
import test_delivery_readback as vectors


UID = os.geteuid()
WORKSPACE_ID = bytes.fromhex("00000000000000130000000000000064")
SOURCE_ID = bytes.fromhex("00000000000000130000000000000065")
TOOLCHAIN_ID = bytes.fromhex("00000000000000130000000000000066")
COMMAND_IDENTITY = (-1, 301, 0o100755, UID, 20, 1, 23, -(2**63), 2**64 - 1, 0)
SCRIPT_IDENTITY = (19, 305, 0o100700, UID, 20, 1, 97, 913, 217, 0)
DEPENDENCIES = (b"\x11" * 32, b"\x22" * 32, b"\x33" * 32, b"\x44" * 32)
SIDECARS = (b"\xa1" * 32, b"\xb2" * 32)
SENTINEL = "private-return-input-sentinel"


def packed_image(path, words, pin):
    # Independently pack each signed 128-bit slot as two 64-bit limbs.
    return (struct.pack(">H", len(path)) + path
            + b"".join(struct.pack(">qQ", -1 if word < 0 else 0, word & 0xffffffffffffffff)
                       for word in words)
            + pin)


def golden(workspace=b"/w", toolchain=b"/t/\xff", command=b"/c", script=b"/s",
           *, parent=900, icon_length=151):
    """Hand-pack payloads and expected fields without using codec internals."""
    source_tool = SOURCE_ID + TOOLCHAIN_ID
    workspace_wire = struct.pack(">H", len(workspace)) + workspace
    tool_wire = struct.pack(">H", len(toolchain)) + toolchain
    payload = (
        workspace_wire + WORKSPACE_ID + source_tool + tool_wire + b"\x4d" * 32
        + packed_image(command, COMMAND_IDENTITY, b"\xc3" * 32)
        + packed_image(script, SCRIPT_IDENTITY, b"\xd4" * 32)
        + struct.pack(">II", parent, parent) + b"".join(DEPENDENCIES)
        + struct.pack(">I", icon_length) + b"\xfe" * 32 + b"".join(SIDECARS)
    )
    tail = source_tool + tool_wire + struct.pack(">I", parent)
    roots = anchors.Roots(workspace, WORKSPACE_ID, SOURCE_ID, TOOLCHAIN_ID, toolchain, b"\x4d" * 32)
    local = anchors.Local(roots, anchors.Image(command, COMMAND_IDENTITY, b"\xc3" * 32),
                          anchors.Image(script, SCRIPT_IDENTITY, b"\xd4" * 32),
                          parent, parent, DEPENDENCIES, icon_length, b"\xfe" * 32)
    return payload, tail, codec.Returned(codec.Measured(local, SIDECARS),
                                         anchors.Exported(SOURCE_ID, TOOLCHAIN_ID, toolchain, parent))


def candidate(approval, value, log_pin):
    return anchors.encode_candidate(approval, value.exported, value.measured.local,
                                    sidecars=value.measured.sidecars, log_sha256=log_pin)


def checked_pair(trusted):
    pairs = [vectors.vectors(index, trusted) for index in (1, 2)]
    sidecars = [vectors.SIDECAR + vectors.wire(sidecar) for _, sidecar in pairs]
    observations = [vectors.OBSERVATION + vectors.wire(row) for row, _ in pairs]
    log = b"synthetic input\n" + b"".join(sidecars + observations) + b"synthetic cleanup\n"
    return log, tuple(sha256(line).digest() for line in sidecars)


def readback(raw, log):
    # Exercise the unchanged reader's parse and full record comparison in memory.
    trusted = reader._read_anchors(BytesIO(raw), len(raw))
    reader._scan(BytesIO(log), trusted, len(log))


class DeliveryReturnTest(unittest.TestCase):
    def setUp(self):
        payload, tail, self.value = golden()
        self.delivery = b"NKPR\x01\x01\x02\xce" + payload
        self.export = b"NKPR\x01\x02\x02\xf8" + payload + tail

    def refused(self, operation, value):
        with self.assertRaises(codec.ReturnRefused) as caught:
            operation(value)
        failure = caught.exception
        self.assertEqual(failure.args, ("Private delivery return refused.",))
        self.assertIsNone(failure.__cause__)
        self.assertIsNone(failure.__context__)

    def assert_wire(self, delivery, export, expected):
        self.assertEqual(codec.encode_delivery(expected.measured), delivery)
        self.assertEqual(codec.encode_export(expected), export)
        measured = codec.decode_delivery(delivery)
        returned = codec.decode_export(export)
        self.assertIs(type(measured), codec.Measured)
        self.assertIs(type(returned), codec.Returned)
        self.assertIs(type(returned.measured.local.roots), anchors.Roots)
        self.assertIs(type(returned.measured.local.command), anchors.Image)
        self.assertIs(type(returned.exported), anchors.Exported)
        self.assertEqual(measured, expected.measured)
        self.assertEqual(returned, expected)
        self.assertEqual(codec.encode_delivery(measured), delivery)
        self.assertEqual(codec.encode_export(returned), export)
        self.assertEqual(export.count(b"NKPR"), 1)

    def test_goldens_use_raw_paths_and_signed_wide_identities(self):
        self.assertEqual((len(self.delivery), len(self.export)), (726, 768))
        self.assert_wire(self.delivery, self.export, self.value)
        self.assertEqual(codec.decode_delivery(self.delivery).local.command.identity[7:9],
                         (-(2**63), 2**64 - 1))
        self.assertEqual(codec.decode_delivery(self.delivery).local.roots.toolchain_path, b"/t/\xff")

    def test_exact_minimum_and_maximum_frame_and_field_bounds(self):
        minimum, tail, low = golden(toolchain=b"/t", parent=2, icon_length=1)
        self.assert_wire(b"NKPR\x01\x01\x02\xcc" + minimum,
                         b"NKPR\x01\x02\x02\xf4" + minimum + tail, low)

        def longest(byte):
            return b"/" + b"/".join([byte * 255] * 3 + [byte * 254])

        paths = tuple(longest(bytes([word])) for word in b"wtcs")
        maximum, tail, high = golden(*paths, parent=2**31 - 1, icon_length=16 * 1024 * 1024)
        delivery = b"NKPR\x01\x01\x12\xc0" + maximum
        export = b"NKPR\x01\x02\x16\xe5" + maximum + tail
        self.assertEqual((len(delivery), len(export)), (4808, 5869))
        self.assert_wire(delivery, export, high)
        for decode, frame in ((codec.decode_delivery, delivery), (codec.decode_export, export)):
            payload = frame[8:] + b"x"
            self.refused(decode, frame[:6] + struct.pack(">H", len(payload)) + payload)

    def test_all_truncations_length_lies_and_extra_frames(self):
        for decode, frame, wrong_kind in ((codec.decode_delivery, self.delivery, self.export),
                                          (codec.decode_export, self.export, self.delivery)):
            for end in range(len(frame)):
                with self.subTest(decode=decode.__name__, end=end):
                    self.refused(decode, frame[:end])
                    if end >= 8:
                        # A truthful length on a truncated payload must still fail.
                        self.refused(decode, frame[:6] + struct.pack(">H", end - 8) + frame[8:end])
            for wrong in (wrong_kind, frame + frame, frame + wrong_kind, frame + b"\0",
                          b"NKPX" + frame[4:], frame[:4] + b"\x00" + frame[5:],
                          frame[:4] + b"\x02" + frame[5:], frame[:5] + b"\x00" + frame[6:],
                          frame[:5] + wrong_kind[5:6] + frame[6:],
                          frame[:6] + b"\x00\x00" + frame[8:], frame[:6] + b"\xff\xff" + frame[8:]):
                self.refused(decode, wrong)
            extra = frame[8:] + b"\0"
            self.refused(decode, frame[:6] + struct.pack(">H", len(extra)) + extra)
        nested = self.export[:6] + struct.pack(">H", len(self.export)) + self.delivery + self.export[726:]
        self.refused(codec.decode_export, nested)

    def test_malformed_and_crossed_wire_fields(self):
        # Offsets are relative to the golden payload, excluding the eight-byte header.
        for offset, replacement in (
            (0, b"\x00\x00"), (0, b"\x00\x01"), (0, b"\x04\x00"), (0, b"\x03\xff"),
            (2, b"/."), (2, b"/\0"), (2, b"//"), (2, b"ww"),
            (4, SOURCE_ID), (4, b"\x01"), (12, bytes(8)),
            (36, SOURCE_ID), (58, bytes(32)),
            (94, struct.pack(">qQ", -1, 2**63 - 1)),
            (94, struct.pack(">qQ", 1, 0)),
            (254, bytes(32)), (288, b"/c"),
            (290, struct.pack(">qQqQ", -1, 2**64 - 1, 0, 301)),
            (482, struct.pack(">I", 901)), (486, struct.pack(">I", 1)),
            (490, bytes(32)), (522, bytes(32)), (554, bytes(32)), (586, bytes(32)),
            (618, struct.pack(">I", 0)), (622, bytes(32)),
            (654, bytes(32)), (686, SIDECARS[0]),
        ):
            for decode, frame in ((codec.decode_delivery, self.delivery), (codec.decode_export, self.export)):
                position = 8 + offset
                with self.subTest(decode=decode.__name__, payload_offset=offset):
                    self.refused(decode, frame[:position] + replacement + frame[position + len(replacement):])
        for offset, replacement in ((718, WORKSPACE_ID), (734, SOURCE_ID), (753, b"x"),
                                    (756, struct.pack(">I", 901))):
            position = 8 + offset
            self.refused(codec.decode_export,
                         self.export[:position] + replacement + self.export[position + len(replacement):])

    def test_exact_types_mutability_and_uninitialized_records(self):
        class DerivedBytes(bytes):
            pass

        class DerivedTuple(tuple):
            pass

        class DerivedInt(int):
            pass

        class DerivedMeasured(codec.Measured):
            __slots__ = ()

        measured, exported = self.value.measured, self.value.exported
        local, roots, image = measured.local, measured.local.roots, measured.local.command
        for decode, frame in ((codec.decode_delivery, self.delivery), (codec.decode_export, self.export)):
            for invalid in (bytearray(frame), memoryview(frame), DerivedBytes(frame), frame.hex(), None):
                self.refused(decode, invalid)
        for invalid in (self.value, {"local": local}, object.__new__(codec.Measured),
                        DerivedMeasured(local, SIDECARS), replace(measured, local=object.__new__(anchors.Local)),
                        replace(measured, local=replace(local, roots=object.__new__(anchors.Roots))),
                        replace(measured, local=replace(local, command=object.__new__(anchors.Image)))):
            self.refused(codec.encode_delivery, invalid)
        for invalid in (measured, object.__new__(codec.Returned),
                        replace(self.value, exported=object.__new__(anchors.Exported)),
                        replace(self.value, exported=replace(exported, delivery_pid=DerivedInt(900))),
                        replace(self.value, exported=replace(exported, source_id=bytearray(SOURCE_ID)))):
            self.refused(codec.encode_export, invalid)
        for pins in (list(SIDECARS), DerivedTuple(SIDECARS), SIDECARS[:1], (*SIDECARS, b"x" * 32),
                     (SIDECARS[0], bytearray(SIDECARS[1])), (SIDECARS[0], SIDECARS[0])):
            self.refused(codec.encode_delivery, replace(measured, sidecars=pins))
        for changes in (
            {"parent": True}, {"parent": DerivedInt(900)}, {"parent": 2**31},
            {"icon_length": 16 * 1024 * 1024 + 1}, {"icon_sha256": DerivedBytes(local.icon_sha256)},
            {"dependencies": list(DEPENDENCIES)}, {"dependencies": DEPENDENCIES[:-1]},
            {"dependencies": (*DEPENDENCIES, b"x" * 32)},
            {"roots": replace(roots, workspace_id=memoryview(WORKSPACE_ID))},
            {"roots": replace(roots, workspace_path=roots.toolchain_path)},
        ):
            self.refused(codec.encode_delivery, replace(measured, local=replace(local, **changes)))
        for identity in (list(image.identity), image.identity[:-1], (*image.identity, 0),
                         (*image.identity[:-1], True), (*image.identity[:-1], 2**64),
                         (*image.identity[:-1], -(2**63) - 1),
                         (*image.identity[:3], UID + 1, *image.identity[4:]),
                         (*image.identity[:5], 2, *image.identity[6:]),
                         (*image.identity[:6], 512 * 1024 * 1024 + 1, *image.identity[7:])):
            changed = replace(local, command=replace(image, identity=identity))
            self.refused(codec.encode_delivery, replace(measured, local=changed))
        for path in (b"/", b"/x/y/", b"/x//y", b"/x/./y", b"/x/../y", b"/x/\0",
                     b"relative", b"/" + b"x" * 256, b"/" + (b"x" * 255 + b"/") * 3 + b"x" * 255):
            changed = replace(local, command=replace(image, path=path))
            self.refused(codec.encode_delivery, replace(measured, local=changed))

    def test_private_refusal_and_abort_boundary(self):
        try:
            raise ValueError(SENTINEL)
        except ValueError:
            self.refused(codec.decode_export, SENTINEL.encode())
            self.refused(codec.encode_delivery, object.__new__(codec.Measured))
        for error in (InterruptedError(SENTINEL), MemoryError(SENTINEL),
                      KeyboardInterrupt(SENTINEL), SystemExit(SENTINEL)):
            with patch.object(anchors, "_image", side_effect=error), self.assertRaises(type(error)) as caught:
                codec.decode_export(self.export)
            self.assertIs(caught.exception, error)
        for record, field in ((self.value, "exported"), (self.value.measured, "sidecars")):
            self.assertEqual(tuple(item.name for item in fields(record)),
                             ("measured", "exported") if field == "exported" else ("local", "sidecars"))
            self.assertFalse(hasattr(record, "__dict__"))
            self.assertNotIn("=", repr(record))
            with self.assertRaises(FrozenInstanceError):
                setattr(record, field, None)

    def test_candidate_and_cross_origin_checks_use_independent_facts(self):
        trusted = vectors.anchors()
        for name in ("command", "script"):
            trusted[name]["identity"][3] = UID
        log, pins = checked_pair(trusted)
        log_pin = sha256(log).digest()
        roots = anchors.Roots(vectors.WORKSPACE, WORKSPACE_ID, SOURCE_ID, TOOLCHAIN_ID,
                              vectors.TOOLCHAIN, bytes.fromhex(trusted["run_correlation"]))

        def image(name):
            facts = trusted[name]
            return anchors.Image(bytes.fromhex(facts["path_hex"]), tuple(facts["identity"]),
                                 bytes.fromhex(facts["sha256"]))

        approved = anchors.Approved(sha256(SENTINEL.encode()).digest(), trusted["revision"],
                                    bytes.fromhex(trusted["source_digest"]),
                                    bytes.fromhex(trusted["toolchain_digest"]), image("command"),
                                    b"/private/export", 151, b"\xfe" * 32)
        local = anchors.Local(roots, image("command"), image("script"), 900, 900,
                              DEPENDENCIES, 151, b"\xfe" * 32)
        measured = codec.Measured(local, pins)
        exported = anchors.Exported(SOURCE_ID, TOOLCHAIN_ID, vectors.TOOLCHAIN, 900)
        value = codec.Returned(measured, exported)
        first = codec.encode_delivery(measured)
        second = codec.encode_export(value)
        self.assertEqual(codec.decode_delivery(first), codec.decode_export(second).measured)
        expected = trusted | {"sidecar_sha256": [pin.hex() for pin in pins], "log_sha256": log_pin.hex()}
        raw = candidate(approved, codec.decode_export(second), log_pin)
        self.assertEqual(raw, json.dumps(expected, sort_keys=True, separators=(",", ":")).encode("ascii") + b"\n")
        readback(raw, log)

        for frame in (first, second):
            for private in (approved.selector, approved.revision.encode(), approved.source_digest,
                            approved.toolchain_digest, log_pin, SENTINEL.encode(), b"private-caller!!",
                            b"private-run-id!!", b"NOKODLV1", b"Native delivery observation"):
                self.assertNotIn(private, frame)
                self.assertNotIn(private.hex().encode(), frame)

        other_roots = replace(roots, source_id=bytes.fromhex(vectors.node(201)),
                              toolchain_id=bytes.fromhex(vectors.node(202)),
                              toolchain_path=b"/other/compiler", workspace_path=b"/other/run/workspace")
        other_measured = replace(measured, local=replace(local, roots=other_roots, parent=901, group=901))
        other_exported = anchors.Exported(other_roots.source_id, other_roots.toolchain_id,
                                          other_roots.toolchain_path, 901)
        other_value = codec.Returned(other_measured, other_exported)
        self.assertEqual(codec.decode_export(codec.encode_export(other_value)), other_value)
        self.refused(codec.encode_export, codec.Returned(other_measured, exported))
        self.refused(codec.encode_export, codec.Returned(measured, other_exported))
        for changes in ({"command": replace(local.command, sha256=b"\x61" * 32)},
                        {"roots": replace(roots, workspace_path=other_roots.workspace_path)},
                        {"script": replace(local.script, sha256=b"\x62" * 32)}, {"icon_length": 152}):
            changed = replace(value, measured=replace(measured, local=replace(local, **changes)))
            decoded = codec.decode_export(codec.encode_export(changed))
            with self.assertRaises(anchors.AnchorRefused):
                candidate(approved, decoded, log_pin)

        # Replace both observation rows and repin the entire log. The separately
        # supplied correlation still identifies the expected original input.
        alternate_log, alternate_pins = checked_pair(trusted | {"run_correlation": "aa" * 32})
        alternate_log_pin = sha256(alternate_log).digest()
        self.assertEqual(alternate_pins, pins)
        alternate_roots = replace(roots, correlation=b"\xaa" * 32)
        alternate = replace(value, measured=replace(measured, local=replace(local, roots=alternate_roots)))
        alternate_raw = candidate(approved, codec.decode_export(codec.encode_export(alternate)), alternate_log_pin)
        readback(alternate_raw, alternate_log)
        with self.assertRaises(reader.Refused):
            readback(candidate(approved, codec.decode_export(second), alternate_log_pin), alternate_log)
        reversed_pins = replace(value, measured=replace(measured, sidecars=pins[::-1]))
        with self.assertRaises(reader.Refused):
            readback(candidate(approved, codec.decode_export(codec.encode_export(reversed_pins)), log_pin), log)


if __name__ == "__main__":
    unittest.main()
