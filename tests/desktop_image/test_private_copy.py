"""Offline controls and an explicit coordinator entry point for Case 1.

Unittest discovery exercises only deterministic controls. Execute this file
with --driver and --base to request native CaseEvidence; missing arguments or
an unmatched case exit nonzero.
"""

import argparse
from io import BytesIO
import json
from pathlib import Path
import struct
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import private_copy_fixture as fixture

oracle = fixture.oracle
check = oracle.check
seed = fixture.seed
ATTEMPT = b"A" * 16


def _root(index, path):
    return check.Root(path, (7, index))


def _planned_inputs():
    workspace = _root(1, "/private fixture/run owner/workspace")
    owner = _root(2, "/private fixture/run owner")
    source = _root(3, "/private fixture/source export")
    tools = _root(4, "/private fixture/toolchain export")
    parent = _root(5, "/private fixture/release parent")
    template, icon, binaries, stage = fixture._payloads()
    review = check.ReviewedExport(
        source, tools, seed.fixture_snapshot(seed.SOURCE_FILES), seed.fixture_snapshot(seed.TOOL_FILES),
        seed.REVISION, seed.SOKO, seed.fixture_components(), seed.VERSION, 90, seed.NUMBER,
        b"darwin-arm64", seed.digest(icon), template)
    vectors = seed.fixture_vectors(Path(workspace.path), Path(tools.path))
    build = seed.wire_pin(seed.BUILD_ID, fixture._build_wire(review, vectors, binaries))
    raw_rows = b"".join(map(seed.member_wire, stage))
    tree = seed.digest(seed.text(b"noko-desktop-tree/v1") + struct.pack(">I", 8) + raw_rows)
    bundle_wire = (seed.text(b"noko-desktop-bundle/v1") + seed.STAGE_ID + build.digest
                   + seed.text(seed.VERSION) + struct.pack(">QI", seed.NUMBER, 8) + raw_rows + tree)
    bundle_pin = seed.wire_pin(seed.STAGE_ID, bundle_wire)
    bundle = check.read_stage_record(bundle_wire, bundle_pin)
    baseline = SimpleNamespace(
        build_pin=build, bundle_pin=bundle_pin, bundle=bundle, reviewed=review,
        roots=tuple(SimpleNamespace(root=root) for root in (workspace, owner, source, tools)))
    return SimpleNamespace(baseline=baseline, vectors=vectors, inventory=b"I" * 7482,
                           parent=SimpleNamespace(anchor=SimpleNamespace(root=parent)))


