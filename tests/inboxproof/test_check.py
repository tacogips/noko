"""Inbox owner controls using only synthetic products and transcripts."""

from dataclasses import replace
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

import check
import inventory as ledger
import native_tests
import proof_dispatch as dispatch


def report(test, failed=False):
    state = "Failed" if failed else "Successful"
    result = "failed" if failed else "was successful"
    return f"Test #1 {test} changed state to {state}.\nFinished 1 test in 1ms. The test {result}.\n"


class InboxPlan(unittest.TestCase):
    def test_checkout_declarations_and_frozen_totals(self):
        check.check_declarations(check.ROOT)
        rows = ledger.trace_rows()
        self.assertEqual((len(rows), sum(count for _, count in rows)), (211, 12_394))
        self.assertEqual(rows[:7], (
            ("reply/named/race_run.itf.json", 17), ("reply/named/repair_run.itf.json", 17),
            ("reply/named/cancel_run.itf.json", 14), ("reply/named/lost_run.itf.json", 16),
            ("reply/named/prefix_run.itf.json", 18), ("reply/named/prune_run.itf.json", 15),
            ("reply/sim/0.itf.json", 61),
        ))
        self.assertEqual(rows[106:112], (
            ("relay/named/fragment_run.itf.json", 24), ("relay/named/pending_run.itf.json", 24),
            ("relay/named/promotion_run.itf.json", 25), ("relay/named/collision_run.itf.json", 18),
            ("relay/named/room_run.itf.json", 6), ("relay/sim/0.itf.json", 61),
        ))
        self.assertEqual(rows[-1], ("relay/sim/99.itf.json", 61))

    def test_declarations_reject_equal_count_replacement_and_reorder(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            for path in ("tests/inboxproof", "odin/cmd/noko"):
                (root / path).mkdir(parents=True)
            for model in ledger.MODELS:
                shutil.copyfile(check.ROOT / model.path, root / model.path)
            files = {source for _, source, _, _ in ledger.NATIVE}
            for source in files:
                path = Path("odin/cmd/noko") / f"{source}_test.odin"
                shutil.copyfile(check.ROOT / path, root / path)
            check.check_declarations(root)
            source = root / ledger.MODELS[0].path
            original = source.read_text()
            for altered in (
                original.replace("run race_run =", "run other_run ="),
                original.replace("run race_run =", "run repair_run =")
                .replace("run repair_run = repairLocated", "run race_run = repairLocated"),
                original + "\n  run unreviewed_test = init\n",
            ):
                source.write_text(altered)
                with self.assertRaises(dispatch.Rejected):
                    check.check_declarations(root)
            source.write_text(original)
            source = root / "odin/cmd/noko/events_inboxproof_reply_controls_darwin_test.odin"
            source.write_text(source.read_text().replace("inboxproof_reply_native_history_limit ::",
                                                          "inboxproof_reply_native_other_limit ::"))
            with self.assertRaises(dispatch.Rejected):
                check.check_declarations(root)

    def test_producer_signatures_and_single_owner(self):
        plan = ledger.formal_plan()
        self.assertEqual(len(plan), 22)
        self.assertEqual(len({producer.argv for producer in plan}), len(plan))
        table = {producer.label: producer for producer in plan}
        for stem, named, additional in (("reply", 6, 28), ("relay", 5, 9)):
            path = f"tests/inboxproof/{stem}.qnt"
            self.assertEqual(table[f"{stem}-named"].argv, (
                "quint", "test", path, "--match", "_run$", "--backend", "rust",
                "--seed=12345", "--out-itf", "{output}/{test}.itf.json",
            ))
            self.assertEqual(len(table[f"{stem}-named"].traces.cases), named)
            self.assertEqual(table[f"{stem}-sim"].argv, (
                "quint", "run", path, "--backend", "rust", "--invariant", "safe", "--max-samples", "1000",
                "--n-traces", "100", "--max-steps", "60", "--seed", "12345", "--out-itf", "{output}/{seq}.itf.json",
            ))
            match = table[f"{stem}-directed"].argv[4]
            self.assertTrue(match.startswith("^(") and match.endswith(")$"))
            self.assertEqual(len(match[2:-2].split("|")), additional)
            self.assertNotIn(ledger.RETENTION, match)
        self.assertEqual(table["reply-retention"].argv, (
            "quint", "test", "tests/inboxproof/reply.qnt", "--match", "^no_effect_retention_test$",
            "--backend", "rust", "--seed=12345",
        ))
        searches = [p for p in plan if p.argv[:3] == ("raven", "quint", "refute")]
        self.assertEqual(len(searches), 11)
        for producer in searches:
            self.assertEqual(producer.argv[5:], ("--seed", "42", "--sim-samples", "20000", "--sim-steps", "60"))

    def test_traces_allow_variable_metadata_but_reject_bad_indices_and_schema(self):
        product = {"#meta": {"format": "ITF", "status": "ok", "source": "tests/inboxproof/reply.qnt"},
                   "vars": ["row", "s"], "states": [{"#meta": {"index": i}, "row": {}, "s": {}} for i in range(17)]}

        def read():
            return dispatch._trace(json.dumps(product).encode(), "tests/inboxproof/reply.qnt",
                                   "race_run", ("row", "s"), 17, 17)

        for timestamp in ("first producer", "later producer"):
            product["#meta"]["timestamp"] = timestamp
            self.assertEqual(read(), 17)
        product["#meta"]["source"] = "tests/inboxproof/relay.qnt"
        with self.assertRaises(dispatch.Rejected):
            read()
        product["#meta"]["source"] = "tests/inboxproof/reply.qnt"
        product["states"][1]["#meta"]["index"] = 0
        with self.assertRaises(dispatch.Rejected):
            read()
        product["states"][1]["#meta"]["index"] = 1
        product["states"].pop()
        with self.assertRaises(dispatch.Rejected):
            read()

    def test_output_override_is_canonical_and_does_not_call_raven(self):
        with tempfile.TemporaryDirectory() as raw, patch.dict(os.environ, {"RAVEN_OUTPUT_DIR": raw}):
            with patch.object(check.subprocess, "check_output") as call:
                self.assertEqual(check.output_root(Path("unused")), Path(raw).resolve())
                call.assert_not_called()


class InboxTranscripts(unittest.TestCase):
    def test_directed_quint_cases_require_exact_reports(self):
        retention = next(p for p in ledger.formal_plan() if p.label == "reply-retention")
        good = b"    ok no_effect_retention_test passed 1 test(s)\n\n  1 passing (3ms)\n"
        check.formal_transcript(retention, good)
        for bad in (b"", good[:-1], good + good, good.replace(b"retention_test", b"foreign_test"),
                    good.replace(b"passed 1", b"passed 0"), good + b"  1 failed\n"):
            with self.subTest(bad=bad), self.assertRaises(dispatch.Rejected):
                check.formal_transcript(retention, bad)

    def test_native_plan_uses_whole_corpus_exactly_and_restores(self):
        with tempfile.TemporaryDirectory() as raw, patch.dict(os.environ, {"ODIN_CHECK_RELEASE": "1"}):
            directory = Path(raw).resolve()
            modes = dispatch._policy()["modes"]
            self.assertEqual(modes, ["none", dispatch.check_modes.last()])
            commands, mutations = check.native_plan(directory / "evidence", directory / "scratch",
                                                    modes, Path(sys.executable), {})
            owner = dispatch.Dispatch(directory / "evidence", checkout=check.ROOT, owner="unit",
                                      revision="unit", inputs=(Path(check.__file__).resolve(),),
                                      producers=ledger.formal_plan(), commands=commands, mutations=mutations)
            table = {entry.label: entry for entry in commands}
            for mode in modes:
                self.assertIn(f"-o:{mode}", table[f"{mode}-build"].argv)
                self.assertIn(native_tests.STATE_LOG, table[f"{mode}-build"].argv)
                self.assertEqual(len(table[f"{mode}-reply"].tests), 13)
                self.assertEqual(len(table[f"{mode}-draft"].tests), 2)
                self.assertEqual(len(table[f"{mode}-reply-base"].tests), 4)
                self.assertNotIn("--replay", table[f"{mode}-expiry"].argv)
                self.assertIn("--replay", table[f"{mode}-cleanup"].argv)
                for phase in ("inventory", "baseline", "restored"):
                    command = table[f"{mode}-{phase}"]
                    self.assertEqual(dict(command.env)[check.ITF_ENV], str(owner.directory / "products"))
                    self.assertNotIn(check.MUTANT_ENV, dict(command.env))
                    self.assertEqual(len(command.products), 4)
                    self.assertEqual(len(command.lines), 212)
                for selector, _, _ in ledger.MUTANTS:
                    command = table[f"{mode}-{selector}"]
                    self.assertEqual(dict(command.env)[check.MUTANT_ENV], selector)
                    self.assertEqual(command.exit, 1)
            with self.assertRaises(dispatch.Rejected):
                owner.finish()

    def test_corpus_transcript_rejects_equal_count_and_partial_replay(self):
        test = "main.inboxproof_replay"
        lines = check.corpus_lines("replay")
        good = "\n".join((*lines, report(test)))
        command = dispatch.Command("replay", ("ignored",), Path.cwd(), (), (), 1, tests=(test,),
                                   select=check.CORPUS_LINE, lines=lines)
        dispatch._check_output(command, 0, good)
        for bad in (
            good.replace("reply/sim/99.itf.json", "reply/sim/98.itf.json"),
            good.replace("relay/named/room_run.itf.json 6", "relay/named/room_run.itf.json 7"),
            good.replace("complete 211 12394", "complete 211 12393"),
            good.replace(lines[0] + "\n", ""),
            good.replace(lines[-1] + "\n", ""),
            good.replace(test, "main.other"),
        ):
            with self.subTest(bad=bad[-100:]), self.assertRaises((dispatch.Rejected, native_tests.Rejected)):
                dispatch._check_output(command, 0, bad)
        with self.assertRaises(dispatch.Rejected):
            dispatch._check_output(command, 1, good)

    def test_mutants_require_first_difference_and_failing_test(self):
        test = "main.inboxproof_replay"
        for selector, difference, target in ledger.MUTANTS:
            markers = f"[ERROR] --- [fixture:1] {difference}\n"
            if target:
                markers += f"[ERROR] --- [fixture:2] inboxproof replay failed at {target}\n"
            good = markers + report(test, failed=True)
            check.negative_log(selector, 1, good)
            for bad in (
                good.replace(difference, "unrelated failure"),
                good.replace(test, "main.inboxproof_itf_inventory"),
                good + markers,
                "reply/named/race_run.itf.json row 0 setup failed\n" + good,
                "inboxproof replay complete 211 12394\n" + good,
                "inboxproof relay fixture: refused connection\n" + good,
                good[:-1],
            ):
                with self.subTest(selector=selector, bad=bad), self.assertRaises(
                    (dispatch.Rejected, native_tests.Rejected)
                ):
                    check.negative_log(selector, 1, bad)
            with self.assertRaises(native_tests.Rejected):
                check.negative_log(selector, 0, good)


if __name__ == "__main__":
    unittest.main()
