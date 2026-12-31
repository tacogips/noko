"""Focused regressions for the Flowproof coordinator's input and dispatch contract."""
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check
import runtime


def trace(source="tests/flowproof/selection.qnt", index=0):
    return {
        "#meta": {"source": source, "format": "ITF", "status": "ok"},
        "vars": sorted(runtime.VARS["selection"]),
        "states": [{
            "#meta": {"index": index}, "inp": {"op": "init"}, "saved": "", "lowered": {},
            "preview": {}, "observed": {}, "draftBeforeSend": False, "previousExact": False,
        }],
    }


class CorpusTests(unittest.TestCase):
    def test_named_source_matches_the_witness_and_random_has_no_suffix(self):
        path = Path("selection/named/scope_run.itf.json")
        with tempfile.TemporaryDirectory() as work:
            product = Path(work) / "trace.json"
            runtime.write_json(product, trace("tests/flowproof/selection.qnt::scope_run"))
            data = product.read_bytes()
        runtime.trace_document(data, "selection", "named", "scope_run", path)
        with self.assertRaisesRegex(ValueError, "producer or source"):
            runtime.trace_document(data, "selection", "named", "ticket_run", path)
        with self.assertRaisesRegex(ValueError, "producer or source"):
            runtime.trace_document(data, "selection", "random", "0", path)

    def test_rejects_boolean_indices_and_duplicate_keys(self):
        with tempfile.TemporaryDirectory() as work:
            product = Path(work) / "trace.json"
            runtime.write_json(product, trace(index=False))
            with self.assertRaisesRegex(ValueError, "invalid ITF index"):
                runtime.trace_document(product.read_bytes(), "selection", "random", "0", product)
        with self.assertRaisesRegex(ValueError, "duplicate JSON key"):
            runtime.decode(b'{"source":"a","source":"b"}')

    def test_rejects_an_unpinned_local_model_before_opening_the_corpus(self):
        with tempfile.TemporaryDirectory() as work:
            with self.assertRaisesRegex(ValueError, "model"):
                runtime.require_source_pin(Path(work).resolve(), {"selection": "changed"})

    def test_rejects_retained_product_symlink_and_hard_link(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            original = root / "original"
            original.write_bytes(b"trace")
            original.chmod(0o600)
            alias = root / "alias"
            alias.symlink_to(original)
            with self.assertRaises(OSError):
                runtime.read_product(alias, 100)
            alias.unlink()
            alias.hardlink_to(original)
            with self.assertRaisesRegex(ValueError, "invalid private product"):
                runtime.read_product(original, 100)


class DispatchTests(unittest.TestCase):
    def test_default_runs_group_before_the_full_native_suite(self):
        pair = Path("/verified/flowproof")
        formal_log = Path("/verified/flowproof.log")
        with patch.object(check, "collect", return_value=(pair, formal_log)) as collect, \
                patch.object(runtime, "corpus_sources", return_value={}) as sources, \
                patch.object(runtime, "verify_native", return_value=0) as native:
            self.assertEqual(check.main([]), 0)
        self.assertEqual(sources.call_count, 2)
        collect.assert_called_once_with(runtime.run_logged)
        native.assert_called_once_with(pair, check.INVENTORY, {}, formal_log, None)

    def test_native_only_revalidates_the_pair_without_starting_the_group(self):
        pair = Path("/verified/flowproof")
        with patch.object(check, "collect") as collect, patch.object(check, "check_inventory") as inventory, \
                patch.object(runtime, "corpus_sources", return_value={}), \
                patch.object(runtime, "require_source_pin") as pin, \
                patch.object(runtime, "verify_native", return_value=1) as native:
            self.assertEqual(check.main(["--replay", str(pair)]), 1)
        collect.assert_not_called()
        pin.assert_called_once_with(pair, {})
        inventory.assert_called_once_with(pair)
        native.assert_called_once_with(pair, check.INVENTORY, {}, None, None)


if __name__ == "__main__":
    unittest.main()
