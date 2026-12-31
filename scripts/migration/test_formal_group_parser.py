"""Static transcript fixtures for the project verification parser."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from formal_group import parse_list, parse_run


BINDINGS = "bindings odin/flowapi/lean_native/flowapi_raven.gen.odin"
BINDING_PART = BINDINGS + " (from odin/flowapi/proofs/Flowapi.lean)"
MODEL = "model tests/attempt_watch/budget.qnt"
MODEL_PART = MODEL + " (simulate 1000x60, 3 runs)"
REPLAY = "replay tests/attempt_watch/replay"
REPLAY_PART = REPLAY + " (tests/attempt_watch/budget.qnt)"
REASON = (
    "vendor/miko/acp/driver.odin uses core:sys/posix; list what the replay reads "
    "under replays.tests/attempt_watch/replay.inputs in raven.json"
)
ADVICE = (
    "  if it reads only its traces, add (otherwise put its files and directories in the list):\n"
    '  {"version":1,"replays":{"tests/attempt_watch/replay":{"inputs":[]}}}\n'
)
SIMULATED = 'note: 1 model was simulated only; "verify" in raven.json adds a model checker\n'
INVENTORY = (
    "bindings     odin/flowapi/lean_native/flowapi_raven.gen.odin (from odin/flowapi/proofs/Flowapi.lean)\n"
    "model        tests/attempt_watch/budget.qnt (simulate 1000x60, 3 runs)\n"
    "replay       tests/attempt_watch/replay (tests/attempt_watch/budget.qnt)\n"
    "skipped      odin/runstore/replay/main.odin: test:runstore runs the release fault controls.\n"
    "not searched vendor/raven: another checkout; run raven verify there\n"
    "raven verify: 3 parts, 1 skipped, 0 unresolved\n"
)
LIST = (
    INVENTORY
    + f"would reuse  {BINDINGS}\n"
    + f"would run    {MODEL}: no stored pass for these inputs; changed since the last pass: its command\n"
    + f"would run    {REPLAY}: cannot be reused: {REASON}\n"
    + ADVICE
    + "raven verify: 2 would run, 1 would be reused\n"
    + SIMULATED
)
RUN = (
    INVENTORY
    + f"reused  {MODEL}\n"
    + f"note: {REPLAY} cannot be reused: {REASON}\n"
    + ADVICE
    + f"ok      {BINDINGS} (1.1 s)\n"
    + f"ok      {REPLAY} (0.3 s)\n"
    + "raven verify: 3 passed, 0 failed, 0 blocked, 0 unresolved, 1 skipped\n"
    + "raven verify: 2 ran, 1 reused\n"
    + SIMULATED
)


class TranscriptTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(TemporaryDirectory())
        self.log = Path(directory) / "stdout.log"

    def list(self, transcript=LIST):
        self.log.write_text(transcript)
        return parse_list(self.log)

    def run_transcript(self, plan, transcript=RUN, *, fresh=False):
        self.log.write_text(transcript)
        return parse_run(self.log, plan, fresh)

    def test_native_predictions_and_actual_origins(self):
        plan = self.list()
        self.assertEqual(set(plan.parts), {BINDING_PART, MODEL_PART, REPLAY_PART})
        self.assertEqual(plan.hits, {BINDING_PART})
        self.assertEqual(plan.skipped, {
            "odin/runstore/replay/main.odin": "test:runstore runs the release fault controls.",
        })
        self.assertEqual(plan.outside, {"vendor/raven"})
        self.assertEqual(self.run_transcript(plan), ((2, 1), {MODEL_PART}, {BINDING_PART, REPLAY_PART}))

    def test_native_short_binding_reuse_and_fresh_execution(self):
        plan = self.list()
        run = RUN.replace(f"reused  {MODEL}", f"reused  {BINDINGS}").replace(
            f"ok      {BINDINGS} (1.1 s)", f"ok      {MODEL} (8.0 s)"
        )
        self.assertEqual(self.run_transcript(plan, run), ((2, 1), {BINDING_PART}, {MODEL_PART, REPLAY_PART}))
        fresh_run = RUN.replace(f"reused  {MODEL}", f"ok      {MODEL} (3.7 s)").replace(
            "2 ran, 1 reused", "3 ran, 0 reused"
        )
        self.assertEqual(self.run_transcript(plan, fresh_run, fresh=True), ((3, 0), set(), set(plan.parts)))

    def test_native_variants_preserve_details_and_all_reused(self):
        first = MODEL + " (simulate 10x2, runs matching (a: b))"
        second = MODEL + " (simulate 20x2, 1 run)"
        inventory = f"{first}\n{second}\nraven verify: 2 parts, 0 skipped, 0 unresolved\n"
        note = SIMULATED.replace("1 model was", "2 models were")
        plan = self.list(
            inventory + f"would run    {first}: --fresh\nwould run    {second}: --fresh\n"
            "raven verify: 2 would run, 0 would be reused\n" + note
        )
        verdicts = (
            f"reused  {second}\nreused  {first}\n"
            "raven verify: 2 passed, 0 failed, 0 blocked, 0 unresolved, 0 skipped\n"
            "raven verify: 0 ran, 2 reused\n" + note
        )
        self.assertEqual(self.run_transcript(plan, inventory + verdicts), ((0, 2), {first, second}, set()))
        with self.assertRaises(ValueError):
            self.run_transcript(plan, inventory + verdicts.replace(f"reused  {first}", f"reused  {MODEL}"))

    def test_list_refuses_incomplete_or_unexpected_records(self):
        for old, new in (
            ("3 parts", "2 parts"),
            ("1 skipped, 0 unresolved", "1 skipped, 1 unresolved"),
            ("not searched vendor/raven: another checkout; run raven verify there",
             "unresolved   tests/regression: traces that no replay program is known for"),
            ("not searched vendor/raven: another checkout; run raven verify there",
             "not searched vendor/raven: skipped by a config error"),
            ("raven verify: 3 parts", "check        tests/attempt_watch/budget.qnt (safe: veil)\nraven verify: 3 parts"),
            ("raven verify: 3 parts", "refute       tests/attempt_watch/budget.qnt (bad: simulator, then veil)\nraven verify: 3 parts"),
            ("raven verify: 3 parts", "tool         tlc\nraven verify: 3 parts"),
            ("raven verify: 3 parts", "raven verify: 3 parts, 1 skipped, 0 unresolved; 1 needs Java\nraven verify: 3 parts"),
            ("2 would run, 1 would be reused", "1 would run, 2 would be reused"),
            ("raven verify: 2 would run, 1 would be reused\n", ""),
            (f"would reuse  {BINDINGS}\n", ""),
            (f"would reuse  {BINDINGS}", f"would reuse  bindings odin/other/flowapi_raven.gen.odin"),
            (f"would reuse  {BINDINGS}", f"would reuse  {BINDINGS}\nwould reuse  {BINDING_PART}"),
            (ADVICE, ADVICE.replace('"inputs":[]', '"inputs":[],"inputs":[]')),
            (ADVICE, ADVICE.replace('"tests/attempt_watch/replay"', '"somewhere/else"')),
            (ADVICE, ADVICE.splitlines(keepends=True)[0]),
            (SIMULATED, SIMULATED.replace("1 model was", "2 models were")),
        ):
            with self.subTest(old=old, new=new), self.assertRaises(ValueError):
                self.list(LIST.replace(old, new))

    def test_run_refuses_inconsistent_inventory_verdicts_and_diagnostics(self):
        plan = self.list()
        for old, new in (
            (INVENTORY, ""),
            (f"reused  {MODEL}\n", ""),
            (f"reused  {MODEL}", f"reused  {MODEL}\nreused  {MODEL_PART}"),
            (f"reused  {MODEL}", f"reused  {MODEL} (simulate 100x60, 3 runs)"),
            (f"ok      {BINDINGS}", "ok      bindings flowapi_raven.gen.odin"),
            ("(1.1 s)", "(1.1 ms)"),
            ("(1.1 s)", "(reused)"),
            ("ok      " + REPLAY, "FAIL    " + REPLAY),
            ("test:runstore runs the release fault controls.", "test:runstore different reason"),
            ("vendor/raven: another checkout", "vendor/odin-http-client: another checkout"),
            ("raven verify: 2 ran, 1 reused\n", ""),
            ("2 ran, 1 reused", "3 ran, 0 reused"),
            ("0 failed, 0 blocked, 0 unresolved", "0 failed, 1 blocked, 0 unresolved"),
            ("0 failed, 0 blocked, 0 unresolved", "1 failed, 0 blocked, 0 unresolved"),
            ("0 failed, 0 blocked, 0 unresolved", "0 failed, 0 blocked, 1 unresolved"),
            (f"note: {REPLAY}", "note: replay tests/unrelated/replay"),
            (f"note: {REPLAY} cannot be reused: {REASON}\n", ""),
            (SIMULATED, SIMULATED + "note: entirely unknown diagnostic\n"),
        ):
            with self.subTest(old=old, new=new), self.assertRaises(ValueError):
                self.run_transcript(plan, RUN.replace(old, new))
        with self.assertRaisesRegex(ValueError, "inconsistent Raven reuse"):
            self.run_transcript(plan, fresh=True)

    def test_legacy_aggregate_only_keeps_ambiguous_origins_open(self):
        plan = self.list(
            "proof Alpha.lean [reuse]\nproof Beta.lean would run\n"
            "raven verify: 2 parts, 0 skipped, 0 unresolved\n"
        )
        self.assertEqual(plan.hits, {"proof Alpha.lean"})
        passed = "ok proof Alpha.lean (0.5 s)\nok proof Beta.lean (0.4 s)\n"
        totals = "raven verify: 2 passed, 0 failed, 0 blocked, 0 unresolved, 0 skipped"
        self.assertEqual(
            self.run_transcript(plan, passed + totals),
            ((2, 0), set(), set(plan.parts)),
        )
        self.assertEqual(
            self.run_transcript(plan, passed + totals + ", 1 ran, 1 reused"),
            ((1, 1), set(plan.parts), set()),
        )
