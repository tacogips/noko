"""Adversarial parser and join fixtures with no native acceptance claim."""

from contextlib import ExitStack
from dataclasses import replace
from pathlib import Path
import os
import struct
import tempfile
from types import SimpleNamespace
import unittest

from submission_itf import Row, Trace, TraceCommitment, sha256
from submission_itf_types import INITIAL_INPUT, INITIAL_STATE, Input, TraceError
from submission_primitive_evidence import (
    collection_pin, encode, private_directory, retained, seal_file, verify_capture,
)
from submission_primitive_projection import compare, declaration, observe
from submission_witness_io import FRAME, STAGES, new_file
from submission_witness_reader import AuditError, diagnostic, read
from submission_witness_test import DIR, FILE, LEAF, NONCE, sample


def symlink_trace():
    events = [INITIAL_INPUT, Input("fixture", 0, "symlink", -1, 0, 0, False),
              Input("enter", 1, "apply", -1, 299, 299, False)]
    for op, value in (("preview", "apply"), ("readApply", "missing"), ("directory", "pinned"),
                      ("exclusive", "EEXIST"), ("lookup", "ELOOP")):
        events.append(Input(op, 1, value, 0 if op == "readApply" else -1,
                            0, 0, op == "preview"))
    initial = INITIAL_STATE.callers[0]
    rows = [Row(0, events[0], INITIAL_STATE)]
    for index, (event, stage) in enumerate(zip(events[1:], (
            "idle", "applyPreview", "readApply", "directory", "exclusive", "lookup", "done")), 1):
        caller = replace(initial, stage=stage, dir=int(index in (5, 6)),
                         cause="lookup:ELOOP" if index == 7 else "")
        rows.append(Row(index, event, replace(INITIAL_STATE, leaf="symlink",
                                              callers=(caller, initial, initial))))
    commitment = TraceCommitment("a" * 64, "b" * 64, "c" * 64,
                                 "named/symlink_refusal_run.itf.json", "d" * 64, 12345, 7, 8)
    return Trace(commitment, tuple(rows))


