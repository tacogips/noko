"""Synthetic controls for the E content reader."""

from copy import deepcopy
from dataclasses import replace
import os
import signal
import unittest

from helper_content import verify_content
from helper_observation import AUDIT_SLOT, Entry, ObservationError, open_launch
import test_helper_observation as fixtures


class HelperContentTest(unittest.TestCase):
    def setUp(self):
        fixture = fixtures.HelperObservationTest()
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        self.fixture = fixture
        self.plan = fixture.plan

    def read(self):
        with open_launch(self.fixture.sink, root=self.fixture.root, plan=self.plan) as launch:
            self.fixture.put(self.fixture.document())
            return launch.read()

    def test_compare_every_row_and_preserve_case_exits(self):
        observed = self.read()
        before = deepcopy(observed)
        results = verify_content(observed, self.plan)
        self.assertEqual(len(results), 130)
        self.assertEqual(results, tuple(row["result"] for row in observed.rows))
        self.assertEqual((results[0]["exit"], results[1]["exit"], results[2]["exit"]),
                         (1, -signal.SIGTERM, 124))
        self.assertEqual(results[0]["stderr"], "codegen: action var op must have a named sum type\n")
        self.assertEqual(results[33]["files"]["p/out.json"], {"mode": "0o644", "text": "[]\n"})
        self.assertIn(AUDIT_SLOT.decode(), results[34]["stderr"])
        self.assertIsNone(results[-1]["files"]["p/Input.lean"])
        self.assertEqual(observed, before)

    def test_structurally_valid_report_can_disagree_with_raw_content(self):
        self.fixture.payload["rows"][3]["result"]["stdout"] = "fabricated output\n"
        observed = self.read()
        with self.assertRaisesRegex(ObservationError, "example-2: reported stdout differs"):
            verify_content(observed, self.plan)

    def test_missing_or_reordered_observations_fail(self):
        observed = self.read()
        for variant in (None, replace(observed, document=b""),
                        replace(observed, rows=observed.rows[:-1]),
                        replace(observed, rows=observed.rows[::-1]),
                        replace(observed, rows=observed.rows + observed.rows[:1])):
            with self.subTest(kind=type(variant).__name__), self.assertRaises(ObservationError):
                verify_content(variant, self.plan)

    def test_counts_need_an_independent_receipt_and_exact_lines(self):
        observed = self.read()
        counts = self.plan.reuse_counts
        for invalid in (None, replace(counts, evidence_sha256=""), replace(counts, theorems=0)):
            with self.subTest(seal=invalid), self.assertRaisesRegex(ObservationError, "count seal"):
                verify_content(observed, replace(self.plan, reuse_counts=invalid))
        with self.assertRaisesRegex(ObservationError, "independent count seal"):
            verify_content(observed, replace(self.plan, reuse_counts=replace(counts, declarations=10)))

        changes = ((31, b"9 declarations", b"8 declarations"),
                   (31, b"4 theorems", b"3 theorems"),
                   (31, b"\n", b"\n(2 declarations, 1 theorems)\n"),
                   (31, b"\n", b""),
                   (32, b"9 declarations", b"10 declarations"))
        for index, old, new in changes:
            with self.subTest(index=index, new=new):
                variant = deepcopy(observed)
                row = variant.rows[index]
                row["stdout"] = row["stdout"].replace(old, new)
                row["result"]["stdout"] = row["stdout"].decode("ascii")
                with self.assertRaisesRegex(ObservationError, "ReuseRule.*raw stream"):
                    verify_content(variant, self.plan)

        # Another proof's literal receipt stays exact too.
        row_plan = replace(self.plan.rows[-1], stdout=self.plan.rows[31].stdout)
        plan = replace(self.plan, rows=self.plan.rows[:-1] + (row_plan,))
        row = observed.rows[-1]
        row["stdout"] = row_plan.stdout
        row["result"]["stdout"] = row_plan.stdout.decode("ascii")
        verify_content(observed, plan)
        row["stdout"] = row["stdout"].replace(b"4 theorems", b"2 theorems")
        row["result"]["stdout"] = row["stdout"].decode("ascii")
        with self.assertRaisesRegex(ObservationError, "raw stream"):
            verify_content(observed, plan)

    def test_path_slot_is_bound_to_the_exact_diagnostic(self):
        observed = self.read()
        for index in range(34, 40):
            row = observed.rows[index]
            row["stderr"] = row["stderr"].replace(b"run.ab12cd_e", b"run.00zz0___")
        verify_content(observed, self.plan)
        row = observed.rows[34]
        original = row["stderr"]
        for changed in (original.replace(os.fsencode(row["work"]), b"/other/work"),
                        original.replace(b"run.00zz0___", b"run.00zz0___x"),
                        original.replace(b":4:8:", b":4:9:"),
                        original + original,
                        self.plan.rows[34].stderr):
            with self.subTest(changed=changed), self.assertRaisesRegex(ObservationError, "FalseTheorem"):
                row["stderr"] = changed
                verify_content(observed, self.plan)
        row["stderr"] = original
        observed.rows[3]["stderr"] = original
        observed.rows[3]["result"]["stderr"] = row["result"]["stderr"]
        with self.assertRaisesRegex(ObservationError, "example-2: raw stream"):
            verify_content(observed, self.plan)

    def test_program_store_cannot_be_replaced_by_reported_success(self):
        observed = self.read()
        row = observed.rows[0]
        row["exit"] = row["result"]["exit"] = 0
        with self.assertRaisesRegex(ObservationError, "program_store.*exit"):
            verify_content(observed, self.plan)
        row["exit"] = 1
        with self.assertRaisesRegex(ObservationError, "program_store.*reported exit"):
            verify_content(observed, self.plan)

    def test_every_file_change_and_reported_value_is_bound(self):
        observed = self.read()
        name = "p/out.json"
        for field, value in (("before", {"mode": "0o644", "data": b""}),
                             ("after", {"mode": "0o600", "data": b"[]\n"}),
                             ("after", {"mode": "0o644", "data": b"{}\n"}),
                             ("after", None)):
            with self.subTest(field=field, value=value):
                variant = deepcopy(observed)
                variant.rows[33]["raw_files"][name][field] = value
                with self.assertRaisesRegex(ObservationError, "p/out.json: file change"):
                    verify_content(variant, self.plan)

        row = observed.rows[33]
        row["raw_files"]["extra"] = {"before": None, "after": {"dir": "0o755"}}
        with self.assertRaisesRegex(ObservationError, "file change index"):
            verify_content(observed, self.plan)
        del row["raw_files"]["extra"]
        row["result"]["files"][name]["text"] = "{}\n"
        with self.assertRaisesRegex(ObservationError, "reported files"):
            verify_content(observed, self.plan)

        row["result"]["files"][name]["text"] = "[]\n"
        lean = observed.rows[-1]
        lean["result"]["files"]["p/input-link"]["link"] = "elsewhere"
        with self.assertRaisesRegex(ObservationError, "example-89: reported files"):
            verify_content(observed, self.plan)
        lean["raw_files"]["p/input-link"]["after"]["link"] = "elsewhere"
        with self.assertRaisesRegex(ObservationError, "p/input-link: file change"):
            verify_content(observed, self.plan)

    def test_decoding_and_summary_use_character_and_byte_limits_respectively(self):
        observed = self.read()
        row = observed.rows[3]
        boundary = "é" * 16384
        large_stream = boundary + r"\xff"
        large_file = ("é" * 8191 + r"\xff").encode()
        short = b"run.ab12cd_e\xff"
        row["stdout"] = boundary.encode()
        row["stderr"] = row["stdout"] + b"\xff"
        row["raw_files"] = {
            "large": {"before": None, "after": {"mode": "0o644", "data": large_file[:-4] + b"\xff"}},
            "short": {"before": None, "after": {"mode": "0o644", "data": short}},
            "fifo": {"before": None, "after": {"fifo": "0o644"}},
        }
        outputs = []
        for name in ("large", "short"):
            data = row["raw_files"][name]["after"]["data"]
            outputs.append((name, Entry("file", "0o644", len(data), fixtures.sha(data))))
        outputs.append(("fifo", Entry("fifo", "0o644")))
        expected = replace(self.plan.rows[3], stdout=row["stdout"], stderr=row["stderr"],
                           outputs=tuple(outputs))
        plan = replace(self.plan, rows=self.plan.rows[:3] + (expected,) + self.plan.rows[4:])
        row["result"] = {
            "exit": 0,
            "stdout": boundary,
            "stderr": f"<16388 characters, sha256 {fixtures.sha(large_stream.encode())}>",
            "files": {
                "large": {"mode": "0o644", "length": 16386, "sha256": fixtures.sha(large_file)},
                "short": {"mode": "0o644", "text": r"run.ab12cd_e\xff"},
                "fifo": {"fifo": "0o644"},
            },
        }
        verify_content(observed, plan)
        row["result"]["files"]["large"]["length"] = 16386.0
        with self.assertRaisesRegex(ObservationError, "reported files"):
            verify_content(observed, plan)
        row["result"]["files"]["large"]["length"] = 16386
        row["raw_files"]["short"]["after"]["data"] = br"run.ab12cd_e\xff"
        with self.assertRaisesRegex(ObservationError, "short: file change"):
            verify_content(observed, plan)
        row["raw_files"]["short"]["after"]["data"] = short
        row["stderr"] = large_stream.encode()
        with self.assertRaisesRegex(ObservationError, "raw stream"):
            verify_content(observed, plan)
