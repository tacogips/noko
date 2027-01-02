"""Parent rejection controls. The full check separately runs the native programs."""

from copy import deepcopy
import json
from pathlib import Path
import tempfile
import unittest

from archive import (decode, Failure, inventory, RECORDINGS, regular, ROUTES, SKIPS,
                     check_routes, validate)
from check import MISMATCHES, same_json
from diagnostics import mismatch
from evidence_test import EvidenceTest  # noqa: F401

ROOT = Path(__file__).resolve().parents[2]


class ArchiveTest(unittest.TestCase):
    def data(self, target):
        return decode(regular(ROOT / RECORDINGS[target].path))

    def config(self):
        return {"traces": dict(ROUTES), "skip": dict(SKIPS)}

    def test_archive_keeps_both_identical_recordings(self):
        first, second = (RECORDINGS[f"rate_limiter.{name}"] for name in ("odin", "lean"))
        self.assertNotEqual(first.path, second.path)
        self.assertEqual(first.object_id, second.object_id)
        self.assertTrue(same_json(self.data("rate_limiter.odin"), self.data("rate_limiter.lean")))

    def test_invalid_archive_routes(self):
        check_routes(self.config())
        for section, key, value in (
            ("skip", "tests/regression", "directory"),
            ("skip", "tests/regression/*.json", "glob"),
            ("skip", next(iter(SKIPS)), "stale reason"),
            ("skip", next(iter(ROUTES)), "overlap"),
            ("traces", next(iter(SKIPS)), "wrong owner"),
            ("traces", next(iter(ROUTES)), "wrong runner"),
            ("skip", "tests/regression/other.itf.json", "extra"),
            ("skip", "tests/./regression/other.itf.json", "alias"),
        ):
            with self.subTest(section=section, key=key):
                config = self.config()
                config[section][key] = value
                with self.assertRaises(Failure):
                    check_routes(config)
        for section in ("skip", "traces"):
            config = self.config()
            config[section].pop(next(iter(config[section])))
            with self.assertRaises(Failure):
                check_routes(config)
        with self.assertRaisesRegex(Failure, "duplicate JSON key"):
            decode(b'{"skip":{"tests/regression/a":"one","tests/regression/a":"two"}}')

    def test_missing_extra_symlink_and_hardlinked_archive_entries(self):
        # Exercise custody without requiring the coordinator's combined manifest.
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp).resolve()
            directory = base / "tests/regression"
            directory.mkdir(parents=True)
            (base / "raven.json").write_text(json.dumps(self.config()))
            for fixture in RECORDINGS.values():
                (base / fixture.path).write_bytes(regular(ROOT / fixture.path))
            self.assertEqual(set(inventory(base)), set(RECORDINGS))
            extra = directory / "extra.itf.json"
            extra.touch()
            with self.assertRaisesRegex(Failure, "missing or extra"):
                inventory(base)
            extra.unlink()
            bad = base / RECORDINGS["rate_limiter.lean"].path
            same = base / RECORDINGS["rate_limiter.odin"].path
            bad.unlink()
            with self.assertRaisesRegex(Failure, "missing or extra"):
                inventory(base)
            bad.symlink_to(same)
            with self.assertRaisesRegex(Failure, "symlink"):
                inventory(base)
            bad.unlink()
            bad.hardlink_to(same)
            with self.assertRaisesRegex(Failure, "aliased"):
                inventory(base)
            bad.unlink()
            bad.write_bytes(same.read_bytes() + b"\n")
            with self.assertRaisesRegex(Failure, "blob drift"):
                inventory(base)

    def test_limiter_auxiliaries_rejected_independently_of_digest(self):
        item = RECORDINGS["rate_limiter.odin"]
        doc = self.data("rate_limiter.odin")
        validate(doc, item)
        cases = (
            (1, "last_kind", "refill", "last_kind"),
            (1, "last_arg", 0, "last_arg"),
            (1, "prev_tokens", 1, "prev_tokens"),
            (1, "prev_consumed", 1, "prev_consumed"),
            (1, "prev_rejected", 1, "prev_rejected"),
            (1, "budget_used", 0, "budget_used transition"),
            (4, "budget_used", 5, "budget_used"),
            (5, "budget_used", 1, "budget_used transition"),
            (5, "rejected", 1, "Init/Reset state"),
            (1, "last", {"tag": "Other", "value": 0}, "unknown tag"),
            (1, "last", {"tag": "Consume", "value": 2**32}, "Consume argument"),
            (5, "last", {"tag": "Reset", "value": 0}, "invalid unit"),
        )
        for step, field, value, diagnostic in cases:
            with self.subTest(step=step, field=field):
                bad = deepcopy(doc)
                bad["states"][step][field] = value
                with self.assertRaisesRegex(Failure, diagnostic):
                    validate(bad, item)
        # The saved perturbation must pass the auxiliary validator to reach
        # the independently compiled oracles.
        validate(self.data("rate_limiter.quint"), RECORDINGS["rate_limiter.quint"])

    def test_gate_envelope_indices_metadata_and_bookkeeping(self):
        item = RECORDINGS["gate.open_above_threshold"]
        original = self.data("gate.open_above_threshold")
        validate(original, item)
        for key, update, diagnostic in (
            ("#meta", {"source": "misplaced.qnt"}, "format/source"),
            ("#meta", {"status": "ok"}, "metadata drift"),
            ("vars", ["last"], "vars differ"),
            ("states", [], "empty or missing states"),
        ):
            doc = deepcopy(original)
            if key == "#meta":
                doc[key].update(update)
            else:
                doc[key] = update
            with self.assertRaisesRegex(Failure, diagnostic):
                validate(doc, item)
        for field, value, diagnostic in (
            ("#meta", {"index": True}, "non-sequential index"),
            ("steps", 0, "steps differ"),
            ("prev_faults", 1, "prev_faults differs"),
            ("prev_mode", {"tag": "Mode_Open", "value": {"#tup": []}}, "prev_mode differs"),
            ("faulted", True, "faulted must stay false"),
        ):
            doc = deepcopy(original)
            doc["states"][1][field] = value
            with self.assertRaisesRegex(Failure, diagnostic):
                validate(doc, item)

    def test_malformed_json_cases_are_distinct(self):
        with self.assertRaisesRegex(Failure, "duplicate JSON key"):
            decode(b'{"states":[{"x":1,"x":2}]}')
        with self.assertRaisesRegex(Failure, "invalid JSON"):
            decode(b'{"states":[')
        with self.assertRaisesRegex(Failure, "non-JSON constant"):
            decode(b'{"states":[NaN]}')


