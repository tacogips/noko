"""Regression tests of the replay report controls of the provider transport gate.

    python -B tests/provider_transport/gate/evidence_test.py

Standard library only. No build, replay or network step runs.
"""

import json
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import evidence  # noqa: E402
import run  # noqa: E402
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

CONTROLS = (
    "control/replay-report-mutant-mixed-set-accepted",
    "control/replay-report-modes",
    "control/replay-report-baseline-traces",
)


def passing_report():
    names = list(evidence.REQUIRED_WITNESSES)
    names += [f"filler{i}Test" for i in range(evidence.WITNESSES - len(names))]
    traces = evidence.WITNESSES + len(evidence.SEEDS) * evidence.TRACES

    def entry():
        summary = {"traces": traces, "unexplained": 0, "steps": 1, "failing": []}
        return {
            "baseline": dict(summary),
            "restored": dict(summary),
            "mutants": {name: {"status": "DETECTED"} for name in evidence.MUTANTS},
        }

    return {"witnesses": names, "modes": {mode: entry() for mode in evidence.MODES}, "survivors": []}


def failed_baseline_report():
    """What replay.py writes when a baseline disagrees: no mutants, no restored."""
    report = passing_report()
    for entry in report["modes"].values():
        del entry["mutants"], entry["restored"]
        entry["baseline"]["unexplained"] = 2
    return report


class StubGate:
    """Records verdicts. The replay step only points at a prepared report."""

    def __init__(self, logs):
        self.logs = logs
        self.results = {}
        self.notes = {}

    def run(self, name, argv, **_):
        self.results[name] = False
        return False, f"Logs and traces: {self.logs}\n"

    def ok(self, name, note):
        self.results[name] = True
        self.notes[name] = note

    def fail(self, name, why):
        self.results[name] = False
        self.notes[name] = why


def gate_replay(report):
    with tempfile.TemporaryDirectory() as tmp:
        base = pathlib.Path(tmp)
        (base / "report.json").write_text(json.dumps(report))
        gate = StubGate(base)
        run.replay(gate, base)
        return gate


class DamagedReports(unittest.TestCase):
    def test_passing_report_yields_three_rejected_copies(self):
        report = passing_report()
        self.assertEqual(evidence.replay_report(report), [])
        damaged = evidence.damaged_reports(report)
        self.assertEqual([text for _, text in damaged], ["mutant mixed-set-accepted", "modes", "baseline traces"])
        for copy, text in damaged:
            self.assertTrue(any(text in p for p in evidence.replay_report(copy)), text)
        self.assertEqual(evidence.replay_report(report), [])

    def test_failed_baseline_without_mutants_is_a_value_error(self):
        report = failed_baseline_report()
        problems = evidence.replay_report(report)
        self.assertIn("none restored missing", problems)
        self.assertIn(f"{check_modes.last()} mutant mixed-set-accepted is None", problems)
        with self.assertRaisesRegex(ValueError, "none restored missing"):
            evidence.damaged_reports(report)
        self.assertNotIn("mutants", report["modes"]["none"])

    def test_missing_mode_or_baseline_is_a_value_error(self):
        no_mode = failed_baseline_report()
        del no_mode["modes"][check_modes.last()]
        no_baseline = passing_report()
        del no_baseline["modes"][check_modes.last()]["baseline"]
        for report, wanted in ((no_mode, "modes"), (no_baseline, f"{check_modes.last()} baseline missing")):
            self.assertTrue(any(wanted in p for p in evidence.replay_report(report)), wanted)
            with self.assertRaisesRegex(ValueError, wanted):
                evidence.damaged_reports(report)


class GateReplay(unittest.TestCase):
    def test_failed_report_fails_closed_without_controls(self):
        report = failed_baseline_report()
        gate = gate_replay(report)
        self.assertIs(gate.results["replay/report"], False)
        self.assertEqual(gate.notes["replay/report"], "; ".join(evidence.replay_report(report)))
        self.assertIs(gate.results["control/replay-report"], False)
        self.assertEqual([n for n in gate.results if n.startswith("control/replay-report-")], [])

    def test_passing_report_keeps_all_controls(self):
        gate = gate_replay(passing_report())
        self.assertIs(gate.results["replay/report"], True)
        for name in CONTROLS:
            self.assertIs(gate.results[name], True, name)
        self.assertNotIn("control/replay-report", gate.results)


if __name__ == "__main__":
    unittest.main()
