"""Expected-only perturbations and coordinator-owned session integration."""

import ast
from dataclasses import replace
from hashlib import sha256
import os
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from custody_compare import _Ledger, _compare, compare, replay, replay_corpus
from custody_itf import InvalidEvidence
from custody_types import Event, Observation, Partial, Snapshot

from test_custody_itf import encoded, entry_for, envelope, last, put, repinned


def make_row(stimulus, result, **cells):
    root = envelope((stimulus, result))
    for key, atom in cells.items():
        put(root, 1, tuple(key.split("__")), atom)
    return repinned(root)[1]


def probe_row():
    return make_row(last("setupProbe", "D", "X", target="slot61"), "absent", D__none__setup="free")


def probe_snapshot():
    return Snapshot(Partial(((("D", "none", "setup"), ("free", "none", "none")),), "absent", "local probe"),
                    (Event(1, "X", 1, 1, "probe", "none", 61, None, None, "EBADF", None),))


class CustodyCompareTest(unittest.TestCase):
    def test_expected_only_perturbations_preserve_actual(self):
        expected, actual = probe_row(), probe_snapshot()
        self.assertEqual(compare(expected, actual).status, "partial")
        state = tuple((tag, ("occupied", "none", "none") if tag == ("D", "none", "setup") else cell)
                      for tag, cell in expected.state)
        for changed in (replace(expected, state=state), replace(expected, result="refused")):
            self.assertEqual(compare(changed, actual).status, "mismatch")
        self.assertEqual(compare(expected, actual).checked, (("D", "none", "setup"),))

    def test_full_observations_check_stable_claims_and_require_independent_evidence(self):
        row = probe_row()
        state = tuple((tag, ("1", "none", "none") if tag == ("E", "none", "receiveCount") else cell)
                      for tag, cell in row.state)
        actual = Snapshot(Observation(state, row.last, row.result, row.violations, False), ())
        changed = compare(row, actual)
        self.assertEqual(changed.status, "mismatch")
        self.assertIn("cell E/none/receiveCount", changed.differences)
        correct = replace(actual, value=replace(actual.value, state=row.state))
        self.assertIn("full observation lacks independent whole-machine evidence", compare(row, correct).differences)

    def test_snapshot_rejects_reversed_and_duplicate_event_serials(self):
        close = Event(1, "X", 7, 1, "close", "T", 61, None, 0, None, None)
        checked = Event(2, "X", 7, 1, "slotFree", "T", 61, None, None, "EBADF", None)
        partial = Partial((), None, "local close")
        for case, events in (("reversed", (checked, close)), ("duplicate", (close, close, checked))):
            with self.subTest(case=case), self.assertRaisesRegex(ValueError, r"\AInvalid event ordering\.\Z"):
                Snapshot(partial, events)

    def test_missing_none_claim_is_distinct_from_unobserved(self):
        row = make_row(last("dropT", "D", "X", handle="T"), "ok",
                       D__T__life="released", D__T__number="free", D__T__attempted="yes", D__T__closePhase="settled")
        tags = {"life", "number", "nonblocking", "cloexec", "attempted", "closePhase"}
        cells = tuple((tag, cell) for tag, cell in row.state if tag[:2] == ("D", "T") and tag[2] in tags)
        events = (
            Event(1, "X", 7, 1, "close", "T", 61, None, 0, None, None),
            Event(2, "X", 7, 1, "slotFree", "T", 61, None, None, "EBADF", None),
            Event(3, "X", 7, 1, "spawnedExit", "none", None, None, 0, None, None),
        )
        debt = ("D", "none", "transferDebt")
        base = Snapshot(Partial(tuple(sorted((*cells, (debt, ("none",) * 3)))), "ok", "local close"), events)
        observed = compare(row, base)
        self.assertEqual(observed.status, "partial")
        self.assertIn(debt, observed.checked)
        missing = replace(base, value=replace(base.value, cells=cells))
        unobserved = compare(row, missing)
        self.assertEqual(unobserved.status, "mismatch")
        self.assertNotIn(debt, unobserved.checked)
        self.assertEqual(unobserved.differences, ("missing or inconsistent measured cells",))

        close, checked, exited = events
        wrong_operation = "missing, surplus or out-of-order raw operation"
        for case, changed, reason in (
            ("reversed operations", tuple(replace(event, serial=i) for i, event in enumerate(reversed(events), 1)),
             wrong_operation),
            ("duplicate operation", (close, replace(close, serial=2), replace(checked, serial=3),
                                     replace(exited, serial=4)), wrong_operation),
            ("different generation", (close, replace(checked, generation=8), exited), "close and resample identity"),
            ("failed close", (replace(close, returned=None, error="EIO"), checked, exited),
             "unexpected raw effect close"),
            ("surplus exit", (*events, replace(exited, serial=4)), wrong_operation),
        ):
            with self.subTest(case=case):
                report = compare(row, replace(base, events=changed))
                self.assertEqual(report.status, "mismatch")
                self.assertEqual(report.differences, (reason,))

    def test_support_does_not_turn_failure_into_unsupported(self):
        row, actual = probe_row(), probe_snapshot()
        self.assertEqual(compare(row, replace(actual, events=())).status, "mismatch")
        self.assertEqual(compare(row, Snapshot(Partial((), None, "unsupported"), ())).status, "mismatch")
        init = repinned(envelope())[0]
        self.assertEqual(compare(init, Snapshot(Partial((), None, "unobserved init"), ())).status, "unsupported")
        self.assertEqual(compare(init, Snapshot(Partial((), "skipped", "unobserved init"), ())).status, "mismatch")

    def test_positive_read_extent_and_fresh_object(self):
        row = make_row(last("read", "D", "X", handle="R", source="A", shape="maximum", progress="complete"),
                       "ok", D__none__readProgress="complete", D__none__readShape="maximum",
                       D__none__receiveObject="A", D__none__receiveSource="A", D__none__receiveCount="1",
                       D__none__ioObserved="yes")
        keys = {"readProgress", "readShape", "receiveObject", "receiveSource", "receiveCount", "ioObserved"}
        cells = tuple((tag, value) for tag, value in row.state if tag[:2] == ("D", "none") and tag[2] in keys)
        content_pin = sha256(b"reader unit vector").digest()
        events = (
            Event(12, "X", 2, 1, "receiveEnter", "R", 9, 5, 5, None, None),
            Event(13, "X", 2, 1, "read", "R", 9, 4809, 4808, None, content_pin),
        )
        actual = Snapshot(Partial(cells, "ok", "local read"), events)
        self.assertEqual(compare(row, actual).status, "partial")
        for change in ({"returned": 17}, {"requested": 0}, {"edge": 2}, {"owner": "Y"}, {"digest": None}):
            got = replace(actual, events=(events[0], replace(events[1], **change)))
            self.assertEqual(compare(row, got).status, "mismatch")
        wrong = replace(actual, events=(replace(events[0], returned=8), events[1]))
        self.assertEqual(compare(row, wrong).status, "mismatch")
        ledger = _Ledger(replay=True)
        ledger.serial = 11
        lane = ledger.edges[1]
        lane.stage = "wait"
        lane.waited = True
        lane.child_generation = 5
        lane.descriptors["R"] = (9, "X", 2)
        lane.written = (4808, content_pin)
        self.assertEqual(_compare(row, actual, ledger).status, "partial")
        stale = replace(actual, events=(replace(events[0], serial=14), replace(events[1], serial=15)))
        self.assertEqual(_compare(row, stale, ledger).status, "mismatch")

    def test_replay_driver_passes_one_label_only_and_retains_failures(self):
        root = envelope((last("select", actor="L", selection="armed"), "ok"))
        rows = repinned(root)
        entry = entry_for(encoded(root), 2)
        owner = object()
        calls = []

        def advance(session, stimulus):
            self.assertIs(session, owner)
            calls.append(("advance", stimulus))

        session = SimpleNamespace(
            start=lambda: owner,
            snapshot=lambda token: calls.append(("snapshot", token)) or Snapshot(Partial((), None, "outer"), ()),
            advance=advance,
            close=lambda token: calls.append(("close", token)),
        )
        with patch.dict("sys.modules", {"custody_session": session}), patch("custody_compare.read_trace", return_value=rows):
            reports = replay(Path("."), entry)
        self.assertEqual([r.status for r in reports], ["unsupported", "unsupported"])
        self.assertEqual(calls, [("snapshot", owner), ("advance", rows[1].last), ("snapshot", owner), ("close", owner)])
        with patch.dict("sys.modules", {
            "custody_session": replace_namespace(session, snapshot=lambda _: (_ for _ in ()).throw(ValueError("cut")),
                                                 close=lambda _: (_ for _ in ()).throw(OSError("cleanup"))),
        }), patch("custody_compare.read_trace", return_value=rows), self.assertRaises(ExceptionGroup) as group:
            replay(Path("."), entry)
        self.assertEqual(tuple(type(e) for e in group.exception.exceptions), (ValueError, OSError))

    def test_replay_rejects_control_before_read_or_session_import(self):
        raw = b"unused"
        entry = entry_for(raw, 33, control="origin_effect_control")
        with patch("custody_compare.read_trace") as reader, self.assertRaisesRegex(InvalidEvidence, "control"):
            replay(Path("."), entry)
        reader.assert_not_called()


