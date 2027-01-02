"""Focused regressions for the Flowproof coordinator's input and dispatch contract."""
import json
import os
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


def line(record):
    return json.dumps(record, separators=(",", ":")).encode() + b"\n"


def selection_state(index):
    saved = "gmail.draft_create" if index else ""
    return {
        "inp": {"op": "init" if not index else "select" if index == 1 else "status", "saved": saved,
                "location": "native" if index == 1 else "", "coordinate": "saved" if index == 1 else "",
                "sequence": int(index == 1), "selector": "", "variant": ""},
        "saved": saved,
        "lowered": {"tag": "Gmail_Draft_Create" if index else "Invalid",
                    "arm": "Gmail_View" if index else "None", "operation": saved, "account": "saved" if index else ""},
        "preview": {"service": False, "gmail": bool(index), "google": False, "stepId": "native" if index else "",
                    "source": "saved-revision" if index else "", "instance": "compiled-instance" if index else "",
                    "sequence": int(bool(index))},
        "observed": {
            "parseKind": "", "structural": "", "binding": "", "preparation": "", "guardResult": "",
            "grant": {"arm": "None", "operation": "", "account": "", "readerAccount": "", "readerRight": "",
                      "readPath": "", "storageAccount": "", "bucketRight": "", "objectRight": "", "listRight": "",
                      "payment": "", "approvalId": "", "confirmation": ""},
            "dispatch": {"serviceOnly": False, "activePresent": False, "livePresent": False, "cancelPresent": False,
                         "startedPresent": False, "deadlinePresent": False, "previewValid": False,
                         "policyPresent": False, "productivityBound": False, "inode": 0, "runId": 0,
                         "serial": 0, "wave": 0, "item": 0},
            "remainingMs": 0, "budgetMs": 0, "workerEntries": 0, "anchoredBeforeSample": False,
        },
        "draftBeforeSend": False,
        "previousExact": False,
    }


def itf_value(value):
    if type(value) is dict:
        return {key: itf_value(child) for key, child in value.items()}
    if type(value) is int:
        return {"#bigint": str(value)}
    return value


class PairingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory()
        cls.addClassCleanup(work.cleanup)
        root = Path(work.name).resolve()
        corpus = root / "scope"
        model = corpus / "selection"
        for folder in (corpus, model, model / "named", model / "random"):
            folder.mkdir(mode=0o700)
        # Keep a fixed fixture profile independent of the runtime constants.
        profile = [("named/scope_run.itf.json", 4), ("named/secondary_run.itf.json", 6),
                   ("named/ticket_run.itf.json", 4), ("named/storage_run.itf.json", 4)]
        profile += [(f"random/{index}.itf.json", 61) for index in range(100)]
        manifest = {"schema": 1, "model": "tests/flowproof/selection.qnt", "module": "selection",
                    "named": [], "random": []}
        cls.records = []
        cls.binaries = {"runhost": {"inode": 1, "sha256": "a" * 64},
                        "replay": {"inode": 2, "sha256": "b" * 64}}
        cls.run_id = "1" * 64
        for path, count in profile:
            doc = trace()
            rows = [selection_state(index) for index in range(count)]
            doc["states"] = [dict(itf_value(actual), **{"#meta": {"index": index}})
                             for index, actual in enumerate(rows)]
            data = line(doc)
            (model / path).write_bytes(data)
            (model / path).chmod(0o600)
            sha = runtime.digest(data)
            manifest[path.split("/")[0]].append({"path": path, "sha256": sha, "bytes": len(data)})
            header = {"version": 1, "runId": cls.run_id, "source": doc["#meta"]["source"], "path": path,
                      "bytes": len(data), "traceDigest": sha, "count": count}
            framed = [line(header)]
            framed.extend(line({"index": index, "actual": actual}) for index, actual in enumerate(rows))
            cls.records.append(framed)
        (model / "manifest.json").write_bytes(line(manifest))
        (model / "manifest.json").chmod(0o600)
        mask = os.umask(0o077)
        try:
            cls.product = runtime.snapshot(corpus, root / "snapshot", {"selection": check.INVENTORY["selection"]},
                                           retained=False)["selection"]
        finally:
            os.umask(mask)
        cls.raw_blocks = [b"".join(records) for records in cls.records]
        cls.stream = b"".join(cls.raw_blocks)

    def validate(self, stream=None, run_id=None):
        return runtime.validate_selection_stream(self.stream if stream is None else stream, self.product,
                                                 self.run_id if run_id is None else run_id)

    def replace_block(self, index, data):
        return b"".join([*self.raw_blocks[:index], data, *self.raw_blocks[index + 1:]])

    def reject_and_restore(self, data, reason):
        with self.assertRaisesRegex(ValueError, reason):
            self.validate(data)
        self.assertEqual(len(self.validate()), 104)

    def test_exact_inventory_and_original_blocks(self):
        blocks = self.validate()
        self.assertEqual(len(blocks), 104)
        self.assertEqual(sum(block.trace.count for block in blocks), 6118)
        self.assertEqual(self.stream.count(b"\n"), 6222)
        self.assertEqual([self.stream[block.offset:block.end] for block in blocks], self.raw_blocks)
        self.assertEqual([block.digest for block in blocks], [runtime.digest(data) for data in self.raw_blocks])

    def test_rejects_missing_first_middle_and_final_rows(self):
        for block_index, row_index in ((0, 1), (54, 31), (103, 61)):
            with self.subTest(block=block_index, row=row_index):
                rows = self.records[block_index]
                mutant = b"".join([*rows[:row_index], *rows[row_index + 1:]])
                self.reject_and_restore(self.replace_block(block_index, mutant), "wrong selection index|missing")

    def test_rejects_missing_first_middle_and_final_traces(self):
        for index in (0, 52, 103):
            with self.subTest(index=index):
                self.reject_and_restore(self.replace_block(index, b""), "wrong selection header|missing")

    def test_rejects_wrong_order_and_duplicates_even_at_equal_totals(self):
        rows = self.records[4]
        for pair in ([rows[2], rows[2]], [rows[3], rows[2]]):
            mutant = b"".join([*rows[:2], *pair, *rows[4:]])
            self.reject_and_restore(self.replace_block(4, mutant), "wrong selection index")
        for pair in ([self.raw_blocks[4]] * 2, [self.raw_blocks[5], self.raw_blocks[4]]):
            mutant = b"".join([*self.raw_blocks[:4], *pair, *self.raw_blocks[6:]])
            self.reject_and_restore(mutant, "wrong selection header")

    def test_rejects_extra_truncated_or_malformed_observations(self):
        rows = self.records[0]
        for mutant, reason in (
            (self.stream + rows[1], "trailing"),
            (self.stream[:-1], "missing"),
            (b"\n" + self.stream, "empty"),
            (b" " * 8192 + self.stream, "oversized"),
            (self.replace_block(0, b"".join([rows[0], b"\xff\n", *rows[2:]])), "invalid selection JSON"),
            (self.replace_block(0, b"".join([rows[0], b'{"index":0,"\\u0069ndex":0}\n', *rows[2:]])), "duplicate"),
            (self.replace_block(0, b"".join([rows[0], rows[1].replace(b'"init"', b'"i\0nit"'), *rows[2:]])), "NUL"),
        ):
            with self.subTest(reason=reason):
                self.reject_and_restore(mutant, reason)

    def test_rejects_bad_scalar_nested_fields_and_changed_input(self):
        rows = self.records[0]
        for before, after, reason in (
            (b'"index":0', b'"index":1', "wrong selection index"),
            (b'"index":0', b'"index":false', "invalid type"),
            (b'"index":0', b'"index":0.0', "invalid JSON number"),
            (b'"index":0', b'"index":-0', "invalid selection integer"),
            (b'"index":0', b'"index":9223372036854775808', "invalid selection integer"),
            (b'"op":"init"', b'"op":"status"', "wrong selection input"),
            (b'"sequence":0', b'"sequence":1', "wrong selection input"),
            (b'"sequence":0', b'"sequence":{"#bigint":"0"}', "invalid type"),
            (b'"confirmation":""', b'"confirmed":""', "invalid fields.*grant"),
            (b'"serial":0', b'"extra":0,"serial":0', "invalid fields.*dispatch"),
            (b'"previousExact":false', b'"previousExact":0', "invalid type"),
            (b'"saved":""', b'"saved":"\\u0000"', "NUL"),
            (b'"saved":""', b'"saved":"\\ud800"', "surrogates"),
        ):
            with self.subTest(after=after):
                self.assertIn(before, rows[1])
                mutant = b"".join([rows[0], rows[1].replace(before, after, 1), *rows[2:]])
                self.reject_and_restore(self.replace_block(0, mutant), reason)

    def test_rejects_stale_nonce_mode_binary_and_changed_snapshot_bytes(self):
        binaries = self.binaries
        args = ("commit", "none", "model", self.product["manifest"], binaries)
        with patch.object(runtime.secrets, "token_hex", return_value="nonce"):
            _, current = runtime.selection_invocation(*args)
            with patch.dict(os.environ, {runtime.check_modes.VARIABLE: "1"}):
                release_mode = runtime.check_modes.last()
            self.assertNotEqual(release_mode, args[1])
            _, mode = runtime.selection_invocation("commit", release_mode, *args[2:])
            changed = dict(binaries, replay=dict(binaries["replay"], inode=3))
            _, binary = runtime.selection_invocation(*args[:-1], changed)
        with patch.object(runtime.secrets, "token_hex", return_value="stale"):
            _, stale = runtime.selection_invocation(*args)
        fresh_stream = self.stream.replace(self.run_id.encode(), current.encode())
        self.assertEqual(len(self.validate(fresh_stream, current)), 104)
        for wrong in (mode, binary, stale):
            with self.subTest(run_id=wrong), self.assertRaisesRegex(ValueError, "wrong selection header"):
                self.validate(fresh_stream, wrong)
        entry = self.product["entries"][0]
        original = entry.snapshot.read_bytes()
        try:
            entry.snapshot.write_bytes(original.replace(b'"init"', b'"junk"', 1))
            with self.assertRaisesRegex(ValueError, "selection snapshot changed"):
                self.validate()
        finally:
            entry.snapshot.write_bytes(original)
        self.assertEqual(len(self.validate()), 104)

    def test_rejects_missing_final_replay_with_valid_prefix_receipts(self):
        blocks = self.validate()
        receipts = [
            {"path": block.trace.path, "traceDigest": block.trace.digest, "blockDigest": block.digest,
             "count": block.trace.count}
            for block in blocks
        ]
        runtime.selection_coverage(receipts, blocks)
        with self.assertRaisesRegex(ValueError, "incomplete or unordered"):
            runtime.selection_coverage(receipts[:-1], blocks)
        runtime.selection_coverage(receipts, blocks)

    def test_producer_uses_an_anonymous_child_only_descriptor_and_waits_for_a_clean_verdict(self):
        for exit_code in (1, 0):
            with self.subTest(exit_code=exit_code), tempfile.TemporaryDirectory() as work:
                root = Path(work)
                with patch.object(runtime.shutil, "which", return_value="/prepared/odin"):
                    mode = runtime.Mode(root / "out", root / "scratch", "none")
                mode.binaries = {name: dict(info, path=str(root / name)) for name, info in self.binaries.items()}
                mode.pairing = {}

                def producer(label, argv, *, child_env, pass_fds, timeout):
                    self.assertEqual(label, "test-runhost")
                    self.assertEqual(argv, [*runtime.SANDBOX, runtime.OFFLINE, root / "runhost",
                                           "-tests:" + ",".join(runtime.RUNHOST_TESTS)])
                    self.assertEqual(timeout, runtime.native_tests.LIMIT)
                    self.assertEqual(set(child_env), {"FLOWPROOF_SELECTION_DIR", "FLOWPROOF_SELECTION_FD",
                                                      "FLOWPROOF_SELECTION_RUN_ID"})
                    self.assertTrue(mode.env.keys().isdisjoint(child_env))
                    run_id = child_env["FLOWPROOF_SELECTION_RUN_ID"]
                    self.assertEqual(child_env["FLOWPROOF_SELECTION_DIR"], str(runtime.selection_root(self.product)))
                    fd, = pass_fds
                    self.assertEqual(child_env["FLOWPROOF_SELECTION_FD"], str(fd))
                    self.assertGreaterEqual(fd, 3)
                    self.assertEqual(os.fstat(fd).st_nlink, 0)
                    with os.fdopen(os.dup(fd), "wb") as child:
                        child.write(self.stream.replace(self.run_id.encode(), run_id.encode()))
                    names = runtime.RUNHOST_TESTS
                    body = "".join(f"Test #{index} {name} changed state to Successful.\n"
                                   for index, name in enumerate(names)).encode()
                    body += b"Finished 4 tests in 1ms. All tests were successful.\n"
                    data = body + f"\nexit={exit_code}\n".encode()
                    log = mode.output / "test-runhost.log"
                    log.write_bytes(data)
                    return {"log": str(log), "sha256": runtime.digest(data), "exit": exit_code,
                            "timedOut": False, "bodyBytes": len(body)}

                with patch.object(mode, "run", side_effect=producer), patch.object(mode, "check_binaries"), \
                        patch.object(runtime, "read_selection_descriptor", wraps=runtime.read_selection_descriptor) as read:
                    if exit_code:
                        with self.assertRaisesRegex(ValueError, "expected exit 0"):
                            mode.produce_selection(self.product, "commit", "model")
                        read.assert_not_called()
                        self.assertNotIn("stream", mode.pairing)
                    else:
                        run_id, stream, blocks = mode.produce_selection(self.product, "commit", "model")
                        read.assert_called_once()
                        self.assertEqual(len(blocks), 104)
                        self.assertEqual(stream, self.stream.replace(self.run_id.encode(), run_id.encode()))
                        self.assertEqual(mode.pairing["stream"]["sha256"], runtime.digest(stream))

    def test_failed_producer_blocks_pairing_and_leaves_independent_checks_running(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            with patch.object(runtime.shutil, "which", return_value="/prepared/odin"):
                mode = runtime.Mode(root / "out", root / "scratch", "none")
            with patch.object(mode, "build"), patch.object(mode, "record"), patch.object(mode, "seal"), \
                    patch.object(mode, "produce_selection", side_effect=ValueError("producer failed")), \
                    patch.object(runtime, "selector_tests", return_value=runtime.SELECTOR_TESTS), \
                    patch.object(mode, "units") as units, patch.object(mode, "scope_control") as scope, \
                    patch.object(mode, "run_paired") as replay:
                mode.selection(self.product, "commit", "model")
            self.assertEqual(units.call_count, 2)
            units.assert_any_call("selection", runtime.SELECTOR_TESTS)
            units.assert_any_call("driver", runtime.DRIVER_TESTS)
            scope.assert_called_once_with(self.product["paths"]["named/scope_run.itf.json"])
            replay.assert_not_called()
            self.assertEqual([item["check"] for item in mode.failures], ["runhost", "selection pairing"])


class ResultTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.log = Path(work.name) / "command.log"
        self.run_id = "1" * 64
        trace = runtime.SelectionTrace("named/scope_run.itf.json", Path("/snapshot/named/scope_run.itf.json"),
                                       42, "2" * 64, 4)
        self.block = runtime.SelectionBlock(trace, 0, 256, "3" * 64)
        self.completion = f"flowproof paired {self.run_id} {trace.path} {trace.digest} {self.block.digest} 4\n".encode()

    def result(self, body, *, code=0, timeout=False):
        trailer = (b"\ntimeout=true\n" if timeout else b"") + f"\nexit={code}\n".encode()
        data = body + trailer
        self.log.write_bytes(data)
        return {"log": str(self.log), "sha256": runtime.digest(data), "exit": code,
                "timedOut": timeout, "bodyBytes": len(body)}

    def test_producer_requires_physical_success_and_exact_native_tests(self):
        names = runtime.RUNHOST_TESTS
        terminal = [f"Test #{index} {name} changed state to Successful.\n" for index, name in enumerate(names)]
        summary = b"Finished 4 tests in 1ms. All tests were successful.\n"
        clean = "".join(terminal).encode() + summary
        cases = (
            (summary, 0, False),                   # Skipped suite.
            (clean, 1, False),                     # Looks clean, process failed.
            (clean, 0, True),                      # Looks clean, process timed out.
            (clean.replace(names[-1].encode(), b"other.test"), 0, False),
            (clean.replace(b"Successful.", b"Failed.", 1), 0, False),
        )
        for body, code, timeout in cases:
            with self.subTest(code=code, timeout=timeout, body=body):
                with self.assertRaises((ValueError, runtime.native_tests.Rejected)):
                    runtime.producer_output(self.result(body, code=code, timeout=timeout))
                runtime.producer_output(self.result(clean))

    def test_receipt_must_be_exact_final_complete_and_bound(self):
        valid = b"host diagnostic\n" + self.completion
        cases = (
            (b"", 0, False),
            (b"quoted: " + self.completion, 0, False),
            (self.completion + b"\nexit=0\n", 0, False),
            (self.completion + self.completion, 0, False),
            (self.completion[:-1], 0, False),
            (self.completion.replace(b"\n", b"\r\n"), 0, False),
            (self.completion.replace(b" 4\n", b" 5\n"), 0, False),
            (self.completion.replace(b"3" * 64, b"4" * 64), 0, False),
            (self.completion.replace(b"2" * 64, b"4" * 64), 0, False),
            (self.completion.replace(self.run_id.encode(), b"4" * 64), 0, False),
            (self.completion.replace(b"scope_run", b"ticket_run"), 0, False),
            (valid, 1, False),
            (valid, 0, True),
        )
        for body, code, timeout in cases:
            with self.subTest(body=body, code=code, timeout=timeout):
                with self.assertRaises(ValueError):
                    runtime.paired_receipt(self.result(body, code=code, timeout=timeout), self.run_id, self.block)
                receipt = runtime.paired_receipt(self.result(valid), self.run_id, self.block)
                self.assertEqual(receipt["count"], 4)
        intact = self.result(valid)
        self.log.write_bytes(self.log.read_bytes()[:-1])
        with self.assertRaisesRegex(ValueError, "incomplete or changed"):
            runtime.paired_receipt(intact, self.run_id, self.block)

    def test_exact_selector_inventory_includes_the_pair_reader(self):
        registered = runtime.selector_tests()
        self.assertEqual(len(registered), 9)
        self.assertIn("selection.selection_paired_reader_rejects_invalid_blocks", registered)
        with patch.object(runtime, "SELECTOR_TESTS", registered[:-1]), self.assertRaises(ValueError):
            runtime.selector_tests()

    def test_truncated_pair_requires_the_missing_final_row(self):
        prefix = f"flowproof selection {self.block.trace.snapshot} ({runtime.SELECTION_SOURCE}) step ".encode()
        for tail in (b"2 pair.line", b"3 pair.header", b"-1 pair.count"):
            with self.subTest(tail=tail), self.assertRaises(ValueError):
                runtime.check_paired_failure(self.result(prefix + tail + b": invalid\n", code=1),
                                             self.block.trace.snapshot, {3}, {"pair.line"})
        runtime.check_paired_failure(self.result(prefix + b"3 pair.line: missing\n", code=1),
                                     self.block.trace.snapshot, {3}, {"pair.line"})

    def test_mutant_must_fail_at_its_first_expected_field_without_a_receipt(self):
        prefix = f"flowproof selection {self.block.trace.snapshot} ({runtime.SELECTION_SOURCE}) step ".encode()
        diagnostic = prefix + b"2 observed.grant.account: expected saved, observed mutated\n"
        def check_failure(result):
            runtime.check_paired_failure(result, self.block.trace.snapshot, {2}, {"observed.grant.account"})

        for mutant in (diagnostic.replace(b"step 2", b"step 1"),
                       diagnostic.replace(b"grant.account", b"grant.arm"),
                       prefix + b"-1 blockDigest: wrong hash\n" + diagnostic,
                       diagnostic + self.completion):
            with self.subTest(mutant=mutant):
                with self.assertRaises(ValueError):
                    check_failure(self.result(mutant, code=1))
                check_failure(self.result(diagnostic, code=1))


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
