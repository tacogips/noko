"""Exercise custody endpoints on explicit private inputs, independently of traces."""

from contextlib import contextmanager
import copy
from dataclasses import FrozenInstanceError, replace
import errno
from hashlib import sha256
import pickle
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from custody_fixture import Channel, FixtureError, Parent, Worker, frame_for
from custody_session import Audit, IncompleteObservation, advance, audit, close, observe, snapshot, start
from custody_types import Event, Partial, Snapshot, Stimulus


N = "none"
EDGES = ((1, "D", "X", "Y", "slot61", 4808), (2, "E", "L", "X", "slot60", 5869))


def label(op, edge, actor, *, handle=N, source=N, cause=N, shape=N, site=None,
          progress=N, target=N):
    return Stimulus(op, edge, actor, handle, source, cause, shape, site or op, N, progress, target)


def cells(cut):
    return {key: value[0] for key, value in cut.value.cells}


@contextmanager
def fixture(edge):
    worker = Worker(edge)
    try:
        yield worker
    finally:
        worker.close()


class CustodySessionTests(unittest.TestCase):
    def cut(self, session, stimulus, result="ok"):
        advance(session, stimulus)
        cut = snapshot(session)
        self.assertIs(snapshot(session), cut)
        self.assertIs(type(cut.value), Partial)
        self.assertEqual(cut.value.result, result)
        with self.assertRaises(IncompleteObservation):
            observe(session)
        self.assertIs(snapshot(session), cut)
        return cut

    def setup_pipe(self, session, lane):
        edge, name, parent, child, slot, _ = lane
        probe = self.cut(session, label("setupProbe", edge, parent, target=slot), "absent")
        self.assertEqual(cells(probe)[name, N, "setup"], "free")
        self.assertEqual([event.operation for event in probe.events],
                         ["endpoint.prepare.enter", "endpoint.setupProbe"])
        allocation = self.cut(session, label("allocate", edge, parent))
        for handle in ("R", "W"):
            self.assertEqual(cells(allocation)[name, handle, "life"], "owned")
            self.assertEqual(cells(allocation)[name, handle, "nonblocking"], N)
            self.assertEqual(cells(allocation)[name, handle, "cloexec"], "yes")
        config = self.cut(session, label("configure", edge, parent))
        self.assertEqual([event.handle for event in config.events
                          if event.operation == "endpoint.configure.setBlocking"], ["R", "W"])
        for handle in ("R", "W"):
            self.assertEqual(cells(config)[name, handle, "nonblocking"], "yes")
        lift = self.cut(session, label("lift", edge, parent, handle="T"))
        lifting, = [event for event in lift.events if event.operation == "endpoint.lift"]
        self.assertEqual((lifting.handle, lifting.requested, lifting.returned),
                         ("W", int(slot[4:]), int(slot[4:])))
        drop = self.cut(session, label("dropW", edge, parent, handle="W"))
        self.assertEqual(cells(drop)[name, "W", "closePhase"], "settled")
        self.assertIn("endpoint.prepare.exit", [event.operation for event in drop.events])
        spawned = self.cut(session, label("spawn", edge, parent, handle="T", source="A"), None)
        self.assertEqual(cells(spawned)[name, N, "spawnPass"], "sole")
        self.assertEqual(cells(spawned)[name, "C", "cloexec"], N)
        inherited, = [event for event in spawned.events if event.operation == "sample.identity"
                      and event.owner == "child"]
        passed, = [event for event in spawned.events if event.operation == "sample.identity"
                   and event.handle == "T"]
        self.assertEqual(inherited.digest, passed.digest)
        transfer = self.cut(session, label("dropT", edge, parent, handle="T"))
        operations = [event.operation for event in transfer.events]
        self.assertLess(operations.index("endpoint.spawned.binding"),
                        operations.index("endpoint.close.attempt"))
        self.assertEqual(cells(transfer)[name, N, "transferDebt"], N)
        adopted = self.cut(session, label("adopt", edge, child, handle="C", source="A"))
        self.assertEqual(cells(adopted)[name, N, "adopted"], "yes")
        self.assertEqual(cells(adopted)[name, "C", "cloexec"], "yes")

    def send_frame(self, session, lane, shape):
        edge, name, _, child, _, _ = lane
        for stimulus in (
            label("execCheck", edge, child, handle="C"),
            label("parentCheck", edge, child, handle="C", source="A"),
        ):
            self.assertEqual(self.cut(session, stimulus, None).events, ())
        cut = self.cut(session, label("send", edge, child, handle="C", source="A", shape=shape))
        self.assertEqual(cells(cut)[name, N, "stream"], shape)
        self.assertEqual(cells(cut)[name, N, "sendCount"], "1")
        written, = [event for event in cut.events if event.operation == "endpoint.write.exit"]
        self.assertEqual(written.returned, len(frame_for(edge, shape)))
        tail = self.cut(session, label("dropC", edge, child, handle="C"))
        self.assertEqual(cells(tail)[name, "C", "life"], "released")
        self.assertIn("endpoint.send.exit", [event.operation for event in tail.events])

    def wait_child(self, session, lane):
        edge, name, parent, child, _, _ = lane
        advance(session, label("exit", edge, child, source="A", target="zero"))
        exited = snapshot(session)
        self.assertIn("fixture.child.controlEOF", [event.operation for event in exited.events])
        self.assertNotIn("fixture.wait.exit", [event.operation for event in exited.events])
        waited = self.cut(session, label("wait", edge, parent, source="A", target="zero"))
        self.assertEqual(cells(waited)[name, N, "childState"], "reaped")
        self.assertEqual(cells(waited)[name, N, "status"], "zero")
        self.assertEqual(cells(waited)[name, N, "reapCount"], "1")
        self.assertEqual(self.cut(session, label("group", edge, parent, source="A",
                                                target="zero/assured"), None).events, ())

    def test_both_edges_at_nominal_and_maximum_sizes_including_split(self):
        for shape, split in (("one", False), ("maximum", False), ("maximum", True)):
            with self.subTest(shape=shape, split=split), start() as session:
                # Park E while D runs. Their identities and raw event ledgers
                # are independent even where both labels name X.
                for lane in reversed(EDGES):
                    self.setup_pipe(session, lane)
                for lane in EDGES:
                    edge, name, parent, _, _, cap = lane
                    self.send_frame(session, lane, shape)
                    self.wait_child(session, lane)
                    if split:
                        first = self.cut(session, label("read", edge, parent, handle="R", source="A",
                                                        shape=shape, progress="partial"))
                        self.assertEqual(cells(first)[name, N, "readProgress"], "partial")
                        self.assertEqual(cells(first)[name, N, "receiveCount"], "1")
                        samples = [event.returned for event in first.events
                                   if event.operation == "endpoint.read.exit"]
                        self.assertEqual(samples, [17])
                    final = self.cut(session, label("read", edge, parent, handle="R", source="A",
                                                    shape=shape, progress="complete"))
                    self.assertEqual(cells(final)[name, N, "readProgress"], "complete")
                    if split:
                        self.assertNotIn((name, N, "receiveCount"), cells(final))
                    spans = [event.returned for event in final.events
                             if event.operation == "endpoint.read.exit"]
                    self.assertEqual(spans, [len(frame_for(edge, shape)) - (17 if split else 0)])
                    eof = self.cut(session, label("eof", edge, parent, handle="R",
                                                  target="positiveRead"))
                    zero, = [event for event in eof.events if event.operation == "endpoint.read.exit"]
                    self.assertGreater(zero.requested, 0)
                    if shape == "maximum":
                        self.assertEqual((zero.requested, len(frame_for(edge, shape))), (1, cap))
                    self.assertEqual(zero.returned, 0)
                    self.cut(session, label("decode", edge, parent, handle="R", shape=shape))
                    published = self.cut(session, label("dropR", edge, parent, handle="R"))
                    self.assertEqual(cells(published)[name, N, "pending"], "A")
                    self.assertEqual(cells(published)[name, "R", "closePhase"], "settled")
                    self.assertEqual(published.events[-1].operation, "endpoint.receive.exit")
                close(session)
                ledger = audit(session)
                all_events = sorted(event.serial for event in ledger.delivery + ledger.export)
                self.assertEqual(all_events, list(range(1, len(all_events) + 1)))

    def test_probe_refusals_are_nonallocating_on_both_slots(self):
        for edge, name, parent, _, slot, _ in EDGES:
            for cause, state in (("occupied" + slot[4:], "occupied"), ("probeError", "error")):
                with self.subTest(edge=edge, cause=cause), start() as session:
                    refused = self.cut(session, label("setupProbe", edge, parent, cause=cause,
                                                      target=slot), "refused")
                    self.assertEqual(cells(refused)[name, N, "setup"], state)
                    ops = [event.operation for event in refused.events]
                    self.assertNotIn("endpoint.allocate", ops)
                    if state == "occupied":
                        self.assertIn("fixture.sentinelIntact", ops)

    def test_wrong_object_and_live_child_are_refused_without_io(self):
        for lane in EDGES:
            edge, name, parent, _, _, cap = lane
            for live in (False, True):
                with self.subTest(edge=edge, live=live), start() as session:
                    self.setup_pipe(session, lane)
                    self.send_frame(session, lane, "one")
                    if not live:
                        self.wait_child(session, lane)
                    cut = self.cut(session, label("read", edge, parent, handle="R",
                                                  source="A" if live else "B",
                                                  site="exit" if live else "read",
                                                  cause=N if live else "wrongObject",
                                                  shape="one", progress="complete"), "refused")
                    self.assertEqual(cells(cut)[name, N, "receiveCount"], "0")
                    self.assertEqual(cells(cut)[name, "R", "life"], "owned")
                    ops = [event.operation for event in cut.events]
                    self.assertNotIn("endpoint.read.enter", ops)
                    self.assertIn("endpoint.receive.invalidated", ops)
                    self.assertEqual("fixture.wait.exit" in ops, not live)
                    close(session)
                    payload = [event for event in audit(session).cleanup
                               if event.operation == "teardown.payloadRead"]
                    wire = frame_for(edge, "one")
                    offset = 0
                    for event in payload:
                        self.assertEqual(event.requested, cap + 1 - offset)
                        self.assertEqual(event.digest, sha256(wire[offset:offset + event.returned]).digest())
                        offset += event.returned
                    self.assertEqual(offset, len(wire))
                    self.assertEqual(payload[-1].returned, 0)

    def test_gap_blocks_dependent_effects_and_shutdown_unwinds_a_parked_call(self):
        with start() as session:
            initial = snapshot(session)
            self.assertEqual(initial.value.cells, ())
            self.assertIsNone(initial.value.result)
            self.cut(session, label("setupProbe", 1, "X", target="slot61"), "absent")
            wrong = label("allocate", 1, "X", source="A")
            self.assertEqual(self.cut(session, wrong, None).events, ())
            self.assertEqual(self.cut(session, replace(wrong, source=N), None).events, ())
            self.cut(session, label("setupProbe", 2, "L", target="slot60"), "absent")
            close(session)
            close(session)
            with self.assertRaises(RuntimeError):
                snapshot(session)

    def test_immutable_boundary_rejects_substitutes_and_ownership_copies(self):
        value = label("read", 1, "X")
        with self.assertRaises(FrozenInstanceError):
            value.op = "wait"
        for invalid in (True, 1.0, "1"):
            with self.assertRaises(ValueError):
                replace(value, edge=invalid)
        with self.assertRaises(ValueError):
            Partial([], None, "open")
        with self.assertRaises(ValueError):
            Event(1, "parent", 1, 1, "read", "R", 3, 5, 4, None, b"short")
        with self.assertRaises(ValueError):
            Snapshot(Partial((), None, "open"), [])
        with start() as session:
            for action in (copy.copy, copy.deepcopy, pickle.dumps):
                with self.assertRaises(TypeError):
                    action(session)

    def test_audit_reconciles_original_cuts_and_worker_order(self):
        with start() as second, start() as first:
            with self.assertRaisesRegex(RuntimeError, "still open"):
                audit(first)
            with self.assertRaises(TypeError):
                audit(object())
            export = self.cut(first, label("setupProbe", 2, "L", target="slot60"), "absent")
            delivery = self.cut(first, label("setupProbe", 1, "X", target="slot61"), "absent")
            close(first)
            close(second)
            checked = audit(first)
            self.assertIs(type(checked), Audit)
            self.assertGreater(checked.identity, 0)
            self.assertNotEqual(checked.identity, audit(second).identity)
            self.assertEqual(audit(second).cleanup, ())
            with self.assertRaises(FrozenInstanceError):
                checked.identity = 0
            self.assertEqual(tuple((event.edge, event.operation, event.returned)
                                   for event in checked.cleanup),
                             ((1, "teardown.supervisor.wait", 0), (2, "teardown.supervisor.wait", 0)))
            self.assertEqual(checked.delivery, delivery.events + checked.cleanup[:1])
            self.assertEqual(checked.export, export.events + checked.cleanup[1:])
            events = export.events + delivery.events + checked.cleanup
            self.assertEqual(tuple(event.serial for event in events), tuple(range(1, len(events) + 1)))
            self.assertTrue(all(event.generation >> 8 == checked.identity for event in events))
            close(first)
            self.assertEqual(audit(first), checked)

    def test_close_unwinds_each_public_barrier(self):
        cmds = (
            (label("setupProbe", 1, "X", target="slot61"), ()),
            (label("allocate", 1, "X"), ("W", "R")),
            (label("configure", 1, "X"), ("W", "R")),
            (label("lift", 1, "X", handle="T"), ("W", "T", "R")),
            (label("dropW", 1, "X", handle="W"), ("T", "R")),
            (label("spawn", 1, "X", handle="T", source="A"), ("C", "T", "R")),
            (label("dropT", 1, "X", handle="T"), ("C", "R")),
            (label("adopt", 1, "Y", handle="C", source="A"), ("C", "R")),
            (label("send", 1, "Y", handle="C", source="A", shape="maximum"), ("C", "R")),
            (label("dropC", 1, "Y", handle="C"), ("R",)),
            (label("exit", 1, "Y", source="A", target="zero"), ("R",)),
            (label("wait", 1, "X", source="A", target="zero"), ("R",)),
            (label("read", 1, "X", handle="R", source="A", shape="maximum", progress="partial"), ("R",)),
            (label("read", 1, "X", handle="R", source="A", shape="maximum", progress="complete"), ("R",)),
            (label("eof", 1, "X", handle="R", target="positiveRead"), ("R",)),
            (label("decode", 1, "X", handle="R", shape="maximum"), ("R",)),
            (label("dropR", 1, "X", handle="R"), ()),
        )
        for index, (last, handles) in enumerate(cmds):
            with self.subTest(index=index, op=last.op), start() as session:
                batches = []
                for stimulus, _ in cmds[:index + 1]:
                    advance(session, stimulus)
                    events = snapshot(session).events
                    self.assertTrue(events)
                    batches.extend(events)
                close(session)
                checked = audit(session)
                self.assertEqual(checked.delivery, tuple(batches) + checked.cleanup)
                self.assertEqual(checked.export, ())
                self.assertEqual(tuple(event.handle for event in checked.cleanup
                                       if event.operation == "teardown.close"), handles)
                self.assertFalse(any(event.operation.startswith("endpoint.") for event in checked.cleanup))
                waits = [event.returned for event in checked.cleanup if event.operation == "teardown.wait"]
                self.assertEqual(waits, [0] if 5 <= index < 11 else [])
                self.assertEqual((checked.cleanup[-1].operation, checked.cleanup[-1].returned),
                                 ("teardown.supervisor.wait", 0))

    def test_paused_read_rejects_second_partial_and_wrong_object(self):
        lane = EDGES[0]
        first = label("read", 1, "X", handle="R", source="A", shape="maximum", progress="partial")
        for bad in (first, replace(first, cause="wrongObject", source="B", progress="complete")):
            with self.subTest(bad=bad), start() as session:
                self.setup_pipe(session, lane)
                self.send_frame(session, lane, "maximum")
                self.wait_child(session, lane)
                partial = self.cut(session, first)
                self.assertEqual(self.cut(session, bad, None).events, ())
                self.assertEqual(self.cut(session, replace(first, progress="complete"), None).events, ())
                close(session)
                checked = audit(session)
                self.assertEqual(checked.delivery[-len(checked.cleanup) - len(partial.events):],
                                 partial.events + checked.cleanup)
                self.assertEqual([event.handle for event in checked.cleanup
                                  if event.operation == "teardown.close"], ["R"])
                self.assertFalse(any(event.operation in ("fixture.spawn", "endpoint.read.exit")
                                     for event in checked.cleanup))

    def test_outer_parks_and_lane_discard_keep_independent_custody(self):
        with start() as session:
            self.cut(session, label("setupProbe", 1, "X", target="slot61"), "absent")
            self.cut(session, label("setupProbe", 2, "L", target="slot60"), "absent")
            parked = (("freezeX", "X", "A"), ("measure", "Y", "A"), ("finishY", "Y", "A"),
                      ("manifest", "X", "A"), ("after", "X", "A"), ("removeX", "X", N), ("log", "L", "A"))
            for op, actor, source in parked:
                self.assertEqual(self.cut(session, label(op, 0, actor, source=source), None).events, ())
            self.cut(session, label("allocate", 1, "X"))
            self.cut(session, label("allocate", 2, "L"))
            discard = label("discard", 1, "X", site="unwind", target="pendingValue")
            self.assertEqual(self.cut(session, discard, None).events, ())
            blocked = self.cut(session, label("configure", 1, "X"), None)
            self.assertEqual(blocked.value.reason, "Local custody is open after an unsupported effect.")
            self.assertTrue(self.cut(session, label("configure", 2, "L")).events)
            close(session)
            self.assertEqual([(event.edge, event.handle) for event in audit(session).cleanup
                              if event.operation == "teardown.close"],
                             [(1, "W"), (1, "R"), (2, "W"), (2, "R")])

    def test_failed_close_preserves_ordered_errors_and_audit(self):
        receive = Channel.receive
        with start() as session:
            export = self.cut(session, label("setupProbe", 2, "L", target="slot60"), "absent")
            delivery = self.cut(session, label("setupProbe", 1, "X", target="slot61"), "absent")
            altered = []

            def bad_final(channel):
                reply = receive(channel)
                if not altered:
                    reply[4].append(["parent", 1, "teardown.close", "T", 61, None, 0, None, None])
                    altered.append(reply)
                return reply

            with patch.object(Channel, "receive", bad_final):
                with self.assertRaises(BaseExceptionGroup) as caught:
                    close(session)
            worker_error, conversion_error = caught.exception.exceptions
            self.assertRegex(str(worker_error.exceptions[0]), "event fields or emitter")
            self.assertRegex(str(conversion_error), "event fields or emitter")
            checked = audit(session)
            self.assertEqual(checked.delivery, delivery.events + checked.cleanup[:1])
            self.assertEqual(checked.export, export.events + checked.cleanup[1:])
            self.assertEqual([(event.edge, event.operation, event.returned) for event in checked.cleanup],
                             [(1, "teardown.supervisor.wait", 0), (2, "teardown.supervisor.wait", 0)])
            close(session)
            self.assertEqual(audit(session), checked)


