"""Expected-only perturbations and coordinator-owned session integration."""

import ast
from dataclasses import replace
from hashlib import sha256
import os
import sys
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from custody_compare import Comparison, _Ledger, _compare, compare, replay, replay_corpus
from custody_events import INIT, LOCAL, UNSUPPORTED, reconcile_cleanup
from custody_itf import CASES, Entry, InvalidEvidence, decode
from custody_types import Event, Observation, Partial, Snapshot, Stimulus

from test_custody_events import drop_t_raw, events, probe_raw, validated_rows
from test_custody_itf import encoded, entry_for, envelope, last, put, repinned


def make_row(stimulus, result, **cells):
    root = envelope((stimulus, result))
    for key, atom in cells.items():
        put(root, 1, tuple(key.split("__")), atom)
    return repinned(root)[1]


def probe_row():
    return make_row(last("setupProbe", "D", "X", target="slot61"), "absent", D__none__setup="free")


def probe_snapshot():
    return Snapshot(Partial(((("D", "none", "setup"), ("free", "none", "none")),), "absent", LOCAL),
                    events(probe_raw(61)))


class CustodyCompareTest(unittest.TestCase):
    def test_expected_only_perturbations_preserve_actual(self):
        expected, actual = probe_row(), probe_snapshot()
        self.assertEqual(compare(expected, actual).status, "partial")
        state = tuple((tag, ("occupied", "none", "none") if tag == ("D", "none", "setup") else cell)
                      for tag, cell in expected.state)
        for changed, difference in ((replace(expected, state=state), "cell D/none/setup"),
                                    (replace(expected, result="refused"), "result")):
            report = compare(changed, actual)
            self.assertEqual(report.status, "mismatch")
            self.assertEqual(report.differences, (difference,))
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
        close, checked = events(drop_t_raw(61, 303))[7:9]
        partial = Partial((), None, "local close")
        for case, batch in (("reversed", (checked, close)), ("duplicate", (close, close, checked))):
            with self.subTest(case=case), self.assertRaisesRegex(ValueError, r"\AInvalid event ordering\.\Z"):
                Snapshot(partial, batch)

    def test_missing_none_claim_is_distinct_from_unobserved(self):
        row = make_row(last("dropT", "D", "X", handle="T"), "ok",
                       D__T__life="released", D__T__number="free", D__T__attempted="yes", D__T__closePhase="settled")
        tags = {"life", "number", "nonblocking", "cloexec", "attempted", "closePhase"}
        cells = tuple((tag, cell) for tag, cell in row.state if tag[:2] == ("D", "T") and tag[2] in tags)
        batch = events(drop_t_raw(61, 303))
        debt = ("D", "none", "transferDebt")
        base = Snapshot(Partial(tuple(sorted((*cells, (debt, ("none",) * 3)))), "ok", LOCAL), batch)
        observed = compare(row, base)
        self.assertEqual(observed.status, "partial")
        self.assertIn(debt, observed.checked)
        missing = replace(base, value=replace(base.value, cells=cells))
        unobserved = compare(row, missing)
        self.assertEqual(unobserved.status, "mismatch")
        self.assertNotIn(debt, unobserved.checked)
        self.assertEqual(unobserved.differences, ("missing or inconsistent measured cells",))

        def renumber(stream):
            return tuple(replace(event, serial=serial) for serial, event in enumerate(stream, 1))

        for case, changed, reason in (
            ("reversed operations", renumber((*batch[:6], batch[8], batch[7], batch[6], *batch[9:])),
             "missing, surplus or out-of-order raw operation endpoint.close.attempt"),
            ("duplicate operation", renumber((*batch[:7], batch[6], *batch[7:])),
             "missing, surplus or out-of-order raw operation endpoint.close"),
            ("different generation", (*batch[:8], replace(batch[8], generation=8 << 8 | 16 | 3), *batch[9:]),
             "foreign event generation"),
            ("failed close", (*batch[:7], replace(batch[7], returned=None, error="OSError:5"), *batch[8:]),
             "unexpected raw effect endpoint.close"),
            ("surplus exit", renumber((*batch, batch[-2])), "surplus raw evidence"),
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
        self.assertEqual(compare(init, Snapshot(Partial((), None, INIT), ())).status, "unsupported")
        self.assertEqual(compare(init, Snapshot(Partial((), "skipped", INIT), ())).status, "mismatch")

    def test_positive_read_extent_and_fresh_object(self):
        ledger = _Ledger(replay=True)
        for row, actual in validated_rows():
            if row.last.op == "read":
                break
            self.assertEqual(_compare(row, actual, ledger).status, "partial")
        self.assertEqual(compare(row, actual).status, "partial")
        batch = actual.events
        for change, reason in (
            ({"returned": 17}, "unexpected read extent"),
            ({"requested": 0}, "unexpected raw effect endpoint.read.exit"),
            ({"edge": 2}, "cross-edge event"),
            ({"owner": "child"}, "raw event owner"),
            ({"digest": None}, "unexpected raw effect endpoint.read.exit"),
        ):
            changed = replace(batch[4], **change)
            got = replace(actual, events=(*batch[:4], changed, *batch[5:]))
            self.assertEqual(compare(row, got).differences, (reason,))
        wrong = replace(actual, events=(replace(batch[0], returned=8), *batch[1:]))
        self.assertEqual(_compare(row, wrong, ledger).differences, ("unexpected raw effect endpoint.receive.enter",))
        self.assertEqual(_compare(row, actual, ledger).status, "partial")
        stale = replace(actual, events=tuple(replace(event, serial=event.serial + len(batch)) for event in batch))
        self.assertEqual(_compare(row, stale, ledger).differences, ("claims at unsupported cut",))

    def test_nominal_probe_final_pair(self):
        row = make_row(last("setupProbe", "E", "L", target="slot60"), "absent", E__none__setup="free")
        actual = Snapshot(Partial(((("E", "none", "setup"), ("free", "none", "none")),), "absent", LOCAL), (
            Event(1, "parent", 288, 2, "endpoint.prepare.enter", "control", None, None, None, None, None),
            Event(2, "parent", 288, 2, "endpoint.setupProbe", "control", 60, 1, None, "OSError:9", None),
        ))
        self.assertEqual(compare(row, actual).checked, (("E", "none", "setup"),))
        self.assertEqual(compare(row, actual).status, "partial")
        shifted = replace(actual, events=tuple(replace(event, serial=event.serial - 1) for event in actual.events))
        self.assertEqual(compare(row, shifted).differences, ("nonpositive event serial",))

    def test_real_six_cut_probe_and_checked_cleanup(self):
        # Exercise the first six stimuli against real endpoints in an isolated session.
        import custody_session as api

        fixture = envelope(
            (last("select", actor="L", selection="armed"), "ok"),
            (last("entryProbe", actor="L", site="entry60", target="slot60"), "absent"),
            (last("entryProbe", actor="L", site="entry61", target="slot61"), "absent"),
            (last("freezeL", actor="L", source="A"), "ok"),
            (last("setupProbe", "E", "L", target="slot60"), "absent"),
        )
        put(fixture, 5, ("E", "none", "setup"), "free")
        rows = repinned(fixture)
        ledger = _Ledger(replay=True)
        with api.start() as session:
            for row in rows:
                if row.index:
                    api.advance(session, row.last)
                actual = api.snapshot(session)
                self.assertEqual(api.snapshot(session), actual)
                report = _compare(row, actual, ledger)
                if row.index < 5:
                    self.assertEqual((report.status, actual.events), ("unsupported", ()))
                else:
                    self.assertEqual((report.status, report.checked), ("partial", (("E", "none", "setup"),)))
        record = api.audit(session)
        reconcile_cleanup(ledger.prefix, record.identity, actual.events, record.delivery,
                          record.export, record.cleanup)

    def test_replay_driver_passes_one_label_only_and_retains_failures(self):
        root = envelope((last("select", actor="L", selection="armed"), "ok"))
        rows = repinned(root)
        entry = entry_for(encoded(root), 2)
        owner = object()
        calls = []

        def advance(session, stimulus):
            self.assertIs(session, owner)
            calls.append(("advance", stimulus))

        snapshots = iter((INIT, UNSUPPORTED))

        def snapshot(token):
            calls.append(("snapshot", token))
            return Snapshot(Partial((), None, next(snapshots)), ())

        def audit(token):
            calls.append(("audit", token))
            return SimpleNamespace(identity=7, delivery=(), export=(), cleanup=())

        session = SimpleNamespace(
            start=lambda: owner, snapshot=snapshot, advance=advance,
            close=lambda token: calls.append(("close", token)), audit=audit, Audit=SimpleNamespace,
        )
        with patch.dict("sys.modules", {"custody_session": session}), patch("custody_compare.read_trace", return_value=rows):
            reports = replay(Path("."), entry)
        self.assertEqual([r.status for r in reports], ["unsupported", "unsupported"])
        self.assertEqual(calls, [("snapshot", owner), ("advance", rows[1].last), ("snapshot", owner), ("close", owner), ("audit", owner)])
        with patch.dict("sys.modules", {
            "custody_session": replace_namespace(session, snapshot=lambda _: (_ for _ in ()).throw(ValueError("cut")),
                                                 close=lambda _: (_ for _ in ()).throw(OSError("cleanup"))),
        }), patch("custody_compare.read_trace", return_value=rows), self.assertRaises(ExceptionGroup) as group:
            replay(Path("."), entry)
        self.assertEqual(tuple(type(e) for e in group.exception.exceptions), (ValueError, OSError))
        self.assertEqual(group.exception.custody_audit.identity, 7)
        self.assertEqual(calls[-1], ("audit", owner))

    def test_replay_rejects_control_before_read_or_session_import(self):
        raw = b"unused"
        entry = entry_for(raw, 33, control="origin_effect_control")
        with (
            patch.dict("sys.modules", {"custody_session": None}),
            patch("custody_compare.read_trace") as reader,
            self.assertRaisesRegex(InvalidEvidence, "control"),
        ):
            replay(Path("."), entry)
        reader.assert_not_called()


def replace_namespace(namespace, **changes):
    return SimpleNamespace(**(vars(namespace) | changes))


class NominalProbeRegressionTest(unittest.TestCase):
    setup = ("E", "none", "setup")

    def pinned_rows(self):
        fixture = Path(__file__).parent / "regressions" / "custody" / "nominal-probe.itf.json"
        raw = fixture.read_bytes()
        # Use a test-only directed name that satisfies the decoder grammar.
        entry = Entry("directed", 0, "part00", "nominal_probe_regression_run.itf.json", 81_634,
                      bytes.fromhex("53ea92ddefbc8c3c2c4297a84c036d4f65e2222ba69c5f18862475f5cb23d56a"),
                      6, CASES)
        self.assertEqual(len(raw), entry.size)
        self.assertEqual(sha256(raw).digest(), entry.sha256)
        return decode(raw, entry)

    def probe(self, generation):
        return Snapshot(Partial(((self.setup, ("free", "none", "none")),), "absent", LOCAL), (
            Event(1, "parent", generation, 2, "endpoint.prepare.enter", "control", None, None, None, None, None),
            Event(2, "parent", generation, 2, "endpoint.setupProbe", "control", 60, 1, None, "OSError:9", None),
        ))

    def test_pinned_nominal_probe_through_public_session(self):
        import custody_session as api

        rows = self.pinned_rows()
        n = "none"
        self.assertEqual(tuple((row.index, row.last, row.result) for row in rows), (
            (0, Stimulus("init", 0, n, n, n, n, n, n, n, n, n), "skipped"),
            (1, Stimulus("select", 0, "L", n, n, n, n, "select", "armed", n, n), "ok"),
            (2, Stimulus("entryProbe", 0, "L", n, n, n, n, "entry60", n, n, "slot60"), "absent"),
            (3, Stimulus("entryProbe", 0, "L", n, n, n, n, "entry61", n, n, "slot61"), "absent"),
            (4, Stimulus("freezeL", 0, "L", n, "A", n, n, "freezeL", n, n, n), "ok"),
            (5, Stimulus("setupProbe", 2, "L", n, n, n, n, "setupProbe", n, n, "slot60"), "absent"),
        ))
        for row in rows:
            self.assertEqual(len(row.state), 197, row.index)
            self.assertEqual(row.violations, frozenset(), row.index)
            self.assertIs(row.dispatchError, False, row.index)
            self.assertEqual(dict(row.state)[self.setup], ("free" if row.index == 5 else n, n, n), row.index)

        ledger = _Ledger(replay=True)
        with api.start() as session:
            for row in rows:
                if row.index:
                    api.advance(session, row.last)
                actual = api.snapshot(session)
                self.assertEqual(api.snapshot(session), actual, row.index)
                report = _compare(row, actual, ledger)
                if row.index < 5:
                    reason = INIT if row.index == 0 else UNSUPPORTED
                    self.assertEqual(actual, Snapshot(Partial((), None, reason), ()), row.index)
                    self.assertEqual(report, Comparison("unsupported", (), (reason,)), row.index)
                else:
                    self.assertEqual(report, Comparison("partial", (self.setup,), ()), row.index)

        record = api.audit(session)
        generation = (record.identity << 8) | (2 << 4)
        self.assertEqual(actual, self.probe(generation))
        self.assertEqual(record.cleanup, (
            Event(3, "parent", generation, 2, "teardown.supervisor.wait", "control", None, None, 0, None, None),
        ))
        self.assertEqual(record.delivery, ())
        self.assertEqual(record.export, actual.events + record.cleanup)
        reconcile_cleanup(ledger.prefix, record.identity, actual.events, record.delivery,
                          record.export, record.cleanup)

    def test_pinned_nominal_probe_pair_in_isolation(self):
        row = self.pinned_rows()[5]
        self.assertEqual(compare(row, self.probe(288)), Comparison("partial", (self.setup,), ()))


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
        indexed = {name: [] for name in relevant}
        cut_counts = {name: 0 for name in relevant}
        read_extents = {name: [] for name in relevant}
        terminal_probe = []

        def consume(entry, row, actual, report):
            name = entry.name.removesuffix(".itf.json")
            if entry.corpus == "directed" and name in relevant and report.status == "partial":
                measurements.add((name, row.last.edge, row.last.op, row.last.cause, row.last.site))
                indexed[name].append((row.index, row.last.edge, row.last.op))
                cut_counts[name] += len(actual.events)
                read_extents[name].extend((row.index, event.edge, event.requested, event.returned)
                                          for event in actual.events if event.operation == "endpoint.read.exit")
            if entry.corpus == "directed" and name == "nominal_run" and row.index == entry.rows - 1:
                terminal_probe.append((row.index, row.last.op, row.last.site, report.status, actual.events))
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

        setup = ("setupProbe", "allocate", "configure", "lift", "dropW", "spawn", "dropT", "adopt")
        writer = ("send", "dropC", "exit", "wait")
        reader = ("read", "eof", "decode", "dropR")

        def points(first, edge, operations):
            return [(first + offset, edge, op) for offset, op in enumerate(operations)]

        pre_e = points(5, 2, setup)
        pre_d = pre_e + points(15, 1, setup)
        d_writer = pre_d + points(27, 1, writer)
        d_done = d_writer + points(32, 1, reader)
        both_done = d_done + points(41, 2, writer) + points(46, 2, reader)
        split = ("read", *reader)
        exact = {
            "nominal_run": both_done,
            "maximum_complete_run": both_done,
            "maximum_split_run": d_writer + points(32, 1, split) + points(42, 2, writer) + points(47, 2, split),
            "setup60_collision_run": [(5, 2, "setupProbe")],
            "setup60_error_run": [(5, 2, "setupProbe")],
            "setup61_collision_run": pre_e + [(15, 1, "setupProbe")],
            "setup61_error_run": pre_e + [(15, 1, "setupProbe")],
            "E_wrongObject_run": d_done + points(41, 2, writer) + [(46, 2, "read")],
            "D_wrongObject_run": d_writer + [(32, 1, "read")],
            "origin_twin_run": d_writer + [(32, 1, "read")],
            "E_live_wait_challenge_run": d_done + points(41, 2, writer[:2]) + [(43, 2, "read")],
            "D_live_wait_challenge_run": pre_d + points(27, 1, writer[:2]) + [(29, 1, "read")],
            "wait_twin_run": pre_d + points(27, 1, writer[:2]) + [(29, 1, "read")],
        }
        self.assertEqual(indexed, exact)
        if sys.platform == "darwin":
            self.assertEqual(cut_counts, dict(zip(exact, (234, 234, 244, 5, 4, 75, 74, 224,
                                                          177, 177, 214, 167, 167), strict=True)))
        self.assertEqual(read_extents["nominal_run"], [
            (32, 1, 4809, 726), (33, 1, 4083, 0), (46, 2, 5870, 768), (47, 2, 5102, 0),
        ])
        self.assertEqual(read_extents["maximum_complete_run"], [
            (32, 1, 4809, 4808), (33, 1, 1, 0), (46, 2, 5870, 5869), (47, 2, 1, 0),
        ])
        self.assertEqual(read_extents["maximum_split_run"], [
            (32, 1, 17, 17), (33, 1, 4792, 4791), (34, 1, 1, 0),
            (47, 2, 17, 17), (48, 2, 5853, 5852), (49, 2, 1, 0),
        ])
        self.assertEqual(terminal_probe, [(61, "decisionProbe", "terminal", "unsupported", ())])
        self.assertEqual(sum(count for _, count in totals["terminalCuts"]), 1715)
        self.assertEqual({gap for (gap, _, _), _ in totals["twinGaps"]}, {"cloexec", "EOF", "veto"})
        self.assertTrue(totals["cleanupEffects"])
        self.assertEqual(sum(count for _, count in totals["effectsByEmitterAndPhase"]),
                         sum(count for _, count in totals["observedEffects"])
                         + sum(count for _, count in totals["cleanupEffects"]))

    def test_endpoint_import_boundary(self):
        service = Path(__file__).parent
        reader_names = {"custody_itf", "custody_inventory", "custody_compare", "test_custody_itf",
                        "test_custody_inventory", "test_custody_compare", "custody_events", "test_custody_events"}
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
