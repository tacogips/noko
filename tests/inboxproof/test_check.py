"""Inbox owner controls using synthetic products and native fixture transcripts."""

from copy import deepcopy
from io import BytesIO, TextIOWrapper
import json
import os
from pathlib import Path
import shutil
import sys
from subprocess import CompletedProcess
import tempfile
import unittest
from unittest.mock import patch, sentinel

import check
import history
import inventory as ledger
import native_tests
import proof_dispatch as dispatch


INTERMEDIATE_RAVEN_PINS = (
    "ee1d3f79ef077415b4bff008fcad095c751739e8",
    "e0851f18809aa5d31da3bed1ff44919a016f90e5",
    "a93bc4b941bea01f0fa07d0e991bad1aad8beb4e",
)


def report(test, failed=False):
    state = "Failed" if failed else "Successful"
    result = "failed" if failed else "was successful"
    return f"Test #1 {test} changed state to {state}.\nFinished 1 test in 1ms. The test {result}.\n"


# Coordinator captures from the pinned Odin runner, with reply and relay
# fixtures as well as the selector rejected before replay is entered.
REPLAY_TEST = "main.inboxproof_replay"
NEGATIVE_CAPTURES = {
    "duplicate_send": (
        "10:15:04", "10:15:04", 443180131577042, "121.614ms", "chat-test\n",
        "events_inboxproof_reply_observe_darwin_test.odin:328:inboxproof_reply_compare()",
        "reply/named/lost_run.itf.json row 11 reopen field posts expected 1 actual 2",
        "reply/named/lost_run.itf.json",
    ),
    "early_promotion": (
        "10:15:04", "10:15:04", 443180523020500, "134.001ms", "chat-test\n",
        "events_inboxproof_reply_observe_darwin_test.odin:322:inboxproof_reply_compare()",
        'reply/named/prefix_run.itf.json row 10 seen field cursor expected "Prior" actual "Candidate"',
        "reply/named/prefix_run.itf.json",
    ),
    "dropped_pending": (
        "10:15:04", "10:15:05", 443180895819583, "268.26ms", "",
        "events_inboxproof_relay_replay_darwin_test.odin:796:relay_proof_observe()",
        "relay/named/pending_run.itf.json row 5 op prepare field pending expected present actual absent",
        "relay/named/pending_run.itf.json",
    ),
    "nonexistent": (
        "10:15:05", "10:15:05", 443181658851417, "256µs", "",
        "events_inboxproof_darwin_test.odin:484:inboxproof_replay()",
        "unknown inboxproof mutant", None,
    ),
}

# Native stdout and stderr from .riela/incoming/live-nonexistent.log, up to
# the wrapper's final rejection line.
EARLY_UNKNOWN_CAPTURE = (
    "[INFO ] --- [2026-12-31 11:43:47] Starting test runner with 1 thread.\n"
    "[INFO ] --- [2026-12-31 11:43:47] The random seed sent to every test is: 448503282093667. "
    "Set with -define:ODIN_TEST_RANDOM_SEED=n.\n"
    "[INFO ] --- [2026-12-31 11:43:47] Memory tracking is enabled. Tests will log their memory usage if there's an issue.\n"
    "[INFO ] --- [2026-12-31 11:43:47] < Final Mem/ Total Mem> <  Peak Mem> (#Free/Alloc) :: [package.test_name]\n"
    "[ERROR] --- [2026-12-31 11:43:47] [events_inboxproof_darwin_test.odin:488:inboxproof_replay()] unknown inboxproof mutant\n"
    "[INFO ] --- [2026-12-31 11:43:47] Test #0 main.inboxproof_replay changed state to Running.\n"
    "[INFO ] --- [2026-12-31 11:43:47] Test #0 main.inboxproof_replay changed state to Failed.\n\n"
    "Finished 1 test in 80µs. The test failed.\n"
    " - main.inboxproof_replay \tunknown inboxproof mutant\n\n"
)


def captured_negative(selector):
    start, end, seed, elapsed, fixture, site, difference, target = NEGATIVE_CAPTURES[selector]
    info = f"[INFO ] --- [2026-12-31 {start}] "
    error = f"[ERROR] --- [2026-12-31 {end}] "
    failed_at = f"{error}[events_inboxproof_darwin_test.odin:499:inboxproof_replay()] inboxproof replay failed at {target}\n"
    return (
        f"{info}Starting test runner with 1 thread.\n"
        f"{info}The random seed sent to every test is: {seed}. Set with -define:ODIN_TEST_RANDOM_SEED=n.\n"
        f"{info}Memory tracking is enabled. Tests will log their memory usage if there's an issue.\n"
        f"{info}< Final Mem/ Total Mem> <  Peak Mem> (#Free/Alloc) :: [package.test_name]\n"
        f"{info}Test #0 {REPLAY_TEST} changed state to Running.\n"
        f"{fixture}{error}[{site}] {difference}\n"
        f"{failed_at if target else ''}"
        f"[INFO ] --- [2026-12-31 {end}] Test #0 {REPLAY_TEST} changed state to Failed.\n\n"
        f"Finished 1 test in {elapsed}. The test failed.\n"
        f" - {REPLAY_TEST} \t{difference}\n\n"
    )


