"""Offline controls and an explicit coordinator entry point for Case 1.

Unittest discovery exercises only deterministic controls. Execute this file
with --driver and --base to request native CaseEvidence; missing arguments or
an unmatched case exit nonzero.
"""

import argparse
import errno
from dataclasses import replace
from io import BytesIO
import json
from pathlib import Path
import socket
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


CLEAN = b"\1\0\0"
GRANT = b"G" * 255
ENTRY_BATCH = b"\1\x20\0\2\0\0\0\1\0\0\0\0"
RETURN_RECORD = b"\x20\1\2\0\0\0\1\1\0\0\0"


def _tags(batch):
    return [(r.code, r.phase, r.step, r.ordinal) for r in batch]


def _frame(sequence, kind, body):
    binding = b"" if sequence == 1 else ATTEMPT + b"\0\0\0\1"
    return (b"NOKOCPT1" + (5 + len(binding) + len(body)).to_bytes(4, "big")
            + sequence.to_bytes(4, "big") + bytes([kind]) + binding + body)


def _clean():
    return dict(status="Complete", primary="None", cleanup="None")


def _event(call, phase, ordinal, step=None, result=None):
    return dict(call=call, phase=phase, step=step, ordinal=ordinal, result=result)


class _Stream:
    def __init__(self, incoming, exit_code=0, close_error=False):
        self.input = BytesIO(incoming)
        self.writes = []
        self.waits = 0
        self.endpoint = self
        self.shutdowns = []
        self.exit = exit_code
        self.close_error = close_error

    def begin_exchange(self):
        pass

    def check_cutoff(self):
        pass

    def read(self, size):
        return self.input.read(min(7, size))

    def write(self, raw):
        self.writes.append(raw)

    def shutdown(self, how):
        self.shutdowns.append(how)
        if self.close_error:
            raise OSError("write half-close")

    def wait(self):
        self.waits += 1


def _current_session(entry=ENTRY_BATCH, return_batch=None, boundary=b"\2" + GRANT, before=100):
    if return_batch is None:
        return_batch = b"\1" + RETURN_RECORD + struct.pack(">QQ", 130, 110) + CLEAN
    stream = _Stream(_frame(1, 1, b"") + _frame(2, 5, entry + boundary + before.to_bytes(8, "big"))
                     + _frame(3, 9, return_batch))
    plan = (fixture.Exchange(1, "inspect_inputs"),
            fixture.Exchange(5, "current", "Build_Argv", batch=(fixture.Record(32, 0, 2, 1),)),
            fixture.Exchange(9, "final_result", batch=(fixture.Record(32, 1, 2, 1),)))
    events = (
        _event("inspect_inputs", "entry", 1), _event("inspect_inputs", "return", 1),
        _event("Current", "entry", 1, "Build_Argv"), _event("current", "entry", 2, "Build_Argv"),
        _event("current", "return", 2, "Build_Argv", _clean()),
        _event("Current", "return", 1, "Build_Argv", _clean()), _event("final_result", "entry", 3),
    )
    transcript = oracle.Transcript(ATTEMPT, 1, (1, 5, 9), events)
    session = fixture.Session(stream, None, SimpleNamespace(grant_deadline=200, request_deadline=201),
                              plan, transcript, ATTEMPT, fixture._evidence(ATTEMPT))
    session.current_custody = lambda **_: None
    session.grant = GRANT
    session.spent = True
    session.empty()
    return session, stream


def _terminal_session():
    # Use a pure terminal control with independently populated peer counts.
    session = fixture.Session(None, SimpleNamespace(baseline=None, parent=None),
                              SimpleNamespace(size=8192), (), None, ATTEMPT, fixture._evidence(ATTEMPT))
    session.current_custody = lambda **_: None
    session.returns = dict.fromkeys(((22, 1), (24, 1), (24, 2), (27, 1), (28, 1), (29, 1), (30, 1)), CLEAN)
    session.actual.update(consumed=1, last="Private_Copy")
    session.spent = session.copy_compared = True
    session.control, session.data, session.parts, session.containment, session.at = 250, 15, 1, 33, 264
    session.cuts = [SimpleNamespace(written=True, sample=dict(deliveredResult=_clean())) for _ in range(207)]
    plan = fixture._plan(1)
    session.plan = plan
    counts = {24: 2, 25: 2, 31: 3, 32: 203, 33: 33, 34: 4, 35: 2}
    session.records = [(fixture.Record(code, phase, 0, ordinal), b"", 0, None)
                       for code in range(1, 39) for ordinal in range(1, 1 + counts.get(code, 1))
                       for phase in (0, 1)]
    return session