def symlink_capture():
    """Construct complete bytes for revalidation tests without using the ITF outputs."""
    root = Path("/private/synthetic/trial")
    image = SimpleNamespace(path=root.parent / "helper", digest=b"d" * 32)
    manifest = {"trial": [2, True, "symlink", "pair", 0], "roles": [1, None]}
    plan_digest = sha256(encode(manifest))
    uid = os.geteuid()
    directory = (*DIR[:3], uid, *DIR[4:])
    binding = {"plan": plan_digest, "nonce": NONCE.hex(), "intent": "ab" * 16,
               "directory": directory, "directoryFd": 11, "ticketFd": 15, "invocations": []}
    snapshot = {
        LEAF: {"stat": (*FILE[:2], 0o120700, uid, 1, 8), "target": "sentinel"},
        "sentinel": {"stat": (3, 82, 0o100600, uid, 1, len(b"protected synthetic sentinel")),
                     "bytes": b"protected synthetic sentinel".hex()}}
    # The approved test writer uses a fixed synthetic uid in metadata predicates.
    record = {"plan": manifest["trial"], "leaf": LEAF, "digest": image.digest.hex(),
              "launches": {}, "exits": {"1": 0, "2": 0}, "errors": [], "ledgers": {},
              "diagnostics": {}, "parent_calls": {}, "directory": directory, "initial": snapshot,
              "final": snapshot, "held_inventory": snapshot, "ticket_total": None,
              "protocol": [], "observation": "sealed audited primitive pair",
              "parent_fd_counts": [12, 12], "passed": True}
    timeline = []
    blobs = {}
    ticket = 0
    channels = {role: {"sent": bytearray(), "received": bytearray()} for role in (1, 2)}

    def note(kind, *args):
        timeline.append([kind, len(timeline) + 1, *args])

    def frame(role, stage, values=(0, 0, 0, 0)):
        nonlocal ticket
        ticket += 1
        note("frame", role, stage)
        record["protocol"].append({"ticket": ticket, "role": role, "stage": stage,
                                   "values": values, "ns": len(timeline)})
        inv = binding["invocations"][role - 1]
        key = bytes.fromhex(inv["keys"][STAGES.index(stage)])
        wire = FRAME.pack(b"NXLOCK01", NONCE, bytes.fromhex(inv["id"]), key, role,
                          STAGES.index(stage), 1, 1, *values[:2], 0, *values[2:])
        channels[role]["sent" if stage in ("start", "finish") else "received"].extend(wire)

    for role in (1, 2):
        keys = [bytes([role * 10 + i]) * 16 for i in range(len(STAGES))]
        invocation = bytes([role]) * 32
        binding["invocations"].append({"role": role, "actor": manifest["roles"][role - 1],
                                        "generation": 1, "id": invocation.hex(),
                                        "keys": [key.hex() for key in keys]})
        fds = (11, 12, 13, 14, 15)
        home = str(root / "disposable" / "home")
        env = dict.fromkeys(("HOME", "TMPDIR", "TMP", "TEMP"), home)
        env.update(X_LOCKPROBE_TARGET=str(root / "disposable" / "target"), LC_ALL="C")
        record["launches"][str(role)] = {
            "pid": 100 + role, "argv": [str(image.path), *map(str, fds), str(role), "0",
                                       *map(str, DIR[:2]), NONCE.hex(), invocation.hex(),
                                       b"".join(keys).hex(), "ab" * 16],
            "env": env, "pass_fds": fds, "parent_pipe_ends": [20 + role, 30 + role],
        }
    blobs["binding.json"] = encode(binding)
    binding_digest = sha256(blobs["binding.json"])
    inv_digest = sha256(encode(snapshot))
    note("preflight")
    note("inventory", inv_digest)
    note("bound", binding_digest)
    for role in (1, 2):
        note("launch", role, 100 + role)
    for role in (1, 2):
        frame(role, "ready")
    note("inventory", inv_digest)
    for role in (1, 2):
        frame(role, "start")
    for role in (1, 2):
        stream = sample(role, lookup=62)
        stream.binding = replace(stream.binding, uid=uid)
        for slot in stream.slots:
            if slot[5:7] == [9, 2]:
                slot[12] = uid  # fstat uid
            if slot[5:7] == [10, 3] and slot[9] == 1:
                slot[10:12] = [uid, uid]
            ticket += 1
            slot[1] = ticket
        raw = blobs[f"event-{role}.bin"] = stream.pack()
        ledger = read(raw, stream.binding, (directory,), None, stream.outcome)
        record["ledgers"][str(role)] = ledger.record()
        record["diagnostics"][str(role)] = diagnostic(raw, stream.binding)
        frame(role, "outcome", stream.outcome)
    note("inventory", inv_digest)
    for stage in ("finish", "cleanup"):
        for role in (1, 2):
            frame(role, stage)
    for role in (1, 2):
        note("reap", role, 100 + role, 0)
    note("collection-pin", directory)
    note("inventory", inv_digest)
    for role, channel in channels.items():
        blobs[f"child-{role}.log"] = b""
        for direction, data in channel.items():
            blobs[f"pipe-{role}-{direction}.bin"] = bytes(data)
    record["ticket_total"] = ticket
    blobs["ticket.bin"] = struct.pack("<Q", ticket)
    blobs["trial.json"], blobs["timeline.json"] = encode(record), encode(timeline)
    return blobs, manifest, plan_digest, binding_digest, image, None, root


