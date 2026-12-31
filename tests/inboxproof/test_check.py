"""Inbox owner controls using only synthetic products and transcripts."""

from copy import deepcopy
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

import check
import history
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
        self.assertEqual(len(plan), 23)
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
        self.assertEqual(table[ledger.HISTORY_ORIGIN].argv, (
            "quint", "test", "tests/inboxproof/reply.qnt", "--match", "^torn_archived_inputs_test$",
            "--backend", "rust", "--seed=12345", "--out-itf", "{output}/{test}.itf.json",
        ))
        self.assertEqual(table[ledger.HISTORY_ORIGIN].traces.cases, (("torn_archived_inputs_test", 61),))
        self.assertEqual([p.destination for p in plan if p.traces],
                         ["T/reply/named", "T/reply/sim", "T/relay/named", "T/relay/sim", "history"])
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
        alternate = next(p for p in ledger.formal_plan() if p.label == ledger.HISTORY_ORIGIN)
        named = good.replace(b"no_effect_retention_test", b"torn_archived_inputs_test")
        check.formal_transcript(alternate, named)
        with self.assertRaises(dispatch.Rejected):
            check.formal_transcript(alternate, good)
        with self.assertRaises(dispatch.Rejected):
            check.formal_transcript(alternate, named.replace(b"passed 1", b"passed 2"))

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
                    self.assertEqual(dict(command.env)[check.ITF_ENV], str(owner.directory / "products/T"))
                    self.assertNotIn(check.MUTANT_ENV, dict(command.env))
                    self.assertEqual(len(command.products), 4)
                    self.assertEqual(len(command.lines), 212)
                command = table[f"{mode}-history"]
                archive_root = owner.directory / "products/history"
                prefix_root = owner.directory.parent / "prefixes"
                self.assertEqual(command.argv[-1], "-tests:main.inboxproof_history")
                self.assertEqual(command.tests, ("main.inboxproof_history",))
                self.assertEqual(dict(command.env)[check.HISTORY_ENV], str(archive_root))
                self.assertEqual(dict(command.env)[check.PREFIX_ENV], str(prefix_root))
                self.assertNotIn(check.MUTANT_ENV, dict(command.env))
                self.assertNotIn(check.ITF_ENV, dict(command.env))
                self.assertEqual(command.products, (dispatch.Use(ledger.HISTORY_ORIGIN, root=archive_root),))
                self.assertEqual(command.inputs[-4:], tuple(prefix_root / name for name, _ in ledger.HISTORY_FILES[1:]))
                self.assertEqual(command.lines[-1], "inboxproof history complete 5 125")
                self.assertEqual(command.exit, 0)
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