def _closing_session(stream):
    plan = (fixture.Exchange(1, "inspect_inputs"), fixture.Exchange(9, "final_result"))
    events = (
        _event("inspect_inputs", "entry", 1), _event("inspect_inputs", "return", 1),
        _event("final_result", "entry", 2), _event("final_result", "return", 2, result=_clean()),
    )
    transcript = oracle.Transcript(ATTEMPT, 1, (1, 9), events)
    return fixture.Session(stream, None, None, plan, transcript, ATTEMPT, fixture._evidence(ATTEMPT))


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
                self.assertEqual(len(fixture._planned_events(plan)), 2 * len(expected) + 560)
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

    def test_frozen_entry_and_return_schedules_have_independent_ordinals_and_steps(self):
        plan = fixture._plan(1)
        batches = [x.batch for x in plan if x.batch]
        first, nested, direct = batches[:3], batches[2:7], batches[7]
        self.assertEqual([(r.code, r.phase, r.step, r.ordinal) for r in first[0]],
                         [(i, phase, 0, 1) for i in range(1, 23) for phase in (0, 1)]
                         + [(23, 0, 1, 1)])
        self.assertEqual(_tags(first[1]), [(23, 1, 1, 1), (24, 0, 2, 1), (32, 0, 2, 1)])
        for ordinal, batch in enumerate(nested, 2):
            self.assertEqual(_tags(batch), [(32, 1, 2, ordinal - 1), (32, 0, 2, ordinal)])
        self.assertEqual(_tags(direct), [(32, 1, 2, 6), (24, 1, 2, 1), (34, 0, 2, 1)])
        self.assertEqual(_tags(batches[8]), [
            (34, 1, 2, 1), (35, 0, 2, 1), (25, 0, 2, 1), (25, 1, 2, 1),
            (35, 1, 2, 1), (24, 0, 7, 2), (32, 0, 7, 7)])
        self.assertEqual(_tags(batches[15]), [
            (34, 1, 7, 2), (26, 0, 7, 1), (26, 1, 7, 1), (35, 0, 7, 2),
            (25, 0, 7, 2), (25, 1, 7, 2), (35, 1, 7, 2), (27, 0, 8, 1), (32, 0, 8, 13)])
        self.assertEqual(_tags(batches[168]), [
            (34, 1, 8, 3), (36, 0, 8, 1), (36, 1, 8, 1), (28, 0, 8, 1), (32, 0, 8, 165)])
        self.assertEqual(_tags(batches[208]), [
            (34, 1, 8, 4), (37, 0, 8, 1), (37, 1, 8, 1), (38, 0, 8, 1), (38, 1, 8, 1),
            (29, 0, 8, 1), (33, 0, 8, 1)])
        self.assertEqual(_tags(batches[-1]), [
            (33, 1, 8, 33), (29, 1, 8, 1), (30, 0, 8, 1), (30, 1, 8, 1),
            (31, 0, 8, 1), (31, 1, 8, 1), (31, 0, 8, 2), (31, 1, 8, 2), (31, 0, 8, 3), (31, 1, 8, 3)])
        self.assertEqual(len(batches), 242)
        entries = [r for batch in batches for r in batch if r.phase == 0]
        returns = [r for batch in batches for r in batch if r.phase == 1]
        self.assertEqual(len(entries), 280)
        self.assertEqual(len(returns), 280)
        self.assertEqual([(r.code, r.ordinal) for r in entries if r.code == 32],
                         [(32, i) for i in range(1, 204)])
        self.assertEqual([(r.code, r.ordinal) for r in returns if r.code == 34],
                         [(34, i) for i in range(1, 5)])
        widths = [1 + sum(30 if r.phase and r.code in (32, 34) else 11 for r in batch)
                  for batch in batches]
        self.assertEqual(widths, [496, 34] + [42] * 5 + [53] + [97] + [42] * 5 + [53]
                         + [119] + [42] * 151 + [53] + [75] + [42] * 38 + [53] + [97]
                         + [23] * 32 + [111])

    def test_literal_outer_lengths_and_exact_ack(self):
        for kind, width, total in ((2, 7482, 7519), (2, 645, 682), (3, 4, 41),
                                   (4, 784, 821), (5, 298, 335), (5, 361, 398),
                                   (5, 383, 420), (5, 339, 376), (5, 306, 343), (5, 317, 354),
                                   (6, 799, 836), (6, 0, 37), (6, 569, 606), (7, 14, 51),
                                   (8, 353, 390), (8, 279, 316), (9, 179, 216)):
            raw = _frame(2, kind, bytes(width))
            self.assertEqual(len(raw), total)
            self.assertEqual(oracle.decode_frame(BytesIO(raw).read), oracle.Frame(2, kind, raw[17:]))
        self.assertEqual(_frame(1, 1, b""), b"NOKOCPT1\0\0\0\x05\0\0\0\x01\x01")
        for kind, width, total in ((2, 0, 37), (4, 291, 328), (5, 267, 304),
                                   (6, 0, 37), (7, 0, 37), (8, 259, 296), (9, 0, 37)):
            raw = oracle.encode_frame(oracle.Frame(2, kind, ATTEMPT + b"\0\0\0\1" + bytes(width)))
            self.assertEqual(raw, _frame(2, kind, bytes(width)))
            self.assertEqual(len(raw), total)

    def test_projected_part_boundaries_and_invalid_inner_sizes(self):
        for total, lengths in ((262144, (262189,)), (262145, (262189, 46)),
                               (1048961, (262189, 262189, 262189, 262189, 430))):
            body = b"p" * total
            self.assertEqual(fixture._part_count(total), len(lengths))
            for index, length in enumerate(lengths):
                offset = index * 262144
                reply = fixture._part_reply(body, offset, offset.to_bytes(4, "big"))
                self.assertEqual(reply[:8], total.to_bytes(4, "big") + offset.to_bytes(4, "big"))
                self.assertEqual(reply[8:], body[offset:offset + 262144])
                self.assertEqual(len(_frame(index + 2, 3, reply)), length)
        for total in (0, 1048962):
            with self.assertRaisesRegex(oracle.ReaderError, "projected total"):
                fixture._part_count(total)
        for wrong in (b"", b"\0" * 3, b"\0" * 5, b"\0\0\0\1"):
            with self.assertRaisesRegex(oracle.ReaderError, "request offset"):
                fixture._part_reply(b"p", 0, wrong)
        inputs = _planned_inputs()
        with patch.object(fixture, "clock_ns", return_value=1):
            projection = fixture._projection(inputs, ATTEMPT, b"/private fixture")
        for update in (dict(request=b""), dict(request=bytes(524289)), dict(policy=b""),
                       dict(policy=bytes(262145))):
            with self.assertRaisesRegex(oracle.ReaderError, "request or policy cap"):
                replace(projection, **update).issue(inputs)
        _, body = projection.issue(inputs)
        for open_size in (0, 1048577):
            with self.assertRaisesRegex(oracle.ReaderError, "Open size"):
                oracle.decode_projected((struct.pack(">III", len(body), 0, open_size) + body[4:],),
                                        projection.words)

    @patch.object(oracle, "check_contained")
    def test_consume_and_containment_echo_their_own_boundaries(self, contained):
        channel, child = b"C" * 16, b"D" * 16
        consume = b"\1" + channel + child + GRANT
        remove = b"\10" + GRANT
        for kind, body, success in (
            (4, consume, True), (4, consume[:-1], False), (4, consume + b"\0", False),
            (4, b"\2" + consume[1:], False), (4, b"\1" + child + channel + GRANT, False),
            (4, consume[:33] + b"x" + GRANT[1:], False), (8, remove, True),
            (8, b"\7" + GRANT, False), (8, remove[:-1], False),
            (8, remove + b"\0", False), (8, b"\10x" + GRANT[1:], False),
        ):
            with self.subTest(kind=kind, success=success):
                name, step = ("consume", "Produce_Grant") if kind == 4 else (
                    "containment_permission", "Private_Copy")
                stream = _Stream(_frame(1, 1, b"") + _frame(2, kind, body))
                plan = (fixture.Exchange(1, "inspect_inputs"), fixture.Exchange(kind, name, step),
                        fixture.Exchange(9, "final_result"))
                events = (
                    _event("inspect_inputs", "entry", 1), _event("inspect_inputs", "return", 1),
                    _event(name, "entry", 2, step), _event(name, "return", 2, step, _clean()),
                )
                transcript = oracle.Transcript(ATTEMPT, 1, (1, kind, 9), events)
                session = fixture.Session(stream, SimpleNamespace(baseline=None, parent=None),
                                          SimpleNamespace(channel=channel, child=child,
                                                          grant_deadline=200, request_deadline=201),
                                          plan, transcript, ATTEMPT, fixture._evidence(ATTEMPT))
                session.current_custody = lambda **_: None
                session.grant = GRANT
                session.returns[(22, 1)] = CLEAN
                session.spent = kind == 8
                session.actual["consumed"] = int(session.spent)
                session.empty()
                owner = session.consume if kind == 4 else session.containment_permission
                with patch.object(fixture, "clock_ns", return_value=100):
                    if success:
                        owner()
                        self.assertEqual(stream.writes[-1], _frame(2, kind, body + CLEAN))
                        self.assertEqual(session.actual["consumed"], 1)
                        self.assertEqual(session.containment, int(kind == 8))
                        self.assertEqual(session.cuts, [])
                    else:
                        with self.assertRaises(oracle.ReaderError):
                            owner()
                        self.assertEqual(len(stream.writes), 1)
                        self.assertEqual(session.actual["consumed"], int(kind == 8))
        contained.assert_called_once_with(None, None)

    def test_decision_publication_is_distinct_from_outcome_and_preserves_first_errors(self):
        data = bytes.fromhex("03 05 01 00 00000001 01 00 00 01 "
                             "16 01 00 00000001 02 0b 00 00 "
                             "1e 01 08 00000001 04 00 11 00")
        expected_record = fixture.Record(5, 1, 0, 1)
        transcript = oracle.Transcript(ATTEMPT, 1, (1, 9), (
            _event("Build_Inventory", "return", 1, result=dict(status="Allow", primary="None",
                                                              cleanup="None")),))
        session = fixture.Session(None, None, None, (), transcript, ATTEMPT, fixture._evidence(ATTEMPT))
        with self.assertRaisesRegex(oracle.ReaderError, "schedule count"):
            session._batch(data, (expected_record,))
        prefix = session.actual["prefix"]
        self.assertEqual([event["result"]["status"] for event in prefix], ["Allow", "Refused", "Unknown"])
        self.assertEqual(session.first_primary, ((22, 1), "Identity"))
        self.assertEqual(session.first_cleanup, ((30, 1), "IO"))
        self.assertEqual(session.actual["close"], dict(status="Unknown", primary="None", cleanup="IO"))
        for publication in (0, 2, 3, 4):
            checker = oracle.Transcript(ATTEMPT, 1, (1, 9), (prefix[0],))
            session = fixture.Session(None, None, None, (), checker, ATTEMPT, fixture._evidence(ATTEMPT))
            with self.assertRaisesRegex(oracle.ReaderError, "worker publication"):
                session._batch(b"\1" + data[1:11] + bytes([publication]), (expected_record,))
            self.assertEqual(session.actual["prefix"], [prefix[0]])

    def test_short_io_and_ancillary_rejection_use_production_driver_methods(self):
        endpoint = unittest.mock.Mock()
        driver = fixture.Driver(endpoint, (), 100, {})
        driver._io_ready = unittest.mock.Mock()
        endpoint.send.side_effect = (InterruptedError(), BlockingIOError(), 2, 1)
        driver.write(b"abc")
        self.assertEqual(endpoint.send.call_count, 4)
        endpoint.send.side_effect = None
        endpoint.send.return_value = 0
        with self.assertRaisesRegex(oracle.ReaderError, "write progress"):
            driver.write(b"a")
        ancillary = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("=ii", 73, 74))]
        endpoint.recvmsg.side_effect = (InterruptedError(), BlockingIOError(),
                                       (b"x", ancillary, socket.MSG_CTRUNC, None))
        with patch.object(fixture.os, "close") as close:
            with self.assertRaisesRegex(oracle.ReaderError, "ancillary data"):
                driver.read(1)
            self.assertEqual([call.args for call in close.call_args_list], [(74,), (73,)])
        endpoint.recvmsg.side_effect = None
        endpoint.recvmsg.return_value = (b"x", [], 0, None)
        with patch.object(fixture, "clock_ns", return_value=100):
            with self.assertRaisesRegex(oracle.ReaderError, "read cutoff"):
                driver.read(1)
        with self.assertRaisesRegex(oracle.ReaderError, "short or invalid frame read"):
            oracle.decode_frame(BytesIO(_frame(2, 9, b"abc")[:-1]).read)

    def test_cancellation_or_drift_stops_current_before_any_reply(self):
        for failure in (KeyboardInterrupt(), OSError(errno.EIO), oracle.ReaderError("original drift")):
            session, stream = _current_session()
            with patch.object(session, "current_custody", side_effect=failure):
                with self.assertRaises(type(failure)):
                    session.current(session.plan[1])
            self.assertTrue(session.poisoned)
            self.assertEqual(len(stream.writes), 1)
            self.assertIsNone(session.evidence["samples"][0]["deliveredResult"])

    def test_current_return_is_joined_only_after_receipt(self):
        session, stream = _current_session()
        with patch.object(fixture, "clock_ns", side_effect=(110, 120)):
            session.current(session.plan[1])
        sample = session.evidence["samples"][0]
        self.assertEqual(sample["event"], 2)
        self.assertEqual(sample["now"], "110")
        self.assertIsNone(sample["after"])
        self.assertIsNone(sample["deliveredResult"])
        self.assertEqual(stream.writes[-1], _frame(2, 5, b"\2" + GRANT + (110).to_bytes(8, "big") + CLEAN))
        session.request(session.exact(b""))
        self.assertEqual(sample["after"], "130")
        self.assertEqual(sample["deliveredNow"], "110")
        self.assertEqual(sample["deliveredGrant"], seed.digest(GRANT).hex())
        self.assertEqual(sample["deliveredResult"], _clean())
        self.assertEqual(session.high_water, 130)
        self.assertEqual(session.cuts[0].second, 120)

    def test_wrong_fields_suppress_the_next_permission_and_keep_actual_prefix(self):
        for location, value in ((1, 33), (2, 1), (3, 7), (7, 2), (8, 1), (9, 17),
                                (10, 19), (11, 1), (0, 2)):
            raw = bytearray(ENTRY_BATCH)
            raw[location] = value
            with self.subTest(location=location):
                session, stream = _current_session(entry=bytes(raw))
                with self.assertRaises(oracle.ReaderError):
                    session.current(session.plan[1])
                self.assertEqual(len(stream.writes), 1)
                self.assertTrue(session.poisoned)
                self.assertEqual(session.actual["prefix"][-1]["phase"], "entry")
        for boundary in (b"\7" + GRANT, b"\2" + b"x" + GRANT[1:]):
            session, stream = _current_session(boundary=boundary)
            with self.assertRaisesRegex(oracle.ReaderError, "current boundary"):
                session.current(session.plan[1])
            self.assertEqual(len(stream.writes), 1)

    def test_batch_returns_cannot_move_between_entries_or_batches(self):
        records = (
            bytes.fromhex("1e 00 08 00000001 00 00 00 00"),
            bytes.fromhex("1e 01 08 00000001 01 00 00 00"),
            bytes.fromhex("1f 00 08 00000001 00 00 00 00"),
        )
        expected = (fixture.Record(30, 0, 8, 1), fixture.Record(30, 1, 8, 1),
                    fixture.Record(31, 0, 8, 1))
        events = (_event("Walk_Close", "entry", 1, "Private_Copy"),
                  _event("Walk_Close", "return", 1, "Private_Copy", _clean()),
                  _event("Descriptor_Close", "entry", 1, "Private_Copy"))

        def session():
            checker = oracle.Transcript(ATTEMPT, 1, (1, 9), events)
            return fixture.Session(None, None, None, (), checker, ATTEMPT, fixture._evidence(ATTEMPT))

        self.assertEqual(session()._batch(b"\3" + b"".join(records) + b"tail", expected), b"tail")
        for order, reason in (((0, 2, 1), "transcript event"), ((0, 1, 1), "transcript event"),
                              ((0, 2), "schedule count"), ((0, 1, 2, 1), "schedule count")):
            with self.subTest(order=order):
                observed = session()
                with self.assertRaisesRegex(oracle.ReaderError, reason):
                    observed._batch(bytes([len(order)]) + b"".join(records[i] for i in order), expected)
                self.assertEqual(len(observed.actual["prefix"]), len(order))

    def test_late_missing_or_changed_current_return_is_terminal(self):
        extension = struct.pack(">QQ", 130, 110) + CLEAN
        cases = (
            (RETURN_RECORD + extension[:-1], "extension width"),
            (RETURN_RECORD + struct.pack(">QQ", 119, 110) + CLEAN, "native after clock cut"),
            (RETURN_RECORD + struct.pack(">QQ", 130, 111) + CLEAN, "current owner echo"),
            (RETURN_RECORD + struct.pack(">QQ", 130, 110) + b"\2\x0e\0", "current owner echo"),
            (RETURN_RECORD + struct.pack(">QQ", 200, 110) + CLEAN, "current deadline"),
            (RETURN_RECORD + struct.pack(">QQ", 201, 110) + CLEAN, "current deadline"),
            (ENTRY_BATCH[1:] + extension, "transcript event"),
            (RETURN_RECORD[:6] + b"\2" + RETURN_RECORD[7:] + extension, "transcript event"),
            (RETURN_RECORD + extension + b" surplus", "request body mismatch"),
        )
        for record, reason in cases:
            with self.subTest(reason=reason):
                session, stream = _current_session(return_batch=b"\1" + record)
                with patch.object(fixture, "clock_ns", side_effect=(110, 120)):
                    session.current(session.plan[1])
                with self.assertRaisesRegex(oracle.ReaderError, reason):
                    session.request(session.exact(b""))
                self.assertEqual(len(stream.writes), 2)
                self.assertTrue(session.poisoned)
        for before, now, second, high in ((0, 110, 120, 0), (100, 99, 120, 0),
                                           (100, 110, 109, 0), (100, 110, 120, 101),
                                           (100, 110, 200, 0)):
            with self.subTest(before=before, now=now, second=second, high=high):
                session, stream = _current_session(before=before)
                session.high_water = high
                with patch.object(fixture, "clock_ns", side_effect=(now, second)):
                    with self.assertRaises(oracle.ReaderError):
                        session.current(session.plan[1])
                self.assertEqual(len(stream.writes), 1)
                self.assertIsNone(session.evidence["samples"][0]["after"])

    def test_current_veto_preserves_actual_cleanup_and_empty_operands(self):
        record = RETURN_RECORD[:7] + b"\4\0\x11\0"
        session, stream = _current_session(
            return_batch=b"\1" + record + struct.pack(">QQ", 130, 110) + CLEAN)
        with patch.object(fixture, "clock_ns", side_effect=(110, 120)):
            session.current(session.plan[1])
        with self.assertRaises(oracle.ReaderError):
            session.request(session.exact(b""))
        sample = session.evidence["samples"][0]
        self.assertEqual(sample["deliveredGrant"], "")
        self.assertEqual(sample["deliveredNow"], "0")
        self.assertEqual(sample["deliveredResult"], dict(status="Unknown", primary="None", cleanup="IO"))
        self.assertEqual(session.first_cleanup, ((32, 1), "IO"))
        self.assertEqual(len(stream.writes), 2)

    @patch.object(oracle, "check_contained")
    def test_terminal_report_checks_every_count_flag_and_resource_independently(self, contained):
        report = (b"\1\0\0" * 7 + struct.pack(">IIBBBIIQ", 1, 0, 8, 31, 0, 7, 7, 0)
                  + b"\1\0\0" + struct.pack(">IIIIB", 250, 15, 1, 33, 1))
        session = _terminal_session()
        session.final(report)
        self.assertEqual(session.evidence["leakedBytes"], "0")
        self.assertEqual(session.actual["remaining"], ["sentinel"])
        contained.assert_called_once_with(None, None)
        for index, delta in [(i, 1) for i in range(68)] + [(30, 1 << i) for i in range(5)]:
            with self.subTest(index=index, delta=delta):
                mutated = bytearray(report)
                mutated[index] ^= delta
                with self.assertRaises(oracle.ReaderError):
                    _terminal_session().final(bytes(mutated))
        for raw in (report[:-1], report + b"\0"):
            with self.assertRaisesRegex(oracle.ReaderError, "final result width"):
                _terminal_session().final(raw)
        session = _terminal_session()
        session.returns[(30, 1)] = b"\4\0\x11"
        with self.assertRaisesRegex(oracle.ReaderError, "terminal outcome changed"):
            session.final(report)

    def test_bad_closure_or_write_cannot_publish_final_match(self):
        for trailing, exit_code, close_error, reason in (
            (b"unexpected", 0, False, "trailing transcript data"),
            (b"", -9, False, "driver exit status"),
            (b"", 0, True, "write half-close"),
        ):
            stream = _Stream(_frame(1, 1, b"") + _frame(2, 9, b"") + trailing, exit_code, close_error)
            session = _closing_session(stream)
            session.request(session.exact(b""))
            session.reply()
            session.request(session.exact(b""))
            session.reply(result=_clean())
            self.assertEqual(stream.writes[-1], _frame(2, 9, b""))
            with self.assertRaisesRegex((OSError, oracle.ReaderError), reason):
                session.finish()
            self.assertEqual(stream.shutdowns, [socket.SHUT_WR])
            self.assertEqual(stream.waits, int(not trailing and not close_error))
        for broken_write in (False, True):
            stream = _Stream(_frame(1, 1, b"") + _frame(2, 9, b""))
            session = _closing_session(stream)
            session.request(session.exact(b""))
            session.reply()
            session.request(session.exact(b""))
            if not broken_write:
                session.reply(result=_clean())
                session.finish()
                self.assertEqual(stream.shutdowns, [socket.SHUT_WR])
                self.assertEqual(stream.waits, 1)
        with patch.object(stream, "write", side_effect=BrokenPipeError):
            with self.assertRaises(BrokenPipeError):
                session.reply(result=_clean())
        self.assertEqual(session.actual["prefix"][-1]["phase"], "entry")
        with self.assertRaisesRegex(oracle.ReaderError, "final reply missing"):
            session.finish()
        self.assertEqual(stream.shutdowns, [])
        self.assertEqual(stream.waits, 0)

    def test_runner_report_requires_one_clean_selected_test_and_real_wait(self):
        good = b"Finished 1 test in 8ms. The test was successful.\n"
        fixture._single_success(good, b"", 0)
        for stdout, stderr, code in ((good + good, b"", 0), (good, b"Memory failure", 0),
                                     (good, b"", -9), (b"", b"", 0),
                                     (good.replace(b"1 test", b"2 tests"), b"", 0)):
            with self.assertRaises(oracle.ReaderError):
                fixture._single_success(stdout, stderr, code)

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
