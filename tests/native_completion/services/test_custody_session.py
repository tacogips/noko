"""Exercise custody endpoints on explicit private inputs, independently of traces."""

from contextlib import contextmanager
import copy
from dataclasses import FrozenInstanceError, replace
import errno
import pickle
import unittest

from custody_fixture import Worker, frame_for
from custody_session import IncompleteObservation, advance, close, observe, snapshot, start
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
                all_events = sorted(event.serial for ledger in session._ledger.values() for event in ledger)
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
            edge, name, parent, _, _, _ = lane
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
                    payload = [event for event in session._cleanup_events
                               if event.operation == "teardown.payloadRead"]
                    self.assertEqual(sum(event.returned for event in payload), len(frame_for(edge, "one")))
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
                self.assertEqual(self.request(worker, "duplicate")[1], "refused")
                cleanup = worker.close()
                self.assertIn("teardown.sentinelIntact", [event[2] for event in cleanup])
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