class PrivateCopyOfflineControls(unittest.TestCase):
    def test_case_one_has_the_reviewed_pair_order_and_exact_event_count(self):
        for parts in (1, 5):
            with self.subTest(parts=parts):
                plan = fixture._plan(parts)
                expected = ((1, 2, 2) + (3,) * parts + (4,)
                            + ((5,) * 7 + (6,) + (7,) * 5) * 2
                            + (5,) * 153 + (6,) + (5,) * 40 + (6,) + (7,) * 5
                            + (8,) * 33 + (9,))
                self.assertEqual(tuple(entry.kind for entry in plan), expected)
                self.assertEqual(len(expected) - expected.count(7), 249 + parts)
                self.assertEqual(expected.count(7), 15)
                self.assertEqual(len(fixture._planned_events(plan)), 2 * len(expected) + 14)
                self.assertEqual([entry.step for entry in plan if entry.call == "direct_current"],
                                 ["Build_Argv", "Source_Recheck", "Private_Copy", "Private_Copy"])
        for count in (0, 6):
            with self.assertRaises(oracle.ReaderError):
                fixture._plan(count)

    def test_signed_stat_fields_and_darwin_generation_have_exact_offsets(self):
        raw = fixture._node_wire(((0xFFFFFFFF, 0x123456789), 0o100755, 501, 20, 1, 37,
                                  -9, 2_000_000_003, (-4, 5), 0, 0xCAFE), (1, bytes(32)))
        self.assertEqual(len(raw), 131)
        self.assertEqual(raw[:16], struct.pack(">QQ", 0xFFFFFFFF, 0x123456789))
        self.assertEqual(struct.unpack(">qqqqqqII", raw[42:98]),
                         (-1, 999_999_991, 2, 3, -4, 5, 0, 0xCAFE))
        self.assertEqual(raw[98:], b"\x01" + bytes(32))
        for stamp in ((1, b"x" * 32), (2, bytes(32)), (3, b"x" * 32)):
            with self.assertRaises(oracle.ReaderError):
                fixture._stamp(stamp)
        for stamp_time in ((0, -1), (0, 10**9), (2**63, 0)):
            with self.assertRaises(oracle.ReaderError):
                fixture._time(stamp_time)

    def test_inventory_binds_the_first_seal_and_every_creation_slot(self):
        inputs = _planned_inputs()
        baseline = inputs.baseline
        mode = (0o40700, 0o40700, 0o100600, 0o100600, 0o100400, *[0o100755] * 3,
                0o40755, 0o40755, 0o100644, 0o40755,
                *[0o100755] * 3, 0o40755, 0o100644)
        nodes = []
        for index, node_mode in enumerate(mode, 20):
            ident = (7, index)
            nodes.append(SimpleNamespace(id=ident, stamp=(1, bytes(32)), stats=(
                ident, node_mode, 501, 20, 1, 1, 0, 0, (-8, 9), 0, 0)))
        creation = tuple(struct.pack(">QQB", *node.id, 1) + bytes(32) for node in nodes[8:])
        payload = (check.CREATION_MAGIC + struct.pack(">QQ", 7, 1)
                   + fixture._pin(baseline.bundle_pin) + b"".join(creation))
        seal = payload + seed.digest(payload)
        baseline.nodes = tuple(nodes)
        baseline.identities = tuple(anchor.root.id for anchor in baseline.roots) + tuple(
            node.id for node in nodes)
        baseline.sealed_files = ((nodes[4], 558, seal),)
        raw = fixture._inventory(baseline, creation)
        self.assertEqual(len(raw), 7482)
        self.assertEqual(raw[:16], struct.pack(">QQ", 7, 1))
        encoded_path = b"/private fixture/run owner/workspace"
        self.assertEqual(raw[16:1040], encoded_path + bytes(1024 - len(encoded_path)))
        self.assertEqual(raw[4160:4256], fixture._pin(baseline.build_pin) + fixture._pin(baseline.bundle_pin))
        self.assertEqual(raw[4256:4814], seal)
        self.assertEqual(raw[4814:5255], b"".join(creation))
        self.assertEqual(raw[5255:5271], struct.pack(">QQ", 7, 20))
        with self.assertRaisesRegex(oracle.ReaderError, "creation witnesses"):
            fixture._inventory(baseline, creation[::-1])
        # Even a self-consistent reseal of swapped creation slots must fail.
        changed = payload[:85] + b"".join(creation[::-1])
        baseline.sealed_files = ((nodes[4], 558, changed + seed.digest(changed)),)
        with self.assertRaisesRegex(oracle.ReaderError, "creation witnesses"):
            fixture._inventory(baseline, creation)

    def test_projected_shape_and_separate_hashes_are_fixed_before_issue(self):
        inputs = _planned_inputs()
        with patch.object(fixture, "_fresh", side_effect=[bytes([i]) * 16 for i in range(1, 6)]), \
                patch.object(fixture, "clock_ns", return_value=1_000_000_000):
            p = fixture._projection(inputs, ATTEMPT, b"/private fixture")
        grant, body = p.issue(inputs)
        self.assertEqual(len(body), p.size)
        self.assertLess(len(body), oracle.CHUNK_SIZE)
        self.assertEqual(len(grant), 255)
        self.assertEqual(grant[:2], b"\x01\x01")
        self.assertEqual(grant[2:82], b"\x01" * 16 + b"\x02" * 16 + b"\x05" * 16 + ATTEMPT + bytes(16))
        self.assertEqual(grant[82:178], seed.digest(p.request) + seed.digest(p.policy) + bytes(32))
        self.assertEqual(grant[246], 0x1F)
        self.assertLess(struct.unpack_from(">Q", grant, 247)[0], p.request_deadline)
        opened, request_pin, policy_pin = oracle.decode_projected(
            (struct.pack(">II", len(body), 0) + body,), p.words)
        self.assertEqual((request_pin, policy_pin), (seed.digest(p.request), seed.digest(p.policy)))
        self.assertEqual(opened[:41], b"NOKOIMA1\x01" + b"\x03" * 16 + b"\x04" * 16)
        self.assertEqual(opened[41:73], seed.digest(b"\0".join(p.words) + b"\0"))
        self.assertEqual(opened[73:328], grant)
        self.assertEqual(opened[328:], seed.text(p.request) + seed.text(p.policy))
        self.assertEqual(p.inspect[-7482:], inputs.inventory)
        self.assertEqual(p.words[-1], request_pin.hex().encode())

    def test_wrong_binding_and_out_of_order_frame_poison_the_plan(self):
        plan = fixture._plan(1)
        binding = oracle.binding(ATTEMPT, 1)
        for bad in (oracle.Frame(2, 3, binding), oracle.Frame(3, 2, binding),
                    oracle.Frame(2, 2, oracle.binding(ATTEMPT, 2))):
            with self.subTest(frame=bad):
                transcript = oracle.Transcript(ATTEMPT, 1, (entry.kind for entry in plan), ())
                transcript.request(BytesIO(oracle.encode_frame(oracle.Frame(1, 1, b""))).read,
                                   1, fixture.Session.exact(b""))
                transcript.reply(oracle.Frame(1, 1, binding), fixture.Session.exact(b""))
                with self.assertRaises(oracle.ReaderError):
                    transcript.request(BytesIO(oracle.encode_frame(bad)).read, 2, fixture.Session.exact(b""))
                with self.assertRaisesRegex(oracle.ReaderError, "failed transcript"):
                    transcript.request(BytesIO().read, 2, fixture.Session.exact(b""))

    def test_wrong_case_and_dry_run_cannot_spawn_or_match(self):
        with patch.object(fixture.os, "posix_spawn", side_effect=AssertionError("spawned")), \
                patch.dict(fixture.os.environ, {"NOKO_PACKAGING_DRY_RUN": ""}):
            unsupported = fixture.run_synthetic_case(Path("/driver"), Path("/base"), fixture.Case(2))
            dry_run = fixture.run_synthetic_case(Path("/driver"), Path("/base"), fixture.CASE_ONE)
        self.assertEqual(unsupported["verdict"], "open")
        self.assertEqual(dry_run["verdict"], "failed")
        self.assertIn("NOKO_PACKAGING_DRY_RUN", dry_run["reason"])
        self.assertEqual(dry_run["commands"], [])
        self.assertEqual(unsupported["commands"], [])


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--driver", required=True, help="absolute canonical Odin test executable")
    parser.add_argument("--base", required=True, help="absolute canonical private 0700 run base")
    args = parser.parse_args()
    evidence = fixture.run_synthetic_case(args.driver, args.base, fixture.CASE_ONE)
    print(json.dumps(evidence, ensure_ascii=True, allow_nan=False))
    return 0 if evidence["verdict"] == "matched" else 1


if __name__ == "__main__":
    raise SystemExit(main())