class InboxPlan(unittest.TestCase):
    def test_stage_admits_only_current_raven_before_compiler_lookup(self):
        with (
            patch.object(check.sys, "platform", "darwin"),
            patch.object(check.os, "chdir"),
            patch.object(check, "git", side_effect=["", "f" * 40] * 5),
            patch.object(check, "check_declarations"),
            patch.object(dispatch, "_origin") as origin,
            patch.object(check.shutil, "which", return_value=None) as which,
        ):
            formal = origin.return_value.formal
            formal.selected_raven.return_value = (sentinel.raven, sentinel.owner)
            for revision in (ledger.RAVEN_PIN, *INTERMEDIATE_RAVEN_PINS):
                with self.subTest(revision=revision):
                    formal.selected_revision.return_value = revision
                    with self.assertRaisesRegex(dispatch.Rejected, "Inbox requires the reviewed Raven revision"):
                        check.stage()
                    formal.selected_revision.assert_called_once_with(sentinel.owner)
                    formal.selected_revision.reset_mock()
                    which.assert_not_called()

            formal.selected_revision.return_value = ledger.CURRENT_RAVEN_PIN
            with self.assertRaisesRegex(dispatch.Rejected, "prepared Odin compiler is unavailable"):
                check.stage()
            formal.selected_revision.assert_called_once_with(sentinel.owner)
            which.assert_called_once_with("odin")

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
        for selector, difference, _ in ledger.MUTANTS:
            capture = captured_negative(selector)
            short = capture.splitlines(keepends=True)[4:-3]
            markers = "".join(line for line in short if line.startswith("[ERROR]"))
            _, summary = report(REPLAY_TEST, failed=True).splitlines()
            good = "".join(short) + summary + "\n"
            check.negative_log(selector, 1, good)
            for bad in (
                good.replace(difference, "unrelated failure"),
                good.replace(REPLAY_TEST, "main.inboxproof_itf_inventory"),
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

    def test_pinned_odin_negative_captures_with_and_without_terminal_echo(self):
        self.assertEqual(NEGATIVE_CAPTURES.keys(), {selector for selector, _, _ in ledger.MUTANTS})
        for selector in NEGATIVE_CAPTURES:
            capture = captured_negative(selector)
            footer = capture.splitlines(keepends=True)[-2]
            with self.subTest(selector=selector):
                check.negative_log(selector, 1, capture)
                check.negative_log(selector, 1, capture.replace(footer, ""))
        # The integrated failure logged the same diagnostic after the caller moved.
        check.negative_log("duplicate_send", 1, captured_negative("duplicate_send").replace(":499:", ":503:"))

    def test_pinned_unknown_error_before_running_preserves_failure_contract(self):
        good = EARLY_UNKNOWN_CAPTURE
        error, running, failed = good.splitlines(keepends=True)[4:7]
        footer = " - main.inboxproof_replay \tunknown inboxproof mutant\n"
        check.negative_log("nonexistent", 1, good)
        check.negative_log("nonexistent", 1, good.replace(footer, ""))
        for case, output in {
            "footer alone": good.replace(error, ""),
            "error after Failed": good.replace(error + running + failed, running + failed + error),
            "Failed before Running": good.replace(running + failed, failed + running),
            "wrong Running ordinal": good.replace(running, running.replace("#0", "#1")),
            "wrong Running test": good.replace(running, running.replace(REPLAY_TEST, "main.other")),
            "duplicate Running": good.replace(running, running * 2),
            "duplicate Failed": good.replace(failed, failed * 2),
            "errors on both sides": good.replace(running, running + error),
            "wrong error source": good.replace(error, error.replace(":inboxproof_replay()", ":unrelated()")),
            "unrelated line before Running": good.replace(running, "setup failed\n" + running),
            "unexpected fixture": good.replace(running, "chat-test\n" + running),
            "injected corpus marker": good.replace(running, "inboxproof replay complete 211 12394\n" + running),
            "wrong summary": good.replace("The test failed.", "The test was successful."),
            "wrapper rejection": good + "Inbox proof: wrong Inbox negative transcript for nonexistent\n",
        }.items():
            with self.subTest(case=case), self.assertRaises((dispatch.Rejected, native_tests.Rejected)):
                check.negative_log("nonexistent", 1, output)

    def test_negative_echo_cannot_supply_or_displace_live_errors(self):
        for selector, (_, _, _, _, _, site, difference, target) in NEGATIVE_CAPTURES.items():
            good = captured_negative(selector)
            first = next(line for line in good.splitlines(keepends=True) if line.startswith("[ERROR]"))
            failed = next(line for line in good.splitlines(keepends=True) if "changed state to Failed." in line)
            finished, footer, _ = good.splitlines(keepends=True)[-3:]
            bad = {
                "footer alone": good.replace(first, ""),
                "missing start": "".join(line for line in good.splitlines(keepends=True)
                                          if "changed state to Running." not in line),
                "different test index": good.replace(failed, failed.replace("#0", "#1")),
                "duplicate live error": good.replace(first, first * 2),
                "extra live error": good.replace(first, first.replace(difference, "setup failed") + first),
                "wrong live source": good.replace(site, "unrelated.odin:1:unrelated()"),
                "bare diagnostic": good.replace(first, difference + "\n"),
                "live error in footer slot": good.replace(footer, first),
                "footer before Finished": good.replace(finished + footer, footer + finished),
                "footer before failure": good.replace(failed, footer + failed).replace(finished + footer, finished),
                "different footer test": good.replace(footer, footer.replace("main.", "alias.")),
                "unqualified footer test": good.replace(footer, footer.replace("main.", "")),
                "different footer diagnostic": good.replace(footer, footer.replace(difference, "setup failed")),
                "different footer spacing": good.replace(footer, footer.replace("\t", " ")),
                "duplicate footer": good.replace(footer, footer * 2),
                "extra footer test": good.replace(footer, footer + footer.replace(REPLAY_TEST, "main.other")),
                "unrelated trailer": good + "fixture teardown failed\n",
                "injected receipt": good + f"inboxproof checked mutant {selector}\n",
                "extra Running test": good.replace(first, failed.replace(REPLAY_TEST, "main.other")
                                                   .replace("Failed.", "Running.") + first),
                "premature success": good.replace(failed, failed.replace("Failed.", "Successful.") + failed),
                "premature Finished": good.replace(first, finished + first).replace(finished + footer, footer),
            }
            if target:
                running = next(line for line in good.splitlines(keepends=True) if "changed state to Running." in line)
                failed_at = next(line for line in good.splitlines(keepends=True) if "inboxproof replay failed at" in line)
                bad.update({
                    "replay error before Running": good.replace(first, "").replace(running, first + running),
                    "missing failed-at": good.replace(failed_at, ""),
                    "duplicate failed-at": good.replace(failed_at, failed_at * 2),
                    "wrong failed-at target": good.replace(failed_at, failed_at.replace(target, "reply/named/other.itf.json")),
                    "wrong error order": good.replace(first + failed_at, failed_at + first),
                    "failed-at in footer": good.replace(footer, footer.replace(difference, f"inboxproof replay failed at {target}")),
                })
            for case, output in bad.items():
                with self.subTest(selector=selector, case=case), self.assertRaises(
                    (dispatch.Rejected, native_tests.Rejected)
                ):
                    check.negative_log(selector, 1, output)

    def test_mutant_child_emits_receipt_only_after_valid_native_failure(self):
        captures = [(selector, captured_negative(selector)) for selector in NEGATIVE_CAPTURES]
        captures.append(("nonexistent", EARLY_UNKNOWN_CAPTURE))
        for selector, good in captures:
            receipt = f"inboxproof checked mutant {selector}\n"
            argv = ("inbox-tests", f"-tests:{REPLAY_TEST}")
            selection = f"{check.FIXTURE_FAILURE}|{check.CORPUS_LINE}|{check.VERDICT_LINE}"
            command = dispatch.Command(selector, argv, Path.cwd(), (), (), 1, exit=1,
                                       tests=(REPLAY_TEST,), select=selection, lines=(receipt.rstrip("\n"),))
            first = next(line for line in good.splitlines(keepends=True) if line.startswith("[ERROR]"))
            for output in (good, good.replace(first, "")):
                with self.subTest(selector=selector, early=good == EARLY_UNKNOWN_CAPTURE, full=output == good), \
                        patch.dict(os.environ, {check.MUTANT_ENV: selector}), \
                        patch.object(check.subprocess, "run", return_value=CompletedProcess(argv, 1, output.encode())), \
                        TextIOWrapper(BytesIO(), encoding="utf-8") as stream, patch.object(sys, "stdout", stream):
                    if output == good:
                        self.assertEqual(check.mutant_child(selector, argv), 1)
                        retained = stream.buffer.getvalue().decode()
                        self.assertEqual(retained, good + receipt)
                        dispatch._check_output(command, 1, retained)
                        check.negative_log(selector, 1, retained.removesuffix(receipt))
                    else:
                        with self.assertRaises(dispatch.Rejected):
                            check.mutant_child(selector, argv)
                        self.assertEqual(stream.buffer.getvalue(), output.encode())


class InboxHistory(unittest.TestCase):
    def test_archived_origins_admit_only_archive_raven_including_archived_current(self):
        raw = (check.HERE / "regressions/v1/manifest.json").read_bytes()
        manifest = history.canonical_document(raw)
        for case, entry in {**manifest["cases"], "current": manifest["current"]}.items():
            origins = entry["origins"]
            commits = {lane: origin["commit"] for lane, origin in origins.items()}
            history.origin_table(origins, commits)
            for revision in (*INTERMEDIATE_RAVEN_PINS, ledger.CURRENT_RAVEN_PIN):
                with self.subTest(case=case, revision=revision):
                    changed = deepcopy(origins)
                    changed["reply/named"]["raven"] = revision
                    with self.assertRaisesRegex(dispatch.Rejected,
                                                "wrong Inbox history archived generator identity"):
                        history.origin_table(changed, commits)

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
