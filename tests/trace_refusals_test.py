"""Offline controls for the exact first-refusal gate."""
import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import trace_refusals as gate  # noqa: E402


def transcript(case, path):
    action = {"aicli-marker": "Init", "pdfcli-marker": "Init", "cliargs-marker": "?"}.get(
        case.id, case.operation)
    header = f"{path} step {case.step} action {action} kind {case.kind}\n"
    details = "".join(f"  detail: {detail} (offset 0)\n" for detail in case.details)
    fields = "".join(f"  field {field}\n" for field in case.fields)
    return header + details + fields


class TraceRefusals(unittest.TestCase):
    def test_exact_fixtures_and_fault_locations(self):
        self.assertEqual(len(gate.REFUSALS), 7)
        self.assertEqual(len({case.key for case in gate.REFUSALS}), 7)
        for case in gate.REFUSALS:
            with self.subTest(case=case.key):
                path = gate.ROOT / case.key
                gate.fixture(case, path)
                valid = transcript(case, path)
                fault = gate.verdict(case, path, 1, valid)
                self.assertEqual(fault["action"], case.operation)
                for wrong in {"-", "?", "Init", "init"} - {fault["reportedAction"]}:
                    bad = valid.replace(f' action {fault["reportedAction"]} ', f' action {wrong} ', 1)
                    self.assertIsNone(gate.verdict(case, path, 1, bad))
                for code, text in (
                    (0, valid), (2, valid), (-11, valid), (124, valid),
                    (1, valid.replace(f"step {case.step} ", f"step {case.step + 1} ", 1)),
                    (1, valid.replace(" action ", " action other\n", 1)),
                    (1, valid.replace(" kind " + case.kind, " kind BAD_TRACE", 1)),
                    (1, valid.replace(str(path), "different.itf.json", 1)),
                    (1, valid + valid), (1, "panic: heap corruption\n" + valid),
                    (1, valid + "SYNTHETIC-CLI-MARKER\n"),
                    (1, valid + "Replayed 1 traces (wrong) leaks=0 bad_frees=0\n"),
                ):
                    self.assertIsNone(gate.verdict(case, path, code, text))

    def test_wrong_detail_or_field_fails(self):
        for case in gate.REFUSALS:
            path = gate.ROOT / case.key
            valid = transcript(case, path)
            for fragment in (*case.details, *case.fields):
                with self.subTest(case=case.key, fragment=fragment):
                    self.assertIsNone(gate.verdict(case, path, 1, valid.replace(fragment, "wrong field")))
        argv = next(case for case in gate.REFUSALS if case.id == "cliargs-argv")
        path = gate.ROOT / argv.key
        valid = transcript(argv, path)
        self.assertIsNone(gate.verdict(argv, path, 1, valid.replace("field argv_len", "field bad_len")))
        edges = next(case for case in gate.REFUSALS if case.id == "flowgraph-edges")
        path = gate.ROOT / edges.key
        self.assertIsNone(gate.verdict(edges, path, 1, transcript(edges, path).replace("to = 0", "to = 1")))

    def test_complete_aggregate_runs_after_wrong_exit_timeout_and_disclosure(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            work = Path(directory)
            runner = work / "runner"
            runner.write_bytes(b"offline fixture for runner identity")
            calls = []

            def child(argv, **kwargs):
                case = gate.REFUSALS[len(calls)]
                calls.append(argv[1])
                self.assertEqual(kwargs["timeout"], 20)
                self.assertEqual(kwargs["stdin"], subprocess.DEVNULL)
                path = gate.ROOT / case.key
                self.assertEqual(argv, [str(runner), str(path)])
                valid = transcript(case, path).encode()
                if len(calls) == 1:
                    return subprocess.CompletedProcess(argv, 0, valid, b"")
                if len(calls) == 2:
                    raise subprocess.TimeoutExpired(argv, 20, output=valid, stderr=b"SYNTHETIC-PDF-MARKER")
                if len(calls) == 3:
                    return subprocess.CompletedProcess(argv, 1, valid, b"SYNTHETIC-FLOWGRAPH-MARKER\n")
                return subprocess.CompletedProcess(argv, 1, b"", valid)

            args = ["trace_refusals.py", str(work)]
            for package in sorted({case.package for case in gate.REFUSALS}):
                args.extend(("--runner", f"{package}={runner}"))
            with patch.object(sys, "argv", args), patch.object(gate.subprocess, "run", side_effect=child):
                self.assertEqual(gate.main(), 1)
            self.assertEqual(len(calls), 7)
            for index, case in enumerate(gate.REFUSALS):
                record = json.loads((work / f"{case.id}.json").read_text())
                self.assertEqual(record["path"], case.key)
                self.assertEqual(record["status"], (0, 124)[index] if index < 2 else 1)
                log = Path(record["log"])
                self.assertEqual(record["logDigest"], gate.digest(log.read_bytes()))
                self.assertNotIn("SYNTHETIC-", log.read_text())
                self.assertEqual(record["error"] is None, index >= 3)

    def test_mixed_batch_keeps_the_same_verdict(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            work = Path(directory)
            case = gate.REFUSALS[0]
            runner = work / "runner"
            runner.write_bytes(b"offline fixture for runner identity")
            positive = work / "positive.itf.json"
            positive.write_bytes(b"stand-in for a previously verified positive trace")
            path = gate.ROOT / case.key
            done = subprocess.CompletedProcess([], 1, transcript(case, path).encode(), b"")
            with patch.object(gate.subprocess, "run", return_value=done) as launch:
                self.assertTrue(gate.capture(case, runner, work, positive=positive))
            self.assertEqual(launch.call_args.args[0], list(map(str, (runner, positive, path, positive))))
            record = json.loads((work / f"{case.id}.json").read_text())
            self.assertEqual(record["positiveCompanion"], str(positive))
            self.assertEqual(record["positiveDigest"], gate.digest(positive.read_bytes()))

    def test_missing_extra_and_stale_evidence_fails_reconciliation(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            work = Path(directory)
            cases = gate.REFUSALS
            runner = work / "runner"
            runner.write_bytes(b"offline fixture for runner identity")
            runners = {case.package: runner for case in cases}
            config = {"skip": {case.key: "a required local refusal" for case in cases}}
            for case in cases:
                done = subprocess.CompletedProcess([], 1, transcript(case, gate.ROOT / case.key).encode(), b"")
                with patch.object(gate.subprocess, "run", return_value=done):
                    self.assertTrue(gate.capture(case, runner, work))
            gate.reconcile(config, work, cases, runners)
            case = cases[0]
            config["skip"]["odin/aicli/tests"] = "directory exclusion"
            with self.assertRaises(ValueError):
                gate.reconcile(config, work, cases, runners)
            del config["skip"]["odin/aicli/tests"]
            config["traces"] = {"odin/aicli/tests": "odin/aicli/replay"}
            with self.assertRaises(ValueError):
                gate.reconcile(config, work, cases, runners)
            del config["traces"]
            log = work / f"{case.id}.log"
            log.write_text("partial log")
            with self.assertRaises(ValueError):
                gate.reconcile(config, work, cases, runners)
            log.unlink()
            with self.assertRaises(OSError):
                gate.reconcile(config, work, cases, runners)


if __name__ == "__main__":
    unittest.main()