class CustodyFaultTests(unittest.TestCase):
    def request(self, worker, op, cause=N, shape=N, progress=N):
        return worker.exchange([op, cause, shape, progress])

    def to_child(self, worker, *, transfer=N, adopt=N):
        for step in ("setupProbe", "allocate", "configure", "lift", "dropW", "spawn"):
            self.request(worker, step)
        self.request(worker, "dropT", transfer)
        return self.request(worker, "adopt", adopt)

    def to_reader(self, worker, *, send=N, transfer=N, shape="one"):
        self.to_child(worker, transfer=transfer)
        next_op, _, _, _ = self.request(worker, "send", send, shape)
        if next_op == "dropC":
            self.request(worker, "dropC")
        self.request(worker, "exit")
        self.request(worker, "wait")

    def test_adopt_checks_actual_close_on_exec_readback(self):
        for edge, *_ in EDGES:
            with self.subTest(edge=edge), fixture(edge) as worker:
                next_op, result, _, events = self.to_child(worker, adopt="missingCloexec")
                self.assertEqual((next_op, result), ("exit", "refused"))
                self.assertIn("fixture.clearCloexec", [event[2] for event in events])
                self.assertIn("endpoint.close", [event[2] for event in events])
                clear = next(event for event in events if event[2] == "fixture.clearCloexec")
                readback = events[events.index(clear) + 1]
                self.assertEqual((clear[3], clear[6]), ("C", 0))
                self.assertEqual((readback[2], readback[3], readback[4], readback[6]),
                                 ("endpoint.adopt.fcntl", "C", clear[4], 0))
                self.assertEqual(events[-1][7], "RuntimeError")

    def test_short_and_zero_writes_cancellation_and_expiry(self):
        for edge, *_ in EDGES:
            for cause, returned in (("shortWrite", [17]), ("zeroWrite", [0]),
                                    ("cancel", []), ("expired", [])):
                with self.subTest(edge=edge, cause=cause), fixture(edge) as worker:
                    self.to_child(worker)
                    next_op, result, _, events = self.request(worker, "send", cause, "one")
                    self.assertEqual((next_op, result), ("exit", "refused"))
                    writes = [event[6] for event in events if event[2] == "endpoint.write.exit"]
                    self.assertEqual(writes, returned)
                    self.assertIn("endpoint.close", [event[2] for event in events])
                    if returned:
                        extent, = returned
                        limit, = [event for event in events if event[2] == "fixture.writeLimit"]
                        write, = [event for event in events if event[2] == "endpoint.write.exit"]
                        digest = sha256(frame_for(edge, "one")[:extent]).hexdigest()
                        self.assertEqual((limit[5], limit[8], write[8]), (extent, digest, digest))
                    else:
                        self.assertEqual([event[6] for event in events if event[2] == "endpoint.cancelled"],
                                         [int(cause == "cancel")])
                        self.assertEqual(events[-1][7],
                                         "TimeoutError:None" if cause == "expired" else "RuntimeError")

    def test_receive_errors_and_duplicate_use(self):
        for edge, _, _, _, _, cap in EDGES:
            scenarios = (
                ("overflow", N, "overflow", "maximum", "ValueError"),
                ("malformed", N, "malformed", "one", "ReturnRefused"),
                ("otherKind", N, "otherKind", "one", "ReturnRefused"),
                (N, "stray", "wouldBlock", "one", "BlockingIOError"),
                (N, N, "cancel", "one", "RuntimeError"),
                (N, N, "expired", "one", "TimeoutError"),
            )
            for send, transfer, cause, shape, error in scenarios:
                with self.subTest(edge=edge, cause=cause), fixture(edge) as worker:
                    self.to_reader(worker, send=send, transfer=transfer, shape=shape)
                    step, result, _, events = self.request(worker, "read", cause, shape, "complete")
                    self.assertEqual((step, result), ("duplicate", "refused"))
                    exit_event, = [event for event in events if event[2] == "endpoint.receive.exit"]
                    self.assertEqual(exit_event[7].split(":")[0], error)
                    reads = [event for event in events if event[2] == "endpoint.read.exit"]
                    if cause == "overflow":
                        self.assertEqual(sum(event[6] for event in reads), cap + 1)
                        self.assertTrue(all(event[6] > 0 for event in reads))
                    if cause == "wouldBlock":
                        self.assertEqual(reads[-1][7], f"BlockingIOError:{errno.EAGAIN}")
                        self.assertNotIn(0, [event[6] for event in reads])
                    if cause in ("cancel", "expired"):
                        self.assertEqual(reads, [])
                    self.assertEqual(self.request(worker, "duplicate")[1], "refused")

    def test_checked_close_does_not_retry_reused_number(self):
        for edge, *_ in EDGES:
            with self.subTest(edge=edge), fixture(edge) as worker:
                self.to_reader(worker)
                _, result, claims, events = self.request(worker, "read", "closeFault", "one", "complete")
                self.assertEqual(result, "refused")
                self.assertIn(["R", "closePhase", "uncertain"], claims)
                self.assertEqual(sum(event[2] == "endpoint.close.attempt" for event in events), 1)
                failed, = [event for event in events if event[2] == "endpoint.close"]
                reused, = [event for event in events if event[2] == "fixture.reuse"]
                self.assertEqual((failed[4], failed[6], failed[7]),
                                 (reused[4], None, f"InterruptedError:{errno.EINTR}"))
                self.assertEqual(reused[5], failed[4])
                self.assertNotIn("sample.afterClose", [event[2] for event in events])
                self.assertEqual(self.request(worker, "duplicate")[1], "refused")
                cleanup = worker.close()
                self.assertIn("teardown.sentinelIntact", [event[2] for event in cleanup])
                intact, = [event for event in cleanup if event[2] == "teardown.sentinelIntact"]
                self.assertEqual((intact[4], intact[8]), (reused[4], reused[8]))
                self.assertFalse(any(event[2] == "teardown.close.attempt" and event[3] == "R"
                                     for event in cleanup))

    def test_successful_receive_also_spends_registration(self):
        for edge, *_ in EDGES:
            with self.subTest(edge=edge), fixture(edge) as worker:
                self.to_reader(worker)
                self.request(worker, "read", shape="one", progress="complete")
                self.request(worker, "eof")
                self.request(worker, "decode", shape="one")
                self.assertEqual(self.request(worker, "dropR")[1], "ok")
                _, result, _, events = self.request(worker, "duplicate")
                self.assertEqual(result, "refused")
                self.assertEqual([event[2] for event in events], ["endpoint.deadlineNs",
                                                                "endpoint.receive.duplicate"])

    def test_private_fault_write_records_changed_bytes_and_overflow(self):
        for edge, *_ in EDGES:
            for cause in ("malformed", "otherKind", "overflow"):
                with self.subTest(edge=edge, cause=cause), fixture(edge) as worker:
                    self.to_child(worker)
                    step, result, _, events = self.request(worker, "send", cause, "one")
                    self.assertEqual((step, result), ("exit", "ok"))
                    frame = frame_for(edge, "one")
                    write, = [event for event in events if event[2] == "endpoint.write.exit"]
                    self.assertEqual(write[6], len(frame))
                    if cause == "overflow":
                        extra, = [event for event in events if event[2] == "fixture.appendByte"]
                        self.assertEqual(extra[5:9], [1, 1, None, sha256(b"x").hexdigest()])
                        self.assertLess(events.index(write), events.index(extra))
                        self.assertEqual(write[8], sha256(frame).hexdigest())
                    else:
                        changed = (b"BAD!" + frame[4:] if cause == "malformed"
                                   else frame[:5] + bytes((3 - edge,)) + frame[6:])
                        limit, = [event for event in events if event[2] == "fixture.writeLimit"]
                        self.assertLess(events.index(limit), events.index(write))
                        self.assertEqual((limit[5], limit[8], write[8]),
                                         (len(changed), sha256(changed).hexdigest(), sha256(changed).hexdigest()))

    def test_rejected_supervisor_cut_stays_raw_and_can_be_closed(self):
        receive = Channel.receive
        changes = (
            (lambda reply: reply.__setitem__(2, "ok"), "barrier"),
            (lambda reply: reply[3].append(reply[3][0][:]), "duplicate"),
            (lambda reply: reply[4][0].__setitem__(1, True), "event fields"),
            (lambda reply: reply[4][0].__setitem__(8, "A" * 64), "event fields"),
            (lambda reply: reply.__setitem__(5, "a" * 64), "inheritance proof"),
        )
        for change, message in changes:
            with self.subTest(message=message), fixture(1) as worker:
                def corrupt(channel):
                    reply = receive(channel)
                    change(reply)
                    return reply

                with patch.object(Channel, "receive", corrupt), self.assertRaisesRegex(FixtureError, message):
                    self.request(worker, "setupProbe")
                self.assertEqual(len(worker.rejected), 1)
                self.assertEqual(worker.rejected[0][0], "cut")
                self.assertEqual(worker.close(), [])
                self.assertEqual(worker.final_status, 0)

    def test_final_claims_must_agree_with_teardown_samples(self):
        receive = Channel.receive
        with fixture(1) as worker:
            self.request(worker, "setupProbe")
            self.request(worker, "allocate")

            def omit_claim(channel):
                reply = receive(channel)
                reply[3].pop()
                return reply

            with patch.object(Channel, "receive", omit_claim), self.assertRaises(BaseExceptionGroup) as caught:
                worker.close()
            self.assertRegex(str(caught.exception.exceptions[0]), "claims disagree")
            self.assertEqual(worker.final_status, 0)
            self.assertEqual([row[3] for row in worker.close_events if row[2] == "teardown.close"], ["W", "R"])

    def test_control_write_failure_still_reaps_parked_child_and_supervisor(self):
        with fixture(1) as worker:
            for step in ("setupProbe", "allocate", "configure", "lift", "dropW", "spawn"):
                self.request(worker, step)
            with patch.object(worker.channel, "send", side_effect=BrokenPipeError(errno.EPIPE, "control")):
                with self.assertRaises(BrokenPipeError):
                    self.request(worker, "dropT")
            with self.assertRaises(BaseExceptionGroup) as caught:
                worker.close()
            self.assertRegex(str(caught.exception.exceptions[0]), "closed its control stream")
            self.assertEqual(worker.final_status, 1)
            self.assertFalse(worker.killed)
            self.assertEqual(worker.rejected[0][0], "failed")
            self.assertEqual([(row[0], row[3]) for row in worker.close_events if row[2] == "teardown.close"],
                             [("child", "C"), ("parent", "T"), ("parent", "R")])
            self.assertEqual([(row[3], row[6]) for row in worker.close_events if row[2] == "teardown.wait"],
                             [("A", 0)])

    def test_child_relay_checks_claims_proof_and_emitter_before_merge(self):
        proof = "a" * 64
        claim = ["C", "life", "owned"]
        row = ["child", 4, "sample.identity", "C", 61, None, None, None, proof]
        cases = (
            ([claim, claim], [row], proof, {}, "duplicate"),
            ([claim], [row], proof, {("C", "life"): "owned"}, "overlap"),
            ([claim], [row], None, {}, "inheritance proof"),
            ([claim], [["parent", *row[1:]]], proof, {}, "event fields or emitter"),
        )
        for claims, events, observed_proof, present, message in cases:
            with self.subTest(message=message):
                reply = ["cut", "adopt", None, claims, events, observed_proof]
                parent = Parent(1, None)
                parent.cells.update(present)
                parent.child_channel = SimpleNamespace(receive=lambda: reply, received=b"rejected wire")
                with self.assertRaisesRegex(FixtureError, message):
                    parent.relay((("adopt", None),), proof=proof)
                self.assertEqual(parent.cells, present)
                self.assertEqual(parent.events, [])
                self.assertEqual(parent.rejected_child_replies, [b"rejected wire"])
