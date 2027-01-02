"""Synthetic private snapshots exercising the comparison entry point."""
from copy import deepcopy
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import corpus_compare as comparison
from corpus_compare import compare_corpora
from inventory import MAX_BYTES, Case, Entry, Input, Inventory, Rejected
import check_modes
from held import canonical
from alias_evidence import INIT, VARS
from derive_inventory import digest


def wire(value):
    if type(value) is int:
        return {"#bigint": str(value)}
    if type(value) is dict:
        return {key: wire(item) for key, item in value.items()}
    return value


class CorpusComparisonTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.run = self.root / "run"
        self.mode = check_modes.last()
        self.held = self.run / self.mode / "snapshots"
        self.current = self.run / "current/products"
        self.record = self.held.parent / "corpus-comparison.json"
        for path in (self.run, self.held.parent, self.held, self.run / "current", self.current):
            path.mkdir(mode=0o700)
        self.records = {}
        self.documents = {}
        entries = {}
        self.profile = {
            "version": 1, "revision": "1" * 40, "raven": "2" * 40, "variables": VARS,
            "versions": {"held": {"raven": "synthetic-held", "quint": None, "evaluator": None},
                         "current": {"raven": "synthetic-current", "quint": "test", "evaluator": "test"}},
            "lanes": {},
        }
        # Oppose lexical sorting in the directed lane.
        for lane, names in (("directed", ("z_run.itf.json", "a_run.itf.json")),
                            ("random", ("0.itf.json", "1.itf.json"))):
            (self.held / lane).mkdir(mode=0o700)
            (self.current / lane).mkdir(mode=0o700)
            label = f"image-{lane}"
            source = "specs/desktopimage.qnt" + ("::{test}" if lane == "directed" else "")
            metadata = {"format": "ITF", "status": "ok", "source": source, "timestamp": 42,
                        "nested": [True, {"note": 'quote" slash\\ braces[]{}'}]}
            self.profile["lanes"][lane] = {"metadata": metadata, "generated": {}}
            originals, products = [], []
            entries[lane] = []
            for position, name in enumerate(names):
                declaration = name.removesuffix(".itf.json") if lane == "directed" else None
                fixture_rows = [deepcopy(INIT), {**deepcopy(INIT), "reply": "refused"}]
                states = [{**wire(row), "#meta": {"index": index}} for index, row in enumerate(fixture_rows)]
                meta = {**metadata, "source": source.replace("{test}", declaration or "")}
                doc = {"#meta": meta, "vars": VARS, "states": states}
                self.documents[lane, position] = doc
                held_raw = canonical(doc)
                held = self.held / lane / name
                held.write_bytes(held_raw)
                held.chmod(0o600)
                current_raw = json.dumps(doc, indent=2).encode()
                current = self.current / lane / name
                current.write_bytes(current_raw)
                current.chmod(0o600)
                descriptor = {"path": str(current), "length": len(current_raw), "sha256": digest(current_raw)}
                original = self.run / "current/restore" / label / name
                originals.append({**descriptor, "path": str(original)})
                products.append({"name": name, "run": declaration, "rows": 2, "file": descriptor})
                entries[lane].append(Entry(Case(name, 2), digest(held_raw), digest(canonical(fixture_rows))))
                if position == 0:
                    self.profile["lanes"][lane].update(
                        heldSample={"path": str(held), "sha256": digest(held_raw)},
                        currentSample={"path": str(current), "sha256": digest(current_raw)},
                    )
            self.records[label] = {"label": label, "tracePlan": {"seed": 12345}, "products": products,
                                   "origin": {"products": list(reversed(originals))}}
        self.plan = Inventory(tuple(entries["directed"]), tuple(entries["random"]))
        self.profile_path = self.root / "profile.json"

    def compare(self, *, profile_raw=None):
        raw = canonical(self.profile) if profile_raw is None else profile_raw
        self.profile_path.write_bytes(raw)
        self.profile_path.chmod(0o600)
        return compare_corpora(self.run, self.plan, self.mode, Input(self.profile_path, digest(raw)),
                               current=self.records)

    def replace_current(self, raw, *, lane="directed", position=0, repin=True):
        record = self.records[f"image-{lane}"]
        pin = record["products"][position]["file"]
        path = Path(pin["path"])
        path.write_bytes(raw)
        if repin:
            original = next(item for item in record["origin"]["products"]
                            if Path(item["path"]).name == path.name)
            for item in (pin, original):
                item.update(length=len(raw), sha256=digest(raw))

    def test_compares_both_lanes_in_inventory_order_and_writes_exclusively(self):
        result = self.compare()
        raw = self.record.read_bytes()
        self.assertEqual(result, Input(self.record, digest(raw)))
        self.assertEqual(self.record.stat().st_mode & 0o777, 0o600)
        report = json.loads(raw)
        self.assertIs(report["equal"], True)
        self.assertIsNone(report["firstDifference"])
        self.assertEqual(report["mode"], self.mode)
        self.assertEqual(report["seed"], 12345)
        self.assertEqual([pair["file"] for pair in report["files"]],
                         ["z_run.itf.json", "a_run.itf.json", "0.itf.json", "1.itf.json"])
        for pair, entry in zip(report["files"], (*self.plan.directed, *self.plan.random), strict=True):
            self.assertEqual(pair["held"]["rowsSha256"], entry.rows_sha256)
            self.assertEqual(pair["current"]["rowsSha256"], entry.rows_sha256)
            self.assertEqual(pair["held"]["sha256"], entry.file_sha256)
            self.assertNotEqual(pair["held"]["sha256"], pair["current"]["sha256"])
            self.assertEqual(pair["originProduct"]["sha256"], pair["current"]["sha256"])
        with self.assertRaises(Rejected):
            self.compare()
        self.assertEqual(self.record.read_bytes(), raw)

    def test_reports_first_recursive_difference_even_when_row_digests_match(self):
        changed = deepcopy(self.documents["directed", 1])
        changed["states"][1]["s"]["content"]["app"]["#bigint"] = "1"
        self.replace_current(canonical(changed), position=1)
        later = deepcopy(self.documents["random", 0])
        later["states"][0]["requested"]["#bigint"] = "1"
        self.replace_current(canonical(later), lane="random")
        # Force the row digest to agree for both decoded values without changing raw pins.
        real_digest = comparison.digest
        expected = self.plan.directed[1].rows_sha256
        with patch.object(comparison, "digest", side_effect=lambda raw: expected if raw.startswith(b"[") else real_digest(raw)):
            # The first, unchanged file has the same decoded rows as the second.
            with self.assertRaisesRegex(Rejected, r"a_run.itf.json row 1 field .*content.*app"):
                self.compare()
        report = json.loads(self.record.read_bytes())
        self.assertIs(report["equal"], False)
        self.assertEqual(report["firstDifference"], {
            "lane": "directed", "position": 1, "file": "a_run.itf.json", "row": 1,
            "field": ["s", "content", "app"], "held": 0, "current": 1,
            "heldPresent": True, "currentPresent": True,
        })
        pair = report["files"][1]
        self.assertEqual(pair["held"]["rowsSha256"], pair["current"]["rowsSha256"])

    def test_row_digest_mismatch_refused_when_rows_agree(self):
        first = self.plan.directed[0]
        self.plan = Inventory((Entry(first.case, first.file_sha256, "0" * 64), self.plan.directed[1]),
                              self.plan.random)
        with self.assertRaisesRegex(Rejected, "row digest differs from inventory"):
            self.compare()
        self.assertFalse(self.record.exists())

    def test_metadata_is_exact_even_with_valid_raw_pins_and_equal_rows(self):
        changed = deepcopy(self.documents["directed", 0])
        changed["#meta"]["nested"][0] = 1
        self.replace_current(canonical(changed))
        with self.assertRaisesRegex(Rejected, r"row None field .*#meta.*nested"):
            self.compare()
        difference = json.loads(self.record.read_bytes())["firstDifference"]
        self.assertEqual(difference["field"], ["#meta", "nested", 0])
        self.assertIs(difference["held"], True)
        self.assertIs(type(difference["current"]), int)

    def test_refuses_unapproved_metadata_and_wrong_profile_literal(self):
        lane = self.profile["lanes"]["directed"]
        lane["generated"] = {"timestamp": {"held": 42, "current": 42}}
        with self.assertRaisesRegex(Rejected, "generated must be empty"):
            self.compare()
        lane["generated"] = {}
        lane["metadata"]["timestamp"] = 43
        with self.assertRaisesRegex(Rejected, "trace.#meta.timestamp"):
            self.compare()
        self.assertFalse(self.record.exists())

    def test_refuses_ambiguous_or_unbounded_json_and_out_of_domain_rows(self):
        valid = canonical(self.documents["directed", 0])
        for raw, error in (
            (valid.replace(b'"vars":', b'"v\\u0061rs":[],"vars":'), "duplicate JSON key"),
            (valid.replace(b'"index":0', b'"index":-0'), "noncanonical number"),
            (valid.replace(b'"index":0', b'"index":0e0'), "unexpected JSON number"),
            (valid.replace(b'"index":0', b'"index":false'), r"#meta.index"),
            (valid.replace(b'"index":1', b'"index":0'), r"#meta.index"),
            (valid.replace(b'"timestamp":42', b'"timestamp":9223372036854775808'), "signed 64-bit"),
            (valid.replace(b'"timestamp":42', b'"timestamp":NaN'), "unexpected JSON number"),
            (valid.replace(b'"timestamp":42', b'"timestamp":' + b"[" * 40 + b"0" + b"]" * 40),
             "nesting limit"),
            (valid.replace(b'"timestamp":42', b'"timestamp":"\\ud800"'), "trace.#meta"),
            (valid.replace(b'"requested":{"#bigint":"0"}', b'"requested":{"#bigint":"00"}'),
             "canonical nonnegative ITF bigint"),
            (valid.replace(b'"requested":{"#bigint":"0"}', b'"requested":{"#bigint":"63"}'),
             "outside the desktop image domain"),
            (valid.replace(b'"origInstall":{"#bigint":"1"}', b'"origInstall":{"#bigint":"3"}'),
             "origInstall"),
            (valid.replace(b'"index":0', b'"index":0,"extra":false'), "expected exactly index"),
            (valid[:-1], "Expecting"),
        ):
            with self.subTest(error=error), self.assertRaisesRegex(Rejected, error):
                self.assertNotEqual(raw, valid)
                self.replace_current(raw)
                self.compare()
        self.assertFalse(self.record.exists())

    def test_refuses_variable_reorder_extra_keys_and_short_rows(self):
        original = self.documents["directed", 0]
        for changed, error in (
            ({**original, "vars": list(reversed(VARS))}, "trace.vars"),
            ({**original, "extra": True}, "trace"),
            ({**original, "states": original["states"][:1]}, "row count"),
            ({**original, "states": [{**original["states"][0], "extra": 0}, original["states"][1]]},
             "states"),
        ):
            with self.subTest(error=error), self.assertRaisesRegex(Rejected, error):
                self.replace_current(canonical(changed))
                self.compare()

    def test_refuses_bad_raw_pin_origin_join_and_product_order(self):
        raw = canonical(self.documents["directed", 0])
        self.replace_current(raw, repin=False)
        with self.assertRaisesRegex(Rejected, "file|pin"):
            self.compare()
        self.replace_current(raw)
        record = self.records["image-directed"]
        original = record["origin"]["products"][0]
        value = original["sha256"]
        original["sha256"] = "0" * 64
        with self.assertRaisesRegex(Rejected, "differs from origin"):
            self.compare()
        original["sha256"] = value
        record["products"].reverse()
        with self.assertRaisesRegex(Rejected, "name"):
            self.compare()

    def test_refuses_missing_and_surplus_files(self):
        path = self.current / "random/1.itf.json"
        raw = path.read_bytes()
        path.unlink()
        with self.assertRaisesRegex(Rejected, "missing inventory member"):
            self.compare()
        path.write_bytes(raw)
        path.chmod(0o600)
        (path.parent / "extra.itf.json").write_bytes(raw)
        with self.assertRaisesRegex(Rejected, "unexpected inventory member"):
            self.compare()

    def test_refuses_file_links_fifo_and_oversize(self):
        path = self.held / "directed/z_run.itf.json"
        outside = self.root / "other"
        path.rename(outside)
        for link in (lambda: path.symlink_to(outside), lambda: os.link(outside, path), lambda: os.mkfifo(path)):
            with self.subTest(link=link):
                link()
                with self.assertRaises(Rejected):
                    self.compare()
                path.unlink()
        with path.open("wb") as output:
            output.truncate(MAX_BYTES + 1)
        path.chmod(0o600)
        with self.assertRaisesRegex(Rejected, "invalid bounded regular file"):
            self.compare()

    def test_refuses_symlinked_lane_and_same_byte_replacement(self):
        lane = self.current / "random"
        other = self.root / "other-lane"
        lane.rename(other)
        lane.symlink_to(other, target_is_directory=True)
        with self.assertRaises(Rejected):
            self.compare()
        lane.unlink()
        other.rename(lane)
        original_recheck = comparison.recheck

        def replace_before_recheck(mark, *, private):
            if mark.path == lane / "0.itf.json":
                replacement = self.root / "replacement"
                replacement.write_bytes(mark.path.read_bytes())
                replacement.chmod(0o600)
                replacement.replace(mark.path)
            original_recheck(mark, private=private)

        with patch.object(comparison, "recheck", side_effect=replace_before_recheck):
            with self.assertRaisesRegex(Rejected, "evidence identity changed"):
                self.compare()
        self.assertFalse(self.record.exists())

    def test_refuses_profile_duplicate_key_and_wrong_independent_pin(self):
        raw = canonical(self.profile)
        duplicate = raw.replace(b'"version":1', b'"version":1,"version":1')
        with self.assertRaisesRegex(Rejected, "duplicate JSON key"):
            self.compare(profile_raw=duplicate)
        with self.assertRaisesRegex(Rejected, "pinned input changed"):
            compare_corpora(self.run, self.plan, self.mode, Input(self.profile_path, digest(raw)),
                            current=self.records)
