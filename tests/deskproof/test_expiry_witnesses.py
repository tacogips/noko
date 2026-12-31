"""Offline regression controls using copies of the supplied full1 exhibits."""

import argparse
import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import expiry_witnesses as audit


INPUT_DIR = None
RELEASE_LIVE = audit.CASES[0]
RETAIN_LOCK = audit.CASES[1]
NO_GRANT = audit.CASES[3]
FIRST_EDGE = b'Rec("kind", "probeRequest", "row", 0, "site", "post")'


def render(value):
    if isinstance(value, dict):
        fields = (f"{json.dumps(key)}, {render(item)}" for key, item in value.items())
        return "Rec(" + ", ".join(fields) + ")"
    if isinstance(value, audit.EdgeSet):
        return "Set(" + ", ".join(map(render, value)) + ")"
    return json.dumps(value)


class WitnessAuditTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if INPUT_DIR is None:
            raise unittest.SkipTest("supply the retained fixtures via --input-dir to this private test script")

    def lines(self, start="normal", case=RELEASE_LIVE):
        return (INPUT_DIR / case.filename(start)).read_bytes().split(b"\n")

    def state(self, lines, index):
        return audit.Valuation(lines[2 + 2 * index].decode()).read()

    def edit_state(self, lines, index, edit):
        state = self.state(lines, index)
        edit(state)
        lines[2 + 2 * index] = ("x = " + render(state)).encode()

    def reject(self, lines, index, detail, start="normal", case=RELEASE_LIVE, digest=None):
        raw = b"\n".join(lines)
        with tempfile.TemporaryDirectory() as tmp:
            exhibit = Path(tmp) / case.filename(start)
            exhibit.write_bytes(raw)
            manifest_sha = hashlib.sha256(raw).hexdigest() if digest is None else digest
            with self.assertRaisesRegex(audit.AuditError, detail) as caught:
                audit.audit_prefix(exhibit, exhibit.read_bytes(), start, case, manifest_sha)
        original = self.lines(start, case)
        self.assertEqual(caught.exception.index, index)
        if index is None or index == 0:
            self.assertIsNone(caught.exception.preimage)
        else:
            self.assertEqual(caught.exception.preimage, self.state(original, index - 1))

    def test_both_starts_all_seven_actual_prefixes(self):
        result = audit.audit_directory(INPUT_DIR)
        pairs = [(item["start"], item["step"]) for item in result["exhibits"]]
        cases = [
            ("stepReleaseLive", 72, "beginPrepare", 8, ["lockStage"]),
            ("stepRetainLock", 85, "release", 8, ["releasedFree"]),
            ("stepEarlyReport", 81, "writeResult", 8, ["result"]),
            ("stepGrantAfterExpiry", 93, "reply", 9, ["ackCount"]),
            ("stepPublishWhileParked", 93, "reply", 9, ["publicStatus"]),
            ("stepChangePair", 125, "reply", 11, [
                "failureAtRow", "observedAtRow", "consumedClassification", "priorFailure", "priorObserved",
            ]),
            ("stepFailedReuse", 131, "recover", 12, ["blocked", "publicStatus", "recovery"]),
        ]
        self.assertEqual(pairs, [(start, case[0]) for start in ("init", "serialInit") for case in cases])
        for item in result["exhibits"]:
            with self.subTest(start=item["start"], step=item["step"]):
                _, last, kind, row, failures = next(case for case in cases if case[0] == item["step"])
                prefix = item["prefix"]
                self.assertEqual(item["firstFailure"], last)
                self.assertEqual(item["failedClauses"], failures)
                self.assertEqual(item["preimageIndex"], last - 1)
                self.assertEqual([entry["index"] for entry in prefix], list(range(last + 1)))
                self.assertEqual(prefix[-1]["markerLine"], 2 + 2 * last)
                self.assertEqual(prefix[-1]["valuationLine"], 3 + 2 * last)
                self.assertTrue(all(len(entry["x"]) == 82 for entry in prefix))
                self.assertEqual(prefix[0]["x"]["serial"], 72057594037927934 if item["start"] == "serialInit" else 0)
                pre, post = prefix[-2]["x"], prefix[-1]["x"]
                self.assertEqual(post["op"], dict(kind=kind, row=row, site=""))
                self.assertEqual(post["prior"]["last"], pre["last"])
                self.assertEqual(post["prior"]["spent"], pre["spent"])
                self.assertEqual(set(post["probe"]), {"requestAt", "sampleAt", "returnAt", "outcome"})
                if kind == "beginPrepare":
                    self.assertEqual((pre["writer"], pre["actualHeld"], pre["clock"]), ("Validating", True, "Live"))
                    self.assertEqual((post["writer"], post["actualHeld"], post["clock"]), ("Waiting", False, "Live"))

    def test_missing_index_and_duplicate_terminal_index(self):
        lines = self.lines()
        del lines[1 + 2 * 17:1 + 2 * 18]
        self.reject(lines, 17, r"expected \[State 17\]")
        lines = self.lines()
        marker = 1 + 2 * RELEASE_LIVE.last
        lines[marker] = b"[State 71]"
        self.reject(lines, 72, r"expected \[State 72\]")
        lines = self.lines()
        lines[-2:-2] = lines[marker:marker + 2]
        self.reject(lines, 73, "one final result")

    def test_swapped_prior_and_high_serial(self):
        lines = self.lines()
        prior = self.state(lines, 1)["prior"]
        self.edit_state(lines, 2, lambda x: x.update(prior=prior))
        self.reject(lines, 2, r"x\.prior\.spent")
        lines = self.lines(start="serial")
        self.edit_state(lines, 1, lambda x: x.update(serial=72057594037927935))
        self.reject(lines, 1, r"x\.serial", start="serial")

    def test_site_and_disabled_edge(self):
        lines = self.lines()
        self.edit_state(lines, 1, lambda x: x["op"].update(site="pre"))
        self.reject(lines, 1, r"x\.op\.site")
        lines = self.lines()
        self.edit_state(lines, 1, lambda x: x.update(op=dict(kind="stutter", row=12, site="")))
        self.reject(lines, 1, "stutter guard failed")
        lines = self.lines(case=RETAIN_LOCK)
        self.edit_state(lines, 85, lambda x: x.update(op=dict(kind="writeResult", row=8, site="")))
        self.reject(lines, 85, "writeResult guard failed", case=RETAIN_LOCK)

    def test_nested_schema_and_probe_bracket(self):
        lines = self.lines()
        self.edit_state(lines, 2, lambda x: x["prior"]["last"]["input"].pop("stamp"))
        self.reject(lines, 2, r"x\.prior\.last\.input: missing fields stamp")
        lines = self.lines()
        self.edit_state(lines, 2, lambda x: x["operand"]["input"].update(consent=1))
        self.reject(lines, 2, r"x\.operand\.input\.consent: expected boolean")
        lines = self.lines()
        self.edit_state(lines, 2, lambda x: x["probe"].update(sampleAt="Live"))
        self.reject(lines, 2, r"x\.probe\.sampleAt")
        lines = self.lines()
        lines[4] = lines[4].replace(b'"sampleAt", "None"', b'"sampleAt", "None", "sampleAt", "None"', 1)
        self.reject(lines, 1, r"x\.probe\.sampleAt: unknown or duplicate")
        lines = self.lines()
        lines[4] = lines[4].replace(b'"sampleAt", "None"', b'"sampleAt", "None", "extra", "None"', 1)
        self.reject(lines, 1, r"x\.probe\.extra: unknown or duplicate")

    def test_both_spent_sets(self):
        lines = self.lines()
        self.edit_state(lines, 2, lambda x: x["prior"].update(spent=audit.EdgeSet()))
        self.reject(lines, 2, r"x\.prior\.spent: missing")
        lines = self.lines()
        self.edit_state(lines, 1, lambda x: x.update(spent=audit.EdgeSet()))
        self.reject(lines, 1, r"x\.spent: missing")
        lines = self.lines()
        lines[4] = lines[4].replace(b"Set(" + FIRST_EDGE + b")",
                                    b"Set(" + FIRST_EDGE + b", " + FIRST_EDGE + b")")
        self.reject(lines, 1, r"x\.spent\[1\]: duplicate set member")
        lines = self.lines()
        self.edit_state(lines, 2, lambda x: x.update(spent=audit.EdgeSet(reversed(x["spent"]))))
        raw = b"\n".join(lines)
        result = audit.audit_prefix("reordered copy", raw, "normal", RELEASE_LIVE, hashlib.sha256(raw).hexdigest())
        self.assertEqual(result["prefix"][2]["x"]["spent"][0]["kind"], "probeSample")

    def test_switched_start_and_payload_result(self):
        self.reject(self.lines(start="serial"), 0, r"x\.start")
        lines = self.lines()
        self.edit_state(lines, 1, lambda x: x["operand"].update(result="Prepared"))
        self.reject(lines, 1, r"x\.operand\.result")
        lines = self.lines()
        lines[-2] = lines[-2].replace(b"seed 42", b"seed 43")
        self.reject(lines, 73, "one final result")

    def test_first_failure_cannot_be_selected_by_final_label(self):
        # A failure of a late noGrant conjunct at State 1 must be located
        # even though the untouched terminal row and result still say 93.
        for field, value in (("dispatchCount", 1), ("issued", 1), ("journal", True)):
            with self.subTest(field=field):
                lines = self.lines(case=NO_GRANT)
                self.edit_state(lines, 1, lambda x: x.update({field: value}))
                self.reject(lines, 1, f"earliest noGrant failure before reviewed cut: {field}", case=NO_GRANT)
        lines = self.lines()
        self.edit_state(lines, 72, lambda x: x.update(actualHeld=True))
        self.reject(lines, 72, r"x\.actualHeld")
        lines = self.lines()
        self.edit_state(lines, 71, lambda x: x.update(actualHeld=False))
        self.reject(lines, 71, "earliest exclusionThroughDecision failure before reviewed cut: lockStage")

    def test_independent_predicate_clauses_locate_earlier_failures(self):
        controls = (
            (audit.CASES[1], 1, lambda x: x.update(actualHeld=True), "freeToHeld"),
            (audit.CASES[2], 1, lambda x: x["report"].update(generation=1), "noResult"),
            (audit.CASES[4], 92, lambda x: x.update(busy=False), "busy"),
            (audit.CASES[5], 124, lambda x: x["report"].update(classification="Indeterminate"),
             "consumedClassification"),
            (audit.CASES[6], 130, lambda x: x.update(internalStatus="Idle"), "internalStatus"),
        )
        for case, index, edit, clause in controls:
            with self.subTest(predicate=case.predicate, clause=clause):
                lines = self.lines(case=case)
                self.edit_state(lines, index, edit)
                self.reject(lines, index, f"earliest {case.predicate} failure before reviewed cut: {clause}",
                            case=case)

    def test_length_header_and_digest_controls(self):
        lines = self.lines()
        self.reject(lines[:1 + 2 * 72] + [lines[-2], b""], 72, r"expected \[State 72\]")
        self.reject(lines[:-1], 73, "one final result")
        self.reject(lines[:-1] + [lines[-2], b""], 73, "one final result")
        bad_header = lines[:]
        bad_header[0] = bad_header[0].replace(b"20000", b"1000")
        self.reject(bad_header, None, "unexpected Rust simulator header")
        self.reject(lines, None, "log SHA-256 differs", digest="0" * 64)

    def test_authentic_request_and_summary_results(self):
        summary = INPUT_DIR / "lossnormal-full1.summary.json"
        original = audit.load_summary(summary)[0]
        for key, value in (
            ("args", RELEASE_LIVE.argv("serial")),
            ("exit", False),
            ("verdict", "no verdict"),
            ("results", [RELEASE_LIVE.result, RELEASE_LIVE.result]),
            ("log", "/other/" + RELEASE_LIVE.filename("serial")),
        ):
            with self.subTest(key=key):
                entry = copy.deepcopy(original)
                entry[key] = value
                with self.assertRaisesRegex(audit.AuditError, "unexpected summary|wrong summary log"):
                    audit.check_request(summary, entry, "normal", RELEASE_LIVE)
        with tempfile.TemporaryDirectory() as tmp:
            exhibit = Path(tmp) / summary.name
            exhibit.write_text('[{"exit":0,"exit":0}]', encoding="utf-8")
            with self.assertRaisesRegex(audit.AuditError, "duplicate summary key"):
                audit.load_summary(exhibit)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input-dir", type=Path, required=True)
    INPUT_DIR = parser.parse_args().input_dir
    unittest.main(argv=[__file__], verbosity=2)