class DiagnosticTest(unittest.TestCase):
    def test_gate_requires_exact_first_failure(self):
        path = "/tmp/witness.itf.json"
        expected = MISMATCHES["gate.no_fault_latch"]
        header = f"{path} step 6 action Update kind STATE_MISMATCH\n"
        fields = ("  field st.mode: expected Fault actual Closed\n"
                  "  field result: expected Accepted(false) actual Accepted(true)\n")
        good = header + fields
        mismatch(1, "", good, path, expected)
        cases = (
            (0, good), (4, good), (-9, good), (124, good), (None, good),
            (1, ""), (1, good[:-1]), (1, good + good),
            (1, good.replace("step 6", "step 5")), (1, good.replace("action Update", "action Tick")),
            (1, good.replace("witness.itf.json", "wrong.itf.json")),
            (1, good.replace("STATE_MISMATCH", "DECODE")),
            (1, good.replace("STATE_MISMATCH", "PARSE")),
            (1, good.replace("expected Fault actual Closed", "expected Closed actual Fault")),
            (1, header + fields.splitlines()[0] + "\n"),
            (1, good + "  field prev_faults: expected 1 actual 0\n"),
            (1, f"{path} step 0 action Init kind PARSE\n" + good),
        )
        for status, output in cases:
            with self.subTest(status=status, output=output), self.assertRaises(Failure):
                mismatch(status, "", output, path, expected)

    def test_limiting_requires_ordered_pair_tagged_diffs(self):
        path = "/tmp/limiter.itf.json"
        for key in ("odin", "lean", "quint"):
            expected = MISMATCHES[f"rate_limiter.{key}"]
            header = f"{path} step {expected.step} action Consume kind CONTRACT_DIVERGENCE\n"
            detail = "  detail: oracles diverged: " + ", ".join(expected.pairs) + "\n"
            first, second = (f"  field [{pair}] {field}: expected {want} actual {got}\n"
                             for pair, field, want, got in expected.fields)
            good = header + detail + first + second
            mismatch(1, "", good, path, expected)
            blocks = "".join(f"  [{pair}]\n    field {field}: expected {want} actual {got}\n"
                             for pair, field, want, got in expected.fields)
            mismatch(1, "", header + detail + blocks, path, expected)
            native = "".join(f"  field {field} [{pair}]: expected {want} actual {got}\n"
                             for pair, field, want, got in expected.fields)
            mismatch(1, "", header + detail + native, path, expected)
            third = ({"ODIN != QUINT", "LEAN != QUINT", "ODIN != LEAN"} - set(expected.pairs)).pop()
            for bad in (
                header + detail + native.replace("]:", "] unexpected:"),
                header + detail + native.replace(expected.fields[0][0], third),
                good + third + "\n",
                good + "  field rejected: expected 0 actual 1\n",
                header + detail + second + first,
                header + detail + first + first,
                header + detail + first,
                good.replace(first, first.replace(expected.fields[0][0], third)),
                good.replace(detail, detail.rstrip() + " (extra)\n"),
                good.replace(first, first.replace("expected", "received")),
            ):
                with self.subTest(key=key, bad=bad), self.assertRaises(Failure):
                    mismatch(1, "", bad, path, expected)

    def test_prefix_equality_distinguishes_json_types(self):
        self.assertFalse(same_json({"consumed": 1}, {"consumed": True}))
        self.assertFalse(same_json({"consumed": 1}, {"consumed": {"#bigint": "1"}}))
        self.assertTrue(same_json({"states": [1], "vars": ["a"]}, {"vars": ["a"], "states": [1]}))


if __name__ == "__main__":
    unittest.main()