class PrimitiveProjectionTest(unittest.TestCase):
    def test_collection_pin_requires_exact_audited_darwin_link_delta(self):
        empty = [17, 91, 0o40700, 501, 2, 64]
        occupied = [*empty[:4], 3, 96]
        for schedule, before, after in (("reverse", empty, occupied),
                                         ("disappear", occupied, empty),
                                         ("ordinary", occupied, occupied)):
            with self.subTest(schedule=schedule):
                self.assertEqual(collection_pin(before, after, schedule), tuple(after))
                for index in range(5):
                    for difference in (-1, 1):
                        changed = after.copy()
                        changed[index] += difference
                        with self.assertRaisesRegex(TraceError, "directory changed custody"):
                            collection_pin(before, changed, schedule)


    def test_private_seal_rejects_post_capture_edit_and_missing_evidence(self):
        blobs, _, plan, binding, *_ = symlink_capture()
        with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
            fd = private_directory(stack, Path(tmp).resolve())
            for name, data in blobs.items():
                new_file(stack, fd, name, data)
            seal = seal_file(fd, "evidence.json", {"plan": plan, "files": {
                name: sha256(data) for name, data in blobs.items()}})
            self.assertEqual(retained(fd, plan, binding, seal), blobs)
            (Path(tmp) / "ticket.bin").write_bytes(b"\0" * 8)
            with self.assertRaisesRegex(TraceError, "retained file digest"):
                retained(fd, plan, binding, seal)
            (Path(tmp) / "pipe-1-sent.bin").unlink()
            with self.assertRaisesRegex(TraceError, "retained inventory"):
                retained(fd, plan, binding, seal)

    def test_revalidates_raw_areas_transcripts_and_exits_before_join(self):
        fixture = symlink_capture()
        blobs, manifest = fixture[:2]
        ledgers, protocol, calls = verify_capture(*fixture)
        facts, teardown = observe(ledgers, protocol, calls, manifest["trial"], manifest["roles"])
        trace = symlink_trace()
        plan = declaration(trace)
        result = compare(trace, plan, facts, "e" * 64, teardown)
        self.assertEqual(result["status"], "partial")
        self.assertFalse(result["accepted"])
        self.assertEqual([row["step"] for row in result["missing"]], [2, 3, 4])

        for name, data in (
            ("event-1.bin", blobs["event-2.bin"]),
            ("pipe-1-received.bin", blobs["pipe-2-received.bin"]),
            ("pipe-1-sent.bin", blobs["pipe-1-sent.bin"] + b"x"),
            ("child-2.log", b"unexpected output"),
            ("trial.json", blobs["trial.json"].replace(b'"exits":{"1":0', b'"exits":{"1":1')),
            ("timeline.json", blobs["timeline.json"].replace(b'"reap"', b'"launch"', 1)),
        ):
            with self.subTest(name=name):
                with self.assertRaises((TraceError, AuditError)):
                    verify_capture({**blobs, name: data}, *fixture[1:])

    def test_join_rejects_wrong_role_reused_source_reorder_and_edited_state(self):
        fixture = symlink_capture()
        facts, teardown = observe(*verify_capture(*fixture), fixture[1]["trial"], fixture[1]["roles"])
        trace = symlink_trace()
        plan = declaration(trace)
        last = facts[-1]
        for changed, message in ((replace(last, role=2), "target"),
                                 (replace(last, sources=facts[0].sources), "reused source"),
                                 (replace(last, point=facts[-2].point), "causal order")):
            with self.subTest(message=message):
                with self.assertRaisesRegex(TraceError, message):
                    compare(trace, plan, (*facts[:-1], changed), "e" * 64, teardown)
        row = trace.rows[-1]
        edited = replace(trace, rows=(*trace.rows[:-1], replace(row, state=replace(row.state, creator=1))))
        result = compare(edited, plan, facts, "e" * 64, teardown)
        self.assertEqual(result["firstDivergence"], {"step": 7, "fields": ["creator"],
                                                     "expected": {"creator": 1}})
        wrong_site = {**plan, "targets": [*plan["targets"][:-1],
                                         {**plan["targets"][-1], "occurrence": 2}]}
        with self.assertRaisesRegex(TraceError, "plan differs"):
            compare(trace, wrong_site, facts, "e" * 64, teardown)


if __name__ == "__main__":
    unittest.main()