def replace_namespace(namespace, **changes):
    return SimpleNamespace(**(vars(namespace) | changes))


@unittest.skipUnless(os.environ.get("CUSTODY_TRACE_ROOT") and os.environ.get("CUSTODY_EVIDENCE_ROOT"),
                     "coordinator must provision both original private roots")
class CustodyIntegrationTest(unittest.TestCase):
    def test_original_corpus_through_joined_public_session(self):
        relevant = {
            "nominal_run": {1, 2},
            "maximum_complete_run": {1, 2},
            "maximum_split_run": {1, 2},
            "setup60_collision_run": {2},
            "setup61_collision_run": {1},
            "setup60_error_run": {2},
            "setup61_error_run": {1},
            "E_wrongObject_run": {2},
            "D_wrongObject_run": {1},
            "E_live_wait_challenge_run": {2},
            "D_live_wait_challenge_run": {1},
            "origin_twin_run": {1},
            "wait_twin_run": {1},
        }
        measurements = set()

        def consume(entry, row, actual, report):
            name = entry.name.removesuffix(".itf.json")
            if name in relevant and report.status == "partial":
                measurements.add((name, row.last.edge, row.last.op, row.last.cause, row.last.site))
            self.assertNotEqual(report.status, "complete")
            self.assertTrue(report.status == "partial" or report.differences)
            if row.index == 0:
                self.assertEqual(report.status, "unsupported")
            if report.status == "partial":
                self.assertTrue(actual.events)

        accounting = []
        self.assertEqual(replay_corpus(Path(os.environ["CUSTODY_TRACE_ROOT"]),
                                       Path(os.environ["CUSTODY_EVIDENCE_ROOT"]), consume,
                                       publish=accounting.append),
                         (1715, 142873, 141158))
        self.assertEqual(len(accounting), 1)
        totals = accounting[0]
        self.assertEqual((totals["rows"], totals["sessionsClosed"], totals["completeCuts"], totals["completeTraces"]),
                         (142873, 1715, 0, 0))
        self.assertEqual(sum(count for _, count in totals["requested"]), 142873)
        self.assertIs(totals["accepted"], False)
        for name, edges in relevant.items():
            for edge in edges:
                if name in ("nominal_run", "maximum_complete_run", "maximum_split_run"):
                    required = {"setupProbe", "allocate", "configure", "lift", "dropW", "spawn", "dropT", "adopt",
                                "send", "dropC", "exit", "wait", "read", "eof", "decode", "dropR"}
                elif "wrongObject" in name or "live_wait" in name or "twin" in name:
                    required = {"read"}
                else:
                    required = {"setupProbe"}
                with self.subTest(run=name, edge=edge):
                    self.assertTrue(required <= {op for n, e, op, _, _ in measurements if n == name and e == edge})
        for name, edge in (("E_wrongObject_run", 2), ("D_wrongObject_run", 1), ("origin_twin_run", 1)):
            self.assertIn((name, edge, "read", "wrongObject", "read"), measurements)
        for name, edge in (("E_live_wait_challenge_run", 2), ("D_live_wait_challenge_run", 1), ("wait_twin_run", 1)):
            self.assertIn((name, edge, "read", "none", "exit"), measurements)

    def test_endpoint_import_boundary(self):
        service = Path(__file__).parent
        reader_names = {"custody_itf", "custody_inventory", "custody_compare", "test_custody_itf",
                        "test_custody_inventory", "test_custody_compare"}
        for filename in ("custody_session.py", "custody_fixture.py", "delivery_pipe.py", "delivery_return.py"):
            tree = ast.parse((service / filename).read_bytes())
            imports = set()
            for node in ast.walk(tree):
                if isinstance(node, ast.ImportFrom):
                    imports.add((node.module or "").split(".")[0])
                elif isinstance(node, ast.Import):
                    imports.update(alias.name.split(".")[0] for alias in node.names)
            with self.subTest(file=filename):
                self.assertTrue(reader_names.isdisjoint(imports))


if __name__ == "__main__":
    unittest.main()