class InboxHistory(unittest.TestCase):
    def audit_fixture(self):
        return {
            "version": 1, "manifestSha256": ledger.MANIFEST_SHA256,
            "reviewSha256": dispatch._digest(b"unit test review"),
            "reviewedCommit": "1234567890abcdef" * 2 + "12345678",
            "approved": True, "obligations": list(ledger.AUDIT_OBLIGATIONS),
            "results": {
                "iprun1": {"originalExit": None, "exit": 1, "rows": 12391, "prefix": 12, "predecessor": 11},
                "iprun3": {"originalExit": None, "exit": 1, "rows": 12391, "prefix": 21, "predecessor": 20},
                "current": {"exit": 0, "rows": 12394, "files": 211,
                            "historyExit": 0, "historyRows": 125, "historyFiles": 5},
            },
        }

    def test_audit_requires_canonical_exact_approval_with_independent_pin(self):
        fixture = self.audit_fixture()
        raw = history.canonical(fixture)

        def check_receipt(content, pin):
            return history.audit_receipt(content, ledger.MANIFEST_SHA256, pin)

        pin = dispatch._digest(raw)
        self.assertEqual(check_receipt(raw, pin), fixture)
        for missing in (None, "", "0" * 64, ledger.MANIFEST_SHA256):
            with self.subTest(missing=missing), self.assertRaises(dispatch.Rejected):
                check_receipt(raw, missing)
        for changed in (
            {**fixture, "version": True}, {**fixture, "approved": 1}, {**fixture, "approved": False},
            {**fixture, "manifestSha256": pin}, {**fixture, "reviewSha256": "0" * 64},
            {**fixture, "reviewedCommit": "a" * 40},
            {**fixture, "obligations": fixture["obligations"][::-1]}, {**fixture, "extra": None},
            {**fixture, "results": {**fixture["results"],
                                  "iprun1": {**fixture["results"]["iprun1"], "originalExit": 1}}},
            {**fixture, "results": {**fixture["results"],
                                  "current": {**fixture["results"]["current"], "historyExit": False}}},
        ):
            wrong = history.canonical(changed)
            with self.subTest(changed=changed), self.assertRaises(dispatch.Rejected):
                check_receipt(wrong, dispatch._digest(wrong))
        for malformed in (raw[:-1], raw + b"\n", b'{"approved":true,' + raw[1:],
                          raw.replace(b'"version":1', b'"version":1.0')):
            with self.subTest(malformed=malformed), self.assertRaises(dispatch.Rejected):
                check_receipt(malformed, dispatch._digest(malformed))

    def test_bundle_refuses_missing_audit_and_revalidates_closed_private_snapshot(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw).resolve()
            source, snapshot = root / "src", root / "snapshot"
            source.mkdir()
            (source / "manifest.json").write_bytes(b"fixture manifest\n")
            with patch.object(ledger, "AUDIT_SHA256", None), self.assertRaisesRegex(dispatch.Rejected, "not pinned"):
                history.Bundle(source, snapshot)
            receipt = history.canonical(self.audit_fixture())
            with patch.object(ledger, "AUDIT_SHA256", dispatch._digest(receipt)), \
                    patch.object(history, "bundle_names", return_value=()):
                with self.assertRaisesRegex(dispatch.Rejected, "inventory"):
                    history.Bundle(source, snapshot)
                # Isolate filesystem validation from the full v1 bundle contract.
                (source / "audit.json").write_bytes(receipt)
                with patch.object(history.Bundle, "validate", autospec=True) as validate:
                    bundle = history.Bundle(source, snapshot)
                    bundle.revalidate()
                    self.assertGreaterEqual(validate.call_count, 3)
                    self.assertEqual(len(bundle.inputs()), 4)
                    alias = root / "alias"
                    os.link(source / "audit.json", alias)
                    with self.assertRaises(dispatch.Rejected):
                        bundle.revalidate()
                    alias.unlink()
                    (snapshot / "extra").symlink_to(snapshot / "audit.json")
                    with self.assertRaises(dispatch.Rejected):
                        bundle.revalidate()
                    (snapshot / "extra").unlink()
                    (snapshot / "audit.json").write_bytes(receipt + b"\n")
                    with self.assertRaises(dispatch.Rejected):
                        bundle.revalidate()

    def test_native_history_requires_ordered_clean_selected_run(self):
        name = f"main.{ledger.HISTORY}"
        markers = history.completions("history", ledger.HISTORY_FILES, total=True)
        started = f"[INFO ] --- [fixture] Test #1 {name} changed state to Running."
        terminal, summary = report(name).splitlines()
        terminal = f"[INFO ] --- [fixture] {terminal}"
        good = "\n".join((started, *markers, terminal, "", summary, "")).encode()
        history.history_log(good, 0)
        for bad in (
            good[:-1], good.replace(b" 61\n", b" 60\n"), good.replace(b"prune-12", b"prune-11"),
            good.replace(b"complete 5 125", b"complete 5 124"),
            good.replace(markers[0].encode(), markers[1].encode()),
            good.replace(terminal.encode(), b""),
            good.replace(started.encode(), started.encode() + b"\ninboxproof replay combined 125"),
            good.replace(started.encode(), started.encode() + b"\n[ERROR] --- fixture teardown"),
            good + markers[0].encode() + b"\n",
        ):
            with self.subTest(bad=bad), self.assertRaises((dispatch.Rejected, native_tests.Rejected)):
                history.history_log(bad, 0)
        with self.assertRaises(dispatch.Rejected):
            history.history_log(good, 1)

    def test_failed_predecessor_requires_its_completion_before_the_later_mismatch(self):
        for case, spec in ledger.ARCHIVES.items():
            with self.subTest(case=case):
                rows = ledger.archived_rows()
                index = next(i for i, (path, _) in enumerate(rows) if path == spec.target)
                later_path = spec.later_failure.split(" ", 1)[0]
                later = next(i for i, (path, _) in enumerate(rows) if path == later_path)
                completed = (*rows[:index], (spec.target, spec.prefix - 1), *rows[index + 1:later])
                markers = history.completions("replay", completed)
                started = "[INFO ] --- [fixture] Test #0 main.inboxproof_replay changed state to Running."
                failed = "[INFO ] --- [fixture] Test #0 main.inboxproof_replay changed state to Failed."
                error = ("[ERROR] --- [fixture] [events_inboxproof_reply_observe_darwin_test.odin:286:"
                         f"inboxproof_reply_compare()] {spec.later_failure}")
                location = ("[ERROR] --- [fixture] [events_inboxproof_darwin_test.odin:372:"
                            f"inboxproof_replay()] inboxproof replay failed at {later_path}")
                summary = f" - main.inboxproof_replay \t{spec.later_failure}"
                fixture = "\n".join((started, *markers, error, location, failed, "",
                                     "Finished 1 test in 1ms. The test failed.", summary, "", ""))
                history.old_failure(fixture, completed, spec.later_failure)
                for wrong in (
                    fixture.replace(markers[index] + "\n", ""),
                    fixture.replace(error + "\n" + location, location + "\n" + error),
                    fixture.replace(spec.later_failure, spec.failure),
                    fixture.replace(error, "[ERROR] --- setup failure\n" + error),
                    fixture.replace(summary + "\n", ""),
                    fixture.replace(failed, failed + "\n" + markers[index]),
                ):
                    with self.assertRaises(dispatch.Rejected):
                        history.old_failure(wrong, completed, spec.later_failure)

    def trace_fixture(self, count):
        image = {
            **dict.fromkeys(history.BOOLEANS, False),
            **{name: {"#bigint": "0"} for name in history.INTEGERS},
            **{name: values.split("|")[0] for name, values in history.ENUMS.items()},
        }
        return {
            "#meta": {"format": "ITF", "format-description": "https://apalache-mc.org/docs/adr/015adr-trace.html",
                      "source": "tests/inboxproof/reply.qnt", "status": "ok",
                      "description": "Created by Quint on test fixture", "timestamp": 1},
            "vars": ["row", "s"],
            "states": [{"#meta": {"index": i}, "s": deepcopy(image),
                        "row": {"op": "arm" if i else "init", "args": [], "id": {"#bigint": "0"},
                                "result": "Ok" if i else ""}} for i in range(count)],
        }

    def test_typed_alignment_rejects_changed_operands_tail_and_extra_delta(self):
        old = self.trace_fixture(61)
        old["states"][20]["row"].update(op="project", args=["Torn"], result="Uncertain")
        fixed = deepcopy(old)
        fixed["#meta"]["timestamp"] = 2
        fixed["states"][20]["row"]["result"] = "Torn"
        archived = history.trace(history.canonical(old), 61, historical=True)
        current = history.trace(history.canonical(fixed), 61)
        history.align(archived, current, ledger.TORN)
        short = history.trace(history.prefix(current, 21), 21)
        self.assertEqual(short["states"], current["states"][:21])
        self.assertEqual(short["#meta"], current["#meta"])
        for index, field, value in (
            (21, "id", {"#bigint": "1"}), (60, "id", {"#bigint": "2"}),
            (20, "id", {"#bigint": "1"}),
        ):
            altered = deepcopy(fixed)
            altered["states"][index]["row"][field] = value
            with self.assertRaises(dispatch.Rejected):
                history.align(archived, history.trace(history.canonical(altered), 61), ledger.TORN)
        altered = deepcopy(fixed)
        altered["states"][60]["s"]["journalSettled"] = True
        with self.assertRaises(dispatch.Rejected):
            history.align(archived, history.trace(history.canonical(altered), 61), ledger.TORN)
        altered = deepcopy(fixed)
        altered["states"][59]["row"].update(op="witness", args=["Conflict"])
        with self.assertRaises(dispatch.Rejected):
            history.align(archived, history.trace(history.canonical(altered), 61), ledger.TORN)
        for bad in (
            history.prefix(fixed, 60),
            history.canonical(fixed).replace(b'"#bigint":"0"', b'"#bigint":"00"', 1),
            history.canonical(fixed).replace(b'"index":0', b'"index":false', 1),
            history.canonical(fixed).replace(b'"index":0', b'"index":0,"index":0', 1),
            history.canonical(fixed).replace(b'"open":false', b'"open":0', 1),
        ):
            with self.assertRaises(dispatch.Rejected):
                history.trace(bad, 61)

    def test_prune_delta_must_include_all_four_rows(self):
        archived = self.trace_fixture(15)
        fixed = deepcopy(archived)
        for row in fixed["states"][11:]:
            row["s"]["journalSettled"] = True
        history.align(archived, fixed, ledger.PRUNE)
        fixed["states"][14]["s"]["journalSettled"] = False
        with self.assertRaises(dispatch.Rejected):
            history.align(archived, fixed, ledger.PRUNE)

    def test_dependency_seal_rejects_stale_inputs(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw).resolve()
            seal = dispatch._write(root / "seal.json", dispatch._json([{"fixture": "before"}]))
            run = object.__new__(check.InboxDispatch)
            run.closures = {"none": seal}
            run.directory = root / "current"
            with patch.object(check, "build_closure", return_value=[{"fixture": "before"}]):
                run.check_closure("none")
            with patch.object(check, "build_closure", return_value=[{"fixture": "after"}]):
                with self.assertRaisesRegex(dispatch.Rejected, "stale Inbox compiler"):
                    run.check_closure("none")

    def test_stage_publication_is_exclusive_and_interruption_leaves_no_stage(self):
        body = {"version": 1, "status": "complete", "blocked": []}
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw).resolve()
            path = root / "stage.json"
            with patch.object(check.os, "link", side_effect=InterruptedError), self.assertRaises(InterruptedError):
                check.publish(root, body, lambda: None)
            self.assertEqual(list(root.iterdir()), [])
            with patch.object(check.dispatch, "_read", side_effect=OSError), self.assertRaises(OSError):
                check.publish(root, body, lambda: None)
            self.assertEqual(list(root.iterdir()), [])
            check.publish(root, body, lambda: None)
            self.assertEqual(path.read_bytes(), history.canonical(body))
            with self.assertRaises(FileExistsError):
                check.publish(root, {**body, "other": True}, lambda: None)
            self.assertEqual(list(root.iterdir()), [path])
            self.assertEqual(path.read_bytes(), history.canonical(body))


if __name__ == "__main__":
    unittest.main()
